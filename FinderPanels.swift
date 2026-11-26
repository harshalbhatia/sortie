import AppKit
import AVFoundation
import ImageIO
import PDFKit
import SwiftUI

/// A held key can cross a sheet boundary on macOS. Only navigation keys may repeat.
struct FinderRepeatGuard: NSViewRepresentable {
    final class Coordinator {
        var monitor: Any?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view] event in
            guard event.isARepeat, let root = view?.window, let window = event.window,
                  window === root || window.sheetParent === root else { return event }
            if let editor = window.firstResponder as? NSTextView, editor.isEditable,
               !event.modifierFlags.contains(.command), ![36, 53, 76].contains(event.keyCode) { return event }
            return [123,124,125,126].contains(event.keyCode) ? event : nil
        }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

struct FinderModal<Content: View>: View {
    let title: String
    let subtitle: String
    let close: () -> Void
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                FilingHeading(title: title, subtitle: subtitle)
                FilingButton(command: .init("Close", "Esc", .escape, action: close))
            }
            content
        }.padding(24).frame(minWidth: 520, idealWidth: 640, maxWidth: 820, alignment: .topLeading)
    }
}

struct FinderInstructionsSheet: View {
    let names: [String]
    let modelAvailable: Bool
    let use: ([String: String]) -> Void
    let close: () -> Void
    @FinderViewState private var notes: [String: String]
    @FocusState private var focused: String?

    init(names: [String], initial: [String: String], modelAvailable: Bool, use: @escaping ([String: String]) -> Void, close: @escaping () -> Void) {
        self.names = names; self.modelAvailable = modelAvailable; self.use = use; self.close = close
        _notes = State(initialValue: initial)
    }

    private var total: Int { names.reduce(0) { $0 + (notes[$1]?.count ?? 0) } }
    private var valid: Bool {
        total <= StoreCategory.totalInstructionLimit && names.allSatisfy { (notes[$0]?.count ?? 0) <= StoreCategory.instructionLimit }
    }

    var body: some View {
        FinderModal(title: "Filing instructions", subtitle: modelAvailable
            ? "Describe what belongs in each folder. The on-device model uses your descriptions."
            : "Enter words or phrases from a file name or its text, separated by commas. For example, boarding pass, train ticket.", close: close) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(names, id: \.self) { name in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Label(name, systemImage: "folder").fontWeight(.medium)
                                Spacer()
                                if let count = notes[name]?.count, count > StoreCategory.instructionLimit {
                                    Text("\(count)/240").foregroundStyle(.red)
                                }
                            }
                            TextField("What belongs here?", text: Binding(get: { notes[name] ?? "" }, set: { notes[name] = $0 }), axis: .vertical)
                                .lineLimit(1...4).textFieldStyle(.roundedBorder).focused($focused, equals: name).accessibilityLabel("Filing instructions for " + name)
                            if !modelAvailable, let note = notes[name], !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                if let phrases = FinderFilingGuide.matchPhrases(note) {
                                    if focused == name {
                                        Text("Looks for " + phrases.map { "“" + $0.trimmingCharacters(in: .whitespaces) + "”" }.joined(separator: " or ")).font(.caption).foregroundStyle(.secondary)
                                    }
                                } else {
                                    Label("This description needs the on-device model. Use a short phrase list to match files in this edition.", systemImage: "info.circle").font(.caption)
                                }
                            }
                        }
                    }
                }.padding(4)
            }.frame(maxHeight: 370)
            HStack {
                Text(total > StoreCategory.totalInstructionLimit ? "Use up to 2,400 characters across all folders." : "Leave blank to use Sortie’s usual suggestions.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                FilingButton(command: .init("Use instructions", "⌘↩", .return, .command, enabled: valid) {
                    use(notes.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty })
                }, primary: true)
            }
        }.onAppear { focused = names.first }
    }
}

/// Single digits act immediately. A prefix keeps longer numbers unambiguous.
func categoryKeyHint(_ number: Int) -> String {
    number <= 9 ? String(number) : ";\(number)↩"
}

