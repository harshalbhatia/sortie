import SwiftUI

private enum PathChange {
    case plain, from, to, trash
    var color: Color {
        switch self { case .plain: .secondary; case .from: .orange; case .to: .green; case .trash: .red }
    }
    var symbol: String {
        switch self { case .plain: "·"; case .from: "−"; case .to: "+"; case .trash: "×" }
    }
    var meaning: String {
        switch self { case .plain: "Keep"; case .from: "Move from"; case .to: "Move to"; case .trash: "Finder Trash" }
    }
}

struct FinderSpreadView: View {
    @ObservedObject var model: FinderModel
    let selected: FinderDraftRow?
    let select: (FinderDraftRow) -> Void
    @Binding var openGroups: Set<String>
    let fileByFile: Bool
    let position: Int?
    let layouts: [FilingCommand]
    let navigation: [FilingCommand]
    let actions: [FilingCommand]
    let batch: FilingCommand
    let nextDecision: FilingCommand
    let decisionJump: Int
    let categoryKeys: [String: Int]
    let assign: (String?, String) -> Void

    @FinderViewState private var showMoves = false
    @FinderViewState private var collapsedSmallGroups: Set<String> = []

    // Both paths fit on a short review. Larger folders start with the exceptions.
    private var smallBatch: Bool { model.rows.count <= 12 }

    private var rootName: String { model.root?.lastPathComponent ?? "Folder" }
    private var moves: [FinderDraftRow] { model.rows.filter(\.moves) }
    private var trashed: [FinderDraftRow] { model.rows.filter(\.trash) }
    private var existingCategories: [String] {
        let protected = Set(model.protectedFolders)
        return model.inventory.protectedFolders.filter { !protected.contains($0) }
    }
    private var exceptions: [FinderDraftRow] { model.rows.filter(\.needsDecision) }
    private var kept: [FinderDraftRow] { model.rows.filter { !$0.moves && !$0.trash && !$0.needsDecision } }
    private func sourcePath(_ row: FinderDraftRow) -> String { model.root?.appendingPathComponent(row.file.filename).path ?? row.file.filename }
    private func destination(_ row: FinderDraftRow) -> String {
        if row.trash { return "Finder Trash / " + row.file.filename }
        guard row.moves, let name = row.destination else { return sourcePath(row) }
        return model.root?.appendingPathComponent(name).appendingPathComponent(row.file.filename).path ?? name + "/" + row.file.filename
    }

