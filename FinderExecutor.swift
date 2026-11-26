import Darwin
import Foundation
import SQLite3

enum FinderAction: Codable, Hashable, Sendable {
    case move(category: String)
    case trash
    case keep
}

struct FinderFilingFeedback: Codable, Equatable, Sendable {
    enum Origin: String, Codable, Sendable { case manual, automatic, excluded }
    let categoryID: String
    let origin: Origin
}

struct FinderPlanItem: Codable, Equatable, Sendable {
    let file: ScannedFile
    let action: FinderAction
    var duplicateKeeper: ScannedFile? = nil
    var feedback: FinderFilingFeedback? = nil
}

enum FinderRowStatus: String, Codable, Sendable {
    case moved, trashed, kept, skipped, uncertain, restored, blocked
}

struct FinderReceiptRow: Identifiable, Codable, Sendable {
    let id: String
    let filename: String
    let source: URL
    var destination: URL?
    let action: FinderAction
    var status: FinderRowStatus
    var message: String
    var feedback: FinderFilingFeedback? = nil
    var restoredURL: URL?
    var blockedRestorePath: URL?
    var restoreVersionAvailable: Bool?

    var restoredLocation: URL { restoredURL ?? source }
    var canRestore: Bool {
        [.moved, .trashed, .blocked].contains(status) && restoreVersionAvailable != false
    }
    var canRestoreAs: Bool { canRestore && status == .blocked && blockedRestorePath != nil }
}

struct FinderReceipt: Identifiable, Sendable {
    let id: UUID
    let folderID: String
    let date: Date
    let scheduled: Bool
    let rows: [FinderReceiptRow]
}

private struct DiskHeader: Codable {
    let id: UUID
    let folderID: String
    let root: URL
    let date: Date
    let scheduled: Bool
}

private struct DiskRow: Codable {
    enum Phase: String, Codable { case ready, applying, finished, restoring }
    let plan: FinderPlanItem
    var receipt: FinderReceiptRow
    var phase: Phase
    var afterVersion: String?
    var trashBookmark: Data?
    // Durable intent. Old journals without this field always used the original filename.
    var alternateRestoreName: String?
}