struct FinderCategoryNumberButton: View {
    let names: [String]
    let keys: [String: Int]
    let apply: (String) -> Void
    @FinderViewState private var entryOpen = false
    @FinderViewState private var input = ""
    @FocusState private var focused: Bool
    private var match: String? {
        guard let number = Int(input), number > 0, String(number) == input else { return nil }
        return names.first { keys[$0] == number }
    }
    var body: some View {
        if names.contains(where: { (keys[$0] ?? 0) > 9 }) {
            FilingButton(command: .init("By number…", ";", ";") { input = ""; entryOpen = true })
                .sheet(isPresented: $entryOpen) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Destination number").font(.headline)
                        TextField("Number", text: $input)
                            .focused($focused).onSubmit { useNumber() }
                        Text(match ?? (input.isEmpty ? "Enter the number beside a destination." : "No destination has that number."))
                            .foregroundStyle(.secondary)
                        HStack {
                            FilingButton(command: .init("Cancel", "Esc", .escape) { entryOpen = false })
                            Spacer()
                            FilingButton(command: .init("Use number", "↩", .return, enabled: match != nil, action: useNumber), primary: true)
                        }
                    }.padding(20).frame(width: 340).onAppear { focused = true }
                }
        }
    }
    private func useNumber() {
        guard let match else { return }
        entryOpen = false
        apply(match)
    }
}

struct FileDestinationSheet: View {
    let row: FinderDraftRow
    let categories: [String]
    let keys: [String: Int]
    let folder: String
    let pick: (String?) -> Void
    let close: () -> Void
    @FinderViewState private var choice = 0
    private var options: [String] { ["Keep in " + folder] + categories.map { $0 + "/" } }
    var body: some View {
        FinderModal(title: "Choose a destination", subtitle: row.file.filename + " · Once filed, your choice helps Sortie suggest folders for similar files.", close: close) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(options.enumerated()), id: \.offset) { index, name in
                            let slot = index == 0 ? 0 : keys[categories[index - 1]]
                            Button { choice = index } label: {
                                HStack {
                                    Image(systemName: choice == index ? "checkmark.circle.fill" : "circle").foregroundStyle(.tint)
                                    Text(name); Spacer(); if let slot { FilingKey(categoryKeyHint(slot)) }
                                }.padding(6).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .background(choice == index ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 5))
                                .modifier(OptionNumberKey(number: slot ?? -1))
                                .id(index)
                        }
                    }
                }.frame(maxHeight: 320).onChange(of: choice) { _, i in proxy.scrollTo(i) }
            }
            HStack {
                FinderCategoryNumberButton(names: categories, keys: keys) { name in
                    if let index = categories.firstIndex(of: name) { choice = index + 1 }
                }
                FilingButton(command: .init("Previous", "↑", .upArrow) { choice = max(0, choice - 1) })
                FilingButton(command: .init("Next", "↓", .downArrow) { choice = min(options.count - 1, choice + 1) })
                Spacer()
                FilingButton(command: .init("Use for this file", "↩", .return) { pick(choice == 0 ? nil : categories[choice - 1]) }, primary: true)
            }
        }.onAppear { choice = row.destination.flatMap { categories.firstIndex(of: $0) }.map { $0 + 1 } ?? 0 }
    }
}

struct OptionNumberKey: ViewModifier {
    let number: Int
    @ViewBuilder func body(content: Content) -> some View {
        if (0...9).contains(number) { content.keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: []) }
        else { content }
    }
}

struct FinderCommandMenu: View {
    let commands: [FilingCommand]
    let close: () -> Void
    let run: (FilingCommand) -> Void
    @FinderViewState private var query = ""
    @FinderViewState private var index = 0
    @FocusState private var typing: Bool
    private var filtered: [FilingCommand] { commands.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) } }
    var body: some View {
        FinderModal(title: "Commands", subtitle: "", close: close) {
            TextField("Find an action", text: $query).textFieldStyle(.roundedBorder).focused($typing)
            ScrollViewReader { proxy in
                ScrollView { LazyVStack(spacing: 2) { ForEach(Array(filtered.enumerated()), id: \.element.id) { offset, cmd in
                    Button { if cmd.enabled { run(cmd) } } label: {
                        HStack { Text(cmd.title); Spacer(); FilingKey(cmd.hint) }.padding(7).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(!cmd.enabled)
                        .background(index == offset ? Color.accentColor.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 5)).id(offset)
                } } }.frame(height: 265).onChange(of: index) { _, new in proxy.scrollTo(new) }
            }
            HStack {
                FilingButton(command: .init("Previous", "↑", .upArrow) { index = max(index - 1, 0) })
                FilingButton(command: .init("Next", "↓", .downArrow) { index = min(index + 1, max(0, filtered.count - 1)) })
                Spacer()
                FilingButton(command: .init("Run", "↩", .return, enabled: filtered.indices.contains(index) && filtered[index].enabled) {
                    if filtered.indices.contains(index), filtered[index].enabled { run(filtered[index]) }
                }, primary: true)
            }
        }.onChange(of: query) { _, _ in index = 0 }.onAppear { typing = true }
    }
}

