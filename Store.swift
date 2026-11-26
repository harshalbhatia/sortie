import Foundation
import CryptoKit
import SQLite3

struct FolderSettings: Codable, Equatable, Sendable {
    var graceDays = 3
    var paused = false
    var excerptsAllowed = true
    var lastCheck: Date? = nil
    var readyCount = 0
    var reviewCatchAllID: String?
}

struct FolderRecord: Identifiable, Equatable, Sendable {
    let id: String
    var path: String
    var bookmark: Data?
    var settings = FolderSettings()
}

struct StoreCategory: Identifiable, Codable, Hashable, Sendable {
    var id = UUID().uuidString
    var name: String
    var filingInstruction: String?

    static let instructionLimit = 240
    static let totalInstructionLimit = 2400

    static func instructions(for items: [Self]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: items.compactMap { item in
            item.filingInstruction.map { (item.name, $0) }
        })
    }
}

struct CategoryList: Equatable, Sendable {
    let revision: Int
    let items: [StoreCategory]
    var catchAllID: String? = nil

    var catchAllName: String? { items.first { $0.id == catchAllID }?.name }
    var matchingCategories: [StoreCategory] { items.filter { $0.id != catchAllID } }
    var matchingNames: [String] { matchingCategories.map(\.name) }
    var instructions: [String: String] { StoreCategory.instructions(for: matchingCategories) }
}

enum CatchAllUpdate {
    case preserve
    case select(String?)
}

struct SavedLabel: Codable, Equatable, Sendable {
    let fileID: String
    let version: String
    let name: String
    let categoryID: String?
    let pinned: Bool
    let revision: Int
}

struct LabelEdit: Codable, Sendable {
    let fileID: String
    let version: String
    let name: String
    let categoryID: String?
    let pinned: Bool
    let expectedRevision: Int
}

struct HistoryChange: Codable, Sendable {
    let name: String
    let before: String?
    let after: String?
    let beforePinned: Bool
    let afterPinned: Bool
}

struct HistoryBatch: Identifiable, Sendable {
    let id: String
    let date: Date
    let source: String
    let undone: Bool
    let canUndo: Bool
    let changes: [HistoryChange]
}

struct FolderRule: Identifiable, Codable, Equatable, Sendable {
    var id = UUID().uuidString
    var name: String
    var categoryID: String
    var nameContains = ""
    var fileExtension = ""
    var minimumBytes: Int64? = nil
    var minimumAgeDays: Int? = nil
    var scheduleMinutes: Int? = nil
    var lastRun: Date? = nil

    func matches(name: String, byteCount: Int64, modified: Date, now: Date = Date()) -> Bool {
        let ext = (name as NSString).pathExtension
        return (nameContains.isEmpty || name.range(of: nameContains, options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) != nil)
            && (fileExtension.isEmpty || ext.caseInsensitiveCompare(fileExtension) == .orderedSame)
            && (minimumBytes.map { byteCount >= $0 } ?? true)
            && (minimumAgeDays.map { now.timeIntervalSince(modified) >= Double($0) * 86_400 } ?? true)
    }
}

struct StoreScheduleCheck: Sendable {
    let folder: FolderRecord
    let rules: [FolderRule]
    let dueRuleIDs: Set<String>
    let checkedAt: Date
    let readyCount: Int
}

private struct StoreFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private enum SQLValue {
    case text(String), integer(Int), blob(Data), null
}

private struct SQLRow {
    let statement: OpaquePointer
    func text(_ col: Int32) -> String {
        String(cString: sqlite3_column_text(statement, col))
    }
    func integer(_ col: Int32) -> Int { Int(sqlite3_column_int64(statement, col)) }
    func optionalText(_ col: Int32) -> String? {
        sqlite3_column_type(statement, col) == SQLITE_NULL ? nil : text(col)
    }
    func data(_ col: Int32) -> Data? {
        guard sqlite3_column_type(statement, col) != SQLITE_NULL else { return nil }
        guard let bytes = sqlite3_column_blob(statement, col) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, col)))
    }
    func decode<T: Decodable>(_ type: T.Type, _ col: Int32) throws -> T {
        guard let value = data(col) else { throw StoreFailure("The local database is missing a record.") }
        return try JSONDecoder().decode(T.self, from: value)
    }
}