// The outer advisory lock spans both the journal commits and the filesystem operation.
// SQLite FULL + fullfsync commits each intent before the corresponding operation.
private final class FinderJournal {
    let db: OpaquePointer
    private let lock: Int32
    init(at directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(
            directory.appendingPathComponent("execution.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Problem("Cannot open the local filing history.") }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            close(fd)
            throw Problem("Cannot lock the local filing history.")
        }
        var opened: OpaquePointer?
        guard
            sqlite3_open_v2(
                directory.appendingPathComponent("Finder.sqlite").path, &opened,
                SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
            let opened
        else {
            sqlite3_close(opened)
            close(fd)
            throw Problem("Cannot open the local filing journal.")
        }
        db = opened
        lock = fd
        try script(
            """
            PRAGMA synchronous=FULL;
            PRAGMA fullfsync=ON;
            CREATE TABLE IF NOT EXISTS batches(id TEXT PRIMARY KEY, folder TEXT NOT NULL, payload BLOB NOT NULL);
            CREATE INDEX IF NOT EXISTS batch_folder ON batches(folder);
            CREATE TABLE IF NOT EXISTS entries(batch TEXT NOT NULL, file TEXT NOT NULL, seq INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(batch,file));
            CREATE INDEX IF NOT EXISTS batch_order ON entries(batch,seq);
            CREATE TABLE IF NOT EXISTS categories(folder TEXT NOT NULL, name TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(folder,name));
            """)
    }
    deinit {
        sqlite3_close(db)
        _ = flock(lock, LOCK_UN)
        close(lock)
    }
    func script(_ text: String) throws {
        guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else {
            throw Problem("Could not commit filing history: " + String(cString: sqlite3_errmsg(db)))
        }
    }
    func query(_ sql: String, _ args: [String], blob: Data? = nil) throws -> [Data] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Problem("Could not read the local filing journal.")
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, s) in args.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(i + 1), s, -1, transient) == SQLITE_OK else {
                throw Problem("Could not bind journal key.")
            }
        }
        if let blob {
            guard
                blob.withUnsafeBytes({
                    sqlite3_bind_blob(stmt, Int32(args.count + 1), $0.baseAddress, Int32($0.count), transient)
                }) == SQLITE_OK
            else { throw Problem("Could not bind journal record.") }
        }
        var data: [Data] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return data
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_blob(stmt, 0) else {
                    throw Problem("The filing journal contains an invalid record.")
                }
                data.append(Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0))))
            default: throw Problem("Could not update filing history: " + String(cString: sqlite3_errmsg(db)))
            }
        }
    }
    func records<T: Decodable>(_ type: T.Type, _ sql: String, _ keys: [String]) throws -> [T] {
        try query(sql, keys).map { try JSONDecoder().decode(type, from: $0) }
    }
    func header(_ batchID: UUID) throws -> DiskHeader? {
        try records(DiskHeader.self, "SELECT payload FROM batches WHERE id=?", [batchID.uuidString]).first
    }
    func headers(_ folderID: String) throws -> [DiskHeader] {
        try records(DiskHeader.self, "SELECT payload FROM batches WHERE folder=? ORDER BY rowid DESC", [folderID])
    }
    func rows(_ header: DiskHeader) throws -> [DiskRow] {
        try records(DiskRow.self, "SELECT payload FROM entries WHERE batch=? ORDER BY seq", [header.id.uuidString])
    }
    func store(_ header: DiskHeader, row: DiskRow, seq: Int) throws {
        _ = try query(
            "INSERT INTO entries(batch,file,seq,payload) VALUES(?,?,?,?) ON CONFLICT(batch,file) DO UPDATE SET payload=excluded.payload",
            [header.id.uuidString, row.plan.file.id, String(seq)], blob: JSONEncoder().encode(row))
    }
    func insert(_ header: DiskHeader, rows: [DiskRow]) throws {
        try script("BEGIN IMMEDIATE")
        do {
            _ = try query(
                "INSERT INTO batches(id,folder,payload) VALUES(?,?,?)", [header.id.uuidString, header.folderID],
                blob: JSONEncoder().encode(header))
            for (i, row) in rows.enumerated() { try store(header, row: row, seq: i) }
            try script("COMMIT")
        } catch {
            try? script("ROLLBACK")
            throw error
        }
    }
    func folderOwner(_ rootID: String, name: String) throws -> String? {
        try records(String.self, "SELECT payload FROM categories WHERE folder=? AND name=?", [rootID, name]).first
    }
    func claimFolder(_ rootID: String, name: String, id: String) throws {
        _ = try query(
            "INSERT INTO categories(folder,name,payload) VALUES(?,?,?)", [rootID, name], blob: JSONEncoder().encode(id))
    }
    func receiptRow(_ row: DiskRow) -> FinderReceiptRow {
        var receipt = row.receipt
        receipt.feedback = row.plan.feedback
        receipt.restoreVersionAvailable = row.afterVersion != nil
        // Old receipts stored only the no-replace error and the original filename.
        if receipt.status == .blocked, receipt.blockedRestorePath == nil,
           receipt.message == FinderOccupied(name: receipt.filename).localizedDescription {
            receipt.blockedRestorePath = receipt.source
        }
        return receipt
    }

    func receipt(_ header: DiskHeader) throws -> FinderReceipt {
        FinderReceipt(id: header.id, folderID: header.folderID, date: header.date,
                      scheduled: header.scheduled, rows: try rows(header).map(receiptRow))
    }

}

private struct FinderStamp {
    let id: String
    let version: String
    let device: dev_t
    init(_ info: stat, volume: String) {
        id = "\(volume)/\(info.st_ino)/\(info.st_birthtimespec.tv_sec).\(info.st_birthtimespec.tv_nsec)"
        version =
            "\(info.st_size)/\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)/\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
        device = info.st_dev
    }
}

private struct FinderOccupied: LocalizedError {
    let name: String
    var errorDescription: String? { "The destination path is occupied. Both items were preserved: " + name }
}

private struct FinderRace: LocalizedError {
    let recovered: Bool
    let errorDescription: String?
    init(recovered: Bool, _ message: String) {
        self.recovered = recovered
        self.errorDescription = message
    }
}

