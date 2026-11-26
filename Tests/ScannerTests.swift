import Darwin
import Foundation
import AppKit
import CoreText

@main
struct ScannerTests {
    static func require(_ result: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try result() else { throw Problem("Scanner test failed: " + message) }
    }

    static func expectError(_ label: String, _ body: () throws -> Void) throws {
        do { try body() }
        catch { return }
        throw Problem("Expected an error: " + label)
    }

    static func main() async throws {
        let fm = FileManager.default
        let parent = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        let folder = parent.appendingPathComponent("files")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        if CommandLine.arguments.contains("--benchmark") {
            try await benchmark(folder)
            return
        }
        func path(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func add(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: path(name)) }
        let content = String(repeating: "0123456789", count: 30_000)
        try add("case1.txt", content)
        try add("case2.txt", content)
        try add("case3.txt", content)
        try add("near.txt", String(content.dropLast()) + "X")
        try add("mode.txt", content)
        guard chmod(path("mode.txt").path, 0o400) == 0 else { throw FolderSkip.unavailable }
        try add("tagged.txt", content)
        try add("unknown.txt", content)
        try add("forked.txt", content)
        try add("acl.txt", content)
        try add("alias", content)
        try add("provider.txt", content)
        func attribute(_ file: String, _ name: String, _ bytes: [UInt8]) throws {
            try require(setxattr(path(file).path, name, bytes, bytes.count, 0, 0) == 0, "write fixture attribute")
        }
        try attribute("tagged.txt", "com.apple.metadata:_kMDItemUserTags", Array("review".utf8))
        try attribute("unknown.txt", "org.fixture.private-metadata", [1, 2])
        try attribute("forked.txt", "com.apple.ResourceFork", [4, 5, 6])
        var aliasFinderInfo = [UInt8](repeating: 0, count: 32)
        aliasFinderInfo[8] = 0x80
        try attribute("alias", "com.apple.FinderInfo", aliasFinderInfo)
        try attribute("provider.txt", "com.apple.fileprovider.fixture", [])
        guard let acl = acl_from_text("!#acl 1\nuser:FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000:root:0:allow:read\n") else {
            throw Problem("Could not create the ACL fixture.")
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        try require(acl_set_file(path("acl.txt").path, ACL_TYPE_EXTENDED, acl) == 0, "set fixture ACL")

        try add("placeholder.icloud", "ineligible")
        try add(".hidden", "ineligible")
        try add("partial.crdownload", "ineligible")
        try add("outside-link-source", "ineligible")
        try fm.linkItem(at: path("outside-link-source"), to: parent.appendingPathComponent("outside-link"))
        try fm.createSymbolicLink(at: path("soft.txt"), withDestinationURL: path("case1.txt"))
        try require(mkfifo(path("pipe").path, 0o600) == 0, "create FIFO fixture")
        try fm.createDirectory(at: path("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: path("Demo.app"), withIntermediateDirectories: true)
        try add("sub/deep.txt", "out of scope")
        for index in 0..<125 { try add("note-\(index).md", "note \(index)") }

        let inventory = try LocalFolder.scan(folder)
        let names = Set(inventory.files.map(\.filename))
        try require(inventory.files.count == 134, "scan every eligible row, including more than 100")
        try require(names.contains("note-124.md") && !names.contains("deep.txt"), "top-level inventory")
        try require(inventory.skipped.values.reduce(0, +) == 10, "exclusions counted by reason")
        try require(inventory.skipped[FolderSkip.link.rawValue] == 3, "hard links, symbolic links and aliases")
        try require(inventory.skipped[FolderSkip.provider.rawValue] == 2, "cloud and provider metadata")
        try require(inventory.skipped[FolderSkip.package.rawValue] == 1, "package")
        try require(LocalFolder.scan(folder, gracePeriod: 3600).files.isEmpty, "recent-file grace")
        let reference = Dictionary(uniqueKeysWithValues: inventory.files.map { ($0.filename, $0) })
        guard let first = reference["case1.txt"], let second = reference["case2.txt"], let third = reference["case3.txt"] else {
            throw Problem("Missing test fixture.")
        }
        var before = stat()
        try require(lstat(path(first.filename).path, &before) == 0, "initial source metadata")
        try require(LocalFolder.folderID(folder) == first.folderID, "stable folder identity")
        try require(LocalFolder.excerpt(first, in: folder).count == 800, "bounded one-file excerpt")
        try require(LocalFolder.previewData(first, in: folder) == Data(content.utf8), "human preview")
        let groups = try LocalFolder.findDuplicates(in: folder, files: inventory.files + [first])
        try require(groups.map { $0.map(\.filename) } == [["case1.txt", "case2.txt", "case3.txt"]], "exact groups and metadata exclusions")
        let report = try LocalFolder.duplicateReport(in: folder, files: inventory.files)
        try require(report.exact == groups && report.contentOnly.count == 1, "separate exact and content-only groups")
        let matchingData = Set(report.contentOnly[0].map(\.filename))
        try require(matchingData.isSuperset(of: ["case1.txt", "case2.txt", "case3.txt", "mode.txt", "tagged.txt"]) && !matchingData.contains("near.txt"), "identical data with distinct metadata is visible; different bytes excluded")
        if let tagged = reference["tagged.txt"] {
            try expectError("metadata-only match is not interchangeable") { _ = try LocalFolder.verifiedDuplicateURL(keeper: first, other: tagged, in: folder) }
        }
        try require(LocalFolder.verifiedDuplicateURL(keeper: first, other: second, in: folder) == path("case2.txt"), "recheck at handoff")
        var after = stat()
        try require(lstat(path(first.filename).path, &after) == 0, "final source metadata")
        try require(before.st_ino == after.st_ino && before.st_size == after.st_size &&
                    before.st_atimespec.tv_sec == after.st_atimespec.tv_sec && before.st_atimespec.tv_nsec == after.st_atimespec.tv_nsec &&
                    before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
                    "source identity, data size, metadata and access date stay unchanged")
        try expectError("same keeper and copy") { _ = try LocalFolder.verifiedDuplicateURL(keeper: first, other: first, in: folder) }
        try add("case1.txt", String(content.dropLast()) + "Z")
        try expectError("edited keeper") { _ = try LocalFolder.verifiedDuplicateURL(keeper: first, other: second, in: folder) }
        try expectError("stale excerpt") { _ = try LocalFolder.excerpt(first, in: folder) }
        try fm.removeItem(at: path("case2.txt"))
        try fm.createSymbolicLink(at: path("case2.txt"), withDestinationURL: path("case3.txt"))
        try expectError("replaced copy") { _ = try LocalFolder.verifiedDuplicateURL(keeper: third, other: second, in: folder) }
        try expectError("absent or escaped row") {
            let forged = ScannedFile(id: first.id, version: first.version, filename: "../outside-link",
                                     size: first.size, modified: first.modified, folderID: first.folderID)
            _ = try LocalFolder.verifiedURL(forged, in: folder)
        }
        let rootLink = parent.appendingPathComponent("redirect")
        try fm.createSymbolicLink(at: rootLink, withDestinationURL: folder)
        try expectError("redirected folder") { _ = try LocalFolder.scan(rootLink) }
        try expectError("provider path") { try LocalFolder.check(parent.appendingPathComponent("CloudStorage")) }
        let renamed = path("renamed.txt")
        try fm.moveItem(at: path("case3.txt"), to: renamed)
        try require(LocalFolder.scan(folder).files.first(where: { $0.filename == "renamed.txt" })?.id == third.id, "identity survives rename")
        try expectError("old Finder name") { _ = try LocalFolder.verifiedURL(third, in: folder) }
        let passage = "Invoice 1042 balance due"
        let bytes = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 400, height: 200)
        let consumer = CGDataConsumer(data: bytes)!
        let pdf = CGContext(consumer: consumer, mediaBox: &page, nil)!
        pdf.beginPDFPage(nil)
        pdf.textPosition = CGPoint(x: 15, y: 100)
        let text = NSAttributedString(string: passage, attributes: [.font: NSFont.systemFont(ofSize: 16)])
        CTLineDraw(CTLineCreateWithAttributedString(text), pdf)
        pdf.endPDFPage()
        pdf.closePDF()
        try (bytes as Data).write(to: path("invoice.pdf"))
        try add("oversize.pdf", "")
        try require(truncate(path("oversize.pdf").path, 16 * 1024 * 1024 + 1) == 0, "oversize fixture")
        let pdfFiles = try LocalFolder.scan(folder).files
        let document = pdfFiles.first { $0.filename == "invoice.pdf" }!
        let oversize = pdfFiles.first { $0.filename == "oversize.pdf" }!
        try require(LocalFolder.excerpt(document, in: folder).contains(passage), "local PDF excerpt")
        try expectError("PDF size limit") { _ = try LocalFolder.excerpt(oversize, in: folder) }
        try expectError("preview size limit") { _ = try LocalFolder.previewData(oversize, in: folder) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try LocalFolder.scan(folder)
        }
        switch await cancelled.result {
        case .failure(is CancellationError): break
        default: throw Problem("The scanner did not stop after cancellation.")
        }
        print("Passed folder inventory, consented reads, exact duplicates, and changed-file handoff checks.")
    }

    static func benchmark(_ folder: URL) async throws {
        for i in 0..<10_000 {
            try Data("synthetic item \(i)".utf8).write(to: folder.appendingPathComponent("fixture-\(i).txt"))
        }
        let clock = ContinuousClock()
        // Sample the main actor at a frame interval while the normal background scan runs.
        let heartbeat = Task { @MainActor in
            var worst = 0.0
            while !Task.isCancelled {
                let tick = clock.now.advanced(by: .milliseconds(16))
                do { try await clock.sleep(until: tick) } catch { break }
                let late = tick.duration(to: clock.now).components
                worst = max(worst, Double(late.seconds) * 1000 + Double(late.attoseconds) / 1e15)
            }
            return worst
        }
        let begin = clock.now
        let count = try await Task.detached { try LocalFolder.scan(folder).files.count }.value
        let scan = begin.duration(to: clock.now).components
        heartbeat.cancel()
        let maxMainDelay = await heartbeat.value
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw Problem("Could not read peak memory.") }
        try require(count == 10_000, "benchmark inventory")
        let seconds = Double(scan.seconds) + Double(scan.attoseconds) / 1e18
        let result: [[String: Any]] = [
            ["name": "Top-level metadata inventory", "metrics": ["files": count, "seconds": seconds,
             "processPeakMiB": Double(usage.ru_maxrss) / 1_048_576.0, "mainActorMaxWakeDelayMs": maxMainDelay]]
        ]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self))
    }
}