struct DuplicateReviewSheet: View {
    let report: DuplicateReport
    let checking: Bool
    let error: String?
    let preferredID: String?
    @Binding var keeperID: String?
    let compare: () -> Void
    let revealFiled: (FiledCopyReference) -> Void
    let inspect: (ScannedFile) -> Void
    let stage: (ScannedFile, ScannedFile) -> Void
    let close: () -> Void
    @FinderViewState private var groupIndex = 0
    @FinderViewState private var extraID: String?
    private var groups: [[ScannedFile]] { report.exact + report.contentOnly + report.filed.map(\.downloads) }
    private var exact: Bool { groupIndex < report.exact.count }
    private var group: [ScannedFile] { groups.indices.contains(groupIndex) ? groups[groupIndex] : [] }
    private var filed: FiledCopyReference? {
        let index = groupIndex - report.exact.count - report.contentOnly.count
        return report.filed.indices.contains(index) ? report.filed[index].original : nil
    }
    private var keeper: ScannedFile? { group.first { $0.id == keeperID } }
    private var others: [ScannedFile] { group.filter { $0.id != keeperID } }
    private var extra: ScannedFile? { others.first { $0.id == extraID } ?? others.first }
    var body: some View {
        FinderModal(title: "Duplicate files", subtitle: "Checks loose files and originals Sortie previously filed in this folder.", close: close) {
            if checking { ProgressView("Comparing files on this Mac…") }
            else if let error { Text(error).foregroundStyle(.secondary) }
            else if groups.isEmpty { Text(report.skipped == 0 ? "No matching copies found." : "No matches among the files compared.") }
            else {
                HStack {
                    Text("Set \(groupIndex + 1) of \(groups.count)").font(.headline); Spacer()
                    FilingButton(command: .init("Previous set", "K", "k", enabled: groupIndex > 0) { groupIndex -= 1; keeperID = nil; extraID = nil })
                    FilingButton(command: .init("Next set", "J", "j", enabled: groupIndex + 1 < groups.count) { groupIndex += 1; keeperID = nil; extraID = nil })
                }
                if exact {
                    Text("Exact copies · choose the original to keep").font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) { ForEach(Array(group.enumerated()), id: \.element.id) { index, file in
                            Button { keeperID = file.id; extraID = nil } label: {
                                HStack { Image(systemName: keeperID == file.id ? "checkmark.circle.fill" : "circle")
                                    Text(file.filename); Spacer(); if index < 9 { FilingKey(String(index + 1)) } }
                            }.buttonStyle(.bordered).modifier(OptionNumberKey(number: index + 1))
                        } }
                    }.frame(maxHeight: 215)
                    if let keeper, let extra {
                        Picker("Extra copy", selection: Binding(get: { extra.id }, set: { extraID = $0 })) {
                            ForEach(others) { Text($0.filename).tag($0.id) }
                        }
                        Text("Keep \(keeper.filename). Stage \(extra.filename) for Finder Trash in the batch.").foregroundStyle(.secondary)
                        FilingButton(command: .init("Stage extra copy", "T", "t") { stage(keeper, extra) }, primary: true)
                    }
                } else {
                    if let filed {
                        Text("Matching file already filed").font(.headline)
                        Text(filed.relativePath).font(.body.monospaced()).textSelection(.enabled)
                        FilingButton(command: .init("Reveal filed original", "⌘O", "o", .command) { revealFiled(filed) })
                        Text("The file data matches byte for byte. Review the new download below.").foregroundStyle(.secondary)
                    } else {
                        Text("Same file data · inspect separately").font(.headline)
                        Text("Finder metadata or resource forks differ or could not be verified. Sortie keeps these copies.").foregroundStyle(.secondary)
                    }
                    Text("Choose a file to inspect.").font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(group.enumerated()), id: \.element.id) { index, file in
                                Button { inspect(file) } label: {
                                    HStack {
                                        Text(file.filename); Spacer()
                                        if index < 9 { FilingKey(String(index + 1)) }
                                    }
                                }.buttonStyle(.bordered).modifier(OptionNumberKey(number: index + 1))
                            }
                        }
                    }.frame(maxHeight: 180)
                }
            }
            if report.skipped > 0 { Text("\(report.skipped) candidates changed or could not be read.").foregroundStyle(.secondary) }
            FilingButton(command: .init("Check again", "⌘R", "r", .command, enabled: !checking) {
                groupIndex = 0; keeperID = nil; extraID = nil; compare()
            })
        }.onAppear { selectPreferredSet() }
            .onChange(of: checking) { _, active in if !active { selectPreferredSet() } }
    }
    private func selectPreferredSet() {
        groupIndex = groups.firstIndex { set in set.contains { $0.id == preferredID } } ?? 0
    }
}