final class FinderExecutor: @unchecked Sendable {
    static let shared = FinderExecutor()
    private let directory: URL
    init(directory: URL? = nil) {
        self.directory =
            directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sortie/Finder", isDirectory: true)
    }
    #if FINDER_EXECUTOR_TESTING
        var beforeOperation: ((FinderPlanItem) throws -> Void)?
        var afterFinalCheck: ((FinderPlanItem) throws -> Void)?
        var afterOperationBeforeCommit: (() throws -> Void)?
        var testTrash: ((URL) throws -> URL)?
    #endif
    static func validCategory(_ name: String) -> Bool {
        !name.isEmpty && name == name.trimmingCharacters(in: .whitespacesAndNewlines) && !name.hasPrefix(".")
            && name.utf8.count <= 255 && !name.contains("/") && !name.contains(":")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && !OpenFolder.isProviderComponent(name) && !OpenFolder.isPackageName(name)
    }
    func history(folderID: String) throws -> [FinderReceipt] {
        let journal = try FinderJournal(at: directory)
        return try journal.headers(folderID).map { try journal.receipt($0) }
    }
    func reconcile(root: URL, folderID: String) throws -> [FinderReceipt] {
        let journal = try FinderJournal(at: directory)
        return try LocalFolder.withFolder(root) { folder in
            guard folder.id == folderID else { throw FolderSkip.changed }
            let headers = try journal.headers(folderID)
            for header in headers { try recover(header, folder: folder, journal: journal) }
            return try headers.map { try journal.receipt($0) }
        }
    }
    func execute(root: URL, folderID: String, items: [FinderPlanItem], batchID: UUID = UUID(), scheduled: Bool = false)
        throws -> FinderReceipt
    {
        guard Set(items.map { $0.file.id }).count == items.count,
            items.allSatisfy({
                $0.file.folderID == folderID && !$0.file.filename.contains("/") && !$0.file.filename.hasPrefix(".")
                    && !$0.file.filename.utf8.contains(0) && !$0.file.filename.isEmpty
            })
        else {
            throw Problem("This batch contains duplicate, invalid, or unrelated file references. Review it again.")
        }
        guard !scheduled || items.allSatisfy({ $0.action != .trash }) else {
            throw Problem("Scheduled checks cannot send files to Trash.")
        }
        let journal = try FinderJournal(at: directory)
        return try LocalFolder.withFolder(root) { folder in
            guard folder.id == folderID else { throw FolderSkip.changed }
            if let old = try journal.header(batchID) {
                guard old.folderID == folderID, old.scheduled == scheduled, try journal.rows(old).map(\.plan) == items else {
                    throw Problem("This batch ID was already used for another request.")
                }
                try recover(old, folder: folder, journal: journal)
                return try journal.receipt(old)
            }
            let header = DiskHeader(id: batchID, folderID: folderID, root: root, date: Date(), scheduled: scheduled)
            let initial = items.map { plan -> DiskRow in
                let file = plan.file
                let source = root.appendingPathComponent(file.filename)
                let target: URL?
                if case .move(let name) = plan.action, Self.validCategory(name) {
                    target = root.appendingPathComponent(name, isDirectory: true).appendingPathComponent(file.filename)
                } else {
                    target = nil
                }
                let kept = plan.action == .keep
                return DiskRow(
                    plan: plan,
                    receipt: FinderReceiptRow(
                        id: file.id, filename: file.filename, source: source, destination: target, action: plan.action,
                        status: kept ? .kept : .skipped, message: kept ? "Kept in place." : "Not started."),
                    phase: kept ? .finished : .ready)
            }
            try journal.insert(header, rows: initial)
            // Verify and dispose duplicate copies while the keeper is still at its reviewed source path.
            let order = initial.indices.sorted {
                (initial[$0].plan.duplicateKeeper != nil ? 0 : 1, $0) < (initial[$1].plan.duplicateKeeper != nil ? 0 : 1, $1)
            }
            let trashIDs = Set(items.filter { $0.action == .trash }.map { $0.file.id })
            let keepIDs = Set(items.compactMap { $0.duplicateKeeper?.id })
            for index in order {
                var row = initial[index]
                if row.phase == .finished { continue }
                if Task.isCancelled { break }
                if row.plan.action == .trash
                    && (keepIDs.contains(row.plan.file.id)
                        || row.plan.duplicateKeeper.map({ trashIDs.contains($0.id) }) == true)
                {
                    row.phase = .finished
                    row.receipt.message =
                        "A duplicate keeper is also marked for Trash. Both copies have been left for review."
                    try journal.store(header, row: row, seq: index)
                    continue
                }
                row.phase = .applying
                row.receipt.status = .uncertain
                row.receipt.message = "Filing was interrupted. Recheck both paths before retrying."
                try journal.store(header, row: row, seq: index)
                var mutated = false
                var stopBatch = false
                do {
                    try apply(&row, folder: folder, journal: journal, mutated: &mutated)
                    row.phase = .finished
                } catch {
                    if let race = error as? FinderRace {
                        stopBatch = true
                        if race.recovered { mutated = false }
                    }
                    row.receipt.status = mutated ? .uncertain : .skipped
                    row.receipt.message = error.localizedDescription
                    row.phase = mutated ? .applying : .finished
                }
                #if FINDER_EXECUTOR_TESTING
                    if mutated { try afterOperationBeforeCommit?() }
                #endif
                try journal.store(header, row: row, seq: index)
                if stopBatch || row.phase == .applying { break }
            }
            return try journal.receipt(header)
        }
    }
    /// A nil selection is used only by the legacy whole-batch entry point.
    func undo(root: URL, batchID: UUID, fileID: String? = nil) throws -> FinderReceipt {
        try restoreFiles(root: root, batchID: batchID, fileIDs: fileID.map { [$0] })
    }

