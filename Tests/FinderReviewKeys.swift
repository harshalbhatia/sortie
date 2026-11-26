import AppKit
import SwiftUI

@main @MainActor enum FinderReviewKeyTests {
    static func main() {
        do { try run() } catch { print(error); exit(1) }
    }
    static func run() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        // Send events only to this offscreen test window and its own sheets.
        let fm = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("SortieFixture-" + UUID().uuidString)
        let root = home.appendingPathComponent("Downloads")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let names = ["Field notes.txt", "Meeting notes.txt", "Project outline.txt"]
        for name in names { try Data(("Monday, 12 October\n\n" + name + "\n\nReview the draft with the team.\nCollect notes before Friday.").utf8).write(to: root.appendingPathComponent(name)) }
        let db = home.appendingPathComponent("test.sqlite")
        let store = try Store(url: db)
        let ex = FinderExecutor(directory: home.appendingPathComponent("journal"))
        let smart = SmartOrganizeController(directory: home.appendingPathComponent("schedules"), openStore: { try Store(url: db) }, executor: ex)
        let suite = "sortie-key-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = FinderModel(store: store, executor: ex, smart: smart, defaults: defaults,
                                modelEnabled: false)
        let inventory = try LocalFolder.scan(root)
        model.root = root
        model.folder = FolderRecord(id: "fixture", path: root.path)
        model.categories = ["Notes"]
        model.rows = inventory.files.sorted { $0.filename < $1.filename }.map {
            FinderDraftRow(file: $0, category: $0.filename == names.last ? "Notes" : nil,
                           evidence: $0.filename == names.last ? "The filename matches Notes." : "Choose a destination or keep this file here.")
        }
        model.page = .spread
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 1000, height: 700),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.contentViewController = NSHostingController(rootView: FinderWorkspaceView(model: model))
        window.setContentSize(NSSize(width: 1000, height: 700))
        window.orderBack(nil)
        func settle(_ t: Double = 0.18) {
            RunLoop.current.run(until: Date().addingTimeInterval(t))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        settle()
        func key(_ text: String, _ code: UInt16, command: Bool = false, option: Bool = false, sheet: Bool = false) {
            let target = sheet ? window.attachedSheet! : window
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? .command : option ? .option : [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                                         context: nil, characters: text, charactersIgnoringModifiers: text,
                                         isARepeat: false, keyCode: code)!
            if !target.performKeyEquivalent(with: event) { target.sendEvent(event) }
            settle(sheet || text == " " || text == "c" ? 0.42 : 0.14)
        }
        func expect(_ ok: Bool, _ message: String) throws {
            guard ok else { throw Problem(message) }
        }
        func enterNumber(_ number: Int, inPicker: Bool = false) throws {
            key(";", 41, sheet: inPicker)
            settle(0.4)
            let parent = inPicker ? window.attachedSheet : window
            guard let entry = parent?.attachedSheet, let editor = entry.firstResponder as? NSTextView else {
                throw Problem("The destination number field did not open")
            }
            editor.insertText(String(number), replacementRange: editor.selectedRange())
            settle()
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: entry.windowNumber,
                                         context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                         isARepeat: false, keyCode: 36)!
            if !entry.performKeyEquivalent(with: event) { entry.sendEvent(event) }
            settle(0.45)
            try expect(parent?.attachedSheet == nil, "Destination number was not accepted")
        }
        func captureIfRequested(_ name: String = "SORTIE_REVIEW_SCREENSHOT") throws {
            guard let path = ProcessInfo.processInfo.environment[name] else { return }
            let view = window.contentView!
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
        }
        func click(_ point: NSPoint) {
            func mouse(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            let up = mouse(.leftMouseUp)
            app.postEvent(up, atStart: true)
            window.sendEvent(mouse(.leftMouseDown))
            if let pending = app.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) {
                window.sendEvent(pending)
            }
            settle()
        }
        key("k", 40) // Select the file with a proposed move.
        key("n", 45)
        key("0", 29)
        try expect(model.rows[0].isPinned && model.rows[1].needsDecision, "Jump must skip the proposed move and reach the first undecided file")
        try captureIfRequested("SORTIE_SPLIT_SCREENSHOT")
        key("n", 45)
        key("t", 17)
        try expect(model.rows[1].trash && !model.rows[0].trash, "N must skip kept files and choose the remaining undecided file")
        key("n", 45)
        key("t", 17)
        try expect(!model.rows[1].trash, "N must preserve the selection when the decision queue is empty")
        key("z", 6, command: true)
        key("z", 6, command: true)
        try expect(model.rows[1].needsDecision, "Draft Undo should bring the file back to the decision queue")
        key("z", 6, command: true)
        key("n", 45) // Wrap from the second undecided file back to the first.
        key("2", 19, command: true)
        key("d", 2)
        settle(0.4)
        try expect(window.attachedSheet != nil, "D opens the duplicate report in file-by-file review")
        key("\u{1B}", 53, sheet: true)
        key("h", 4)
        try expect(model.rows[0].isPinned && model.rows[0].category == nil, "Keep under first file")
        key("k", 40)
        key("t", 17)
        try expect(model.rows[0].trash, "K stops at first file and T stages it")
        key("z", 6, command: true)
        try expect(!model.rows[0].trash, "Command Z restores the draft")
        key("j", 38)
        key("h", 4)
        try expect(model.rows[1].isPinned, "Next stays in the initial review order after editing")
        key("j", 38)
        key("j", 38)
        key("t", 17)
        try expect(model.rows[2].trash, "J stops at last file")
        key("t", 17)
        try expect(!model.rows[2].trash, "T can unstage the same file")
        key("c", 8)
        try expect(window.attachedSheet != nil, "C opens destination picker")
        key("\u{1B}", 53, sheet: true)
        key(" ", 49)
        try expect(window.attachedSheet != nil, "Space opens Quick Look")
        key("\u{1B}", 53, sheet: true)
        key("t", 17)
        try expect(model.rows[2].trash, "Esc restores selection")
        key("r", 15)
        key("t", 17)
        try expect(!model.rows[2].trash, "Review batch preserves the selection and staged change")
        key("h", 4)
        try expect(!model.rows[2].isPinned, "Batch review does not bind the single-file Keep key")
        key("2", 19, command: true)
        key("\r", 36, command: true)
        try expect(model.page == .spread && !model.busy, "File view cannot submit the batch")
        model.status = ""
        settle()
        try captureIfRequested()
        key("1", 18, command: true)
        key("h", 4)
        try expect(!model.rows[2].isPinned, "Command 1 returns to batch review")
        try expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == names, "All originals still have their original paths")
        model.rows = []
        settle()
        key("2", 19, command: true)
        key("j", 38)
        key("k", 40)
        key("t", 17)
        key("r", 15)
        try expect(model.rows.isEmpty && model.page == .spread, "Empty review returns to batch")
        model.resetDraft()
        model.openAttention()
        settle()
        // Click the Sortie wordmark in this test window using window-local coordinates.
        let content = window.contentView!
        let point = content.convert(NSPoint(x: 70, y: content.isFlipped ? 22 : content.bounds.height - 22), to: nil)
        click(point)
        try expect(model.page == .welcome && model.folder == nil, "Clicking Sortie returns to Home")
        try model.prepareSelection(root)
        settle()
        key("\u{1B}", 53)
        try expect(model.page == .welcome && model.folder == nil, "Esc exits folder setup")
        try model.prepareSelection(root)
        model.scopeConfirmed = true
        model.scanFolder()
        while model.busy { settle(0.05) }
        settle()
        try expect(model.page == .categories, "Destination review opened")
        key("\u{1B}", 53)
        try expect(model.page == .welcome && window.attachedSheet == nil, "Back to Home exits an untouched destination review")
        key("\r", 36)
        while model.busy { settle(0.05) }
        try expect(model.page == .attention && model.folderID != nil, "Return opens the saved folder from Home")
        key("c", 8)
        key("1", 18)
        key("\u{1B}", 53)
        settle()
        try expect(window.attachedSheet != nil, "Exiting with destination edits offers a choice")
        key("\u{1B}", 53, sheet: true)
        try expect(model.page == .categories && window.attachedSheet == nil, "Keep reviewing preserves the session")
        key("\u{1B}", 53)
        settle()
        try expect(window.attachedSheet != nil, "The unapproved selection was preserved")
        key("d", 2, command: true, sheet: true)
        try expect(model.page == .welcome && window.attachedSheet == nil, "Discard returns to Home")
        try expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == names, "Navigating Home changed the fixture files")
        key("\r", 36)
        while model.busy { settle(0.05) }
        key("c", 8)
        key("m", 46, option: true)
        settle()
        try expect(window.attachedSheet != nil, "Option-M opens the catch-all setting")
        key("\r", 36, sheet: true)
        try expect(window.attachedSheet == nil && model.approved.catchAllID == nil, "Catch-all draft was applied before destination approval")
        key("\r", 36, command: true)
        try expect(model.page == .spread && model.approved.catchAllName == "Miscellaneous", "Keyboard setup did not approve the default catch-all")
        key("v", 9)
        key("c", 8)
        key("m", 46, option: true)
        settle()
        try expect(window.attachedSheet != nil, "Catch-all setting could not reopen")
        key("0", 29, command: true, sheet: true)
        key("\r", 36, command: true)
        try expect(model.page == .spread && model.approved.catchAllID == nil, "Keyboard disable did not restore manual review")
        key("v", 9)
        key("c", 8)
        key("i", 34, command: true)
        settle()
        guard let sheet = window.attachedSheet, let editor = sheet.firstResponder as? NSTextView else {
            throw Problem("Command-I should focus the first filing instruction")
        }
        editor.insertText("field notes", replacementRange: editor.selectedRange())
        settle()
        key("\r", 36, command: true, sheet: true)
        try expect(window.attachedSheet == nil && model.approved.instructions.isEmpty, "Use instructions should stage the edit")
        key("\r", 36, command: true)
        try expect(model.page == .spread && model.approved.instructions.values.contains("field notes"), "Keyboard edit did not reach approved destinations")
        key("v", 9)
        key("c", 8)
        let newCategory = "Field archive"
        guard let unchecked = model.approved.items.first?.name else { throw Problem("Expected an approved destination") }
        model.categories.append(newCategory)
        settle()
        let slots = model.categoryKeys(for: model.categories)
        let digitCodes: [UInt16] = [29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
        guard let uncheckedKey = slots[unchecked], let archiveKey = slots[newCategory],
              (1...9).contains(uncheckedKey), (1...9).contains(archiveKey) else {
            throw Problem("Missing category shortcut in setup")
        }
        key(String(uncheckedKey), digitCodes[uncheckedKey])
        key(String(archiveKey), digitCodes[archiveKey])
        key("\r", 36, command: true)
        try expect(model.page == .spread && !model.approved.items.contains(where: { $0.name == unchecked }),
                   "Unchecked destination remained active")
        try expect(model.categoryKeys(for: model.categories)[newCategory] == archiveKey,
                   "Category shortcut shifted after unchecking an earlier destination")
        key(String(archiveKey), digitCodes[archiveKey])
        guard let assigned = model.rows.first(where: { $0.isPinned && $0.category == newCategory }) else {
            throw Problem("The inspector number did not assign the approved category")
        }
        key("0", 29)
        try expect(model.rows.first(where: { $0.id == assigned.id })?.needsDecision == false &&
                   model.rows.first(where: { $0.id == assigned.id })?.category == nil,
                   "Explicit Keep did not settle the file")
        key("z", 6, command: true)
        try expect(model.rows.first(where: { $0.id == assigned.id })?.category == newCategory,
                   "Draft Undo did not restore the inspector assignment")
        key("t", 17)
        key("j", 38)
        key("u", 32)
        try expect(!model.rows.contains(where: { $0.trash }),
                   "Fixed approval bar did not unstage the named file after the selection moved")
        try expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == names,
                   "Editing the fixed approval bar changed originals before approval")
        // A folder can accumulate more than nine destinations, even when only a few stay enabled.
        key("v", 9)
        key("c", 8)
        let farDestination = "Filed research"
        model.categories.append(contentsOf: (1...10).map { "Test category " + String($0) } + [farDestination])
        settle()
        guard let farSlot = model.categoryKeys(for: model.categories)[farDestination], farSlot > 9 else {
            throw Problem("Expected a multi-digit destination number")
        }
        try enterNumber(farSlot)
        key("\r", 36, command: true)
        try expect(model.approved.items.contains(where: { $0.name == farDestination }), "Number did not enable the folder in setup")
        try enterNumber(farSlot)
        try expect(model.rows.contains(where: { $0.isPinned && $0.category == farDestination }), "Number did not assign in Finder spread")
        key("0", 29)
        key("2", 19, command: true)
        try enterNumber(farSlot)
        try expect(model.rows.contains(where: { $0.isPinned && $0.category == farDestination }), "Number did not assign in file-by-file review")
        key("0", 29)
        key("c", 8)
        try enterNumber(farSlot, inPicker: true)
        try expect(!model.rows.contains(where: { $0.category == farDestination }), "Number in the picker bypassed Use for this file")
        key("\r", 36, sheet: true)
        try expect(model.rows.contains(where: { $0.isPinned && $0.category == farDestination }), "The destination picker dropped a multi-digit choice")
        key("r", 15)
        model.stopClassification()
        model.rows = inventory.files.sorted { $0.filename < $1.filename }.map { file in
            FinderDraftRow(file: file, category: file.filename == names[2] ? farDestination : nil,
                           evidence: "", isPinned: file.filename == names[0])
        }
        settle()
        key("\r", 36, command: true)
        while model.busy { settle(0.05) }
        try expect(model.page == .receipt && model.receipt?.rows.filter { $0.status == .moved }.count == 1,
                   "A pending decision must not block an approved move")
        try expect(fm.fileExists(atPath: root.appendingPathComponent(farDestination).appendingPathComponent(names[2]).path) &&
                   names.prefix(2).allSatisfy { fm.fileExists(atPath: root.appendingPathComponent($0).path) },
                   "Approving must leave both the kept file and the undecided file at their paths")
        print("Native Home navigation, stable destination keys, inspector choices and approval bar checks passed.")
        window.orderOut(nil)
        try FinderRestoreSheetKeyTests.run()
    }
}
