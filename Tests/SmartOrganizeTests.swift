import Foundation

@main struct SmartOrganizeTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }
    static func check(_ truth: @autoclosure () throws -> Bool, _ why: String) throws {
        if try !truth() { throw Failure(why) }
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        let work = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("sortie-smart-" + UUID().uuidString)
        let root = work.appendingPathComponent("Downloads")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let db = work.appendingPathComponent("simple.sqlite")
        let disk = work.appendingPathComponent("policy")
        let store = try Store(url: db)
        let executor = FinderExecutor(directory: work.appendingPathComponent("journal"))
        let controller = SmartOrganizeController(directory: disk, openStore: { try Store(url: db) }, executor: executor)
        let id = try LocalFolder.folderID(root)
        let grant = try root.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        let folder = try store.approveScope(FolderRecord(id: id, path: root.path, bookmark: grant), newGrant: true)
        _ = try store.approve(folderID: id, categories: [StoreCategory(name: "Receipts"), StoreCategory(name: "Rail", filingInstruction: "rail pass")], expectedRevision: 0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        let start = calendar.startOfDay(for: Date())
        func day(_ offset: Int, _ hour: Int = 19) -> Date {
            calendar.date(byAdding: .hour, value: hour, to: calendar.date(byAdding: .day, value: offset, to: start)!)!
        }
        func write(_ name: String, _ body: String = "sample") throws {
            try Data(body.utf8).write(to: root.appendingPathComponent(name))
        }
        func exists(_ path: String) -> Bool { fm.fileExists(atPath: root.appendingPathComponent(path).path) }
        func state() throws -> SmartFolderState {
            guard let policy = controller.state(folderID: id) else { throw Failure("missing policy") }
            return policy
        }
        let timing = SmartTiming()
        let weekly = SmartTiming(weekly: true, weekday: 5, hour: 14, minute: 15)
        let next = calendar.dateComponents([.weekday, .hour, .minute], from: weekly.next(after: start))
        try check(next.weekday == 5 && next.hour == 14 && next.minute == 15, "chosen weekly time ignored")
        try check(!controller.hasPolicy(folderID: id), "legacy folder got permission")
        do { try await controller.enable(folder: folder, timing: timing, model: false, notify: false, now: day(0,8)); throw Failure("enabled without a manual move") }
        catch is Problem {}
        try write("old receipt.txt")
        try write("manual receipt.txt")
        let manual = try LocalFolder.withFolder(root) { try $0.inspect("manual receipt.txt") }
        let receipt = try executor.execute(root: root, folderID: id, items: [FinderPlanItem(file: manual, action: .move(category: "Receipts"))])
        try check(receipt.rows.first?.status == .moved, "manual setup move failed: " + (receipt.rows.first?.message ?? "missing receipt"))
        try write("Cedar retainer 01.sortiefixture")
        let seed = try LocalFolder.withFolder(root) { try $0.inspect("Cedar retainer 01.sortiefixture") }
        let target = try store.categories(folderID: id).items[0]
        _ = try executor.execute(root: root, folderID: id, items: [FinderPlanItem(file: seed, action: .move(category: target.name),
                                  feedback: FinderFilingFeedback(categoryID: target.id, origin: .manual))])
        try await controller.enable(folder: folder, timing: timing, model: false, notify: false, now: day(0,8))
        try write("new receipt.txt")
        try write("Cedar retainer 02.sortiefixture")
        try write("rail-pass-receipt.txt")
        try write("opaque-note.txt", "rail pass")
        try write("travel ticket.pdf")
        try write("scan-42.txt")
        try write("rename receipt.txt")
        await controller.poll(id, now: day(0,10))
        try fm.moveItem(at: root.appendingPathComponent("rename receipt.txt"), to: root.appendingPathComponent("renamed receipt.txt"))
        await controller.poll(id, now: day(2))
        try check(exists("new receipt.txt") && exists("old receipt.txt"), "grace or baseline broken")
        try check(try !state().protected.isEmpty, "owner rename not protected")
        controller.isReviewing = { $0 == id }
        await controller.poll(id, now: day(3))
        try check(exists("new receipt.txt"), "schedule moved an item under manual review")
        controller.isReviewing = { _ in false }
        await controller.poll(id, now: day(3))
        try check(exists("Receipts/new receipt.txt") && exists("old receipt.txt") && exists("renamed receipt.txt"), "scheduled move, baseline, or manual protection failed")
        try check(exists("Cedar retainer 02.sortiefixture"), "Existing schedule used history without permission")
        try check(exists("Rail/rail-pass-receipt.txt") && exists("opaque-note.txt"), "Scheduled instructions must take priority and respect name-only permission")
        try check(exists("travel ticket.pdf") && !exists("Travel"), "created unapproved destination")
        try check(try state().proposals.map(\.name) == ["Travel"], "missing category proposal")
        try check(try state().issues.values.contains { $0.contains("scan-42") }, "missing ambiguous file")
        try controller.approveProposal(folderID: id, name: "Travel")
        try check(!exists("Travel"), "approval moved files before scheduled check")
        await controller.poll(id, now: day(4))
        try check(exists("Travel/travel ticket.pdf"), "approved proposal did not file")
        try await controller.edit(folderID: id, timing: timing, model: false, notify: false, now: day(4), useFilingHistory: true)
        try fm.moveItem(at: root.appendingPathComponent("Receipts/new receipt.txt"), to: root.appendingPathComponent("new receipt.txt"))
        await controller.poll(id, now: day(5))
        try check(exists("Receipts/Cedar retainer 02.sortiefixture"), "Opted-in schedule ignored a manual example")
        try check(try state().protected.values.contains { $0.contains("new receipt.txt") }, "manually returned file not protected")
        try controller.pause(id)
        try write("paused receipt.txt")
        await controller.poll(id, now: day(6))
        await controller.poll(id, now: day(10))
        let backlog = try await controller.prepareBacklog(folderID: id, now: day(10))
        try check(backlog.moves.map(\.file.filename) == ["paused receipt.txt"] && exists("paused receipt.txt"), "pause or preview changed files")
        try controller.resume(backlog, apply: false, now: day(10))
        await controller.poll(id, now: day(13))
        try check(exists("paused receipt.txt"), "ignored explicit keep backlog")
        try controller.pause(id)
        try write("approved receipt.txt")
        await controller.poll(id, now: day(14))
        let approved = try await controller.prepareBacklog(folderID: id, now: day(18))
        try check(approved.moves.map(\.file.filename) == ["approved receipt.txt"], "wrong backlog")
        try controller.resume(approved, apply: true, now: day(18))
        try check(exists("Receipts/approved receipt.txt"), "approved backlog failed")
        try check(try executor.history(folderID: id).contains { $0.scheduled && $0.rows.contains { $0.status == .moved } }, "missing scheduled receipt")

        try write("changed receipt.txt")
        await controller.poll(id, now: day(19))
        try fm.moveItem(at: root.appendingPathComponent("changed receipt.txt"), to: work.appendingPathComponent("old"))
        try write("changed receipt.txt", "replacement")
        await controller.poll(id, now: day(22))
        try check(try state().paused && exists("changed receipt.txt"), "source replacement should pause")
        let change = try await controller.prepareBacklog(folderID: id, now: day(22))
        try controller.resume(change, apply: false, now: day(22))
        try store.revoke(folderID: id)
        await controller.poll(id, now: day(23))
        try check(try state().paused && state().accessProblem != nil && state().lastCheck != nil, "lost grant did not pause and preserve last check")
        try check(try state().digests.contains { $0.filed == 1 }, "missing daily receipt")
        // Reopen a snapshot of the private policy store as a new process would.
        let saved = work.appendingPathComponent("reopened")
        try fm.copyItem(at: disk, to: saved)
        let reopened = SmartOrganizeController(directory: saved, openStore: { try Store(url: db) }, executor: executor)
        try check(try reopened.state(folderID: id) == state(), "relaunch changed standing permission or lost held items")
        let duplicateProcess = SmartOrganizeController(directory: disk)
        try check(duplicateProcess.unavailable != nil && !duplicateProcess.hasPolicy(folderID: id), "concurrent copy acquired standing permission")
        try controller.remove(id)
        try check(!controller.hasPolicy(folderID: id), "policy did not turn off")
        _ = try store.approveScope(folder, newGrant: true)
        let regranted = try store.setPaused(folderID: id, paused: false)
        let destinations = try store.categories(folderID: id)
        try await controller.enable(folder: regranted, timing: timing, model: false, notify: false, now: day(24,8), expectedCategories: destinations.matchingCategories)
        var edited = destinations.items
        guard let rail = edited.firstIndex(where: { $0.name == "Rail" }) else { throw Failure("missing guided destination") }
        edited[rail].filingInstruction = "station ticket"
        _ = try store.approve(folderID: id, categories: edited, expectedRevision: destinations.revision)
        try write("station ticket.txt")
        await controller.poll(id, now: day(25))
        try check(try state().paused && state().accessProblem?.contains("destination") == true && exists("station ticket.txt"), "Edited instructions ran under the previous schedule approval")
        // Interpose an unrelated file after a backlog preview, just before approval.
        let second = work.appendingPathComponent("Scheduled collision")
        let project = second.appendingPathComponent("Existing project")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let inside = project.appendingPathComponent("project receipt.txt")
        try Data("project".utf8).write(to: inside)
        let secondID = try LocalFolder.folderID(second)
        let bookmark = try second.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        let scope = try store.approveScope(FolderRecord(id: secondID, path: second.path, bookmark: bookmark), newGrant: true)
        _ = try store.approve(folderID: secondID, categories: [StoreCategory(name: "Receipts")], expectedRevision: 0)
        let firstName = "setup receipt.txt"
        try Data("manual".utf8).write(to: second.appendingPathComponent(firstName))
        let firstFile = try LocalFolder.withFolder(second) { try $0.inspect(firstName) }
        _ = try executor.execute(root: second, folderID: secondID, items: [FinderPlanItem(file: firstFile, action: .move(category: "Receipts"))])
        try await controller.enable(folder: scope, timing: timing, model: false, notify: false, now: day(0,8))
        let waiting = second.appendingPathComponent("new receipt.txt")
        let occupied = second.appendingPathComponent("Receipts/new receipt.txt")
        try Data("arrival".utf8).write(to: waiting)
        try controller.pause(secondID)
        await controller.poll(secondID, now: day(1))
        let reviewed = try await controller.prepareBacklog(folderID: secondID, now: day(5))
        try check(reviewed.moves.map(\.file.filename) == ["new receipt.txt"], "An item inside a project entered the backlog")
        try Data("occupant".utf8).write(to: occupied)
        try controller.resume(reviewed, apply: true, now: day(5))
        try check(try Data(contentsOf: waiting) == Data("arrival".utf8), "The scheduled collision removed the source")
        try check(try Data(contentsOf: occupied) == Data("occupant".utf8), "The scheduled collision overwrote the destination")
        try check(try Data(contentsOf: inside) == Data("project".utf8), "Scheduled filing modified a project child")
        try check(controller.state(folderID: secondID)?.paused == true, "A blocked scheduled move must pause the policy")
        print("PASS: scheduled backlog collision after preview preserves the source, occupant and existing project, and pauses the folder.")
        print("PASS: separate standing consent, manual Finder receipt, three-day grace, daily/weekly cadence, baseline, name/type matches, category proposal, held files, pause and both resume choices, scheduled receipts, manual protection, source replacement, revoked access.")
    }
}
