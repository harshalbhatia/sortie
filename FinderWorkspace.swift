import AppKit
import SwiftUI

// The command-line SDK supplies the State property wrapper without the optional SwiftUI compiler plug-in.
typealias FinderViewState<Value> = SwiftUI.State<Value>

enum FinderPage: Equatable {
    case welcome, scope, categories, spread, receipt, attention, history, search
}

struct FinderDraftRow: Identifiable {
    let file: ScannedFile
    var category: String?
    var evidence: String
    var isPinned = false
    var isStale = false
    var trash = false
    var catchAll: String?
    var usesFilingHistory = false
    var usesCatchAll: Bool { category == nil && catchAll != nil && !usesFilingHistory && !isPinned && !isStale && !trash }
    var destination: String? { usesCatchAll ? catchAll : category }
    var explanation: String { usesCatchAll ? "Catch-all folder for unmatched files." : evidence }
    var id: String { file.id }
    var needsDecision: Bool { !trash && (isStale || (destination == nil && !isPinned)) }
    var moves: Bool { !trash && !isStale && destination != nil }
}

private enum FinderPanel: String, Identifiable {
    case commands, quickLook, destination, evidence, duplicates, undo, newCategory, catchAllFolder, filingInstructions, discardForHome
    var id: Self { self }
}

struct FilingCommand: Identifiable {
    let title: String
    let hint: String
    let key: KeyEquivalent
    let modifiers: EventModifiers
    let enabled: Bool
    let action: () -> Void
    var id: String { hint }
    init(_ title: String, _ hint: String, _ key: KeyEquivalent, _ modifiers: EventModifiers = [],
         enabled: Bool = true, action: @escaping () -> Void) {
        self.title = title
        self.hint = hint
        self.key = key
        self.modifiers = modifiers
        self.enabled = enabled
        self.action = action
    }
}

struct FilingKey: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 10, weight: .medium, design: .monospaced))
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 3)).accessibilityHidden(true)
    }
}

struct FilingButton: View {
    let command: FilingCommand
    var primary = false
    var body: some View {
        let button = Button(action: command.action) {
            HStack(spacing: 7) { Text(command.title); FilingKey(command.hint) }
        }
        Group {
            if primary { button.buttonStyle(SortiePrimaryButtonStyle()) }
            else { button.buttonStyle(.bordered) }
        }
        .keyboardShortcut(command.key, modifiers: command.modifiers)
        .disabled(!command.enabled)
        .accessibilityHint("Keyboard shortcut " + command.hint)
    }
}

