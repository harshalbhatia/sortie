import SwiftUI
import AppKit

struct FolderToolsView: View {
    @StateObject private var m: FolderToolsModel
    let bareKeys: Bool
    let close: () -> Void
    @FocusState private var field: Int?

    init(mode: FolderToolMode, folder: FolderRecord, root: URL, files: [ScannedFile],
         categories: CategoryList, store: Store, bareKeys: Bool, close: @escaping () -> Void) {
        _m = StateObject(wrappedValue: FolderToolsModel(mode: mode, folder: folder, root: root,
                                                      files: files, categories: categories, store: store))
        self.bareKeys = bareKeys; self.close = close
    }

    struct Action: Identifiable {
        let title: String
        let key: KeyEquivalent
        let modifiers: EventModifiers
        let enabled: Bool
        let perform: () -> Void
        var id: String { title }
        var hint: String {
            let symbol: String
            switch key {
            case .return: symbol = "↩"
            case .escape: symbol = "Esc"
            case .upArrow: symbol = "↑"
            case .downArrow: symbol = "↓"
            default: symbol = String(key.character).uppercased()
            }
            return (modifiers.contains(.control) ? "⌃" : "") + (modifiers.contains(.option) ? "⌥" : "") + (modifiers.contains(.command) ? "⌘" : "") + symbol
        }
    }
    private func act(_ name: String, _ key: KeyEquivalent, _ modifiers: EventModifiers = [], _ enabled: Bool = true, _ run: @escaping () -> Void) -> Action {
        let letter = key.character.isLetter
        let mods: EventModifiers = letter && modifiers.isEmpty && !bareKeys ? .control : modifiers
        return Action(title: name, key: key, modifiers: mods, enabled: enabled, perform: run)
    }

    private var actions: [Action] {
        var list = [Action]()
        switch m.step {
        case .home:
            if m.mode == .rules {
                list = [
                    act("New rule", "n", [], !m.vocabulary.items.isEmpty) { m.beginRule(edit: false) },
                    act("Edit rule", "e", [], m.rule != nil) { m.beginRule(edit: true) },
                    act("Previous rule", .upArrow, [], m.ruleIndex > 0) { m.chooseRule(-1) },
                    act("Next rule", .downArrow, [], m.ruleIndex + 1 < m.rules.count) { m.chooseRule(1) },
                    act("Preview run", "t", [], m.rule != nil) { m.previewManual() },
                    act(m.rule?.scheduleMinutes == nil ? "Enable schedule…" : "Pause schedule", "s", [], m.rule != nil) {
                        if m.rule?.scheduleMinutes != nil { m.disableSchedule() }
                        else { m.message = ""; m.step = .approveSchedule }
                    },
                    act("Remove rule…", "d", [], m.rule != nil) { m.step = .approveDelete }
                ]
            } else { list = [act("Compare contents…", "b") { m.step = .allowCompare }] }
        case .draft:
            list = [
                act("Test rule", "t", [.command]) { field = nil; m.testDraft() },
                act("Save rule", "s", [.command], m.preview != nil) { m.saveRule() },
                act("Next category", "c", [.option]) {
                    let items = m.vocabulary.items
                    if let i = items.firstIndex(where: { $0.id == m.target }) { m.target = items[(i + 1) % items.count].id }
                }
            ]
            for (index, label) in ["Rule name", "Name contains", "Extension", "Minimum age", "Minimum bytes"].enumerated() {
                list.append(act(label, KeyEquivalent(Character(String(index + 1))), .option) { field = index })
            }
        case .approveApply:
            let count = m.preview?.count ?? 0
            list = [act("Save \(count) labels", .return, .command, count > 0) { m.applyManual() }]
        case .approveSchedule:
            list = [act("Change interval", "i") { m.interval = m.interval == 60 ? 1440 : 60 },
                    act("Enable schedule", .return, .command) { m.saveSchedule() }]
        case .approveDelete: list = [act("Remove this rule", .return, .command) { m.deleteRule() }]
        case .allowCompare: list = [act("Read and compare", .return, .command) { m.compare() }]
        case .comparing: break
        case .sets:
            list = [
                act("Previous set", "[", [], m.groupIndex > 0) { m.changeGroup(-1) },
                act("Next set", "]", [], m.groupIndex + 1 < m.sets.count) { m.changeGroup(1) },
                act("Previous copy", .upArrow, [], m.copyIndex > 0) { m.selectCopy(-1) },
                act("Next copy", .downArrow, [], m.copyIndex + 1 < m.group.count) { m.selectCopy(1) },
                act("Keep this copy", "k", [], m.copy != nil) { m.keeper = m.copy; m.message = "Keeper selected." },
                act("Reveal other copy", "r", .command, m.other != nil) { m.reveal() }
            ]
        }
        list.append(act(m.step == .home || m.step == .sets ? "Done" : "Back", .escape) {
            m.cancelWork(); field = nil
            if m.step == .home || m.step == .sets { close() }
            else { m.preview = nil; m.step = .home; m.message = "" }
        })
        return list
    }