/// The connection lock also covers transactions. BEGIN IMMEDIATE serializes other store instances.
private final class Database {
    let connection: OpaquePointer
    private let lock = NSRecursiveLock()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw StoreFailure("Could not open the local database.")
        }
        connection = handle
        sqlite3_busy_timeout(handle, 5_000)
    }

    deinit { sqlite3_close(connection) }

    func rows<T>(_ sql: String, _ values: [SQLValue] = [], _ read: (SQLRow) throws -> T) throws -> [T] {
        lock.lock()
        defer { lock.unlock() }
        var raw: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &raw, nil) == SQLITE_OK, let statement = raw else { throw failure() }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .text(let text): result = sqlite3_bind_text(statement, index, text, -1, transient)
            case .integer(let integer): result = sqlite3_bind_int64(statement, index, Int64(integer))
            case .blob(let data):
                if data.isEmpty { result = sqlite3_bind_zeroblob(statement, index, 0) }
                else { result = data.withUnsafeBytes { sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), transient) } }
            case .null: result = sqlite3_bind_null(statement, index)
            }
            guard result == SQLITE_OK else { throw failure() }
        }
        var output: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: output.append(try read(SQLRow(statement: statement)))
            case SQLITE_DONE: return output
            default: throw failure()
            }
        }
    }

    private func failure() -> StoreFailure {
        StoreFailure("Local database error. \(String(cString: sqlite3_errmsg(connection)))")
    }

    func execute(_ sql: String, _ values: [SQLValue] = []) throws {
        _ = try rows(sql, values) { _ in () }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}

private struct LabelChange: Codable {
    let previous: SavedLabel?
    let previousWriter: String?
    let saved: SavedLabel
    let display: HistoryChange
}

private struct StoredBatch: Codable {
    var changes: [LabelChange] = []
    var handoff: HistoryChange? = nil
}

private struct SaveRequest: Encodable {
    let categoryRevision: Int
    let source: String
    let edits: [LabelEdit]
}

final class Store: @unchecked Sendable {
    private let db: Database