    private func withRestoreBatch<T>(root: URL, batchID: UUID,
                                    _ operation: (DiskHeader, OpenFolder, FinderJournal) throws -> T) throws -> T {
        let journal = try FinderJournal(at: directory)
        guard let header = try journal.header(batchID) else { throw Problem("The filing receipt is missing.") }
        return try LocalFolder.withFolder(root) { folder in
            guard header.folderID == folder.id, header.root.standardizedFileURL.path == root.standardizedFileURL.path else {
                throw Problem("Reconnect the original folder to restore this batch.")
            }
            try recover(header, folder: folder, journal: journal)
            return try operation(header, folder, journal)
        }
    }

    /// Check by directory descriptor, including names occupied by a dangling symlink.
    private func nameExists(_ name: String, in folder: OpenFolder) throws -> Bool {
        var info = stat()
        if fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        if errno == ENOENT { return false }
        throw posixError("Could not check the restore path")
    }

    private func numberedName(_ filename: String, number: Int) throws -> String {
        let original = filename as NSString
        let ext = original.pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        let ending = " " + String(number) + suffix
        let capacity = Int(NAME_MAX) - ending.utf8.count
        guard capacity > 0 else { throw Problem("The extension is too long for a numbered name. Free the original path and retry.") }
        var stem = original.deletingPathExtension
        while stem.utf8.count > capacity { stem.removeLast() }
        return stem.isEmpty ? String(number) + suffix : stem + ending
    }

    private func verifiedCollision(_ record: DiskRow, folder: OpenFolder,
                                   journal: FinderJournal) throws -> FinderReceiptRow {
        let row = journal.receiptRow(record)
        guard row.canRestoreAs, let filedURL = row.destination, let version = record.afterVersion,
              try nameExists(row.filename, in: folder) else {
            throw Problem("Restore as needs a verified collision at the original path. Check the receipt and retry the original path.")
        }
        let stamp: FinderStamp
        switch record.plan.action {
        case .keep: throw Problem("The receipt has no move to restore.")
        case .move(let category):
            _ = try categoryIdentity(category, folder: folder, journal: journal, create: false)
            stamp = try stampAt(folder.fd, category + "/" + row.filename, folder: folder)
        case .trash:
            stamp = try withLocatedDestination(record, expected: filedURL) { try trashStamp($0, folder: folder) }
        }
        guard stamp.id == row.id, stamp.version == version else {
            throw Problem("The filed item changed. Its current placement is protected.")
        }
        return row
    }

    func previewRestoreAs(root: URL, batchID: UUID, rowID: String) throws -> URL {
        try withRestoreBatch(root: root, batchID: batchID) { header, folder, journal in
            guard let record = try journal.rows(header).first(where: { $0.plan.file.id == rowID }) else {
                throw Problem("This file is no longer on the receipt.")
            }
            let row = try verifiedCollision(record, folder: folder, journal: journal)
            for number in 2...10000 {
                let name = try numberedName(row.filename, number: number)
                if try !nameExists(name, in: folder) { return root.appendingPathComponent(name) }
            }
            throw Problem("Could not find a free numbered filename. Free the original path and retry.")
        }
    }