private enum LocalPreview {
    case image(CGImage), document(PDFDocument), text(String), audio(AVAudioPlayer)
}

/// Render only local, verified bytes. External links and media references are never handed to a viewer.
struct FinderQuickLook: View {
    let file: ScannedFile
    let root: URL
    let reveal: () -> Void
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { FilingHeading(title: "Quick Look", subtitle: file.filename)
                FilingButton(command: .init("Reveal in Finder", "⌘R", "r", .command, action: reveal))
                FilingButton(command: .init("Close", "Esc", .escape, action: close)) }
            Divider()
            FinderPreviewContent(file: file, root: root, inline: false)
        }.padding(24).frame(minWidth: 660, idealWidth: 790, minHeight: 465, idealHeight: 590)
    }
}

struct FinderPreviewContent: View {
    let file: ScannedFile
    let root: URL
    let inline: Bool
    @FinderViewState private var content: LocalPreview?
    @FinderViewState private var note = "Opening local preview…"
    @FinderViewState private var page = 0
    @FinderViewState private var playing = false
    var body: some View {
        Group {
            switch content {
            case let .image(image):
                Image(decorative: image, scale: 1).resizable().scaledToFit().accessibilityLabel(file.filename)
            case let .document(doc):
                VStack(spacing: 7) {
                    if let p = doc.page(at: page) { Image(nsImage: p.thumbnail(of: NSSize(width: 1300, height: 1500), for: .cropBox)).resizable().scaledToFit() }
                    if inline {
                        Text("Page 1 of \(doc.pageCount)").font(.caption).foregroundStyle(.secondary)
                    } else {
                        HStack {
                            FilingButton(command: .init("Previous page", "←", .leftArrow, enabled: page > 0) { page -= 1 })
                            Text("\(page + 1) / \(doc.pageCount)").monospacedDigit()
                            FilingButton(command: .init("Next page", "→", .rightArrow, enabled: page + 1 < doc.pageCount) { page += 1 })
                        }
                    }
                }
            case let .text(text):
                ScrollView { Text(text).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            case let .audio(player):
                VStack(spacing: 18) {
                    Image(systemName: "waveform").font(.system(size: 68)).foregroundStyle(.tint)
                    Text(Duration.seconds(player.duration).formatted(.time(pattern: .minuteSecond))).monospacedDigit()
                    FilingButton(command: .init(playing ? "Pause" : "Play", "Space", .space) {
                        if player.isPlaying { player.pause(); playing = false } else { if player.currentTime >= player.duration { player.currentTime = 0 }; playing = player.play() }
                    })
                }
            case nil:
                VStack(spacing: 12) {
                    Image(systemName: isAudio ? "waveform" : "doc").font(.system(size: inline ? 32 : 48))
                    Text(note).multilineTextAlignment(.center).font(inline ? .callout : .headline)
                }.foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: file.id) { await load() }
            .task(id: playing) {
                guard playing, case let .audio(player) = content else { return }
                while !Task.isCancelled, player.isPlaying { try? await Task.sleep(for: .milliseconds(250)) }
                if !Task.isCancelled { playing = false }
            }
            .onDisappear { if case let .audio(player) = content { player.stop() } }
    }
    private var fileExtension: String { (file.filename as NSString).pathExtension.lowercased() }
    private var isAudio: Bool { ["wav", "mp3", "m4a", "aif", "aiff", "caf", "aac"].contains(fileExtension) }
    @MainActor private func load() async {
        do {
            let ext = fileExtension
            let audio = isAudio
            if inline && audio { note = "Open Quick Look to play audio."; return }
            if inline { try await Task.sleep(for: .milliseconds(120)) }
            let read = Task.detached(priority: .userInitiated) { [file, root] in
                try Task.checkCancellation()
                if !audio { return try LocalFolder.previewData(file, in: root) }
                guard file.size <= 64 * 1024 * 1024 else { throw Problem("This audio file exceeds the 64 MiB preview limit.") }
                return try LocalFolder.withFolder(root) { folder in
                    try folder.withContent(file) { try $0.readExactly(Int(file.size)) }
                }
            }
            let data = try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
            try Task.checkCancellation()
            if audio { content = .audio(try AVAudioPlayer(data: data)); return }
            if ext == "pdf", let doc = PDFDocument(data: data), doc.pageCount > 0 { content = .document(doc); return }
            if LocalFolder.textTypes.contains(ext), let text = String(data: data.prefix(128 * 1024), encoding: .utf8) {
                content = .text(text); return
            }
            if let source = CGImageSourceCreateWithData(data as CFData, nil),
               let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways:true,
                  kCGImageSourceCreateThumbnailWithTransform:true, kCGImageSourceThumbnailMaxPixelSize:1800] as CFDictionary) {
                content = .image(image); return
            }
            note = "This file has no supported local preview."
        } catch { note = error.localizedDescription }
    }
}

