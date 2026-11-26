import AppKit
import Foundation

/// Compile against the shipping model, scanner, store, command catalog and rules with -DRULES_ONLY_RELEASE.
/// Add -disableBareLetters YES to exercise the modified letter bindings. No window is activated.
@main @MainActor enum WorkflowTests {
    static func require(_ result: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try result() else { throw Problem("Workflow test failed. " + message) }
    }

    static func until(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            try require(ContinuousClock.now < deadline, message)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    static func checkCatalog(_ model: OrganizerModel) throws {
        let commands = model.activeCommands
        try require(commands.allSatisfy { !$0.hint.isEmpty && !$0.title.isEmpty }, "Every command needs a visible hint")
        try require(Set(commands.map(\.id)).count == commands.count, "Duplicate command ID in this context")
        try require(Set(commands.map(\.hint)).count == commands.count, "Two commands use one shortcut in this context")
    }

    static func event(_ key: String, modifiers: NSEvent.ModifierFlags = [], held: Bool = false) throws -> NSEvent {
        let codes: [String: (UInt16, String)] = ["escape": (53, "\u{1b}"), "return": (36, "\r"), "space": (49, " "),
                                                "up": (126, "\u{f700}"), "down": (125, "\u{f701}")]
        let (code, value) = codes[key] ?? (0, key)
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                                           characters: value, charactersIgnoringModifiers: value, isARepeat: held, keyCode: code) else {
            throw Problem("Could not create keyboard event.")
        }
        return event
    }

    static func press(_ model: OrganizerModel, _ key: String, _ mods: NSEvent.ModifierFlags = [], held: Bool = false) throws {
        let input = try event(key, modifiers: mods, held: held)
        try require(model.handle(input), "No command handled \(key) on \(model.page). \(model.status)")
    }

    static func letter(_ model: OrganizerModel, _ key: String, held: Bool = false) throws {
        try press(model, key, model.bareKeys ? [] : .control, held: held)
    }

    static func checkFiles(_ original: [ScannedFile], root: URL, contents: [String: Data]) throws {
        try require(try LocalFolder.scan(root).files == original, "File identity, name, size or version changed")
        for (name, bytes) in contents {
            try require(try Data(contentsOf: root.appendingPathComponent(name)) == bytes, "Contents changed for \(name)")
        }
    }

