import Darwin
import Foundation

@main
struct FinderExecutorTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
    static func require(_ ok: @autoclosure () throws -> Bool, _ why: String) throws { if try !ok() { throw Failure(why) } }
    static func main() throws {
        let fm = FileManager.default
        let scratch =
            CommandLine.arguments.contains("--container-fixture")
            ? try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            : URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        let work = scratch.appendingPathComponent("sortie-executor-" + UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let root = work.appendingPathComponent("Downloads")
        let journal = work.appendingPathComponent("journal")
        let bin = work.appendingPathComponent("fixture-trash")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let executor = FinderExecutor(directory: journal)
        let folder = try LocalFolder.folderID(root)
        func write(_ name: String, _ body: String = "test") throws -> URL {
            let url = root.appendingPathComponent(name)
            try Data(body.utf8).write(to: url)
            return url
        }
        func scan(_ name: String) throws -> ScannedFile { try LocalFolder.withFolder(root) { try $0.inspect(name) } }
        func run(_ items: [FinderPlanItem], id: UUID = UUID()) throws -> FinderReceipt {
            try executor.execute(root: root, folderID: folder, items: items, batchID: id)
        }
        executor.testTrash = { url in
            let to = bin.appendingPathComponent(url.lastPathComponent)
            try fm.moveItem(at: url, to: to)
            return to
        }

        let pdf = try write("Invoice.pdf")
        let first = try scan("Invoice.pdf")
        let batch = UUID()
        let move = FinderPlanItem(file: first, action: .move(category: "Receipts"))
        let receipt = try run([move], id: batch)
        try require(receipt.rows[0].status == .moved, "expected move, got " + receipt.rows[0].message)
        let target = root.appendingPathComponent("Receipts/Invoice.pdf")
        try require(fm.fileExists(atPath: target.path) && !fm.fileExists(atPath: pdf.path), "wrong move paths")
        try require(try run([move], id: batch).rows[0].status == .moved, "failed idempotent replay")
        _ = try write("Invoice.pdf", "obstruction")
        try require(
            try executor.undo(root: root, batchID: batch).rows[0].status == .blocked, "overwrote an occupied original")
        try require(try String(contentsOf: pdf, encoding: .utf8) == "obstruction", "lost obstruction")
        try fm.moveItem(at: pdf, to: root.appendingPathComponent("Moved obstruction.pdf"))
        try require(try executor.undo(root: root, batchID: batch).rows[0].status == .restored, "restore failed")
        try require(try Data(contentsOf: pdf) == Data("test".utf8), "lost original bytes")

        try fm.createDirectory(at: root.appendingPathComponent("Existing Project"), withIntermediateDirectories: false)
        let p = try scan("Invoice.pdf")
        for category in ["Existing Project", "..", "Trips/Other", "demo.app", ".hidden", "Dropbox"] {
            try require(
                try run([FinderPlanItem(file: p, action: .move(category: category))]).rows[0].status == .skipped,
                "unsafe destination: " + category)
        }
        let occupied = target
        try Data("keep".utf8).write(to: occupied)
        try require(
            try run([FinderPlanItem(file: p, action: .move(category: "Receipts"))]).rows[0].status == .skipped,
            "overwrote existing destination")
        try require(try String(contentsOf: occupied, encoding: .utf8) == "keep", "lost existing destination")
        let old = try scan("Invoice.pdf")
        _ = try write("Invoice.pdf", "new payload")
        try require(
            try run([FinderPlanItem(file: old, action: .trash)]).rows[0].status == .skipped, "stale source was trashed")

        let current = try scan("Invoice.pdf")
        let trash = try run([FinderPlanItem(file: current, action: .trash)])
        try require(trash.rows[0].status == .trashed, "trash failed: " + trash.rows[0].message)
        try require(
            !fm.fileExists(atPath: pdf.path) && fm.fileExists(atPath: bin.appendingPathComponent("Invoice.pdf").path),
            "wrong Trash path")
        try require(try executor.undo(root: root, batchID: trash.id).rows[0].status == .restored, "Trash Undo failed")

        _ = try write("DupeA.pdf", "identical")
        _ = try write("DupeB.pdf", "identical")
        let a = try scan("DupeA.pdf")
        let b = try scan("DupeB.pdf")
        let both = try run([
            FinderPlanItem(file: a, action: .trash), FinderPlanItem(file: b, action: .trash, duplicateKeeper: a),
        ])
        try require(both.rows.allSatisfy { $0.status == .skipped }, "both duplicates disposed")
        let dupe = try run([
            FinderPlanItem(file: a, action: .move(category: "Duplicates")),
            FinderPlanItem(file: b, action: .trash, duplicateKeeper: a),
        ])
        try require(
            dupe.rows.map(\.status) == [.moved, .trashed],
            "duplicate comparison: " + dupe.rows.map(\.message).joined(separator: ", "))

        _ = try write("Raced.pdf")
        let raced = try scan("Raced.pdf")
        executor.beforeOperation = { _ in
            try fm.moveItem(at: root.appendingPathComponent("Raced.pdf"), to: root.appendingPathComponent("Original.pdf"))
            _ = try write("Raced.pdf", "replacement")
        }
        let switched = try run([FinderPlanItem(file: raced, action: .move(category: "Inbox"))])
        try require(
            switched.rows[0].status == .skipped
                && !fm.fileExists(atPath: root.appendingPathComponent("Inbox/Raced.pdf").path), "moved a substituted source")
        let replacement = try scan("Raced.pdf")
        let outside = work.appendingPathComponent("outside")
        executor.beforeOperation = { _ in
            try fm.moveItem(at: root.appendingPathComponent("Inbox"), to: outside)
            try fm.createSymbolicLink(at: root.appendingPathComponent("Inbox"), withDestinationURL: outside)
        }
        let escaped = try run([FinderPlanItem(file: replacement, action: .move(category: "Inbox"))])
        try require(
            escaped.rows[0].status == .skipped && !fm.fileExists(atPath: outside.appendingPathComponent("Raced.pdf").path),
            "escaped selected root")
        executor.beforeOperation = nil

        _ = try write("Work.txt", "reviewed bytes")
        let workItem = try scan("Work.txt")
        let next = try write("Next.txt", "leave me here")
        let nextItem = try scan("Next.txt")
        executor.afterFinalCheck = { _ in
            try fm.moveItem(
                at: root.appendingPathComponent("Work.txt"), to: root.appendingPathComponent("User moved original.txt"))
            _ = try write("Work.txt", "another process wrote this")
        }
        let lateSwitch = try run([
            FinderPlanItem(file: workItem, action: .move(category: "Late")),
            FinderPlanItem(file: nextItem, action: .move(category: "Late")),
        ])
        try require(
            lateSwitch.rows[0].status == .skipped && lateSwitch.rows[0].message.contains("returned"),
            "late source was left in an unapproved destination")
        try require(
            try String(contentsOf: root.appendingPathComponent("Work.txt"), encoding: .utf8) == "another process wrote this",
            "lost replacement after source race")
        try require(
            try String(contentsOf: root.appendingPathComponent("User moved original.txt"), encoding: .utf8)
                == "reviewed bytes", "changed user-moved original")
        try require(
            !fm.fileExists(atPath: root.appendingPathComponent("Late/Work.txt").path) && fm.fileExists(atPath: next.path),
            "continued filing after a source race")
        let outsideLate = work.appendingPathComponent("outside-late")
        executor.afterFinalCheck = { _ in
            try fm.moveItem(at: root.appendingPathComponent("Late"), to: outsideLate)
            try fm.createSymbolicLink(at: root.appendingPathComponent("Late"), withDestinationURL: outsideLate)
        }
        let lateEscape = try run([FinderPlanItem(file: nextItem, action: .move(category: "Late"))])
        try require(
            lateEscape.rows[0].status == .skipped
                && !fm.fileExists(atPath: outsideLate.appendingPathComponent("Next.txt").path)
                && fm.fileExists(atPath: next.path), "late destination escaped selected root")
        executor.afterFinalCheck = { _ in
            try fm.moveItem(at: next, to: root.appendingPathComponent("Next user move.txt"))
            _ = try write("Next.txt", "keep out of Trash")
        }
        let lateTrash = try run([FinderPlanItem(file: nextItem, action: .trash)])
        try require(
            lateTrash.rows[0].status == .skipped && !fm.fileExists(atPath: bin.appendingPathComponent("Next.txt").path),
            "late source substitution sent an unrelated item to Trash")
        try require(
            try String(contentsOf: next, encoding: .utf8) == "keep out of Trash",
            "did not restore source after late Trash race")
        executor.afterFinalCheck = nil

        let fault = UUID()
        executor.afterOperationBeforeCommit = { throw Failure("simulated process interruption") }
        do {
            _ = try run([FinderPlanItem(file: replacement, action: .move(category: "Recovered"))], id: fault)
            throw Failure("fault hook did not run")
        } catch let e as Failure { try require(e.description == "simulated process interruption", "unexpected fault") }
        executor.afterOperationBeforeCommit = nil
        let reopened = FinderExecutor(directory: journal)
        let recovered = try reopened.reconcile(root: root, folderID: folder)
        try require(
            recovered.first(where: { $0.id == fault })?.rows[0].status == .moved, "completed rename was not reconciled")

        // Use the same set-based entry point as the restore sheet. The other two
        // rows must stay filed when only one row is selected.
        let book = try write("Book.pdf", "original book")
        _ = try write("Call.wav", "recording")
        _ = try write("Spare.txt", "duplicate draft")
        let bookFile = try scan("Book.pdf"), callFile = try scan("Call.wav"), spareFile = try scan("Spare.txt")
        let mixed = try run([FinderPlanItem(file: bookFile, action: .move(category: "Library")),
                             FinderPlanItem(file: callFile, action: .move(category: "Audio")),
                             FinderPlanItem(file: spareFile, action: .trash)])
        let selected = try executor.restoreFiles(root: root, batchID: mixed.id, fileIDs: [callFile.id])
        try require(selected.rows.map(\.status) == [.moved, .restored, .trashed], "restore changed an unchecked row")
        let untouched = try executor.restoreFiles(root: root, batchID: mixed.id, fileIDs: [])
        try require(untouched.rows.map(\.status) == selected.rows.map(\.status), "empty selection restored files")
        _ = try write("Book.pdf", "obstruction")
        let blocked = try executor.restoreFiles(root: root, batchID: mixed.id, fileIDs: [bookFile.id])
        try require(blocked.rows[0].canRestoreAs && blocked.rows[0].blockedRestorePath == book,
                    "original-path collision was not identified")
        let alternate = try executor.previewRestoreAs(root: root, batchID: mixed.id, rowID: bookFile.id)
        try require(alternate.lastPathComponent == "Book 2.pdf" && !fm.fileExists(atPath: alternate.path),
                    "preview was not side-effect free")
        _ = try write("Book 2.pdf", "second obstruction")
        let racedAlternate = try executor.restoreFiles(root: root, batchID: mixed.id, fileIDs: [bookFile.id], approvedAlternate: alternate)
        try require(racedAlternate.rows[0].canRestoreAs && racedAlternate.rows[0].blockedRestorePath == alternate,
                    "stale preview silently chose a different name")
        let third = try executor.previewRestoreAs(root: root, batchID: mixed.id, rowID: bookFile.id)
        try require(third.lastPathComponent == "Book 3.pdf" && !fm.fileExists(atPath: third.path), "retry preview")
        do {
            _ = try executor.restoreFiles(root: root, batchID: mixed.id, fileIDs: [bookFile.id],
                                          approvedAlternate: work.appendingPathComponent(third.lastPathComponent))
            throw Failure("alternate could escape the root")
        } catch is Problem {}
        executor.afterOperationBeforeCommit = { throw Failure("alternate restore interrupted") }
        do {
            _ = try executor.restoreFiles(root: root, batchID: mixed.id, fileIDs: [bookFile.id], approvedAlternate: third)
            throw Failure("missing alternate interruption hook")
        } catch let error as Failure { try require(error.description == "alternate restore interrupted", "unexpected injected failure") }
        executor.afterOperationBeforeCommit = nil
        let recoveredRestore = try reopened.reconcile(root: root, folderID: folder).first { $0.id == mixed.id }!
        let restored = recoveredRestore.rows[0]
        try require(restored.status == .restored && restored.source == book && restored.restoredLocation == third &&
                    restored.destination?.lastPathComponent == "Book.pdf" && !restored.canRestore, "restore intent lost on restart")
        try require(try scan("Book 3.pdf").id == bookFile.id, "restored a different file")
        let replay = try reopened.restoreFiles(root: root, batchID: mixed.id, fileIDs: [bookFile.id], approvedAlternate: third)
        try require(replay.rows[0].restoredURL == third, "repeat confirmation lost its recorded result")
        try require(try String(contentsOf: book, encoding: .utf8) == "obstruction" && String(contentsOf: alternate, encoding: .utf8) == "second obstruction",
                    "overwrite during alternate recovery")
        _ = try write("Spare.txt", "trash obstruction")
        _ = try executor.restoreFiles(root: root, batchID: mixed.id, fileIDs: [spareFile.id])
        let trashName = try executor.previewRestoreAs(root: root, batchID: mixed.id, rowID: spareFile.id)
        let fromTrash = try executor.restoreFiles(root: root, batchID: mixed.id, fileIDs: [spareFile.id], approvedAlternate: trashName)
        try require(fromTrash.rows[2].restoredLocation == trashName && (try scan("Spare 2.txt")).id == spareFile.id,
                    "alternate restore from Trash chose the wrong file")
        _ = try write("Revised.txt", "original")
        let revisedFile = try scan("Revised.txt")
        let edited = try run([FinderPlanItem(file: revisedFile, action: .move(category: "Edits"))])
        _ = try write("Edits/Revised.txt", "changed after filing")
        _ = try write("Revised.txt", "obstruction")
        let changed = try executor.undo(root: root, batchID: edited.id)
        try require(changed.rows[0].status == .blocked && !changed.rows[0].canRestoreAs,
                    "changed source incorrectly offered Restore as")
        do {
            _ = try executor.previewRestoreAs(root: root, batchID: edited.id, rowID: revisedFile.id)
            throw Failure("offered alternate path for changed source")
        } catch is Problem {}
        print("PASS: selective restore, original/alternate collision, approval scope, crash recovery, and Trash restore under a new name.")

        if CommandLine.arguments.contains("--system-trash") {
            executor.testTrash = nil
            let name = "Sortie-fixture-" + UUID().uuidString + ".txt"
            _ = try write(name, "throwaway test file")
            let synthetic = try scan(name)
            let disposition = try run([FinderPlanItem(file: synthetic, action: .trash)])
            try require(
                disposition.rows[0].status == .trashed,
                "System Trash rejected the owned fixture: " + disposition.rows[0].message)
            let returned = try executor.undo(root: root, batchID: disposition.id)
            try require(
                returned.rows[0].status == .restored, "Could not restore the owned fixture: " + returned.rows[0].message)
            try require(try scan(name).id == synthetic.id, "System Trash changed the file identity on return.")
            print("PASS: macOS Finder Trash accepted and restored the disposable fixture.")
        }
        print(
            "PASS: move, no overwrite, safe Undo/retry, source substitution, parent replacement, protected projects, comparison/keeper protection, fixture Trash, interruption recovery, idempotent receipt."
        )
    }
}