    private func toolButton(_ command: Action) -> some View {
        let writing = field != nil && command.modifiers.isEmpty && (command.key.character.isLetter || command.key == .upArrow || command.key == .downArrow)
        return Button { guard command.enabled else { return }; command.perform() } label: {
            HStack(spacing: 6) {
                Text(command.title)
                Text(command.hint).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
        }
        .keyboardShortcut(writing ? nil : KeyboardShortcut(command.key, modifiers: command.modifiers))
        .disabled(!command.enabled)
        .accessibilityLabel(command.title + ", " + command.hint)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading) {
                    Text(m.mode == .duplicates ? "Exact duplicates" : "Rules and schedules").font(.title2.bold())
                    Text(m.root.path).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("Commands  ⌘K") { showPalette() }.keyboardShortcut("k")
                Button("Shortcuts  ?") { showPalette() }
                    .keyboardShortcut(field == nil ? KeyboardShortcut("?", modifiers: []) : nil)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !m.message.isEmpty { Text(m.message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            Divider()
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading, spacing: 8) {
                ForEach(actions) { toolButton($0) }
            }
        }
        .padding(20).frame(minWidth: 610, idealWidth: 680, minHeight: 440, idealHeight: 520)
        .background(ToolKeyGuard().frame(width: 0, height: 0))
        .onAppear { m.checked { try m.reload() } }
        .onDisappear { m.cancelWork() }
        .sheet(isPresented: $m.palette) {
            ToolPalette(commands: actions, dismiss: { m.palette = false })
        }
    }

    private func showPalette() { field = nil; m.palette = true }

    @ViewBuilder private var content: some View {
        switch m.step {
        case .home:
            if m.mode == .duplicates {
                Text("Compare exact copies in this folder").font(.headline)
                Text("Each comparison checks the folder again. Pick the copy to keep, then inspect the other in Finder.")
            } else if m.rules.isEmpty {
                Text("No saved rules").font(.headline)
                Text("Choose a name, file type, size or age condition. Test it on this folder before saving.")
            } else {
                ForEach(Array(m.rules.enumerated()), id: \.element.id) { index, rule in
                    Button { m.ruleIndex = index } label: {
                        HStack {
                            Image(systemName: index == m.ruleIndex ? "largecircle.fill.circle" : "circle")
                            VStack(alignment: .leading) {
                                Text(rule.name).font(.headline)
                                Text(summary(rule)).font(.callout)
                            }
                            Spacer()
                            Text(rule.scheduleMinutes.map { "Every \($0) min" } ?? "Manual").foregroundStyle(.secondary)
                        }.padding(8).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        case .draft:
            Text("Assign a category when all conditions match").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                inputRow("Rule name   ⌥1", $m.title, 0)
                inputRow("Name contains   ⌥2", $m.token, 1)
                inputRow("File extension   ⌥3", $m.ext, 2)
                inputRow("Minimum age in days   ⌥4", $m.days, 3)
                inputRow("Minimum size in bytes   ⌥5", $m.bytes, 4)
                GridRow {
                    Text("Category   ⌥C")
                    Picker("Category", selection: $m.target) { ForEach(m.vocabulary.items) { Text($0.name).tag($0.id) } }.labelsHidden()
                }
            }
            .onChange(of: [m.title, m.token, m.ext, m.days, m.bytes, m.target]) { m.preview = nil }
            if let preview = m.preview { sampleMatches(preview) }
        case .approveApply:
            Text("Save labels for this folder?").font(.headline)
            if let r = m.rule { Text(summary(r)) }
            if let preview = m.preview { sampleMatches(preview) }
            Text("Original files keep their Finder paths. History can undo this batch.")
        case .approveSchedule:
            Text("Enable scheduled labels?").font(.headline)
            if let r = m.rule { Text(summary(r)) }
            Text("Every \(m.interval) minutes while Sortie runs. Grace period: \(m.folder.settings.graceDays) days.")
            Text("Next eligible check: " + Date().addingTimeInterval(Double(m.interval) * 60).formatted())
            Text("The schedule uses approved rules on unassigned files. It reads metadata and saves labels. It does not use a model or move files.")
        case .approveDelete:
            Text("Remove “\(m.rule?.name ?? "")” and its schedule?").font(.headline)
            Text("Existing labels stay in your folder view.")
        case .allowCompare:
            Text("Read file contents for this comparison?").font(.headline)
            Text("Read the bytes of candidate files on this Mac. No contents go to the model. Hard links, resource forks and unsupported metadata are excluded.")
        case .comparing:
            ProgressView().controlSize(.small)
            Text(m.message.isEmpty ? "Comparing local files…" : m.message)
        case .sets:
            if !m.group.isEmpty {
                Text("Set \(m.groupIndex + 1) of \(m.sets.count) · \(m.group.count) copies").font(.headline)
                ForEach(Array(m.group.enumerated()), id: \.element.id) { index, file in
                    Button { m.copyIndex = index } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Image(systemName: m.copyIndex == index ? "largecircle.fill.circle" : "circle")
                                Text(file.filename).font(.headline)
                                if m.keeper?.id == file.id { Text("Keep").bold() }
                            }
                            Text(m.root.appendingPathComponent(file.filename).path).font(.callout)
                            Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file) + " · " + file.modified.formatted()).font(.caption)
                        }.padding(7).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if let file = m.other { Text("Finder will reveal “\(file.filename)”. Check it again there before choosing Trash.") }
            }
        }
    }
    @ViewBuilder private func inputRow(_ name: String, _ binding: Binding<String>, _ index: Int) -> some View {
        GridRow { Text(name); TextField(name, text: binding).labelsHidden().focused($field, equals: index) }
    }
    private func summary(_ rule: FolderRule) -> String {
        var conditions: [String] = []
        if !rule.nameContains.isEmpty { conditions.append("Name contains “" + rule.nameContains + "”") }
        if !rule.fileExtension.isEmpty { conditions.append("Type ." + rule.fileExtension) }
        if let age = rule.minimumAgeDays { conditions.append("Age ≥ \(age) days") }
        if let bytes = rule.minimumBytes { conditions.append("Size ≥ \(bytes) bytes") }
        let target = m.vocabulary.items.first { $0.id == rule.categoryID }?.name ?? "Unavailable"
        return conditions.joined(separator: " · ") + " → " + target
    }
    @ViewBuilder private func sampleMatches(_ edits: [LabelEdit]) -> some View {
        Text("\(edits.count) matches · \(m.files.count - edits.count) skipped").bold()
        if let item = edits.first { Text("Matches: " + item.name) }
        let included = Set(edits.map(\.fileID))
        if let item = m.files.first(where: { !included.contains($0.id) }) { Text("Skipped: " + item.filename) }
    }
}