struct FinderFolderNameSheet: View {
    enum Mode { case destination, catchAll(String?) }
    let mode: Mode

    let existing: [String]
    let protected: [String]
    let choose: (String?) -> Void
    let close: () -> Void
    @FinderViewState private var text = ""
    @FocusState private var focus: Bool
    private var name: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var configuringCatchAll: Bool {
        if case .catchAll = mode { return true }
        return false
    }
    private var reason: String? {
        if name.isEmpty { return "Enter a folder name." }
        if !FinderExecutor.validCategory(name) || name.count > 48 || FinderSuggestions.key(name) == FinderSuggestions.key(Classifier.review) { return "Use a folder name of up to 48 characters without path separators." }
        if protected.contains(where: { FinderSuggestions.key($0) == FinderSuggestions.key(name) }) { return "An existing protected folder has this name." }
        if !configuringCatchAll && existing.contains(where: { FinderSuggestions.key($0) == FinderSuggestions.key(name) }) { return "This name is already in the list." }
        return nil
    }
    var body: some View {
        FinderModal(title: configuringCatchAll ? "Catch-all folder" : "Add a destination",
                    subtitle: configuringCatchAll ? "Use this folder for unmatched files in manual reviews. You approve the moves in Finder spread." : "This folder is created when an approved file needs it.", close: close) {
            TextField("Folder name", text: $text).textFieldStyle(.roundedBorder).focused($focus)
            if let reason, !name.isEmpty { Text(reason).foregroundStyle(.secondary) }
            HStack {
                FilingButton(command: .init(configuringCatchAll ? "Use folder" : "Add to review", "↩", .return, enabled: reason == nil) {
                    guard reason == nil else { return }
                    choose(existing.first { FinderSuggestions.key($0) == FinderSuggestions.key(name) } ?? name)
                }, primary: true)
                if configuringCatchAll {
                    FilingButton(command: .init("Keep unmatched files here", "⌘0", "0", .command) { choose(nil) })
                }
            }
        }.onAppear {
            if case let .catchAll(current) = mode { text = current ?? "Miscellaneous" }
            focus = true
        }
    }
}
