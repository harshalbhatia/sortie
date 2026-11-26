import Foundation
import Darwin

@main enum StoreTests {
    struct Failed: Error, CustomStringConvertible { let description: String }
    static func check(_ result: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !result() { throw Failed(description: message) }
    }
    static func rejects(_ message: String, _ work: () throws -> Void) throws {
        do { try work() } catch { return }
        throw Failed(description: message)
    }

    // These child processes use the same file as the parent but have independent SQLite connections.
    static func worker(mode: String, url: URL, id: String) throws {
        let store = try Store(url: url)
        let list = try store.categories(folderID: "f1")
        let ids = mode == "crash" ? ["interrupted-a", "interrupted-b"] : [mode]
        let edits = ids.map { LabelEdit(fileID: $0, version: "v1", name: $0, categoryID: list.items[0].id, pinned: false, expectedRevision: 0) }
        do {
            try store.save(batchID: id, folderID: "f1", categoryRevision: list.revision, edits: edits) { file in
                if file == "interrupted-b" { _exit(91) }
                return "v1"
            }
        } catch {
            if mode == "contended" { _exit(17) }
            throw error
        }
    }

    static func child(_ mode: String, url: URL, id: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = [mode, url.path, id]
        try process.run()
        return process
    }

    static func main() throws {
        let args = CommandLine.arguments
        if args.count == 4 { try worker(mode: args[1], url: URL(fileURLWithPath: args[2]), id: args[3]); return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("test.sqlite")
        let store = try Store(url: url)
        let folder = FolderRecord(id: "f1", path: "/fixture/one", bookmark: Data([1, 2, 3]))
        let other = FolderRecord(id: "f2", path: "/fixture/two", bookmark: Data([4]))
        try store.approveScope(folder)
        try store.approveScope(other)
        let receipts = StoreCategory(name: "Receipts"), bills = StoreCategory(name: "Bills")
        let list = try store.approve(folderID: folder.id, categories: [receipts, bills], expectedRevision: 0)
        try check(try Store(url: url).folders() == [folder, other], "Grants did not survive reopen")
        try check(try store.categories(folderID: other.id).items.isEmpty, "A folder saw another folder's categories")
        try rejects("Older approval changed the categories") { try store.approve(folderID: folder.id, categories: [bills], expectedRevision: 0) }
        try rejects("Duplicate names were approved") { try store.approve(folderID: folder.id, categories: [bills, StoreCategory(name: "bILLS")], expectedRevision: 1) }
        func edit(_ file: String, _ category: String?, pin: Bool = false, revision: Int = 0) -> LabelEdit {
            LabelEdit(fileID: file, version: "v1", name: "\(file).pdf", categoryID: category, pinned: pin, expectedRevision: revision)
        }
        func save(_ id: String, _ edits: [LabelEdit], current: (String) -> String? = { _ in "v1" }) throws -> Int {
            try store.save(batchID: id, folderID: folder.id, categoryRevision: list.revision, edits: edits, currentVersion: current)
        }
        let initial = [edit("a", receipts.id, pin: true), edit("b", bills.id)]
        try rejects("A stale file was saved") { _ = try save("first", initial) { $0 == "a" ? "v1" : "v2" } }
        try check(try store.assignments(folderID: folder.id).isEmpty, "A partial save was visible")
        try check(try store.history(folderID: folder.id).isEmpty, "Failed save left a history entry")
        try rejects("Invalid category was accepted") { _ = try save("first", [edit("a", "unknown")]) }
        try check(try save("first", initial) == 2, "Expected two assignments")
        try check(try save("first", initial.reversed()) { _ in nil } == 2, "Idempotent retry failed")
        try rejects("Same ID accepted another payload") { _ = try save("first", [edit("a", bills.id)]) }
        try check(try store.history(folderID: folder.id).count == 1, "Duplicate history after retry")
        try check(try store.assignments(folderID: other.id).isEmpty, "Labels leaked across folders")
        try check(try Store(url: url).assignments(folderID: folder.id)["a"]?.pinned == true, "Pin did not persist")
        try rejects("A stale draft was accepted") { _ = try save("second", [edit("a", bills.id)]) }
        try check(try save("second", [edit("a", bills.id, pin: true, revision: 1)]) == 1, "Second edit failed")
        try rejects("Undo ignored a later edit") { try store.undo(batchID: "first", folderID: folder.id) }
        try check(try store.assignments(folderID: folder.id)["b"]?.categoryID == bills.id, "Partial undo was visible")
        let firstHistory = try store.history(folderID: folder.id)
        try check(firstHistory.first?.changes.first?.before == "Receipts" && firstHistory.first?.changes.first?.after == "Bills", "Missing prior or new label")
        try check(try store.undo(batchID: "second", folderID: folder.id) == 1, "Could not undo second edit")
        try check(try store.undo(batchID: "first", folderID: folder.id) == 2, "Could not undo prior batch")
        try check(try store.undo(batchID: "first", folderID: folder.id) == 0, "Undo repeated an operation")
        try check(try store.assignments(folderID: folder.id)["a"]?.categoryID == nil, "Undo did not restore unassigned state")
        try rejects("Undo revived an old draft") { _ = try save("stale", [edit("a", receipts.id)]) }
        try check(try store.history(folderID: folder.id).allSatisfy(\.undone), "Missing undo status")
        try rejects("A retry after Undo reported a saved batch") { _ = try save("first", initial) }
        print("Passed folder isolation, persistence, idempotency, file and label revision checks, atomic saves, history and undo conflicts.")

        let stopped = try child("crash", url: url, id: "crashed-batch")
        stopped.waitUntilExit()
        try check(stopped.terminationStatus == 91, "The interruption fixture missed the open transaction")
        let recovered = try Store(url: url)
        let afterCrash = try recovered.assignments(folderID: folder.id)
        try check(afterCrash["interrupted-a"] == nil && afterCrash["interrupted-b"] == nil, "Interrupted transaction left a partial label")
        try check(try !recovered.history(folderID: folder.id).contains { $0.id == "crashed-batch" }, "Interrupted transaction left a receipt")
        let retries = try (0..<4).map { _ in try child("repeated", url: url, id: "concurrent-retries") }
        retries.forEach { $0.waitUntilExit() }
        try check(retries.allSatisfy { $0.terminationStatus == 0 }, "Concurrent retry failed")
        try check(try recovered.history(folderID: folder.id).filter { $0.id == "concurrent-retries" }.count == 1, "Concurrent retry duplicated history")
        let contenders = try (0..<4).map { try child("contended", url: url, id: "concurrent-\($0)") }
        contenders.forEach { $0.waitUntilExit() }
        try check(contenders.filter { $0.terminationStatus == 0 }.count == 1 && contenders.filter { $0.terminationStatus == 17 }.count == 3, "Concurrent writers lost a precondition")
        print("Passed crash recovery and concurrent saves across independent processes.")

        let rule = FolderRule(name: "Bills over 1 KB", categoryID: bills.id, nameContains: "BILL", fileExtension: "PDF", minimumBytes: 1_024, minimumAgeDays: 7)
        try store.saveRule(folderID: folder.id, rule: rule)
        let now = Date(), old = now.addingTimeInterval(-7 * 86_400)
        try check(rule.matches(name: "bill-01.pdf", byteCount: 1_024, modified: old, now: now), "Matching case was skipped")
        try check(!rule.matches(name: "bill.txt", byteCount: 1_024, modified: old, now: now), "Wrong extension matched")
        try check(!rule.matches(name: "bill.pdf", byteCount: 256, modified: old, now: now), "Undersized file matched")
        try check(!rule.matches(name: "bill.pdf", byteCount: 1_024, modified: now, now: now), "New file matched")
        try check(!rule.matches(name: "photo.pdf", byteCount: 1_024, modified: old, now: now), "Unrelated file matched")
        let reopened = try Store(url: url)
        try check(try reopened.rules(folderID: folder.id) == [rule], "Saved rule changed after reopen")
        try check(try reopened.rules(folderID: other.id).isEmpty, "Rule leaked across folders")
        try store.setSchedule(folderID: folder.id, ruleID: rule.id, minutes: 10, expectedRule: rule)
        let active = try reopened.rules(folderID: folder.id)
        guard let last = active[0].lastRun else { throw Failed(description: "Missing first due date") }
        let run = StoreScheduleCheck(folder: folder, rules: active, dueRuleIDs: [rule.id], checkedAt: last.addingTimeInterval(600), readyCount: 3)
        let scheduledEdits = [edit("bill-01", bills.id)]
        func runSchedule(_ id: String, _ edits: [LabelEdit], check: StoreScheduleCheck) throws -> Int {
            try reopened.save(batchID: id, folderID: folder.id, categoryRevision: list.revision, edits: edits, source: "Schedule", schedule: check) { _ in "v1" }
        }
        try check(try runSchedule("run1", scheduledEdits, check: run) == 1, "Scheduled save failed")
        try check(try store.rules(folderID: folder.id)[0].lastRun == run.checkedAt, "Scheduled save lost run time")
        try check(try store.folders()[0].settings.readyCount == 3, "Scheduled save lost ready count")
        try rejects("Reused schedule approval") { _ = try runSchedule("run2", scheduledEdits, check: run) }
        let ready = try store.folders()[0], scheduled = try store.rules(folderID: folder.id)
        let later = StoreScheduleCheck(folder: ready, rules: scheduled, dueRuleIDs: [rule.id], checkedAt: run.checkedAt.addingTimeInterval(600), readyCount: 3)
        try rejects("Scheduled rule overwrote an assigned file") { _ = try runSchedule("run2", [edit("bill-01", bills.id, revision: 1)], check: later) }
        try check(try runSchedule("run2", [], check: later) == 0, "Empty pass should have no effect on labels")
        try check(try store.history(folderID: folder.id).filter { $0.source == "Schedule" }.count == 1, "Unchanged run produced history")
        try store.saveRule(folderID: folder.id, rule: rule)
        try check(try store.rules(folderID: folder.id)[0].scheduleMinutes == nil, "Changing a rule retained its schedule")
        try rejects("An old approval enabled a changed rule") { try store.setSchedule(folderID: folder.id, ruleID: rule.id, minutes: 30, expectedRule: active[0]) }
        try store.setSchedule(folderID: folder.id, ruleID: rule.id, minutes: 1, expectedRule: rule)
        let preRevoke = StoreScheduleCheck(folder: try store.folders()[0], rules: try store.rules(folderID: folder.id), dueRuleIDs: [rule.id], checkedAt: Date().addingTimeInterval(600), readyCount: 0)
        let scanning = try store.approveScope(preRevoke.folder)
        try reopened.setPaused(folderID: folder.id, paused: true)
        let scanTime = (scanning.settings.lastCheck ?? Date()).addingTimeInterval(1)
        let completed = try store.recordScan(scope: scanning, at: scanTime, readyCount: 23)
        try check(completed.settings.paused && completed.settings.readyCount == 23, "Scan completion overwrote a concurrent pause")
        let changed = try reopened.updateSettings(folderID: folder.id, excerptsAllowed: false)
        try check(changed.settings.paused && changed.settings.readyCount == 23, "Saving an unrelated preference lost concurrent changes")
        try store.updateSettings(folderID: folder.id, graceDays: 5)
        try check(try store.rules(folderID: folder.id)[0].scheduleMinutes == 1, "Narrower eligibility lost an existing schedule")
        let expanded = try store.updateSettings(folderID: folder.id, graceDays: 0)
        try check(expanded.settings.paused && !expanded.settings.excerptsAllowed && expanded.settings.readyCount == 0, "New scope lost unrelated settings or retained stale counts")
        try check(try store.rules(folderID: folder.id)[0].scheduleMinutes == nil, "Broadening the grace period retained an existing schedule")
        try rejects("A scan using an earlier grace period published stale counts") { try store.recordScan(scope: scanning, at: Date(), readyCount: 23) }
        try store.setPaused(folderID: folder.id, paused: false)
        try store.setSchedule(folderID: folder.id, ruleID: rule.id, minutes: 1, expectedRule: rule)
        try rejects("A stale schedule sheet approved broader eligibility") {
            try store.setSchedule(folderID: folder.id, ruleID: rule.id, minutes: 1, expectedGraceDays: 3)
        }
        let activeScan = try store.approveScope(preRevoke.folder)
        try store.revoke(folderID: folder.id)
        try rejects("An in-flight scan restored a revoked grant") { try store.recordScan(scope: activeScan, at: Date(), readyCount: 23) }
        try rejects("An old scope screen restored a revoked grant") { try store.approveScope(activeScan) }
        try rejects("Folder revocation did not invalidate a pending run") { _ = try runSchedule("after-revoke", [edit("bill-02", bills.id)], check: preRevoke) }
        try check(try store.rules(folderID: folder.id)[0].scheduleMinutes == nil, "Revoking a folder retained its schedule")
        try check(try store.folders()[0].bookmark == nil, "Revoking a folder retained its bookmark")
        let restored = try store.approveScope(folder, newGrant: true)
        try check(restored.settings.paused && !restored.settings.excerptsAllowed && restored.settings.graceDays == 0, "A new picker grant changed existing settings")
        try store.recordHandoff(folderID: folder.id, keeper: "copy A", candidate: "copy B")
        let handoff = try store.history(folderID: folder.id)[0]
        try check(!handoff.canUndo && handoff.source == "Finder handoff", "Finder handoff must remain outside Undo")
        try rejects("Handoff accepted undo") { try store.undo(batchID: handoff.id, folderID: folder.id) }
        print("Passed rule predicates, schedule approval and deadlines, repeat runs, revocation and Finder handoff history.")
    }
}