// A held key must not confirm an action on the screen opened by its first press.
private struct ToolKeyGuard: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view] event in
            guard event.isARepeat, let owner = view?.window, let window = event.window,
                  window === owner || window.sheetParent === owner else { return event }
            switch event.keyCode {
            case 36, 53, 76: return nil // Return, Escape, keypad Enter
            default: return event
            }
        }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
    final class Coordinator { var monitor: Any? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

private struct ToolPalette: View {
    let commands: [FolderToolsView.Action]
    let dismiss: () -> Void
    @StateObject private var state = Search()
    @FocusState private var focus: Bool
    final class Search: ObservableObject { @Published var query = ""; @Published var selection = 0 }
    var filtered: [FolderToolsView.Action] { commands.filter { state.query.isEmpty || $0.title.localizedCaseInsensitiveContains(state.query) } }
    var body: some View {
        VStack(alignment: .leading) {
            TextField("Find a command", text: $state.query).focused($focus).onSubmit { execute(state.selection) }
            ScrollView {
                ForEach(Array(filtered.enumerated()), id: \.element.id) { index, action in
                    Button { execute(index) } label: {
                        HStack { Text(action.title); Spacer(); Text(action.hint).foregroundStyle(.secondary) }
                            .padding(5).background(index == state.selection ? Color.accentColor.opacity(0.18) : .clear)
                    }.buttonStyle(.plain).disabled(!action.enabled)
                }
            }
            Text("↑ ↓ Select     Return Run     Esc Close").font(.caption)
        }.padding().frame(width: 420, height: 340).onAppear { focus = true }
        .onChange(of: state.query) { state.selection = 0 }
        .onKeyPress(.upArrow) { state.selection = max(0, state.selection - 1); return .handled }
        .onKeyPress(.downArrow) { state.selection = min(max(0, filtered.count - 1), state.selection + 1); return .handled }
        .onExitCommand(perform: dismiss)
    }
    private func execute(_ index: Int) {
        guard filtered.indices.contains(index), filtered[index].enabled else { return }
        let action = filtered[index]; dismiss()
        Task { @MainActor in await Task.yield(); action.perform() }
    }
}
