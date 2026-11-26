import Foundation

/// Uses the same selection, review, commit, search, recovery and reopen methods as the native window.
/// Only Finder Trash is substituted, so a test cannot put a file in the owner's Trash.
@main @MainActor struct FinderModelTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func check(_ result: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !result() { throw Failure(message) }
    }

    static func settle(_ model: FinderModel) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(15))
        while model.busy || model.classifying || model.checkingCopies {
            guard ContinuousClock.now < end else { throw Failure("Timed out: " + model.status) }
            try await Task.sleep(for: .milliseconds(12))
        }
    }

    static func row(_ name: String, in model: FinderModel) throws -> FinderDraftRow {
        guard let row = model.rows.first(where: { $0.file.filename == name }) else { throw Failure("Missing draft: " + name) }
        return row
    }

    static func receipt(_ model: FinderModel, _ id: String, _ expected: FinderRowStatus) throws -> FinderReceipt {
        guard let receipt = model.receipt, let item = receipt.rows.first(where: { $0.id == id }) else {
            throw Failure("Missing receipt row. " + model.status)
        }
        try check(item.status == expected, "Expected \(expected) for \(item.filename), got \(item.status). \(item.message) \(model.status)")
        return receipt
    }

    static func main() async throws {
        let fm = FileManager.default
        let work = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("sortie-window-tests-" + UUID().uuidString)
        let downloads = work.appendingPathComponent("Downloads"), bin = work.appendingPathComponent("Test Trash")
        let project = downloads.appendingPathComponent("Existing project")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        try fm.createDirectory(at: bin, withIntermediateDirectories: false)
        let suite = "sortie-window-tests." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure("Could not isolate preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = work.appendingPathComponent("labels.sqlite")
        let store = try Store(url: db)
        let executor = FinderExecutor(directory: work.appendingPathComponent("journal"))
        executor.testTrash = { source in
            let destination = bin.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.moveItem(at: source, to: destination)
            return destination
        }
        let smart = SmartOrganizeController(directory: work.appendingPathComponent("policies"),
                                            openStore: { try Store(url: db) }, executor: executor)
        func window() -> FinderModel {
            FinderModel(store: store, executor: executor, smart: smart, defaults: defaults, modelEnabled: false)
        }
        func write(_ path: String, _ text: String) throws -> URL {
            let url = downloads.appendingPathComponent(path)
            try Data(text.utf8).write(to: url)
            return url
        }
        func bytes(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
        let original = try write("scan_120.txt", "The original receipt.")
        let extra = try write("old copy.dat", "Identical bytes.")
        let keeper = try write("keeper.dat", "Identical bytes.")
        let unclear = try write("unknown.zzz", "Unknown.")
        let protected = try write("Existing project/brief.txt", "The project stays here.")
        let originalInode = try fm.attributesOfItem(atPath: original.path)[.systemFileNumber] as? NSNumber
        let destination = downloads.appendingPathComponent("Receipts/scan_120.txt")
        let trashed = bin.appendingPathComponent(extra.lastPathComponent)

        let model = window()
        try check(model.page == .welcome, "Expected onboarding")
        try model.prepareSelection(downloads)
        try check(model.page == .scope && !model.scopeConfirmed && model.rows.isEmpty, "Picking a folder skipped the local-folder check")
        model.scanFolder()
        try check(!model.busy && model.page == .scope, "Scanning started without scope confirmation")
        model.scopeConfirmed = true
        model.scanFolder()
        try await settle(model)
        try check(model.page == .categories && model.protectedFolders.contains("Existing project"), "Protected folder missing after scan. " + model.status)
        model.approveCategories(["Existing project"])
        try check(model.page == .categories, "An existing project became a destination")
        model.approveCategories(["Receipts"])
        try check(model.page == .spread && model.rows.count == 4, "Only loose files belong in review. " + model.status)
        try check(!fm.fileExists(atPath: destination.deletingLastPathComponent().path), "Category approval created a folder before approving moves")
        let file = try row(original.lastPathComponent, in: model)
        let copy = try row(extra.lastPathComponent, in: model)
        let survivor = try row(keeper.lastPathComponent, in: model)
        model.setCategory("Receipts", for: file.id)
        try check(try row(original.lastPathComponent, in: model).isPinned, "Correction failed to pin the selected file")
        try check(try row(unclear.lastPathComponent, in: model).needsDecision, "Correction changed an unrelated file")
        model.toggleTrash(copy.id)
        try check(try row(extra.lastPathComponent, in: model).trash, "Stage failed")
        model.toggleTrash(copy.id)
        try check(try !row(extra.lastPathComponent, in: model).trash, "Unstage failed")
        try await settle(model)
        try check(model.duplicateGroups.contains { Set($0.map(\.id)) == Set([copy.id,survivor.id]) }, "No exact copy comparison")
        model.chooseDuplicate(keeper: survivor.file, discard: copy.file)
        try check(try row(extra.lastPathComponent, in: model).trash, "A chosen exact copy was not staged")
        model.toggleTrash(survivor.id)
        try check(try !row(keeper.lastPathComponent, in: model).trash, "Both copies could be staged")
        model.openSmartOrganize()
        try check(!model.smartPresented && !model.canOfferSmart, "Smart Organize opened before successful manual filing")
        try check(fm.fileExists(atPath: original.path) && fm.fileExists(atPath: extra.path) && !fm.fileExists(atPath: trashed.path), "Draft changed the filesystem")
        model.commit()
        try await settle(model)
        let first = try receipt(model, file.id, .moved)
        _ = try receipt(model, copy.id, .trashed)
        try check(model.page == .receipt && first.rows.count == 4 && model.history.first?.id == first.id, "Receipt or history lost rows")
        try check(try bytes(destination) == "The original receipt." && bytes(trashed) == bytes(keeper), "Committed files have incorrect contents")
        try check(try fm.attributesOfItem(atPath: destination.path)[.systemFileNumber] as? NSNumber == originalInode && originalInode != nil, "Moved file has a different identity")
        try check(!fm.fileExists(atPath: original.path) && !fm.fileExists(atPath: extra.path), "Source items still exist after a move")
        try check(try bytes(protected) == "The project stays here." && bytes(unclear) == "Unknown.", "An unchanged or protected file moved")
        guard let folderID = model.folderID else { throw Failure("Missing folder") }
        try check(model.canOfferSmart && !model.smartPresented && !smart.hasPolicy(folderID: folderID), "Manual approval implicitly granted standing permission")
        model.openSmartOrganize()
        try check(model.smartPresented && !smart.hasPolicy(folderID: folderID), "Opening smart setup changed standing permission")
        model.smartPresented = false
        let found = model.searchFiles(original.path)
        try check(found.contains { $0.name == file.file.filename && $0.path == destination.path }, "Search by original path did not show the filed location")

        _ = try write(file.file.filename, "An unrelated file occupies the original path.")
        model.page = .spread
        let pending = try row(unclear.lastPathComponent, in: model)
        model.setCategory("Receipts", for: pending.id)
        let draftToken = model.token
        model.page = .history
        model.undo(first)
        try await settle(model)
        try check(model.canUndoDraft && model.token == draftToken && model.rows.first(where: { $0.id == pending.id })?.category == "Receipts", "Restoring an earlier batch discarded an active draft")
        let blocked = try receipt(model, file.id, .blocked)
        _ = try receipt(model, copy.id, .restored)
        try check(try bytes(original) == "An unrelated file occupies the original path." && bytes(destination) == "The original receipt.", "Blocked restore changed either file")
        try check(try bytes(extra) == bytes(keeper) && !fm.fileExists(atPath: trashed.path), "Restore from fixture Trash failed")
        try fm.moveItem(at: original, to: work.appendingPathComponent("displaced obstruction"))
        model.undo(blocked)
        try await settle(model)
        _ = try receipt(model, file.id, .restored)
        try check(try bytes(original) == "The original receipt." && !fm.fileExists(atPath: destination.path), "Restore retry lost the original")
        try check(model.history.count == 1 && !model.canOfferSmart, "Undo added a second batch or enabled an offer for a restored batch")

        let manual = try write("loose-note.txt", "I chose this file.")
        model.refreshReview()
        try await settle(model)
        let next = try row(manual.lastPathComponent, in: model)
        model.setCategory("Receipts", for: next.id)
        model.commit()
        try await settle(model)
        _ = try receipt(model, next.id, .moved)
        let expected = downloads.appendingPathComponent("Receipts/loose-note.txt")
        let userPath = downloads.appendingPathComponent("Renamed by owner.txt")
        try fm.moveItem(at: expected, to: userPath)
        let reopened = window()
        try check(reopened.page == .welcome && reopened.folder == nil && reopened.root == nil && !reopened.busy,
                  "A saved folder reopened automatically on launch")
        guard let saved = reopened.preferredRecent else { throw Failure("Home lost the saved folder") }
        reopened.openRecent(saved)
        try await settle(reopened)
        try check(reopened.page == .attention && !reopened.accessLost, "Relaunch lost the folder grant. " + reopened.status)
        try check(reopened.history.count == 2 && reopened.lastCheck != nil, "Relaunch lost history")
        let ownerRow = try row(userPath.lastPathComponent, in: reopened)
        try check(ownerRow.id == next.id && ownerRow.isPinned && ownerRow.category == nil, "Owner's move did not protect this file")
        try check(reopened.protectedFiles.contains { $0.contains(userPath.lastPathComponent) }, "Owner's placement is missing from Protected")
        try check(reopened.searchFiles(expected.path).contains { $0.path == userPath.path }, "Search lost the known path after the owner moved a file")
        try check(!smart.hasPolicy(folderID: folderID), "Reopening implicitly enabled a schedule")
        reopened.reviewCategories()
        reopened.goHome()
        try check(reopened.page == .welcome && reopened.root == nil && reopened.folderID == nil &&
                  reopened.rows.isEmpty && !reopened.scopeConfirmed && !reopened.classifying && !reopened.checkingCopies,
                  "Back to Home retained a folder session")
        try check(reopened.recentFolders.contains { $0.id == saved.id } && (try store.categories(folderID: saved.id)).items.map(\.name) == ["Receipts"],
                  "Leaving destination review changed grants or approved destinations")
        reopened.openRecent(saved)
        try check(reopened.busy && reopened.canGoHome, "Home should be available during the initial folder scan")
        reopened.goHome()
        try await Task.sleep(for: .milliseconds(140))
        try check(reopened.page == .welcome && !reopened.busy && reopened.root == nil && reopened.rows.isEmpty,
                  "A cancelled read reopened the folder")
        let fixture = work.appendingPathComponent("New downloads")
        try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
        let examples = [
            "Project brief.docx": "A project brief",
            "Quarterly update.pptx": "Slide contents",
            "Export 993.txt": "Project: Cedar Grove\nQuarterly review.",
            "Export 994.txt": "We discussed Cedar Grove with the team.",
            "Scan 0042.txt": "Invoice number: 1234\nAmount due: 30",
            "Mixed.txt": "Invoice number: 123\nPayment receipt number: 32",
            "unknown.xyz": "No type match",
            "copy.dat": "A sample duplicate",
            "renamed.dat": "A sample duplicate",
            "different.dat": "B sample duplicate"
        ]
        for (name, text) in examples { try Data(text.utf8).write(to: fixture.appendingPathComponent(name)) }
        let review = window()
        try review.prepareSelection(fixture)
        review.scopeConfirmed = true
        review.scanFolder()
        try await settle(review)
        try check(review.categories.contains("Documents") && review.categories.contains("Presentations"), "Missing suggested destinations")
        review.approveCategories(["Documents", "Presentations", "Invoices", "Receipts", "Cedar Grove"])
        try await settle(review)
        for (name, wanted) in [("Project brief.docx", "Documents"), ("Quarterly update.pptx", "Presentations"), ("Scan 0042.txt", "Invoices"), ("Export 993.txt", "Cedar Grove"), ("Export 994.txt", "Documents")] {
            try check(try row(name, in: review).category == wanted, "Unnecessary manual review for " + name)
        }
        try check(try row("Mixed.txt", in: review).category == "Documents", "Ambiguous content assigned a specific destination")
        try check(try row("unknown.xyz", in: review).needsDecision, "An unknown type got an unsupported suggestion")
        try check(review.duplicateGroups.map { $0.map(\.filename) } == [["copy.dat", "renamed.dat"]], "Initial review did not surface exact duplicates automatically")
        try check(review.rows.allSatisfy { !$0.trash } && Set(try fm.contentsOfDirectory(atPath: fixture.path)) == Set(examples.keys), "Review changed files or staged a copy without approval")
        review.openAttention()
        try Data("New workbook".utf8).write(to: fixture.appendingPathComponent("report.xlsx"))
        review.refreshReview()
        try await settle(review)
        review.reviewCategories()
        try check(review.categories.contains("Spreadsheets") && !review.checkedDestinations.contains("Spreadsheets"), "An upgrade must offer new destinations for explicit approval")
        // A lone re-download must be checked against its filed original without searching project folders.
        let incoming = work.appendingPathComponent("Repeated downloads")
        try fm.createDirectory(at: incoming, withIntermediateDirectories: true)
        let bytes = Data("Distinct document payload.".utf8)
        try bytes.write(to: incoming.appendingPathComponent("invoice-101.txt"))
        let archive = window()
        try archive.prepareSelection(incoming)
        archive.scopeConfirmed = true
        archive.scanFolder()
        try await settle(archive)
        archive.approveCategories(["Invoices"])
        try await settle(archive)
        archive.commit()
        try await settle(archive)
        let originalPath = incoming.appendingPathComponent("Invoices/invoice-101.txt")
        let downloadPath = incoming.appendingPathComponent("new-download.data")
        try bytes.write(to: downloadPath)
        let protectedDir = incoming.appendingPathComponent("Existing project")
        try fm.createDirectory(at: protectedDir, withIntermediateDirectories: false)
        try bytes.write(to: protectedDir.appendingPathComponent("another.data"))
        archive.refreshReview()
        try await settle(archive)
        try check(archive.rows.count == 1 && archive.copyReport.filed.count == 1, "A single re-download did not find its earlier filed original")
        try check(archive.copyReport.filed.first?.original.relativePath == "Invoices/invoice-101.txt" &&
                  archive.copyReport.filed.first?.downloads.first?.filename == "new-download.data" &&
                  archive.copyReport.exact.isEmpty && !archive.rows[0].trash, "Cross-folder comparison exposed an unverified Trash choice")
        try Data(repeating: 65, count: bytes.count).write(to: downloadPath)
        archive.refreshReview()
        try await settle(archive)
        try check(archive.copyReport.filed.isEmpty, "Equal-size different contents matched")
        try fm.moveItem(at: originalPath, to: protectedDir.appendingPathComponent("relocated.txt"))
        try bytes.write(to: originalPath)
        try bytes.write(to: downloadPath)
        archive.refreshReview()
        try await settle(archive)
        try check(archive.copyReport.filed.isEmpty && archive.rows.count == 1, "Replaced original or protected project entered the copy set")
        try await checkCatchAll(in: work, store: store, makeWindow: window)
        try await checkFilingInstructions(in: work, makeWindow: window)
        try await checkLearning(in: work, makeWindow: window)
        print("PASS: native Finder model onboarding, category approval, protected projects, per-file correction, duplicate comparison, Trash staging, physical filing, separate smart permission, receipts, history search, blocked restore and retry, manual placement protection, and relaunch.")
    }
    static func checkFilingInstructions(in base: URL, makeWindow: () -> FinderModel) async throws {
        let root = base.appendingPathComponent("Instruction test")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (file, body) in [("invoice-17.txt", "a boarding pass"), ("train-ticket.png", ""), ("both.txt", "boarding pass and payment received"), ("unpaid.bin", ""), ("receipt.txt", "other")] {
            try Data(body.utf8).write(to: root.appendingPathComponent(file))
        }
        let window = makeWindow()
        try window.prepareSelection(root)
        window.scopeConfirmed = true
        window.scanFolder()
        try await settle(window)
        let names = ["Personal", "Receipts", "Invoices"]
        let instructions = ["Personal": "Files mentioning boarding pass or train ticket.", "Receipts": "payment received, paid"]
        window.approveCategories(names, catchAll: "Other", instructions: instructions)
        try await settle(window)
        try check(try row("invoice-17.txt", in: window).category == "Personal" && row("invoice-17.txt", in: window).explanation.contains("local excerpt"), "Instruction did not override the ordinary invoice match")
        try check(try row("train-ticket.png", in: window).category == "Personal", "Filename instruction failed")
        try check(try row("both.txt", in: window).needsDecision && !row("both.txt", in: window).usesCatchAll, "Conflicting instructions should require a decision")
        try check(try row("unpaid.bin", in: window).usesCatchAll && row("receipt.txt", in: window).usesCatchAll, "Substring or stock rule bypassed the instructions")
        guard let folder = window.folder else { throw Failure("Missing fixture folder") }
        let reopened = makeWindow()
        reopened.openRecent(folder)
        try await settle(reopened)
        try check(reopened.approved.instructions == instructions, "Reopened folder lost the instructions")
        reopened.reviewCategories()
        reopened.approveCategories(names, catchAll: "Other", instructions: [:])
        try await settle(reopened)
        try check(try row("invoice-17.txt", in: reopened).category == "Invoices", "Clearing instructions did not restore the ordinary match")
        try check(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Personal").path), "Saving filing instructions moved originals")
        print("PASS: filing instructions override ordinary matches, explain evidence, hold conflicts, persist, and can be cleared before moving files.")
    }
    static func checkCatchAll(in base: URL, store: Store, makeWindow: () -> FinderModel) async throws {
        let fm = FileManager.default
        let root = base.appendingPathComponent("Catch-all test")
        try fm.createDirectory(at: root.appendingPathComponent("Project"), withIntermediateDirectories: true)
        for (name, text) in [("scan.txt", "Invoice number: 100"), ("unknown.bin", "unmatched"), ("stay.bin", "keep")] {
            try Data(text.utf8).write(to: root.appendingPathComponent(name))
        }
        let model = makeWindow()
        try model.prepareSelection(root)
        model.scopeConfirmed = true
        model.scanFolder()
        try await settle(model)
        model.approveCategories(["Invoices"], catchAll: "Project")
        try check(model.page == .categories && model.approved.catchAllID == nil, "A protected folder became the catch-all")
        model.approveCategories(["Invoices"], catchAll: "Odds and Ends")
        try await settle(model)
        let unmatched = try row("unknown.bin", in: model)
        let specific = try row("scan.txt", in: model)
        let kept = try row("stay.bin", in: model)
        try check(unmatched.usesCatchAll && unmatched.destination == "Odds and Ends" && !unmatched.needsDecision, "No catch-all move in the draft")
        try check(specific.category == "Invoices" && !specific.usesCatchAll, "Catch-all took priority over document text")
        try check(!fm.fileExists(atPath: root.appendingPathComponent("Odds and Ends").path), "Catch-all folder created before approval")
        model.toggleTrash(unmatched.id)
        try check(try !row("unknown.bin", in: model).moves && row("unknown.bin", in: model).trash, "Trash and catch-all moves overlapped")
        model.undoDraft()
        try check(try row("unknown.bin", in: model).usesCatchAll, "Draft undo lost the catch-all")
        model.setCategory(nil, for: kept.id)
        try check(try !row("stay.bin", in: model).moves, "Keep here was overridden")
        var stale = unmatched
        stale.isStale = true
        try check(!stale.moves && stale.needsDecision, "Changed files entered the catch-all")
        model.commit()
        try await settle(model)
        let batch = try receipt(model, unmatched.id, .moved)
        _ = try receipt(model, specific.id, .moved)
        _ = try receipt(model, kept.id, .kept)
        try check(fm.fileExists(atPath: root.appendingPathComponent("Odds and Ends/unknown.bin").path) &&
                  fm.fileExists(atPath: root.appendingPathComponent("Invoices/scan.txt").path), "Approved Finder moves used the wrong destinations")
        guard let folder = model.folder else { throw Failure("Missing catch-all fixture folder") }
        let reopened = makeWindow()
        reopened.openRecent(folder)
        try await settle(reopened)
        try check(reopened.approved.catchAllName == "Odds and Ends" && reopened.approved.matchingNames == ["Invoices"], "Catch-all preference did not survive reopening")
        try check(try !row("stay.bin", in: reopened).moves, "Saved Keep here lost priority on reopening")
        reopened.undo(batch)
        try await settle(reopened)
        _ = try receipt(reopened, unmatched.id, .restored)
        try Data("new arrival".utf8).write(to: root.appendingPathComponent("new.bin"))
        reopened.refreshReview()
        try await settle(reopened)
        try check(try !row("unknown.bin", in: reopened).moves && row("new.bin", in: reopened).usesCatchAll,
                  "Restored originals or new arrivals used the wrong policy")
        reopened.reviewCategories()
        reopened.approveCategories(["Invoices", "Odds and Ends"])
        try await settle(reopened)
        try check(reopened.approved.catchAllName == nil && (try row("new.bin", in: reopened)).needsDecision, "Disabling the catch-all still routed unmatched files")
        reopened.reviewCategories()
        reopened.approveCategories([], catchAll: "Miscellaneous")
        try await settle(reopened)
        try check(reopened.approved.matchingNames.isEmpty && (try row("new.bin", in: reopened)).destination == "Miscellaneous", "Catch-all-only review needs another category")
        try check(try store.categories(folderID: folder.id).catchAllName == "Miscellaneous", "New role was not saved with its category revision")
        print("PASS: catch-all opt-in, specific matches, preview, Trash, Keep here, Finder moves, Undo, protected files, persistence and disable")
    }

}