    func restoreFiles(root: URL, batchID: UUID, fileIDs: Set<String>?,
                      approvedAlternate: URL? = nil) throws -> FinderReceipt {
        try withRestoreBatch(root: root, batchID: batchID) { header, folder, journal in
            let rows = try journal.rows(header)
            var alternate: String?
            if let approvedAlternate {
                guard let fileIDs, fileIDs.count == 1, let id = fileIDs.first,
                      let record = rows.first(where: { $0.plan.file.id == id }) else {
                    throw Problem("Choose one blocked file for Restore as.")
                }
                if record.receipt.status == .restored, record.receipt.restoredURL == approvedAlternate {
                    return try journal.receipt(header)
                }
                let row = try verifiedCollision(record, folder: folder, journal: journal)
                let name = approvedAlternate.lastPathComponent
                let numberPart = (name as NSString).deletingPathExtension.split(separator: " ").last
                guard let numberPart, let number = Int(numberPart), (2...10000).contains(number),
                      approvedAlternate == root.appendingPathComponent(name),
                      try numberedName(row.filename, number: number) == name else {
                    throw Problem("Approve a previewed filename in the original folder.")
                }
                alternate = name
            }
            for i in rows.indices.reversed() {
                var row = rows[i]
                guard fileIDs?.contains(row.plan.file.id) != false,
                    [.moved, .trashed, .blocked].contains(row.receipt.status),
                    let version = row.afterVersion, let destination = row.receipt.destination
                else { continue }
                row.phase = .restoring
                row.alternateRestoreName = alternate
                row.receipt.status = .uncertain
                row.receipt.blockedRestorePath = nil
                let restoreName = alternate ?? row.plan.file.filename
                let restoreURL = root.appendingPathComponent(restoreName)
                row.receipt.message = "Restore interrupted. Check " + restoreURL.path + " and the filed path."
                try journal.store(header, row: row, seq: i)
                var mutated = false
                var stopBatch = false
                do {
                    try restore(row, from: destination, to: restoreName, version: version, folder: folder,
                                journal: journal, mutated: &mutated)
                    row.receipt.status = .restored
                    row.receipt.restoredURL = restoreURL
                    row.receipt.message = alternate == nil ? "Restored to the original path." : "Restored as " + restoreName + "."
                    row.phase = .finished
                } catch {
                    if let race = error as? FinderRace {
                        stopBatch = true
                        if race.recovered { mutated = false }
                    }
                    row.receipt.status = mutated ? .uncertain : .blocked
                    if !mutated, error is FinderOccupied { row.receipt.blockedRestorePath = restoreURL }
                    row.receipt.message = error.localizedDescription
                    row.phase = mutated ? .restoring : .finished
                }
                #if FINDER_EXECUTOR_TESTING
                    if mutated { try afterOperationBeforeCommit?() }
                #endif
                try journal.store(header, row: row, seq: i)
                if stopBatch || mutated && row.phase == .restoring { break }
            }
            return try journal.receipt(header)
        }
    }