struct FilingHeading: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 30, weight: .semibold)).tracking(-0.9)
            if !subtitle.isEmpty { Text(subtitle).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct FinderWorkspaceView: View {
    @ObservedObject var model: FinderModel
    @FinderViewState private var savedFolderID: String?
    @FinderViewState private var selectedID: String?
    @FinderViewState private var decisionJump = 0
    @FinderViewState private var fileByFile = false
    @FinderViewState private var fileOrder: [String] = []
    @FinderViewState private var panel: FinderPanel?
    @FinderViewState private var draftCatchAll: String?
    @FinderViewState private var draftInstructions: [String: String] = [:]
    @FinderViewState private var extraCategories: [String] = []
    @FinderViewState private var allowed: Set<String> = []
    @FinderViewState private var openGroups: Set<String> = []
    @FinderViewState private var query = ""
    @FinderViewState private var inspectedReceipt: FinderReceipt?
    @FinderViewState private var duplicateKeeperID: String?
    @FinderViewState private var frozenCommandList: [FilingCommand] = []
    @FinderViewState private var receiptFileID: String?
    @FinderViewState private var historyQuery = ""
    @FinderViewState private var restoreFileID: String?
    @FinderViewState private var historyID: UUID?
    @FinderViewState private var searchID: String?
    @FocusState private var searchFocused: Bool

    private var folderName: String { model.root?.lastPathComponent ?? model.folder.map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? "Folder" }
    private var orderedRows: [FinderDraftRow] {
        model.rows.filter(\.needsDecision) + model.rows.filter { !$0.needsDecision }
    }
    private var selected: FinderDraftRow? {
        if let selectedID, let row = model.rows.first(where: { $0.id == selectedID }) { return row }
        return orderedRows.first
    }
    private var fileIndex: Int? { selected.flatMap { fileOrder.firstIndex(of: $0.id) } }
    private func setLayout(fileMode: Bool) {
        if fileMode && fileOrder.isEmpty { fileOrder = orderedRows.map(\.id) }
        if let selected { pickRow(selected) }
        fileByFile = fileMode
    }
    private var layoutCommands: [FilingCommand] {
        [.init("Finder spread", "⌘1", "1", .command) { setLayout(fileMode: false) },
         .init("File by file", "⌘2", "2", .command) { setLayout(fileMode: true) }]
    }
    private func assign(_ category: String?, to id: String) {
        guard let row = model.rows.first(where: { $0.id == id }), !row.trash else { return }
        model.setCategory(category, for: id)
        if let updated = model.rows.first(where: { $0.id == id }) { pickRow(updated) }
    }
    private var categoryKeys: [String: Int] {
        model.categoryKeys(for: proposedNames + [draftCatchAll].compactMap { $0 })
    }
    private var currentReceipt: FinderReceipt? { inspectedReceipt ?? model.receipt }
    private var ready: Bool { !model.busy && !model.accessLost }
    private var connected: Bool {
        switch model.page {
        case .welcome, .scope, .categories: false
        default: true
        }
    }
    private func pickRow(_ item: FinderDraftRow) {
        selectedID = item.id
        if item.moves { openGroups.insert("moves"); openGroups.insert("to/" + (item.destination ?? "")) }
        else if !item.needsDecision && !item.trash { openGroups.insert("kept") }
    }
    private func step(_ delta: Int) {
        if fileByFile {
            guard let index = fileIndex, fileOrder.indices.contains(index + delta),
                  let row = model.rows.first(where: { $0.id == fileOrder[index + delta] }) else { return }
            pickRow(row)
            return
        }
        guard !orderedRows.isEmpty else { return }
        let index = orderedRows.firstIndex { $0.id == selected?.id } ?? 0
        pickRow(orderedRows[(index + delta + orderedRows.count) % orderedRows.count])
    }
    private var panelCommand: FilingCommand {
        FilingCommand("Commands", "⌘K", "k", .command) { frozenCommandList = allCommands; panel = .commands }
    }
    private func requestHome() {
        guard model.canGoHome, panel == nil, !model.smartPresented else { return }
        let editedChoices = model.page == .categories && (allowed != model.checkedDestinations || !extraCategories.isEmpty || draftCatchAll != model.approved.catchAllName || draftInstructions != model.approved.instructions)
        if editedChoices || model.canUndoDraft { panel = .discardForHome }
        else { model.goHome() }
    }
    private var homeCommand: FilingCommand {
        .init("Go to Home", "⇧⌘H", "h", [.shift, .command], enabled: model.canGoHome, action: requestHome)
    }
    private var backToHome: FilingCommand {
        .init("Back to Home", "Esc", .escape, enabled: model.canGoHome, action: requestHome)
    }
    private var savedFolder: FolderRecord? {
        model.recentFolders.first { $0.id == savedFolderID } ?? model.preferredRecent
    }
    private var openSavedFolder: FilingCommand? {
        guard let savedFolder else { return nil }
        let name = URL(fileURLWithPath: savedFolder.path).lastPathComponent
        return .init("Open " + name, "↩", .return, enabled: !model.busy) { model.openRecent(savedFolder) }
    }
    private var scopeCommands: [FilingCommand] {
        [.init("Choose another folder…", "⌘O", "o", .command, enabled: !model.busy) { model.chooseFolder() },
         .init("Continue", "↩", .return, enabled: model.scopeConfirmed && ready) { model.scanFolder() }]
    }
    private var proposedNames: [String] { model.categories + extraCategories }
    private var ordinaryNames: [String] {
        proposedNames.filter { FinderSuggestions.key($0) != draftCatchAll.map(FinderSuggestions.key) }
    }
    private var catchAllCommand: FilingCommand {
        .init("Catch-all folder…", "⌥M", "m", .option, enabled: ready) { panel = .catchAllFolder }
    }
    private var addCategory: FilingCommand { .init("Add folder…", "⌘N", "n", .command, enabled: ready) { panel = .newCategory } }
    private var instructionsCommand: FilingCommand {
        .init("Filing instructions…", "⌘I", "i", .command, enabled: ready && ordinaryNames.contains(where: allowed.contains)) { panel = .filingInstructions }
    }
    private var categoryCommand: FilingCommand {
        .init("Review Finder changes", "⌘↩", .return, .command, enabled: !model.busy && (!allowed.isEmpty || draftCatchAll != nil)) {
            let keys = categoryKeys
            model.approveCategories(ordinaryNames.filter(allowed.contains), catchAll: draftCatchAll, instructions: draftInstructions)
            if model.page == .spread { model.rememberCategoryKeys(keys) }
        }
    }
    private var reviewNavigation: [FilingCommand] {
        let available = ready && selected != nil
        return [
            .init("Previous", "K", "k", enabled: available && (!fileByFile || (fileIndex ?? 0) > 0)) { step(-1) },
            .init("Next", "J", "j", enabled: available && (!fileByFile || (fileIndex ?? 0) + 1 < fileOrder.count)) { step(1) }
        ]
    }
    private var fileActions: [FilingCommand] {
        let available = ready && selected != nil
        let editable = available && selected?.isStale == false
        var commands: [FilingCommand] = [
            .init("Quick Look", "Space", .space, enabled: available) { panel = .quickLook },
            .init("Destination…", "C", "c", enabled: editable && selected?.trash == false) { panel = .destination }
        ]
        if fileByFile {
            commands.append(.init("Keep here", "H", "h", enabled: editable && selected?.trash == false && !(selected?.isPinned == true && selected?.category == nil)) {
                if let selected { model.setCategory(nil, for: selected.id) }
            })
        } else {
            commands.append(.init("Why?", "I", "i", enabled: available) { panel = .evidence })
        }
        commands.append(.init(selected?.trash == true ? "Unstage" : "Stage for Trash", "T", "t", enabled: editable) {
            if let id = selected?.id { selectedID = id; model.toggleTrash(id) }
        })
        let exact = model.duplicateGroups.count
        let similar = model.copyReport.contentOnly.count
        let filed = model.copyReport.filed.count
        let copyTitle: String
        if model.checkingCopies { copyTitle = "Checking copies…" }
        else if model.copyError != nil { copyTitle = "Check copies…" }
        else if filed > 0 { copyTitle = exact + similar == 0 ? "Already filed · \(filed)" : "Copy sets · \(exact + similar + filed)" }
        else if exact > 0 { copyTitle = exact == 1 && similar == 0 ? "1 duplicate set" : "Copy sets · \(exact + similar)" }
        else if similar > 0 { copyTitle = "Matching contents · \(similar)" }
        else if model.copyReport.skipped > 0 { copyTitle = "Copies · incomplete" }
        else { copyTitle = "Duplicates · 0" }
        commands.append(.init(copyTitle, "D", "d", enabled: ready && !model.rows.isEmpty) {
            duplicateKeeperID = nil; panel = .duplicates
        })
        commands.append(.init("Undo edit", "⌘Z", "z", .command, enabled: model.canUndoDraft && ready) { model.undoDraft() })
        return commands
    }
    private var batchCommand: FilingCommand {
        if fileByFile { return .init("Review batch", "R", "r") { setLayout(fileMode: false) } }
        let moveCount = model.rows.filter(\.moves).count
        let trashCount = model.rows.filter(\.trash).count
        let moves = moveCount == 1 ? "1 move" : "\(moveCount) moves"
        let approval = moveCount + trashCount == 0 ? "Finish review" : (trashCount == 0 ? "Approve " + moves : "Approve " + moves + " · \(trashCount) to Trash")
        return .init(approval, "⌘↩", .return, .command, enabled: ready && !model.waitingForDestinations) { model.commit() }
    }
    private var nextDecisionCommand: FilingCommand {
        .init("Next undecided file", "N", "n", enabled: ready && model.rows.contains(where: \.needsDecision)) {
            let undecided = model.rows.filter(\.needsDecision)
            guard let first = undecided.first else { return }
            let currentIndex = undecided.firstIndex { $0.id == selected?.id }
            let next = currentIndex.map { undecided[($0 + 1) % undecided.count] } ?? first
            // Selecting the same item must also reveal it if the user scrolled away.
            if next.id == selected?.id { decisionJump += 1 }
            pickRow(next)
        }
    }
    private var receiptCommands: [FilingCommand] {
        guard let receipt = currentReceipt else { return [] }
        let rows = receipt.rows
        let ordered = FinderReceiptDetail.displayOrder.flatMap { status in rows.filter { $0.status == status } }
        let revealed = ordered.first { $0.id == receiptFileID } ?? ordered.first
        let revealPath = revealed.flatMap { row -> String? in
            switch row.status {
            case .moved, .trashed: row.destination?.path
            case .blocked: (row.blockedRestorePath ?? row.destination ?? row.source).path
            case .restored: row.restoredLocation.path
            case .kept, .skipped, .uncertain: row.source.path
            }
        }
        var commands: [FilingCommand] = [
            .init("Done", "↩", .return) { inspectedReceipt = nil; model.openAttention() },
            .init("Previous file", "K", "k", enabled: !rows.isEmpty) { receiptFileID = adjacent(ordered.map(\.id), current: revealed?.id, delta: -1) },
            .init("Next file", "J", "j", enabled: !rows.isEmpty) { receiptFileID = adjacent(ordered.map(\.id), current: revealed?.id, delta: 1) },
            .init("Reveal in Finder", "⌘R", "r", .command, enabled: revealPath != nil && ready) {
                if let revealPath { model.reveal(path: revealPath) }
            },
            .init("Restore files…", "⌘Z", "z", .command, enabled: ready && rows.contains(where: \.canRestore)) {
                restoreFileID = receiptFileID
                panel = .undo
            }
        ]
        if model.canOfferSmart && receipt.id == model.receipt?.id && !receipt.scheduled && rows.contains(where: { $0.status == .moved }) {
            commands.append(.init("Set up Smart Organize…", "G", "g", enabled: ready) { model.openSmartOrganize() })
        }
        return commands
    }
    private var navCommands: [FilingCommand] {
        guard connected else { return [] }
        var items: [FilingCommand] = [
            .init("Folder", "V", "v", enabled: !model.busy && model.page != .attention) { inspectedReceipt = nil; model.openAttention() },
            .init("Review", "F", "f", enabled: ready && model.page != .spread) {
                inspectedReceipt = nil
                if model.canUndoDraft { model.page = .spread } else { model.refreshReview() }
            },
            .init("History", "Y", "y", enabled: !model.busy && model.page != .history) { model.page = .history },
            .init("Find", "⌘F", "f", .command, enabled: !model.busy) {
                if model.page == .search { searchFocused = true } else { model.page = .search }
            }
        ]
        if let folder = model.folder, model.smart.hasPolicy(folderID: folder.id) {
            items.append(.init("Smart Organize", "G", "g", enabled: !model.busy) { model.openSmartOrganize() })
        }
        if model.page == .search || model.page == .history {
            // Plain letters must remain available to the native search field.
            return items.map { cmd in
                cmd.modifiers.isEmpty ? FilingCommand(cmd.title, "⌥" + cmd.hint, cmd.key, .option, enabled: cmd.enabled, action: cmd.action) : cmd
            }
        }
        return items
    }
    private var allCommands: [FilingCommand] {
        let actions: [FilingCommand]
        switch model.page {
        case .welcome: actions = [openSavedFolder, openFolder].compactMap { $0 }
        case .scope: actions = scopeCommands + [backToHome, .init("Confirm local folder", "X", "x", enabled: ready) { model.scopeConfirmed.toggle() }]
        case .categories: actions = [categoryCommand, addCategory, instructionsCommand, catchAllCommand, backToHome] + categoryToggles
        case .spread: actions = layoutCommands + reviewNavigation + fileActions + [batchCommand] + (fileByFile ? [] : [nextDecisionCommand])
        case .receipt: actions = receiptCommands
        case .attention: actions = attentionCommands
        case .history: actions = historyCommands
        case .search: actions = searchCommands
        }
        return actions + navCommands + (model.page == .welcome ? [] : [homeCommand])
    }
    private var openFolder: FilingCommand { .init("Choose folder…", "⌘O", "o", .command, enabled: !model.busy) { model.chooseFolder() } }
    private var categoryToggles: [FilingCommand] {
        let keys = categoryKeys
        return ordinaryNames.compactMap { name in
            guard let slot = keys[name], slot < 10 else { return nil }
            let hint = String(slot)
            return .init(name, hint, KeyEquivalent(Character(hint))) { toggleCategory(name) }
        }
    }
    private func toggleCategory(_ name: String) {
        if allowed.contains(name) { allowed.remove(name) } else { allowed.insert(name) }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                if model.page == .welcome {
                    brand
                } else {
                    Button(action: homeCommand.action) {
                        HStack(spacing: 5) { brand; FilingKey(homeCommand.hint) }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.link)
                    .keyboardShortcut(homeCommand.key, modifiers: homeCommand.modifiers)
                    .disabled(!homeCommand.enabled)
                    .accessibilityLabel("Sortie Home")
                    .help("Go to Home (⇧⌘H)")
                }
                if model.root != nil || model.folder != nil {
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    Text(folderName).foregroundStyle(.secondary)
                }
                Spacer()
                FilingButton(command: panelCommand)
            }.padding(.horizontal, 24).padding(.vertical, 11)
            Divider()
            Group {
                switch model.page {
                case .welcome, .scope, .categories: setup
                case .spread:
                    FinderSpreadView(model: model, selected: selected, select: pickRow, openGroups: $openGroups,
                                     fileByFile: fileByFile, position: fileIndex.map { $0 + 1 },
                                     layouts: layoutCommands, navigation: reviewNavigation, actions: fileActions, batch: batchCommand,
                                     nextDecision: nextDecisionCommand, decisionJump: decisionJump,
                                     categoryKeys: categoryKeys, assign: assign)
                case .receipt: receiptView
                case .attention: attention
                case .history: history
                case .search: search
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if !model.status.isEmpty || model.busy {
                Divider()
                HStack(spacing: 8) {
                    if model.busy { ProgressView().controlSize(.small) }
                    Text(model.status).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                    Spacer()
                }.padding(.horizontal, 24).padding(.vertical, 7)
            }
            if model.page == .scope || model.page == .categories {
                Divider()
                HStack {
                    FilingButton(command: backToHome)
                    Spacer()
                    if model.page == .categories {
                        FilingButton(command: instructionsCommand)
                        FilingButton(command: addCategory)
                        FilingButton(command: categoryCommand, primary: true)
                    } else {
                        FilingButton(command: scopeCommands[0])
                        FilingButton(command: scopeCommands[1], primary: true)
                    }
                }.padding(.horizontal, 22).padding(.vertical, 9)
            }
            if connected {
                Divider()
                HStack {
                    ForEach(navCommands) { command in
                        FilingButton(command: command, primary: model.page == .attention && command.title == "Review" && !model.accessLost)
                    }
                    Spacer()
                }
                    .padding(.horizontal, 22).padding(.vertical, 9)
            }
        }
        .frame(minWidth: 850, idealWidth: 1040, minHeight: 595, idealHeight: 720)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(FinderRepeatGuard())
        .onChange(of: model.page, initial: true) { _, page in
            panel = nil
            if page == .welcome {
                savedFolderID = nil; inspectedReceipt = nil; frozenCommandList = []
                extraCategories = []; allowed = []; selectedID = nil; fileOrder = []
            }
            if page == .categories {
                extraCategories = []; allowed = model.checkedDestinations; draftCatchAll = model.approved.catchAllName
                draftInstructions = model.approved.instructions
            }
            if page == .spread {
                selectedID = orderedRows.first?.id; openGroups = []; fileByFile = false; fileOrder = []
            }
            if page == .receipt { receiptFileID = nil }
            if page == .search { query = ""; searchID = nil; searchFocused = true }
            if page == .history { historyQuery = ""; historyID = model.history.first?.id }
        }
        .onChange(of: model.rows.map(\.id)) { _, ids in
            guard model.page == .spread, !fileOrder.isEmpty || fileByFile else { return }
            let current = Set(ids)
            let previous = Set(fileOrder)
            fileOrder = fileOrder.filter(current.contains) + orderedRows.map(\.id).filter { !previous.contains($0) }
            if let selectedID, !current.contains(selectedID) { self.selectedID = fileOrder.first }
        }
        .onChange(of: model.categories) { _, _ in if model.page == .categories { allowed = model.checkedDestinations } }
        .sheet(item: $panel) { item in sheet(item) }
        .sheet(isPresented: $model.smartPresented) {
            if let folder = model.folder {
                SmartFilingView(folder: folder, canEnable: model.canOfferSmart, exampleReceipt: model.receipt, openHistory: {
                    model.smartPresented = false
                    model.page = .history
                }, close: { model.smartPresented = false })
            }
        }
    }
    private var brand: some View {
        HStack(spacing: 8) { SortieMark(); Text("Sortie").fontWeight(.semibold) }
    }
    @ViewBuilder private var setup: some View {
        ScrollView { VStack(alignment: .leading, spacing: 20) {
            SortieMark(size: 58)
            if model.page == .welcome {
                FilingHeading(title: "Home", subtitle: "Choosing a folder starts a preview. You approve the moves and any files sent to Trash.")
                if let savedFolder, let openSavedFolder {
                    if model.recentFolders.count > 1 {
                        Picker("Saved folders", selection: Binding(get: { savedFolder.id }, set: { savedFolderID = $0 })) {
                            ForEach(model.recentFolders) { folder in
                                Text((folder.path as NSString).abbreviatingWithTildeInPath).tag(folder.id)
                            }
                        }.fixedSize()
                    } else {
                        Label((savedFolder.path as NSString).abbreviatingWithTildeInPath, systemImage: "folder")
                    }
                    HStack { FilingButton(command: openSavedFolder, primary: true); FilingButton(command: openFolder) }
                } else {
                    FilingButton(command: openFolder, primary: true)
                }
                Label("Names and file contents stay on this Mac.", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
            } else if model.page == .scope {
                FilingHeading(title: "Check " + folderName, subtitle: model.root?.path ?? "")
                Label("Checked by Sortie · Local disk, outside known cloud folders", systemImage: "checkmark.circle")
                Text("Check your other sync and backup tools. If you are unsure, choose another folder.").foregroundStyle(.secondary)
                Toggle(isOn: $model.scopeConfirmed) {
                    HStack { Text("My sync and backup tools keep this folder on this Mac."); FilingKey("X") }
                }.keyboardShortcut("x", modifiers: [])
            } else {
                FilingHeading(title: "Use these folders?", subtitle: "These suggestions use file names and types. Choose which category folders Sortie can create directly inside " + folderName + ".")
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Unmatched files").fontWeight(.medium)
                        Text(draftCatchAll.map { "Move to " + folderName + "/" + $0 } ?? "Keep in " + folderName).foregroundStyle(.secondary)
                    }
                    Spacer()
                    FilingButton(command: catchAllCommand)
                }
                Divider()
                if proposedNames.isEmpty && draftCatchAll == nil { Text("Add a destination or choose a catch-all folder.").foregroundStyle(.secondary) }
                let keys = categoryKeys
                FinderCategoryNumberButton(names: ordinaryNames, keys: keys, apply: toggleCategory)
                ForEach(ordinaryNames, id: \.self) { name in
                    let slot = keys[name]
                    let toggle = Toggle(isOn: Binding(get: { allowed.contains(name) }, set: { _ in toggleCategory(name) })) {
                        HStack {
                            Label(name + "/", systemImage: "folder").fontWeight(.medium)
                            if let slot { FilingKey(categoryKeyHint(slot)) }
                            Spacer()
                            Text(draftInstructions[name] ?? (model.categoryExamples[name] ?? []).prefix(2).joined(separator: " · ")).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    toggle.modifier(OptionNumberKey(number: slot ?? -1))
                    Divider()
                }
                if model.classifying { FilingButton(command: .init("Continue with manual review", "⌘.", ".", .command) { model.stopClassification() }) }
            }
        }.padding(36).frame(maxWidth: 730, alignment: .leading).frame(maxWidth: .infinity) }
    }

    private var attentionCommands: [FilingCommand] {
        if model.accessLost { return [.init("Reconnect " + folderName + "…", "O", "o", enabled: !model.busy) { model.reconnect() }] }
        var commands: [FilingCommand] = []
        if let failed = model.history.first(where: { $0.rows.contains(where: { $0.status == .blocked || $0.status == .uncertain }) }) {
            commands.append(.init("Inspect recovery", "I", "i") { inspectedReceipt = failed; model.page = .receipt })
        }
        commands.append(openFolder)
        commands.append(.init("Review destinations", "C", "c", enabled: ready) { model.reviewCategories() })
        return commands
    }
    private var attention: some View {
        ScrollView { VStack(alignment: .leading, spacing: 18) {
            FilingHeading(title: folderName, subtitle: "What needs your attention")
            if model.accessLost {
                GroupBox("Access paused") { VStack(alignment: .leading, spacing: 8) {
                    Text(model.folder?.path ?? model.root?.path ?? "")
                    Text("Last successful check · " + (model.lastCheck?.formatted() ?? "No recorded check")).foregroundStyle(.secondary)
                    if let cmd = attentionCommands.first { FilingButton(command: cmd, primary: true) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6) }
            } else {
                let needs = model.rows.filter(\.needsDecision)
                GroupBox("Needs decision · " + String(needs.count)) { VStack(alignment: .leading, spacing: 7) {
                    Text(needs.isEmpty ? "No loose files are waiting for a decision." : needs.prefix(4).map { $0.file.filename }.joined(separator: " · "))
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6) }
                if let id = model.folderID, model.smart.hasPolicy(folderID: id) {
                    Label(model.smart.status(folderID: id), systemImage: "calendar").foregroundStyle(.secondary)
                }
                ForEach(attentionCommands) { FilingButton(command: $0, primary: model.accessLost && $0.hint == "O") }
            }
            DisclosureGroup("Protected · " + String(model.protectedFolders.count + model.protectedFiles.count)) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.protectedFolders, id: \.self) { Label($0 + "/ · existing folder", systemImage: "folder") }
                    ForEach(model.protectedFiles, id: \.self) { Label($0, systemImage: "pin") }
                    if model.protectedFolders.isEmpty && model.protectedFiles.isEmpty { Text("No protected items in this folder.").foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
        }.padding(24) }
    }
    private var historyTerm: String { historyQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func matchesHistory(_ row: FinderReceiptRow) -> Bool {
        [row.filename, row.source.path, row.destination?.path, row.restoredURL?.path].compactMap { $0 }
            .contains { $0.localizedCaseInsensitiveContains(historyTerm) }
    }
    private var filteredHistory: [FinderReceipt] {
        guard !historyTerm.isEmpty else { return model.history }
        return model.history.filter { $0.rows.contains(where: matchesHistory) }
    }
    private var historyCommands: [FilingCommand] {
        let list = filteredHistory
        return [
            .init("Previous", "⌥K", "k", .option, enabled: !list.isEmpty) { historyID = adjacent(list.map(\.id), current: historyID, delta: -1) },
            .init("Next", "⌥J", "j", .option, enabled: !list.isEmpty) { historyID = adjacent(list.map(\.id), current: historyID, delta: 1) },
            .init("Open receipt", "↩", .return, enabled: !list.isEmpty) {
                inspectedReceipt = list.first { $0.id == historyID } ?? list.first; model.page = .receipt
            }
        ]
    }
    private var history: some View {
        VStack(alignment: .leading, spacing: 14) {
            FilingHeading(title: "Move history", subtitle: "Open a receipt to see what happened to each original file.")
            TextField("Search filenames or paths in History", text: $historyQuery)
                .textFieldStyle(.roundedBorder)
                .onChange(of: historyQuery) { _, _ in historyID = filteredHistory.first?.id }
            if filteredHistory.isEmpty && !historyQuery.isEmpty {
                ContentUnavailableView("No matching receipts", systemImage: "magnifyingglass")
            } else if model.history.isEmpty {
                ContentUnavailableView("No batches yet", systemImage: "clock", description: Text("Completed reviews appear here."))
            } else {
                List(selection: $historyID) {
                    ForEach(filteredHistory) { item in
                        HStack {
                            Image(systemName: item.scheduled ? "calendar" : "folder")
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.date.formatted()).fontWeight(.medium)
                                let names = item.rows.filter { historyTerm.isEmpty ? $0.status != .kept : matchesHistory($0) }.map(\.filename)
                                Text((names.isEmpty ? item.rows.map(\.filename) : names).prefix(3).joined(separator: " · "))
                                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(); Text(FinderReceiptDetail.counts(item)).foregroundStyle(.secondary)
                        }.tag(item.id).contentShape(Rectangle()).onTapGesture(count: 2) { inspectedReceipt = item; model.page = .receipt }
                    }
                }
            }
            HStack { ForEach(historyCommands) { FilingButton(command: $0, primary: $0.hint == "↩") } }
        }.padding(24)
    }
    private func adjacent<ID: Equatable>(_ values: [ID], current: ID?, delta: Int) -> ID? {
        guard !values.isEmpty else { return nil }
        let index = values.firstIndex { $0 == current } ?? 0
        return values[(index + delta + values.count) % values.count]
    }
    private var searchCommands: [FilingCommand] {
        [.init("Reveal in Finder", "⌘R", "r", .command, enabled: searchID != nil && ready) {
            if let item = model.searchFiles(query).first(where: { $0.id == searchID }) { model.reveal(path: item.path) }
         }]
    }
    private var search: some View {
        let results = model.searchFiles(query)
        return VStack(alignment: .leading, spacing: 12) {
            FilingHeading(title: "Find a file", subtitle: "Search file names and known current or previous paths.")
            HStack { Image(systemName: "magnifyingglass"); TextField("Name or path", text: $query).textFieldStyle(.roundedBorder).focused($searchFocused); FilingKey("⌘F") }
            List(selection: $searchID) { ForEach(results) { item in
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).fontWeight(.medium)
                    Text(item.path).font(.callout).foregroundStyle(.secondary)
                    if !item.oldPath.isEmpty && item.oldPath != item.path { Text("Previously " + item.oldPath).font(.caption).foregroundStyle(.secondary) }
                }.tag(item.id)
            } }
            HStack { ForEach(searchCommands) { FilingButton(command: $0, primary: true) } }
        }.padding(24)
    }
    @ViewBuilder private var receiptView: some View {
        if let currentReceipt { FinderReceiptDetail(receipt: currentReceipt, commands: receiptCommands, skipped: model.skipCounts, selectedID: $receiptFileID, canReveal: ready, reveal: model.reveal(path:), restore: { id in
            receiptFileID = id; restoreFileID = id; panel = .undo
        }) }
        else { ContentUnavailableView("No receipt selected", systemImage: "doc.text") }
    }

    @ViewBuilder private func sheet(_ item: FinderPanel) -> some View {
        switch item {
        case .commands:
            FinderCommandMenu(commands: frozenCommandList) { panel = nil } run: { cmd in
                panel = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { cmd.action() }
            }
        case .discardForHome:
            VStack(alignment: .leading, spacing: 18) {
                FilingHeading(title: "Discard edits and go Home?", subtitle: "Your unapproved choices for this review will be cleared.")
                HStack {
                    FilingButton(command: .init("Keep reviewing", "Esc", .escape) { panel = nil }, primary: true)
                    FilingButton(command: .init("Discard and go Home", "⌘D", "d", .command) {
                        panel = nil; model.goHome()
                    })
                }
            }.padding(24).frame(minWidth: 460)
        case .newCategory:
            FinderFolderNameSheet(mode: .destination, existing: proposedNames + [draftCatchAll].compactMap { $0 }, protected: model.protectedFolders) { name in
                if let name { extraCategories.append(name); allowed.insert(name) }
                panel = nil
            } close: { panel = nil }
        case .catchAllFolder:
            FinderFolderNameSheet(mode: .catchAll(draftCatchAll), existing: proposedNames, protected: model.protectedFolders) { name in
                draftCatchAll = name; panel = nil
            } close: { panel = nil }
        case .filingInstructions:
            FinderInstructionsSheet(names: ordinaryNames.filter(allowed.contains), initial: draftInstructions, modelAvailable: model.modelEnabled) { notes in
                draftInstructions = notes; panel = nil
            } close: { panel = nil }
        case .quickLook:
            if let file = selected?.file, let root = model.root { FinderQuickLook(file: file, root: root, reveal: { model.reveal(path: root.appendingPathComponent(file.filename).path) }) { panel = nil } }
        case .destination:
            if let row = selected {
                FileDestinationSheet(row: row, categories: model.categories, keys: categoryKeys, folder: folderName) { name in
                    selectedID = row.id; model.setCategory(name, for: row.id); panel = nil
                    if let name { openGroups.insert("moves"); openGroups.insert("to/" + name) } else { openGroups.insert("kept") }
                } close: { panel = nil }
            }
        case .evidence:
            FinderModal(title: "Why this destination?", subtitle: selected?.file.filename ?? "", close: { panel = nil }) {
                Text(selected?.explanation ?? "").textSelection(.enabled)
            }
        case .duplicates:
            DuplicateReviewSheet(report: model.copyReport, checking: model.checkingCopies, error: model.copyError, preferredID: selected?.id,
                keeperID: $duplicateKeeperID, compare: model.compareDuplicates, revealFiled: model.revealFiledCopy, inspect: { file in
                    guard let row = model.rows.first(where: { $0.file == file }) else { return }
                    setLayout(fileMode: true); pickRow(row); panel = nil
                }, stage: { keeper, extra in
                    model.chooseDuplicate(keeper: keeper, discard: extra)
                    selectedID = extra.id
                    panel = nil
                }, close: { panel = nil })
        case .undo:
            if let receipt = currentReceipt {
                FinderRestoreSheet(receipt: receipt, fileID: restoreFileID, reveal: model.reveal(path:),
                    previewName: { try model.previewRestoreAs(receipt, rowID: $0) },
                    restore: { ids in
                        panel = nil; inspectedReceipt = nil; model.undo(receipt, fileIDs: ids)
                    }, restoreAs: { id, url in
                        panel = nil; inspectedReceipt = nil; model.restoreAs(receipt, rowID: id, approvedURL: url)
                    }, close: { panel = nil })
            }
        }
    }
}