    convenience init() throws {
        let fm = FileManager.default
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var directory = support.appendingPathComponent("Sortie", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var properties = URLResourceValues()
        properties.isExcludedFromBackup = true
        try directory.setResourceValues(properties)
        try self.init(url: directory.appendingPathComponent("Folders.sqlite"))
    }

    init(url: URL) throws {
        db = try Database(url: url)
        try db.execute("PRAGMA foreign_keys=ON")
        try db.execute("PRAGMA synchronous=FULL")
        try db.execute("PRAGMA fullfsync=ON")
        try db.transaction {
            let version = try db.rows("PRAGMA user_version") { $0.integer(0) }.first
            guard version == 0 || version == 1 else { throw StoreFailure("A newer version of Sortie is required for this database.") }
            try db.execute("""
                CREATE TABLE IF NOT EXISTS finder_paths (folder TEXT NOT NULL, file TEXT NOT NULL,
                    state BLOB NOT NULL, PRIMARY KEY(folder,file))
                """)
            if version == 1 { return }
            try db.execute("""
                CREATE TABLE folders (id TEXT PRIMARY KEY, path TEXT NOT NULL, bookmark BLOB, settings BLOB NOT NULL,
                    categories BLOB NOT NULL, category_revision INTEGER NOT NULL)
                """)
            try db.execute("""
                CREATE TABLE labels (folder TEXT REFERENCES folders(id), file TEXT NOT NULL, state BLOB NOT NULL, writer TEXT,
                    PRIMARY KEY(folder, file))
                """)
            try db.execute("""
                CREATE TABLE batches (folder TEXT REFERENCES folders(id), id TEXT NOT NULL, created INTEGER NOT NULL, source TEXT NOT NULL,
                    fingerprint BLOB, changes BLOB NOT NULL, count INTEGER NOT NULL, undone INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY(folder, id))
                """)
            try db.execute("""
                CREATE TABLE rules (folder TEXT REFERENCES folders(id), id TEXT NOT NULL, rule BLOB NOT NULL, PRIMARY KEY(folder, id))
                """)
            try db.execute("PRAGMA user_version=1")
        }
    }

    private func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func folderRow(_ row: SQLRow) throws -> FolderRecord {
        try FolderRecord(id: row.text(0), path: row.text(1), bookmark: row.data(2), settings: row.decode(FolderSettings.self, 3))
    }

    func folders() throws -> [FolderRecord] {
        try db.rows("SELECT id,path,bookmark,settings FROM folders ORDER BY path,id", [], folderRow)
    }

    private func existingFolder(_ id: String) throws -> FolderRecord? {
        try db.rows("SELECT id,path,bookmark,settings FROM folders WHERE id=?", [.text(id)], folderRow).first
    }

    private func folder(_ id: String) throws -> FolderRecord {
        guard let folder = try existingFolder(id) else {
            throw StoreFailure("Choose the folder again.")
        }
        return folder
    }

    private func writeFolder(_ record: FolderRecord) throws {
        guard !record.id.isEmpty, !record.path.isEmpty, record.settings.graceDays >= 0, record.settings.readyCount >= 0 else {
            throw StoreFailure("Check the folder path and settings.")
        }
        try db.execute("""
            INSERT INTO folders(id,path,bookmark,settings,categories,category_revision) VALUES(?,?,?,?,?,0)
            ON CONFLICT(id) DO UPDATE SET path=excluded.path,bookmark=excluded.bookmark,settings=excluded.settings
            """, [.text(record.id), .text(record.path), record.bookmark.map(SQLValue.blob) ?? .null,
                  .blob(try encoded(record.settings)), .blob(try encoded([StoreCategory]()))])
    }

    /// Only a fresh picker grant may replace or restore a saved bookmark.
    @discardableResult func approveScope(_ selection: FolderRecord, newGrant: Bool = false) throws -> FolderRecord {
        try db.transaction {
            guard var current = try existingFolder(selection.id) else {
                try writeFolder(selection)
                return selection
            }
            if newGrant {
                guard let granted = selection.bookmark else { throw StoreFailure("Choose the folder again to restore access.") }
                current.path = selection.path
                current.bookmark = granted
                try writeFolder(current)
            } else if current.bookmark != selection.bookmark {
                throw StoreFailure("Folder access changed. Choose the folder again.")
            }
            return current
        }
    }

    @discardableResult func recordScan(scope: FolderRecord, at date: Date, readyCount: Int) throws -> FolderRecord {
        try db.transaction {
            var current = try folder(scope.id)
            guard current.bookmark == scope.bookmark, current.settings.graceDays == scope.settings.graceDays else {
                throw StoreFailure("Folder access or the grace period changed. Scan the folder again.")
            }
            if let last = current.settings.lastCheck, last > date { return current }
            current.settings.lastCheck = date
            current.settings.readyCount = readyCount
            try writeFolder(current)
            return current
        }
    }

    @discardableResult func setPaused(folderID: String, paused: Bool) throws -> FolderRecord {
        try db.transaction {
            var current = try folder(folderID)
            current.settings.paused = paused
            try writeFolder(current)
            return current
        }
    }

    @discardableResult func updateSettings(folderID: String, graceDays: Int? = nil, excerptsAllowed: Bool? = nil) throws -> FolderRecord {
        try db.transaction {
            var current = try folder(folderID)
            if let days = graceDays, days != current.settings.graceDays {
                if days < current.settings.graceDays { try clearSchedules(folderID) }
                current.settings.graceDays = days
                current.settings.readyCount = 0
                current.settings.lastCheck = nil
            }
            if let excerptsAllowed { current.settings.excerptsAllowed = excerptsAllowed }
            try writeFolder(current)
            return current
        }
    }

    private func clearSchedules(_ folderID: String) throws {
        for var rule in try rules(folderID: folderID) where rule.scheduleMinutes != nil {
            rule.scheduleMinutes = nil
            rule.lastRun = nil
            try writeRule(folderID, rule)
        }
    }

    func revoke(folderID: String) throws {
        try db.transaction {
            var record = try folder(folderID)
            record.bookmark = nil
            record.settings.paused = true
            record.settings.excerptsAllowed = false
            record.settings.readyCount = 0
            try writeFolder(record)
            try clearSchedules(folderID)
        }
    }

    func categories(folderID: String) throws -> CategoryList {
        guard let list = try db.rows("SELECT category_revision,categories,settings FROM folders WHERE id=?", [.text(folderID)], {
            try CategoryList(revision: $0.integer(0), items: $0.decode([StoreCategory].self, 1), catchAllID: $0.decode(FolderSettings.self, 2).reviewCatchAllID)
        }).first else { throw StoreFailure("Choose the folder again.") }
        return list
    }

    @discardableResult func approve(folderID: String, categories items: [StoreCategory], expectedRevision: Int, catchAll: CatchAllUpdate = .preserve) throws -> CategoryList {
        let notes = items.compactMap(\.filingInstruction)
        guard notes.allSatisfy({ $0.count <= StoreCategory.instructionLimit }),
              notes.reduce(0, { $0 + $1.count }) <= StoreCategory.totalInstructionLimit else {
            throw StoreFailure("Use up to 240 characters per folder and 2,400 across all filing instructions.")
        }
        let names = items.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard items.count <= 24, Set(items.map(\.id)).count == items.count, Set(names).count == names.count,
              !names.contains("needs review"), !names.contains(""), items.allSatisfy({
                  !$0.id.isEmpty && $0.name.count <= 48 && $0.name.rangeOfCharacter(from: .controlCharacters) == nil
              }) else { throw StoreFailure("Use up to 24 distinct category names of 1 to 48 characters. Needs Review is reserved.") }
        return try db.transaction {
            let current = try categories(folderID: folderID)
            guard current.revision == expectedRevision else { throw StoreFailure("Categories changed. Review the current list again.") }
            let fallback: String?
            switch catchAll {
            case .preserve: fallback = items.first { $0.id == current.catchAllID }?.id
            case .select(let id):
                guard id == nil || items.contains(where: { $0.id == id }) else { throw StoreFailure("Choose an approved catch-all folder.") }
                fallback = id
            }
            if current.items == items && current.catchAllID == fallback { return current }
            let removed = Set(current.items.map(\.id)).subtracting(items.map(\.id))
            if !removed.isEmpty {
                let assigned = try assignments(folderID: folderID).values.compactMap(\.categoryID)
                let targets = try rules(folderID: folderID).map(\.categoryID)
                guard removed.isDisjoint(with: assigned + targets) else { throw StoreFailure("Reassign saved labels and update rules before removing a category they use.") }
            }
            if current.catchAllID != fallback {
                var record = try folder(folderID)
                record.settings.reviewCatchAllID = fallback
                try writeFolder(record)
            }
            let result = CategoryList(revision: current.revision + 1, items: items, catchAllID: fallback)
            try db.execute("UPDATE folders SET categories=?,category_revision=? WHERE id=?", [.blob(try encoded(items)), .integer(result.revision), .text(folderID)])
            return result
        }
    }

    func assignments(folderID: String) throws -> [String: SavedLabel] {
        let values = try db.rows("SELECT state FROM labels WHERE folder=?", [.text(folderID)]) { try $0.decode(SavedLabel.self, 0) }
        return Dictionary(uniqueKeysWithValues: values.map { ($0.fileID, $0) })
    }

    private func label(_ folder: String, _ file: String) throws -> (state: SavedLabel, writer: String?)? {
        try db.rows("SELECT state,writer FROM labels WHERE folder=? AND file=?", [.text(folder), .text(file)]) {
            (try $0.decode(SavedLabel.self, 0), $0.optionalText(1))
        }.first
    }

    private func write(_ state: SavedLabel, folder: String, writer: String?) throws {
        try db.execute("""
            INSERT INTO labels(folder,file,state,writer) VALUES(?,?,?,?)
            ON CONFLICT(folder,file) DO UPDATE SET state=excluded.state,writer=excluded.writer
            """, [.text(folder), .text(state.fileID), .blob(try encoded(state)), writer.map(SQLValue.text) ?? .null])
    }

    /// Read the live file version inside the same transaction as the draft and assignment checks.
    @discardableResult func save(batchID: String, folderID: String, categoryRevision: Int, edits: [LabelEdit],
                                 source: String = "Review", schedule: StoreScheduleCheck? = nil,
                                 currentVersion: (String) throws -> String?) throws -> Int {
        guard !batchID.isEmpty, Set(edits.map(\.fileID)).count == edits.count else { throw StoreFailure("Each file must appear once in a batch.") }
        let request = SaveRequest(categoryRevision: categoryRevision, source: source, edits: edits.sorted { $0.fileID < $1.fileID })
        let fingerprint = Data(SHA256.hash(data: try encoded(request)))
        return try db.transaction {
            if let receipt = try db.rows("SELECT fingerprint,count,undone FROM batches WHERE folder=? AND id=?", [.text(folderID), .text(batchID)], {
                ($0.data(0), $0.integer(1), $0.integer(2) != 0)
            }).first {
                guard receipt.0 == fingerprint else { throw StoreFailure("This batch was already used for a different selection.") }
                guard !receipt.2 else { throw StoreFailure("This batch was already undone. Start a new preview to save labels again.") }
                return receipt.1
            }
            let categories = try categories(folderID: folderID)
            guard categories.revision == categoryRevision else { throw StoreFailure("Categories changed. Preview the files again.") }
            let names = Dictionary(uniqueKeysWithValues: categories.items.map { ($0.id, $0.name) })
            if let schedule { try checkSchedule(schedule, folderID: folderID, edits: edits) }
            var batch = StoredBatch()
            for edit in edits {
                guard !edit.fileID.isEmpty, !edit.version.isEmpty, !edit.name.isEmpty,
                      try currentVersion(edit.fileID) == edit.version else { throw StoreFailure("\(edit.name) changed or is missing. Review the file again.") }
                if let categoryID = edit.categoryID, names[categoryID] == nil { throw StoreFailure("Choose an approved category for \(edit.name).") }
                let old = try label(folderID, edit.fileID)
                guard (old?.state.revision ?? 0) == edit.expectedRevision else { throw StoreFailure("The saved label for \(edit.name) changed. Review the file again.") }
                if schedule != nil && (old?.state.pinned == true || old?.state.categoryID != nil) { throw StoreFailure("A scheduled file already has a label or pin.") }
                let sameLabel = old?.state.categoryID == edit.categoryID && (old?.state.pinned ?? false) == edit.pinned
                if sameLabel && (old == nil || old?.state.version == edit.version) { continue }
                let saved = SavedLabel(fileID: edit.fileID, version: edit.version, name: edit.name, categoryID: edit.categoryID,
                                       pinned: edit.pinned, revision: edit.expectedRevision + 1)
                let display = HistoryChange(name: edit.name, before: old?.state.categoryID.flatMap { names[$0] },
                                            after: edit.categoryID.flatMap { names[$0] }, beforePinned: old?.state.pinned ?? false, afterPinned: edit.pinned)
                batch.changes.append(LabelChange(previous: old?.state, previousWriter: old?.writer, saved: saved, display: display))
                try write(saved, folder: folderID, writer: batchID)
            }
            if let schedule { try finishSchedule(schedule, folderID: folderID) }
            if !edits.isEmpty {
                try insertBatch(folderID, batchID, source: source, fingerprint: fingerprint, batch: batch, count: batch.changes.count)
            }
            return batch.changes.count
        }
    }

    private func insertBatch(_ folder: String, _ id: String, source: String, fingerprint: Data?, batch: StoredBatch, count: Int) throws {
        let now = Int(Date().timeIntervalSince1970 * 1_000_000)
        try db.execute("INSERT INTO batches(folder,id,created,source,fingerprint,changes,count) VALUES(?,?,?,?,?,?,?)",
                       [.text(folder), .text(id), .integer(now), .text(source), fingerprint.map(SQLValue.blob) ?? .null,
                        .blob(try encoded(batch)), .integer(count)])
    }

    func history(folderID: String) throws -> [HistoryBatch] {
        try db.rows("SELECT id,created,source,undone,changes FROM batches WHERE folder=? AND count>0 ORDER BY created DESC,rowid DESC", [.text(folderID)]) {
            let data = try $0.decode(StoredBatch.self, 4)
            let undone = $0.integer(3) != 0
            return HistoryBatch(id: $0.text(0), date: Date(timeIntervalSince1970: Double($0.integer(1)) / 1_000_000),
                                source: $0.text(2), undone: undone, canUndo: !undone && !data.changes.isEmpty,
                                changes: data.handoff.map { [$0] } ?? data.changes.map(\.display))
        }
    }

    func recordHandoff(folderID: String, keeper: String, candidate: String) throws {
        let display = HistoryChange(name: candidate, before: "Keeper: \(keeper)", after: "Shown in Finder", beforePinned: false, afterPinned: false)
        try insertBatch(folderID, UUID().uuidString, source: "Finder handoff", fingerprint: nil, batch: StoredBatch(handoff: display), count: 1)
    }

    @discardableResult func undo(batchID: String, folderID: String) throws -> Int {
        try db.transaction {
            guard let (batch, undone) = try db.rows("SELECT changes,undone FROM batches WHERE folder=? AND id=?", [.text(folderID), .text(batchID)], {
                (try $0.decode(StoredBatch.self, 0), $0.integer(1) != 0)
            }).first else { throw StoreFailure("Could not find this batch.") }
            if undone { return 0 }
            guard !batch.changes.isEmpty else { throw StoreFailure("This history entry has no saved labels to undo.") }
            let approved = Set(try categories(folderID: folderID).items.map(\.id))
            for change in batch.changes.reversed() {
                let saved = change.saved
                guard let current = try label(folderID, saved.fileID), current.writer == batchID else {
                    throw StoreFailure("A later edit changed \(saved.name). Undo that edit first. This batch is still saved.")
                }
                if let category = change.previous?.categoryID, !approved.contains(category) {
                    throw StoreFailure("The previous category for \(saved.name) was removed. This batch is still saved.")
                }
                // Keep a revision even when Undo restores an unassigned file. Older drafts must remain stale.
                let restored = SavedLabel(fileID: saved.fileID, version: change.previous?.version ?? saved.version,
                                          name: change.previous?.name ?? saved.name, categoryID: change.previous?.categoryID,
                                          pinned: change.previous?.pinned ?? false, revision: current.state.revision + 1)
                try write(restored, folder: folderID, writer: change.previousWriter)
            }
            try db.execute("UPDATE batches SET undone=1 WHERE folder=? AND id=?", [.text(folderID), .text(batchID)])
            return batch.changes.count
        }
    }

    func rules(folderID: String) throws -> [FolderRule] {
        try db.rows("SELECT rule FROM rules WHERE folder=? ORDER BY id", [.text(folderID)]) { try $0.decode(FolderRule.self, 0) }
    }

    private func rule(_ folderID: String, _ ruleID: String) throws -> FolderRule {
        guard let rule = try db.rows("SELECT rule FROM rules WHERE folder=? AND id=?", [.text(folderID), .text(ruleID)], {
            try $0.decode(FolderRule.self, 0)
        }).first else { throw StoreFailure("The rule was removed. Review the current rules.") }
        return rule
    }

    private func writeRule(_ folderID: String, _ rule: FolderRule) throws {
        try db.execute("""
            INSERT INTO rules(folder,id,rule) VALUES(?,?,?) ON CONFLICT(folder,id) DO UPDATE SET rule=excluded.rule
            """, [.text(folderID), .text(rule.id), .blob(try encoded(rule))])
    }

    /// Saving a rule draft clears its schedule. A separate approval starts scheduled use.
    func saveRule(folderID: String, rule input: FolderRule) throws {
        var rule = input
        rule.name = input.name.trimmingCharacters(in: .whitespacesAndNewlines)
        rule.nameContains = input.nameContains.trimmingCharacters(in: .whitespacesAndNewlines)
        rule.fileExtension = input.fileExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        if rule.fileExtension.hasPrefix(".") { rule.fileExtension.removeFirst() }
        guard !rule.id.isEmpty, !rule.name.isEmpty, rule.fileExtension.rangeOfCharacter(from: CharacterSet(charactersIn: "/.")) == nil,
              (rule.minimumBytes ?? 0) >= 0, (rule.minimumAgeDays ?? 0) >= 0,
              !rule.nameContains.isEmpty || !rule.fileExtension.isEmpty || rule.minimumBytes != nil || rule.minimumAgeDays != nil else {
            throw StoreFailure("Enter a rule name and at least one valid condition.")
        }
        rule.scheduleMinutes = nil
        rule.lastRun = nil
        try db.transaction {
            guard try categories(folderID: folderID).items.contains(where: { $0.id == rule.categoryID }) else { throw StoreFailure("Choose an approved category for this rule.") }
            try writeRule(folderID, rule)
        }
    }

    func setSchedule(folderID: String, ruleID: String, minutes: Int?, expectedRule: FolderRule? = nil, expectedGraceDays: Int? = nil) throws {
        try db.transaction {
            var rule = try rule(folderID, ruleID)
            if let expectedRule, rule != expectedRule { throw StoreFailure("The rule changed. Test it again before enabling the schedule.") }
            if let minutes {
                guard minutes > 0 else { throw StoreFailure("The schedule interval must be positive.") }
                let scope = try folder(folderID)
                guard scope.bookmark != nil else { throw StoreFailure("Choose the folder again before enabling a schedule.") }
                guard !scope.settings.paused else { throw StoreFailure("Resume the folder before enabling a schedule.") }
                if let expectedGraceDays, expectedGraceDays != scope.settings.graceDays {
                    throw StoreFailure("The grace period changed. Review the schedule again.")
                }
            }
            rule.scheduleMinutes = minutes
            rule.lastRun = minutes == nil ? nil : Date()
            try writeRule(folderID, rule)
        }
    }

    func deleteRule(folderID: String, ruleID: String) throws {
        try db.execute("DELETE FROM rules WHERE folder=? AND id=?", [.text(folderID), .text(ruleID)])
    }

    private func checkSchedule(_ check: StoreScheduleCheck, folderID: String, edits: [LabelEdit]) throws {
        let approvedFolder = try folder(folderID)
        guard approvedFolder == check.folder, approvedFolder.bookmark != nil, !approvedFolder.settings.paused,
              check.readyCount >= 0, !check.dueRuleIDs.isEmpty,
              try rules(folderID: folderID) == check.rules else { throw StoreFailure("The folder or its schedules changed. Check the schedules again.") }
        let due = check.rules.filter { rule in
            guard check.dueRuleIDs.contains(rule.id), let interval = rule.scheduleMinutes, let last = rule.lastRun else { return false }
            return check.checkedAt.timeIntervalSince(last) >= Double(interval) * 60
        }
        let destinations = Set(due.map(\.categoryID))
        guard Set(due.map(\.id)) == check.dueRuleIDs,
              edits.allSatisfy({ !$0.pinned && $0.categoryID.map(destinations.contains) == true }) else {
            throw StoreFailure("The schedule is not due or its approved action changed.")
        }
    }

    private func finishSchedule(_ check: StoreScheduleCheck, folderID: String) throws {
        for var rule in check.rules where check.dueRuleIDs.contains(rule.id) {
            rule.lastRun = check.checkedAt
            try writeRule(folderID, rule)
        }
        var folder = check.folder
        folder.settings.lastCheck = check.checkedAt
        folder.settings.readyCount = check.readyCount
        try writeFolder(folder)
    }
}

struct FinderPathMark: Codable, Equatable {
    let id: String
    let original: String
    var path: String
    var bookmark: Data?
    var protected: Bool
}

extension Store {
    func finderPaths(folderID: String) throws -> [String: FinderPathMark] {
        let rows = try db.rows("SELECT state FROM finder_paths WHERE folder=?", [.text(folderID)]) {
            try $0.decode(FinderPathMark.self, 0)
        }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    }

    func saveFinderPaths(_ marks: [FinderPathMark], folderID: String) throws {
        guard !marks.isEmpty else { return }
        try db.transaction {
            for mark in marks {
                try db.execute("INSERT OR REPLACE INTO finder_paths(folder,file,state) VALUES(?,?,?)",
                               [.text(folderID), .text(mark.id), .blob(try encoded(mark))])
            }
        }
    }
}