    static func main() async throws {
        try require(!Classifier.isAvailable, "Compile the deterministic workflow test with -DRULES_ONLY_RELEASE")
        let fm = FileManager.default
        let work = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = work.appendingPathComponent("selected-folder", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let names = (1...9).map { "receipt-\($0).txt" } + ["z-scan.txt"]
        let contents = Dictionary(uniqueKeysWithValues: names.map { ($0, Data("Synthetic text for \($0)".utf8)) })
        for (name, data) in contents { try data.write(to: root.appendingPathComponent(name)) }
        let original = try LocalFolder.scan(root).files
        try require(original.count == 10, "Expected ten eligible fixture files")
        let scoped = CommandLine.arguments.contains("--scoped")
        let bookmark = scoped ? try root.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                       includingResourceValuesForKeys: nil, relativeTo: nil) : try root.bookmarkData(options: .minimalBookmark)
        let record = try FolderRecord(id: LocalFolder.folderID(root), path: root.path, bookmark: bookmark, settings: FolderSettings(graceDays: 0))
        let db = work.appendingPathComponent("workflow.sqlite")
        let store = try Store(url: db)
        let first = OrganizerModel(store: store)
        if CommandLine.arguments.contains("-disableBareLetters") { try require(!first.bareKeys, "Modified shortcut mode was not active") }
        try checkCatalog(first)
        first.openScope(record, url: root)
        try press(first, "return", .command)
        try require(!first.busy && !first.confirmed && first.page == .scope, "Scan must wait for scope approval")
        try letter(first, "v"); try press(first, "return", .command)
        try await until("Scan did not finish") { !first.busy }
        try require(first.page == .categories && first.files == original, "Scan did not reach category review. " + first.status)
        try checkCatalog(first)
        try letter(first, "n"); try require(first.sheet == .add, "N did not open Add category")
        first.textInput = "Client Work" // Simulate the text field binding. The Return key confirms the draft.
        try press(first, "return")
        try require(first.categories.contains { $0.name == "Client Work" }, "Category missing from draft")
        try require(try store.categories(folderID: record.id).items.isEmpty, "An unapproved category was saved")
        try press(first, "return", .command)
        try await until("Category approval did not finish") { !first.busy }
        let list = try store.categories(folderID: record.id)
        guard let receipts = list.items.first(where: { $0.name == "Receipts" }), let client = list.items.first(where: { $0.name == "Client Work" }) else {
            throw Problem("Approved categories are missing.")
        }
        try require(first.page == .review && first.selectedCount == 0 && first.drafts.count == 10, "Manual review must defer unclear rows")
        try press(first, "escape"); try require(first.page == .browse, "An empty draft did not close")
        try letter(first, "u"); try require(first.toolsMode == .rules, "U did not open folder rules")
        try require(!first.handle(try event("return", modifiers: .command)), "Background approval ran beneath folder tools")
        let tools = FolderToolsModel(mode: .rules, folder: record, root: root, files: first.files, categories: list, store: store)
        try tools.reload(); tools.beginRule(edit: false)
        tools.title = "Receipt text"; tools.token = "receipt"; tools.ext = "txt"; tools.target = receipts.id
        tools.testDraft(); try require(tools.preview?.count == 9 && tools.step == .draft, "Rule test needs nine matches and one skip. " + tools.message)
        tools.saveRule()
        guard let savedRule = tools.rule else { throw Problem("Missing saved manual rule") }
        var overlapping = FolderRule(name: "Small receipt", categoryID: receipts.id, nameContains: "receipt")
        try require(RuleEngine.match(original[0], rules: [savedRule, overlapping]) == .category(receipts.id), "Compatible rules must agree on their category")
        overlapping.categoryID = client.id
        try require(RuleEngine.match(original[0], rules: [savedRule, overlapping]) == .conflict, "Different rule destinations require review")
        try require(RuleEngine.edits(files: original, rules: [savedRule, overlapping], eligibleIDs: [savedRule.id], labels: [:], categories: list, now: Date()).isEmpty,
                    "A schedule ignored a conflicting manual rule")
        try require(tools.rule?.scheduleMinutes == nil && tools.step == .home, "Saving a rule incorrectly started a schedule")
        try require(try store.history(folderID: record.id).isEmpty, "Rule preview wrote labels")
        first.toolsMode = nil
        try press(first, "return", .command); try await until("Rule preview did not finish") { !first.busy }
        try require(first.page == .review && first.selected == original[0].id && first.selectedCount == 9, "Saved rules were not used for preview")
        try checkCatalog(first)
        let required = ["previous": "K", "next": "J", "preview": "Space", "accept": "A", "category": "C", "later": "L", "toggle": "X", "save": "⌘↩", "undo": "⌘Z"]
        for (id, hint) in required {
            let actual = first.activeCommands.first { $0.id == id }?.hint
            let modified = !first.bareKeys && hint.count == 1 ? "⌃" + hint : hint
            try require(actual == modified, "Incorrect visible review hint for \(id)")
        }
        if !first.bareKeys { try require(!first.handle(try event("l")), "A bare letter caused a decision in modified mode") }
        try press(first, "space"); try require(first.sheet == .preview, "Human preview did not open")
        try await until("Human preview did not load") { first.previewData != nil || !first.previewMessage.contains("Opening") }
        try require(first.previewData == contents[original[0].filename], "Human preview showed the wrong file")
        try press(first, "escape"); try press(first, "escape", held: true)
        try require(first.sheet == nil && first.selected == original[0].id && first.draftChanges.isEmpty, "Closing preview changed row focus or the draft")
        try press(first, "?", .shift); try require(first.panel == .shortcuts, "Shortcut list did not open")
        try press(first, "escape"); try press(first, "k", .command)
        first.panelQuery = "change category"
        try require(first.panelCommands.map(\.id) == ["category"], "The command palette did not find Change category")
        try press(first, "return"); try require(first.sheet == .category && first.panel == nil, "Palette bypassed category selection")
        first.textInput = "Client Work"; try press(first, "return")
        try require(first.selected == original[1].id && first.drafts[original[0].id]?.pinned == true, "Correction did not pin and advance")
        try press(first, "escape"); try require(first.sheet == .discard, "Escape omitted discard confirmation")
        try press(first, "escape", held: true); try require(first.sheet == .discard, "Holding Escape confirmed an action")
        try press(first, "escape"); try require(first.sheet == nil && first.page == .review, "Fresh Escape did not preserve the draft")
        try letter(first, "x"); try require(first.selectedCount == 8 && first.selected == original[1].id, "Toggling a row changed focus")
        try press(first, "z", .command); try require(first.selectedCount == 9 && first.selected == original[1].id, "Draft undo did not restore the row")
        try letter(first, "a"); try require(first.selected == original[2].id, "Accept did not advance")
        try letter(first, "a", held: true); try require(first.selected == original[2].id, "Holding Accept changed another row")
        for _ in 2..<9 { try letter(first, "a") }
        try require(first.selected == original[9].id, "Review skipped the unclear file")
        try press(first, "k", .command); first.panelQuery = "defer"; try press(first, "return")
        try require(first.selected == nil && first.page == .review && first.selectedCount == 9, "Final decision must stop at the summary")
        try require(try store.assignments(folderID: record.id).isEmpty, "Keyboard decisions committed before Save")
        try press(first, "return", .command)
        try await until("Saving the batch did not finish") { !first.busy }
        guard let batchID = first.receipt else { throw Problem("Missing receipt. " + first.status) }
        let labels = try store.assignments(folderID: record.id)
        try require(first.page == .browse && labels.count == 9 && labels[original[0].id]?.categoryID == client.id && labels[original[0].id]?.pinned == true,
                    "Saved correction or receipt is incorrect")
        try require(labels[original[9].id] == nil && labels[original[1].id]?.categoryID == receipts.id, "Saved an unclear file or lost an accepted rule")
        try checkFiles(original, root: root, contents: contents)

        let reopened = try Store(url: db)
        let second = OrganizerModel(store: reopened)
        guard let restored = try reopened.folders().first else { throw Problem("Missing saved folder.") }
        if scoped { second.openRecent(restored) } else { second.openScope(restored, url: root) }
        try require(second.page == .scope, "Could not reopen the saved folder. " + second.status)
        try letter(second, "v"); try press(second, "return", .command)
        try await until("Reopen scan did not finish") { !second.busy }
        try require(second.page == .browse && second.saved.count == 9, "Reopen lost the folder view")
        try press(second, "return", .command); try await until("Second preview did not finish") { !second.busy }
        try require(second.drafts[original[0].id]?.category == client.id && second.drafts[original[0].id]?.pinned == true && second.selectedCount == 0,
                    "A saved pin lost to an approved rule")
        try press(second, "escape"); try letter(second, "h"); try checkCatalog(second)
        try require(second.page == .history && second.currentBatch?.id == batchID && second.currentBatch?.changes.count == 9, "History is missing the original batch")
        try press(second, "z", .command); try require(second.currentBatch?.undone == true && second.saved.values.allSatisfy { $0.categoryID == nil && !$0.pinned }, "History undo lost the prior state")
        try press(second, "escape")
        tools.previewManual(); try require(tools.preview?.count == 9, "Manual rule preview lost the restored files")
        tools.applyManual(); try require(tools.step == .home && tools.preview == nil, "Manual run failed. " + tools.message)
        tools.previewManual(); try require(tools.preview?.count == 0, "Unchanged files matched a second manual run")
        try require(try reopened.history(folderID: record.id).count == 2, "Expected one new manual rule batch")
        tools.step = .approveSchedule; tools.saveSchedule()
        guard let rule = tools.rule, let interval = rule.scheduleMinutes, let last = rule.lastRun else { throw Problem("Schedule approval failed. " + tools.message) }
        guard let scheduledFolder = try reopened.folders().first else { throw Problem("Missing scheduled folder") }
        try require(try !FolderScheduler.tick(scheduledFolder, store: reopened, now: last), "A schedule ran before its deadline")
        if scoped {
            guard let manualBatch = try reopened.history(folderID: record.id).first else { throw Problem("Missing manual rule batch") }
            try reopened.undo(batchID: manualBatch.id, folderID: record.id)
            let due = last.addingTimeInterval(Double(interval) * 60 + 1)
            try require(try FolderScheduler.tick(scheduledFolder, store: reopened, now: due), "The authorized schedule did not run")
            let afterSchedule = try reopened.history(folderID: record.id)
            try require(afterSchedule.first?.source == "Scheduled rule" && afterSchedule.first?.changes.count == 9, "The due rule did not save its nine eligible files")
            guard let updatedFolder = try reopened.folders().first else { throw Problem("Missing folder after scheduled run") }
            let next = due.addingTimeInterval(Double(interval) * 60 + 1)
            try require(try FolderScheduler.tick(updatedFolder, store: reopened, now: next), "An unchanged scheduled pass did not finish")
            try require(try reopened.history(folderID: record.id).count == afterSchedule.count, "An unchanged scheduled pass duplicated work")
            try require(try reopened.rules(folderID: record.id).first?.lastRun == next, "The scheduler did not persist its completion time")
        }
        tools.disableSchedule(); try require(tools.rule?.scheduleMinutes == nil, "Disabling the schedule failed")
        let lateCopy = root.appendingPathComponent("new-copy.txt")
        let duplicates = FolderToolsModel(mode: .duplicates, folder: record, root: root, files: original, categories: list, store: store)
        try contents[names[0]]!.write(to: lateCopy)
        duplicates.compare(); try await until("Duplicate comparison did not finish") { duplicates.step != .comparing }
        let expectedNames = Set([names[0], lateCopy.lastPathComponent])
        try require(duplicates.sets.contains { Set($0.map(\.filename)) == expectedNames }, "Duplicate comparison missed a file added since the scan. " + duplicates.message)
        try fm.removeItem(at: lateCopy)
        try checkFiles(original, root: root, contents: contents)
        print("Passed the ten-file keyboard workflow, preview, correction, deferral, save, reopen, pin precedence, history undo, rule preview and manual application.")
        print(scoped ? "Passed a due scheduled pass with a real security-scoped bookmark." : "Ran in fixture mode without a picker grant. The due scheduled bookmark pass requires --scoped.")
    }
}