    private var reviewHint: String {
        if fileByFile { return "Your choices stay in this draft until you approve the batch." }
        if model.rows.isEmpty { return "No loose files to review." }
        return "Select a file to see its current and proposed paths."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                FilingHeading(title: "Review Finder changes", subtitle: reviewHint)
                HStack(spacing: 2) {
                    ForEach(Array(layouts.enumerated()), id: \.element.id) { index, command in
                        let active = index == (fileByFile ? 1 : 0)
                        Button(action: command.action) {
                            HStack(spacing: 6) {
                                Image(systemName: index == 0 ? "rectangle.split.2x1" : "doc")
                                Text(command.title)
                                FilingKey(command.hint)
                            }.padding(.horizontal, 10).padding(.vertical, 6)
                                .background(active ? Color.accentColor.opacity(0.17) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        }.buttonStyle(.plain).keyboardShortcut(command.key, modifiers: command.modifiers)
                            .accessibilityAddTraits(active ? .isSelected : [])
                            .accessibilityHint("Keyboard shortcut " + command.hint)
                    }
                }.padding(3).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
            }
            if model.classifying {
                HStack {
                    if model.waitingForDestinations { Text("Checking for more specific destinations…").foregroundStyle(.secondary) }
                    FilingButton(command: .init("Stop suggestions", "⌘.", ".", .command) { model.stopClassification() })
                }
            }
            if fileByFile { singleFile } else { spread }
        }.padding(.horizontal, 22).padding(.vertical, 16)
    }

    @ViewBuilder private var spread: some View {
        HStack(spacing: 0) {
            pane(before: true)
            Divider()
            pane(before: false)
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(.separator.opacity(0.8)))
        .frame(minHeight: 108, maxHeight: .infinity)
        if let selected {
            VStack(alignment: .leading, spacing: 3) {
                pathLine(selected.moves ? .from : selected.trash ? .trash : .plain, label: "From", path: sourcePath(selected))
                if selected.needsDecision {
                    Text(selected.isStale ? "File changed since preview" : "No destination chosen").font(.callout.weight(.medium))
                } else {
                    pathLine(selected.trash ? .trash : selected.moves ? .to : .plain,
                             label: selected.trash ? "Trash" : selected.moves ? "To" : "Will stay in " + rootName,
                             path: destination(selected))
                }
                destinationChoices(selected)
            }
        }
        actionStrip
        Divider()
        approvalBar
    }

    private func showAction(_ command: FilingCommand) -> Bool {
        switch command.hint {
        case "I", "H": return false
        case "⌘Z": return command.enabled
        case "D":
            // A partial or failed comparison must remain visible, as must a historical match.
            return !model.duplicateGroups.isEmpty || !model.copyReport.contentOnly.isEmpty
                || !model.copyReport.filed.isEmpty || model.copyReport.skipped > 0 || model.copyError != nil
        default: return true
        }
    }

    private var actionStrip: some View {
        let visible = actions.filter(showAction)
        return ScrollView(.horizontal) {
            HStack(spacing: 7) {
                ControlGroup {
                    ForEach(navigation) { command in
                        Button(action: command.action) {
                            HStack(spacing: 4) {
                                Image(systemName: command.hint == "K" ? "chevron.up" : "chevron.down")
                                FilingKey(command.hint)
                            }
                        }.keyboardShortcut(command.key, modifiers: command.modifiers)
                            .accessibilityLabel(command.title + " file")
                            .accessibilityHint("Keyboard shortcut " + command.hint)
                            .help(command.title + " (" + command.hint + ")")
                            .disabled(!command.enabled)
                    }
                }.controlSize(.small)
                ForEach(visible) { FilingButton(command: $0) }
            }.padding(.vertical, 2)
        }.background {
            // These actions also appear in Commands. Keep their direct keys available.
            ForEach(actions.filter { !showAction($0) }) { command in
                Button(action: command.action) { EmptyView() }
                    .keyboardShortcut(command.key, modifiers: command.modifiers)
                    .disabled(!command.enabled)
            }.frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    private func destinationChoices(_ row: FinderDraftRow) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                let names = model.approved.items.map(\.name)
                FinderCategoryNumberButton(names: names, keys: categoryKeys) { name in assign(name, row.id) }
                ForEach(names, id: \.self) { name in
                    if let number = categoryKeys[name] {
                        Button { assign(name, row.id) } label: {
                            HStack { Text(name); FilingKey(categoryKeyHint(number)) }
                        }.buttonStyle(.bordered).modifier(OptionNumberKey(number: number))
                            .accessibilityHint("Keyboard shortcut " + categoryKeyHint(number))
                    }
                }
                FilingButton(command: FilingCommand("Keep here", "0", "0") { assign(nil, row.id) })
            }.controlSize(.small).padding(.vertical, 2)
        }.disabled(row.isStale || row.trash || model.busy || model.accessLost)
    }

    private var approvalBar: some View {
        let staged = trashed
        let moveCount = moves.count
        let keptCount = kept.count
        let pendingCount = exceptions.count
        let stays = keptCount + pendingCount
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(moveCount) to move · \(staged.count) to Trash · \(stays) \(stays == 1 ? "stays" : "stay") in \(rootName)")
                        .font(.headline).fixedSize(horizontal: false, vertical: true)
                    if stays > 0 {
                        HStack(spacing: 6) {
                            Text("\(keptCount) kept").foregroundStyle(.secondary)
                            if pendingCount > 0 {
                                Text("·").foregroundStyle(.secondary)
                                Button(action: nextDecision.action) {
                                    HStack(spacing: 4) {
                                        Text(pendingCount == 1 ? "1 needs a decision" : "\(pendingCount) need a decision")
                                        FilingKey(nextDecision.hint)
                                    }
                                }
                                .buttonStyle(.link)
                                .keyboardShortcut(nextDecision.key, modifiers: nextDecision.modifiers)
                                .disabled(!nextDecision.enabled)
                                .help("Next undecided file (N)")
                                .accessibilityHint("Jump to the next undecided file. Keyboard shortcut N.")
                            }
                        }.font(.callout)
                    }
                }
                Spacer(minLength: 12)
                FilingButton(command: batch, primary: true)
            }
            if !staged.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(staged) { row in
                            HStack(spacing: 8) {
                                Image(systemName: "trash").foregroundStyle(.red)
                                Text(row.file.filename).lineLimit(1).truncationMode(.middle)
                                Text("→ Finder Trash").foregroundStyle(.secondary)
                                Spacer()
                                let unstage = Button {
                                    select(row)
                                    model.toggleTrash(row.id)
                                } label: {
                                    HStack { Text("Unstage"); if row.id == staged.first?.id { FilingKey("U") } }
                                }
                                if row.id == staged.first?.id { unstage.keyboardShortcut("u", modifiers: []) }
                                else { unstage }
                            }.font(.callout)
                                .controlSize(.small)
                                .disabled(row.isStale || model.busy || model.accessLost)
                                .help(sourcePath(row) + " → Finder Trash")
                        }
                    }
                }.frame(height: CGFloat(min(staged.count, 2)) * 24)
            }
            movePaths
        }
    }

    @ViewBuilder private var singleFile: some View {
        if let row = selected {
            let source = rootName + "/" + row.file.filename
            let target = row.trash ? "Finder Trash/" + row.file.filename
                : row.moves ? rootName + "/" + (row.destination ?? "") + "/" + row.file.filename : source
            VStack(alignment: .leading, spacing: 8) {
                Text("File \(position ?? 1) of \(model.rows.count)").font(.callout).monospacedDigit().foregroundStyle(.secondary)
                Text(row.file.filename).font(.title2.weight(.semibold)).lineLimit(2).truncationMode(.middle)
            }
            HStack(spacing: 0) {
                Group {
                    if let root = model.root, !row.isStale, !model.accessLost {
                        FinderPreviewContent(file: row.file, root: root, inline: true).id(row.file)
                    } else {
                        Label("Preview unavailable", systemImage: "doc").foregroundStyle(.secondary)
                    }
                }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Label(row.trash ? "Staged for Trash" : row.moves ? "Proposed move" : row.needsDecision ? "No destination chosen" : "Will stay in " + rootName,
                              systemImage: row.trash ? "trash" : row.moves ? "folder" : row.needsDecision ? "questionmark.circle" : "pin")
                            .font(.headline)
                        pathLine(row.moves ? .from : .plain, label: "From", path: source).help(sourcePath(row))
                        if !row.needsDecision {
                            pathLine(row.trash ? .trash : row.moves ? .to : .plain,
                                     label: row.trash ? "Trash" : row.moves ? "To" : "Keep", path: target).help(destination(row))
                        }
                        destinationChoices(row)
                        Divider()
                        if let set = model.duplicateGroups.first(where: { $0.contains(row.file) }) {
                            Label("Exact copies · \(set.count) files", systemImage: "doc.on.doc").font(.callout)
                        } else if model.copyReport.contentOnly.contains(where: { $0.contains(row.file) }) {
                            Label("Matching file data · check Finder metadata", systemImage: "doc.on.doc").font(.callout)
                        }
                        if let prior = model.copyReport.filed.first(where: { $0.downloads.contains(row.file) }) {
                            Label("Also filed in " + prior.original.relativePath, systemImage: "folder").font(.callout)
                        }
                        Text(row.explanation).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        Text(ByteCountFormatter.string(fromByteCount: row.file.size, countStyle: .file)).font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                }.frame(maxWidth: .infinity)
            }.frame(maxHeight: .infinity)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator.opacity(0.8)))
            actionStrip
        } else {
            ContentUnavailableView("No loose files to review", systemImage: "folder")
        }
        Divider()
        HStack {
            Spacer()
            FilingButton(command: batch, primary: true)
        }
    }
    private var movePaths: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button { showMoves.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: showMoves ? "chevron.down" : "chevron.right").font(.caption2).frame(width: 10)
                    Text("Move paths").fontWeight(.semibold)
                    FilingKey("⌥M")
                }
            }.buttonStyle(.plain).keyboardShortcut("m", modifiers: .option)
            if showMoves && !moves.isEmpty {
                ScrollView { LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(moves) { row in
                        Text(sourcePath(row) + " → " + destination(row)).textSelection(.enabled)
                            .font(.system(.caption, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading)
                    }
                } }.frame(height: CGFloat(min(3, moves.count)) * 24)
            }
        }
    }
    private func pathLine(_ type: PathChange, label: String, path: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(type.symbol).foregroundStyle(type.color).bold()
            Text(label).fontWeight(.semibold)
            Text(path).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
        }.font(.system(.callout, design: .monospaced)).accessibilityElement(children: .combine)
    }
    private func pane(before: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Text(before ? "Before" : "After").font(.title3.bold()); Spacer()
                Text(before ? "Current paths" : "Proposed paths").font(.caption).foregroundStyle(.secondary) }
                .padding(.horizontal, 12).padding(.vertical, 9)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        Label(rootName, systemImage: "folder.fill").fontWeight(.semibold).foregroundStyle(.primary).padding(.vertical, 5)
                        if !exceptions.isEmpty {
                            Label("Needs decision · \(exceptions.count)", systemImage: "questionmark.circle").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(exceptions) { row in fileLine(row, side: before, change: .plain) }
                        }
                        if before {
                            if !moves.isEmpty {
                                if smallBatch {
                                    ForEach(moves) { row in fileLine(row, side: true, change: .from) }
                                } else {
                                    treeGroup("moves", name: "Loose files ready to move", count: moves.count, sample: moves[0].file.filename, change: .from, shortcut: "b") {
                                        ForEach(moves) { row in fileLine(row, side: true, change: .from) }
                                    }
                                }
                            }
                        } else {
                            ForEach(Array(Set(moves.compactMap(\.destination))).sorted(), id: \.self) { category in
                                let group = moves.filter { $0.destination == category }
                                let shortcut = categoryKeys[category].flatMap { (1...9).contains($0) ? KeyEquivalent(Character(String($0))) : nil }
                                treeGroup("to/" + category, name: category + "/", count: group.count, sample: group.first?.file.filename ?? "", change: .to, shortcut: shortcut, modifiers: .option) {
                                    ForEach(group) { row in fileLine(row, side: false, change: .to) }
                                }
                            }
                        }
                        if !trashed.isEmpty {
                            Label(before ? "Staged for Trash" : "Finder Trash", systemImage: "trash")
                                .font(.callout.weight(.semibold)).foregroundStyle(.red).padding(.top, 4)
                            ForEach(trashed) { row in fileLine(row, side: before, change: .trash) }
                        }
                        if !kept.isEmpty {
                            if smallBatch {
                                ForEach(kept) { row in fileLine(row, side: before, change: .plain) }
                            } else {
                                treeGroup("kept", name: "Will stay here", count: kept.count, sample: kept[0].file.filename, change: .plain) {
                                    ForEach(kept) { row in fileLine(row, side: before, change: .plain) }
                                }
                            }
                        }
                        let existing = before ? existingCategories : existingCategories.filter { name in !moves.contains(where: { $0.destination == name }) }
                        ForEach(existing, id: \.self) { name in
                            Label(name + "/", systemImage: "folder.fill").font(.callout).foregroundStyle(.secondary).padding(.leading, 14)
                        }
                        if !model.protectedFolders.isEmpty {
                            treeGroup("folders", name: "Protected folders", count: model.protectedFolders.count, sample: model.protectedFolders[0] + "/", change: .plain) {
                                ForEach(model.protectedFolders, id: \.self) { name in
                                    Label(name + "/", systemImage: "folder.fill").foregroundStyle(.secondary).padding(.leading, 14)
                                        .help("Existing folder and its contents stay here.")
                                }
                            }
                        }
                        if model.rows.isEmpty && model.protectedFolders.isEmpty { Text("No loose files to file.").foregroundStyle(.secondary).padding(8) }
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: selected?.id) { _, id in DispatchQueue.main.async { if let id { proxy.scrollTo(id, anchor: .center) } } }
                .onChange(of: decisionJump) { _, _ in
                    if let id = selected?.id { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    private func treeGroup<Content: View>(_ key: String, name: String, count: Int, sample: String, change: PathChange, shortcut: KeyEquivalent? = nil, modifiers: EventModifiers = [], @ViewBuilder content: () -> Content) -> some View {
        let category = key.hasPrefix("to/")
        let opened = openGroups.contains(key) || (smallBatch && category && !collapsedSmallGroups.contains(key))
        let controls = Button {
            if opened {
                openGroups.remove(key)
                if smallBatch && category { collapsedSmallGroups.insert(key) }
            } else {
                collapsedSmallGroups.remove(key)
                openGroups.insert(key)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: opened ? "chevron.down" : "chevron.right").font(.caption2).frame(width: 10)
                Text(change.symbol).bold().foregroundStyle(change.color)
                if category { Image(systemName: "folder.fill").foregroundStyle(.blue.opacity(0.75)) }
                Text(name).fontWeight(.semibold).lineLimit(1)
                Text("\(count) " + (key == "folders" ? (count == 1 ? "folder" : "folders") : (count == 1 ? "file" : "files"))).foregroundStyle(.secondary)
                if let shortcut { FilingKey((modifiers == .option ? "⌥" : "") + String(shortcut.character).uppercased()) }
                Spacer()
                if !opened { Text(sample).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary) }
            }.padding(.horizontal, 4).padding(.vertical, 5)
                .background(change == .plain ? Color.clear : change.color.opacity(0.09), in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityValue(opened ? "Expanded" : "Collapsed")
        return VStack(alignment: .leading, spacing: 1) {
            if let shortcut { controls.keyboardShortcut(shortcut, modifiers: modifiers) } else { controls }
            if opened { content().padding(.leading, 9) }
        }
    }
    private func fileLine(_ row: FinderDraftRow, side: Bool, change: PathChange) -> some View {
        let active = selected?.id == row.id
        return HStack(spacing: 4) {
            Button { select(row) } label: {
                HStack(spacing: 5) {
                    Text(change.symbol).font(.body.monospaced().bold()).foregroundStyle(change.color).frame(width: 11)
                    Image(systemName: row.isPinned ? "pin" : "doc").font(.caption).foregroundStyle(.secondary)
                    Text(row.file.filename).lineLimit(1).truncationMode(.middle)
                    if row.isStale { Text("Changed").font(.caption).foregroundStyle(.secondary) }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(side ? sourcePath(row) : destination(row))
            if side {
                Button {
                    select(row); model.toggleTrash(row.id)
                } label: {
                    Image(systemName: row.trash ? "arrow.uturn.backward" : "trash").font(.caption)
                        .foregroundStyle(row.trash ? Color.red : .secondary).padding(3)
                }.buttonStyle(.plain).disabled(row.isStale || model.busy || model.accessLost)
                    .help(row.trash ? "Unstage (T)" : "Stage for Trash (T)")
                    .accessibilityLabel((row.trash ? "Unstage " : "Stage for Trash ") + row.file.filename)
            }
        }.padding(.horizontal, 4).padding(.vertical, 4)
            .background(change == .plain ? Color.clear : change.color.opacity(0.13), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(active ? Color.accentColor : .clear, lineWidth: 1.4))
            .accessibilityLabel((row.needsDecision ? "No destination chosen" : change.meaning) + " " + row.file.filename).id(row.id)
    }
}

struct FinderReceiptDetail: View {
    let receipt: FinderReceipt
    let commands: [FilingCommand]
    let skipped: [String: Int]
    @Binding var selectedID: String?
    let canReveal: Bool
    static let displayOrder: [FinderRowStatus] = [.blocked, .uncertain, .skipped, .moved, .trashed, .restored, .kept]
    let reveal: (String) -> Void
    let restore: (String) -> Void
    static func counts(_ receipt: FinderReceipt) -> String {
        let count: (FinderRowStatus) -> Int = { status in receipt.rows.filter { $0.status == status }.count }
        var parts = ["\(count(.moved)) moved", "\(count(.trashed)) to Trash"]
        if count(.restored) > 0 { parts.append("\(count(.restored)) restored") }
        let issues = count(.blocked) + count(.uncertain) + count(.skipped)
        if issues > 0 { parts.append("\(issues) need attention") }
        return parts.joined(separator: " · ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let count: (FinderRowStatus) -> Int = { status in receipt.rows.filter { $0.status == status }.count }
            let title: String = {
                if count(.blocked) > 0 {
                    let n = count(.blocked)
                    return "\(n) " + (n == 1 ? "file could" : "files could") + " not be restored"
                }
                if count(.restored) > 0 { return "Restore receipt" }
                return "Filing receipt"
            }()
            FilingHeading(title: title, subtitle: Self.counts(receipt) + "  ·  " + receipt.date.formatted())
            ScrollView { VStack(alignment: .leading, spacing: 12) {
            ForEach(Self.displayOrder, id: \.rawValue) { status in
                let group = receipt.rows.filter { $0.status == status }
                if !group.isEmpty { ReceiptGroup(status: status, rows: group, selectedID: $selectedID, canReveal: canReveal, reveal: reveal, restore: restore) }
            }
            if !skipped.isEmpty {
                Text("Latest scan exclusions · " + skipped.keys.sorted().map { "\($0) \(skipped[$0] ?? 0)" }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            }.frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: .infinity)
            Divider()
            if let smart = commands.first(where: { $0.hint == "G" }) {
                HStack { Text("Organize future downloads?").font(.headline); FilingButton(command: smart) }
            }
            HStack {
                ForEach(commands.filter { $0.hint != "G" && $0.hint != "↩" }) { cmd in
                    FilingButton(command: cmd, primary: count(.blocked) > 0 && cmd.hint == "⌘Z")
                }
                Spacer()
                if let done = commands.first(where: { $0.hint == "↩" }) { FilingButton(command: done, primary: count(.blocked) == 0) }
            }
        }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ReceiptGroup: View {
    let status: FinderRowStatus
    let rows: [FinderReceiptRow]
    @Binding var selectedID: String?
    let canReveal: Bool
    let reveal: (String) -> Void
    let restore: (String) -> Void
    @FinderViewState var open: Bool
    init(status: FinderRowStatus, rows: [FinderReceiptRow], selectedID: Binding<String?>, canReveal: Bool, reveal: @escaping (String) -> Void, restore: @escaping (String) -> Void) {
        self._selectedID = selectedID; self.canReveal = canReveal
        self.status = status; self.rows = rows; self.reveal = reveal; self.restore = restore
        _open = State(initialValue: [.blocked,.uncertain,.skipped,.trashed].contains(status) || (status == .moved && rows.count <= 12))
    }
    var body: some View {
        let title: String = switch status { case .moved: "Moved"; case .trashed: "Sent to Finder Trash"; case .kept: "Kept in place"; case .skipped: "Skipped"; case .uncertain: "Check in Finder"; case .blocked: "Restore blocked"; case .restored: "Restored" }
        DisclosureGroup(isExpanded: $open) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.filename).fontWeight(.medium)
                    Text("Original · " + row.source.path).font(.callout).textSelection(.enabled)
                    if row.status == .restored {
                        Text("Restored to · " + row.restoredLocation.path).font(.callout).textSelection(.enabled)
                    } else if let dest = row.destination {
                        Text("Filed at · " + dest.path).font(.callout).textSelection(.enabled)
                    }
                    if let occupied = row.blockedRestorePath {
                        Text("Occupied · " + occupied.path).font(.callout).textSelection(.enabled)
                    }
                    if !row.message.isEmpty { Text(row.message).foregroundStyle(.secondary) }
                    HStack {
                        if let path = row.blockedRestorePath ?? (row.status == .restored ? row.restoredLocation : row.destination) {
                            Button { selectedID = row.id; reveal(path.path) } label: {
                                Text(row.blockedRestorePath == nil ? "Reveal in Finder" : "Reveal obstruction")
                            }.disabled(!canReveal)
                        }
                        if row.canRestore {
                            Button { restore(row.id) } label: {
                                HStack { Text(row.status == .blocked ? "Recovery options…" : "Restore…"); if selectedID == row.id { FilingKey("⌘Z") } }
                            }.disabled(!canReveal)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(5)
                    .background(selectedID == row.id ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 4))
                    .contentShape(Rectangle()).onTapGesture { selectedID = row.id }
                Divider()
            }
        } label: { Text(title + " · " + String(rows.count)).font(.headline) }
        .onChange(of: selectedID) { _, id in if rows.contains(where: { $0.id == id }) { open = true } }
    }
}