    private func apply(_ row: inout DiskRow, folder: OpenFolder, journal: FinderJournal, mutated: inout Bool) throws {
        let plan = row.plan
        let source = row.receipt.source
        try folder.verify(plan.file)
        switch plan.action {
        case .keep: return
        case .move(let category):
            guard Self.validCategory(category), let target = row.receipt.destination else {
                throw Problem("Choose a single, plain folder name for this category.")
            }
            let owner = try categoryIdentity(category, folder: folder, journal: journal, create: true)
            try coordinate(source: source, target: target) {
                #if FINDER_EXECUTOR_TESTING
                    try beforeOperation?(plan)
                #endif
                try folder.verify(plan.file)
                try checkCategory(category, owner: owner, folder: folder)
                let relative = category + "/" + plan.file.filename
                #if FINDER_EXECUTOR_TESTING
                    try afterFinalCheck?(plan)
                #endif
                // Resolve both paths beneath the original root inside the kernel.
                // A separate destination dirfd could follow a directory moved outside that root.
                try renameExclusive(fromFD: folder.fd, from: plan.file.filename, toFD: folder.fd, to: relative)
                mutated = true
                let s = try verifyArrival(
                    fromFD: folder.fd, from: plan.file.filename, toFD: folder.fd, to: relative,
                    id: plan.file.id, version: plan.file.version, folder: folder
                ) {
                    try self.checkCategory(category, owner: owner, folder: folder)
                }
                row.afterVersion = s.version
                try syncCategory(category, folder: folder)
                row.receipt.status = .moved
                row.receipt.message = "Moved."
            }
        case .trash:
            try coordinate(source: source, target: nil) {
                #if FINDER_EXECUTOR_TESTING
                    try beforeOperation?(plan)
                #endif
                try folder.verify(plan.file)
                var trashSubmitted = false
                defer { if trashSubmitted { mutated = true } }
                let dispose: (URL) throws -> URL = { url in
                    #if FINDER_EXECUTOR_TESTING
                        try self.afterFinalCheck?(plan)
                        if let testTrash = self.testTrash { return try testTrash(url) }
                    #endif
                    var result: NSURL?
                    try FileManager.default.trashItem(at: url, resultingItemURL: &result)
                    trashSubmitted = true
                    guard let result else { throw Problem("Finder Trash accepted the item but did not return its path.") }
                    return result as URL
                }
                let target: URL
                if let keeper = plan.duplicateKeeper {
                    target = try LocalFolder.withVerifiedDuplicateURL(
                        keeper: keeper, other: plan.file, in: folder.url, perform: dispose)
                } else {
                    target = try dispose(source)
                }
                mutated = true
                row.receipt.destination = target
                let trashDirectory = open(
                    target.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard trashDirectory >= 0 else {
                    throw Problem("Could not verify the item in Finder Trash. Inspect it in Finder.")
                }
                defer { close(trashDirectory) }
                let stamp = try verifyArrival(
                    fromFD: folder.fd, from: plan.file.filename, toFD: trashDirectory, to: target.lastPathComponent,
                    id: plan.file.id, version: plan.file.version, folder: folder)
                row.afterVersion = stamp.version
                row.trashBookmark = try? target.bookmarkData(
                    options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
                try syncDirectory(folder.fd)
                row.receipt.status = .trashed
                row.receipt.message = "Sent to Finder Trash."
            }
        }
    }

    private func restore(
        _ row: DiskRow, from target: URL, to restoredName: String, version: String, folder: OpenFolder, journal: FinderJournal, mutated: inout Bool
    ) throws {
        let file = row.plan.file
        var didRestore = false
        defer { mutated = didRestore }
        let perform: (URL) throws -> Void = { currentURL in
            try self.coordinate(source: currentURL, target: folder.url.appendingPathComponent(restoredName)) {
                try folder.checkRoot()
                switch row.plan.action {
                case .keep: return
                case .move(let category):
                    let owner = try self.categoryIdentity(category, folder: folder, journal: journal, create: false)
                    try self.checkCategory(category, owner: owner, folder: folder)
                    let relative = category + "/" + file.filename
                    let stamp = try self.stampAt(folder.fd, relative, folder: folder)
                    guard stamp.id == file.id, stamp.version == version else {
                        throw Problem("The filed item changed. Its current placement is protected.")
                    }
                    try self.renameExclusive(fromFD: folder.fd, from: relative, toFD: folder.fd, to: restoredName)
                    didRestore = true
                    _ = try self.verifyArrival(
                        fromFD: folder.fd, from: relative, toFD: folder.fd, to: restoredName, id: file.id, version: version,
                        folder: folder)
                    try self.syncCategory(category, folder: folder)
                case .trash:
                    let parent = currentURL.deletingLastPathComponent()
                    let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                    guard fd >= 0 else {
                        throw Problem("Finder Trash is unavailable. Locate the item in Finder to restore it.")
                    }
                    defer { close(fd) }
                    let stamp = try self.stampAt(fd, currentURL.lastPathComponent, folder: folder)
                    guard stamp.id == file.id, stamp.version == version else {
                        throw Problem("The item in Finder Trash changed. Restore it from Finder if appropriate.")
                    }
                    try self.renameExclusive(
                        fromFD: fd, from: currentURL.lastPathComponent, toFD: folder.fd, to: restoredName)
                    didRestore = true
                    _ = try self.verifyArrival(
                        fromFD: fd, from: currentURL.lastPathComponent, toFD: folder.fd, to: restoredName, id: file.id,
                        version: version, folder: folder)
                    try self.syncDirectory(fd)
                    try self.syncDirectory(folder.fd)
                }
                guard try self.stampAt(folder.fd, restoredName, folder: folder).id == file.id else {
                    throw Problem("Could not verify the restored identity. Inspect the original path.")
                }
            }
        }
        try withLocatedDestination(row, expected: target, perform: perform)
    }

    private func recover(_ header: DiskHeader, folder: OpenFolder, journal: FinderJournal) throws {
        guard header.root.standardizedFileURL.path == folder.url.standardizedFileURL.path else { return }
        for (i, var row) in try journal.rows(header).enumerated() where row.phase != .finished {
            if row.phase == .ready {
                row.receipt.status = .skipped
                row.receipt.message = "The batch stopped before this item started."
                row.phase = .finished
                try journal.store(header, row: row, seq: i)
                continue
            }
            let file = row.plan.file
            let homeName = row.phase == .restoring ? (row.alternateRestoreName ?? file.filename) : file.filename
            let home = try? stampAt(folder.fd, homeName, folder: folder)
            var there: FinderStamp?
            if case .move(let category) = row.plan.action, Self.validCategory(category),
                (try? categoryIdentity(category, folder: folder, journal: journal, create: false)) != nil
            {
                there = try? stampAt(folder.fd, category + "/" + file.filename, folder: folder)
            } else if case .trash = row.plan.action, let target = row.receipt.destination {
                there = try? withLocatedDestination(row, expected: target) { try trashStamp($0, folder: folder) }
            }
            if row.phase == .restoring, let home, home.id == file.id, there?.id != file.id,
               let version = row.afterVersion,
               home.version.split(separator: "/").prefix(2).elementsEqual(version.split(separator: "/").prefix(2)) {
                row.phase = .finished
                row.receipt.status = .restored
                row.receipt.restoredURL = folder.url.appendingPathComponent(homeName)
                row.receipt.message = "Restored path verified after restart."
            } else if row.phase == .restoring, there?.id == file.id, there?.version == row.afterVersion {
                row.phase = .finished
                row.receipt.status = .blocked
                if try nameExists(homeName, in: folder) {
                    row.receipt.blockedRestorePath = folder.url.appendingPathComponent(homeName)
                }
                row.receipt.message = "The filed item is still present. You can retry Undo."
            } else if row.phase == .applying, home?.id == file.id, home?.version == file.version, there?.id != file.id {
                row.phase = .finished
                row.receipt.status = .skipped
                row.receipt.message = "The original is unchanged. Review a fresh batch."
            } else if row.phase == .applying, home?.id != file.id, let there, there.id == file.id,
                there.version.split(separator: "/").prefix(2).elementsEqual(file.version.split(separator: "/").prefix(2))
            {
                // The move is proven. Only enable automatic Undo when a post-operation version was durable.
                row.phase = .finished
                row.receipt.status = row.plan.action == .trash ? .trashed : .moved
                row.receipt.message =
                    row.afterVersion == there.version
                    ? "Filed path verified after restart."
                    : "Filed path verified after restart. Use Finder to restore this item because the final version was not recorded."
                if row.afterVersion != there.version { row.afterVersion = nil }
            } else {
                row.receipt.status = .uncertain
                row.receipt.message =
                    "The interrupted operation cannot be verified. Inspect the original and destination in Finder."
            }
            try journal.store(header, row: row, seq: i)
        }
    }

    private func coordinate(source: URL, target: URL?, perform work: () throws -> Void) throws {
        let c = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var outcome: Result<Void, Error>?
        if let target {
            c.coordinate(
                writingItemAt: source, options: .forMoving, writingItemAt: target, options: [], error: &coordinationError
            ) { s, t in
                outcome = Result {
                    guard s.standardizedFileURL.path == source.standardizedFileURL.path,
                        t.standardizedFileURL.path == target.standardizedFileURL.path
                    else { throw FolderSkip.changed }
                    try work()
                    c.item(at: s, didMoveTo: t)
                }
            }
        } else {
            c.coordinate(writingItemAt: source, options: .forDeleting, error: &coordinationError) { s in
                outcome = Result {
                    guard s.standardizedFileURL.path == source.standardizedFileURL.path else { throw FolderSkip.changed }
                    try work()
                }
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw Problem("File coordination did not complete.") }
        try outcome.get()
    }
    private func categoryIdentity(_ category: String, folder: OpenFolder, journal: FinderJournal, create: Bool) throws
        -> String
    {
        guard Self.validCategory(category) else { throw Problem("Invalid category folder.") }
        if let known = try journal.folderOwner(folder.id, name: category) {
            try checkCategory(category, owner: known, folder: folder)
            return known
        }
        guard create else { throw Problem("The category folder is no longer registered.") }
        try folder.checkRoot()
        var existing = stat()
        guard fstatat(folder.fd, category, &existing, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else {
            throw Problem("The destination already exists or cannot be checked. Choose another category.")
        }
        // Record the identity under an unpredictable temporary name before publishing.
        // A newly arrived project at the requested category name must never be adopted.
        let temporary = ".sortie-category-" + UUID().uuidString
        guard mkdirat(folder.fd, temporary, 0o700) == 0 else { throw posixError("Could not create category folder") }
        let owner = try categoryStamp(temporary, folder: folder)
        var published = false
        defer {
            if !published, (try? categoryStamp(temporary, folder: folder)) == owner {
                _ = unlinkat(folder.fd, temporary, AT_REMOVEDIR)
            }
        }
        try renameExclusive(fromFD: folder.fd, from: temporary, toFD: folder.fd, to: category)
        published = true
        try checkCategory(category, owner: owner, folder: folder)
        try syncDirectory(folder.fd)
        try journal.claimFolder(folder.id, name: category, id: owner)
        return owner
    }
    private func categoryStamp(_ category: String, folder: OpenFolder) throws -> String {
        let fd = openat(folder.fd, category, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Problem("The original category folder is missing or was replaced.") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == folder.device, info.st_flags & UInt32(SF_DATALESS) == 0,
            !(try OpenFolder.attributeNames(fd)).contains(where: OpenFolder.isProviderAttribute),
            !FileManager.default.isUbiquitousItem(at: folder.url.appendingPathComponent(category))
        else { throw FolderSkip.provider }
        return FinderStamp(info, volume: folder.volume).id
    }
    private func checkCategory(_ category: String, owner: String, folder: OpenFolder) throws {
        guard try categoryStamp(category, folder: folder) == owner else {
            throw Problem("The destination folder changed. Existing projects are protected.")
        }
    }
    private func stampAt(_ parent: Int32, _ relative: String, folder: OpenFolder) throws -> FinderStamp {
        try stampAt(parent, relative, folder: folder, allowDirectory: false)
    }

    private func stampAt(_ parent: Int32, _ relative: String, folder: OpenFolder, allowDirectory: Bool) throws -> FinderStamp
    {
        let fd = openat(parent, relative, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC | O_RESOLVE_BENEATH)
        guard fd >= 0 else { throw posixError("The file is missing or inaccessible") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == folder.device,
            info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 || allowDirectory && info.st_mode & S_IFMT == S_IFDIR,
            info.st_flags & UInt32(SF_DATALESS) == 0
        else { throw FolderSkip.changed }
        return FinderStamp(info, volume: folder.volume)
    }

    // A cooperating writer respects NSFileCoordinator. A raw POSIX rename can still
    // substitute a source between the last check and the kernel call. Check the item
    // that actually arrived. Put it back only while identifiable and its old name is free.
    private func verifyArrival(
        fromFD: Int32, from: String, toFD: Int32, to: String, id: String, version: String,
        folder: OpenFolder, checkParent: () throws -> Void = {}
    ) throws -> FinderStamp {
        let observed = try stampAt(toFD, to, folder: folder, allowDirectory: true)
        let sameContents = observed.version.split(separator: "/").prefix(2)
            .elementsEqual(version.split(separator: "/").prefix(2))
        let parentOK = (try? checkParent()) != nil
        if observed.id == id && sameContents && parentOK { return observed }
        do {
            try folder.checkRoot()
            let current = try stampAt(toFD, to, folder: folder, allowDirectory: true)
            guard current.id == observed.id, current.version == observed.version else { throw FolderSkip.changed }
            try renameExclusive(fromFD: toFD, from: to, toFD: fromFD, to: from)
            let restored = try stampAt(fromFD, from, folder: folder, allowDirectory: true)
            guard restored.id == observed.id else { throw FolderSkip.changed }
            try syncDirectory(fromFD)
            try syncDirectory(toFD)
        } catch {
            throw FinderRace(
                recovered: false,
                "A file or folder changed during the operation. Check both paths in Finder. The batch stopped.")
        }
        throw FinderRace(
            recovered: true,
            "A file or folder changed during the operation. The item returned to its previous path. Review the folder again."
        )
    }
    private func trashStamp(_ url: URL, folder: OpenFolder) throws -> FinderStamp {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw Problem("The Trash path cannot be verified. Check it in Finder.") }
        defer { close(parent) }
        return try stampAt(parent, url.lastPathComponent, folder: folder)
    }
    private func withLocatedDestination<T>(_ row: DiskRow, expected: URL, perform: (URL) throws -> T) throws -> T {
        var url = expected
        if let bookmark = row.trashBookmark {
            var stale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                relativeTo: nil, bookmarkDataIsStale: &stale)
            {
                guard !stale, resolved.standardizedFileURL.path == expected.standardizedFileURL.path else {
                    throw Problem("This item was moved after filing. Its new placement is protected.")
                }
                url = resolved
            }
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try perform(url)
    }
    private func renameExclusive(fromFD: Int32, from: String, toFD: Int32, to: String) throws {
        let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
        guard renameatx_np(fromFD, from, toFD, to, flags) == 0 else {
            if errno == EEXIST { throw FinderOccupied(name: to) }
            throw posixError("The Finder move could not finish")
        }
    }
    private func syncCategory(_ name: String, folder: OpenFolder) throws {
        let fd = openat(folder.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw FolderSkip.changed }
        defer { close(fd) }
        try syncDirectory(fd)
        try syncDirectory(folder.fd)
    }
    private func syncDirectory(_ fd: Int32) throws {
        guard fsync(fd) == 0 else { throw posixError("Could not sync the folder change") }
    }
    private func posixError(_ operation: String) -> Problem { Problem("\(operation): \(String(cString:strerror(errno))).") }
}
