import CryptoKit
import Darwin
import Foundation

struct FiledCopyReference: Identifiable, Sendable {
    let id: String
    let category: String
    let filename: String
    var relativePath: String { category + "/" + filename }
}

struct FiledCopyMatch: Sendable {
    let original: FiledCopyReference
    let downloads: [ScannedFile]
}

struct DuplicateReport: Sendable {
    var exact: [[ScannedFile]] = []
    var contentOnly: [[ScannedFile]] = []
    var filed: [FiledCopyMatch] = []
    var skipped = 0
}

extension LocalFolder {
    static func findDuplicates(in root: URL, files: [ScannedFile]) throws -> [[ScannedFile]] {
        try duplicateReport(in: root, files: files).exact
    }

    static func duplicateReport(in root: URL, files: [ScannedFile], previouslyFiled: [FiledCopyReference] = []) throws -> DuplicateReport {
        try withFolder(root) { folder in
            var report = DuplicateReport()
            var skipped = Set<String>()
            let sizes = Dictionary(grouping: files, by: \.size)
            var hashes: [String: Data] = [:]
            for candidates in sizes.values where candidates.count > 1 {
                var seen = Set<String>()
                var buckets: [Data: [[ScannedFile]]] = [:]
                var metadata: [String: DuplicateMetadata] = [:]
                for file in candidates where seen.insert(file.id).inserted {
                    try Task.checkCancellation()
                    guard let digest = try? folder.withContent(file, perform: { handle in
                        metadata[file.id] = try? DuplicateMetadata(handle.fileDescriptor)
                        return try Self.digest(handle, size: file.size)
                    }) else { skipped.insert(file.id); continue }
                    hashes[file.id] = digest

                    var groups = buckets[digest] ?? []
                    var match: Int?
                    for i in groups.indices {
                        // A previous representative can change during a long scan.
                        guard let other = groups[i].first(where: folder.stillNames) else { continue }
                        do {
                            if try folder.compareBytes(other, file, rehash: false, checkMetadata: false) {
                                match = i; break
                            }
                        } catch { skipped.insert(file.id) }
                    }
                    if let match { groups[match].append(file) } else { groups.append([file]) }
                    buckets[digest] = groups
                }
                for group in buckets.values.joined() where group.count > 1 {
                    let current = group.filter { file in
                        if folder.stillNames(file) { return true }
                        skipped.insert(file.id); return false
                    }.sorted { $0.filename < $1.filename }
                    guard current.count > 1 else { continue }
                    let parts = Dictionary(grouping: current, by: { metadata[$0.id] })
                    for (key, files) in parts where key != nil && files.count > 1 { report.exact.append(files) }
                    if parts.count > 1 || parts.keys.contains(nil) { report.contentOnly.append(current) }
                }
            }
            try Task.checkCancellation()
            for (category, records) in Dictionary(grouping: previouslyFiled, by: \.category) {
                try Task.checkCancellation()
                guard OpenFolder.validName(category), !OpenFolder.isPackageName(category) else { continue }
                do {
                    var matches: [FiledCopyMatch] = []
                    try withFolder(root.appendingPathComponent(category, isDirectory: true)) { destination in
                        guard destination.device == folder.device else { throw FolderSkip.mounted }
                        for record in records {
                            try Task.checkCancellation()
                            guard OpenFolder.validName(record.filename),
                                  let original = try? destination.inspect(record.filename), original.id == record.id else {
                                skipped.insert(record.id); continue
                            }
                            guard let sameSize = sizes[original.size] else { continue }
                            guard let originalHash = try? destination.withContent(original, perform: { try digest($0, size: original.size) }) else {
                                skipped.insert(record.id); continue
                            }
                            var copies: [ScannedFile] = []
                            for file in sameSize where file.id != original.id {
                                try Task.checkCancellation()
                                if hashes[file.id] == nil {
                                    hashes[file.id] = try? folder.withContent(file) { try digest($0, size: file.size) }
                                }
                                guard let hash = hashes[file.id] else { skipped.insert(file.id); continue }
                                guard originalHash == hash else { continue }
                                do {
                                    if try folder.compareBytes(file, original, rehash: false, checkMetadata: false, otherFolder: destination) {
                                        copies.append(file)
                                    }
                                } catch { skipped.insert(file.id) }
                            }
                            if !copies.isEmpty {
                                matches.append(FiledCopyMatch(original: record, downloads: copies.sorted { $0.filename < $1.filename }))
                            }
                        }
                    }
                    report.filed.append(contentsOf: matches)
                } catch is CancellationError { throw CancellationError() }
                catch { skipped.formUnion(records.map(\.id)) }
            }
            try Task.checkCancellation()
            report.filed.sort { $0.original.relativePath < $1.original.relativePath }
            report.exact.sort { $0[0].filename < $1[0].filename }
            report.contentOnly.sort { $0[0].filename < $1[0].filename }
            report.skipped = skipped.count
            return report
        }
    }

    private static func digest(_ handle: FileHandle, size: Int64) throws -> Data {
        var hash = SHA256()
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            let chunk = try handle.readExactly(Int(min(128 * 1024, remaining)))
            hash.update(data: chunk)
            remaining -= Int64(chunk.count)
        }
        return Data(hash.finalize())
    }

    static func verifiedDuplicateURL(keeper: ScannedFile, other: ScannedFile, in root: URL) throws -> URL {
        try withVerifiedDuplicateURL(keeper: keeper, other: other, in: root) { $0 }
    }

    static func withVerifiedDuplicateURL<T>(keeper: ScannedFile, other: ScannedFile, in root: URL,
                                            perform: (URL) throws -> T) throws -> T {
        try withFolder(root) { folder in
            guard try folder.compareBytes(keeper, other, rehash: true) else {
                throw Problem("These copies no longer match. Compare the folder again.")
            }
            try folder.checkRoot()
            guard folder.stillNames(keeper), folder.stillNames(other) else { throw FolderSkip.changed }
            return try perform(root.appendingPathComponent(other.filename))
        }
    }
}

private struct DuplicateMetadata: Hashable {
    let user: uid_t
    let group: gid_t
    let mode: mode_t
    let flags: UInt32
    let attributes: [String: Data]

    private static let supportedAttributes: Set<String> = [
        "com.apple.provenance", "com.apple.quarantine", "com.apple.FinderInfo",
        "com.apple.metadata:kMDItemWhereFroms", "com.apple.metadata:_kMDItemUserTags"
    ]

    init(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_nlink == 1 else { throw FolderSkip.changed }
        user = info.st_uid
        group = info.st_gid
        mode = info.st_mode
        flags = info.st_flags

        // APFS reports ENOENT when no extended ACL exists. Reject ACLs and all other failures.
        if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(acl))
            throw FolderSkip.unavailable
        }
        guard errno == ENOENT else { throw FolderSkip.unavailable }

        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.fileattr = UInt32(ATTR_FILE_RSRCLENGTH)
        var fork = [UInt8](repeating: 0, count: 12)
        guard fgetattrlist(fd, &request, &fork, fork.count, 0) == 0,
              fork.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) == fork.count,
              fork.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }) == 0 else {
            throw FolderSkip.unavailable
        }
        var values: [String: Data] = [:]
        for name in try OpenFolder.attributeNames(fd) {
            guard Self.supportedAttributes.contains(name) else { throw FolderSkip.unavailable }
            let count = fgetxattr(fd, name, nil, 0, 0, 0)
            guard (0...65536).contains(count) else { throw FolderSkip.unavailable }
            var data = Data(count: count)
            guard data.withUnsafeMutableBytes({ fgetxattr(fd, name, $0.baseAddress, count, 0, 0) }) == count else {
                throw FolderSkip.changed
            }
            values[name] = data
        }
        attributes = values
    }
}

private extension OpenFolder {
    func compareBytes(_ first: ScannedFile, _ second: ScannedFile, rehash: Bool, checkMetadata: Bool = true, otherFolder: OpenFolder? = nil) throws -> Bool {
        guard first.id != second.id, first.size == second.size else { return false }
        return try withContent(first) { left in
            try (otherFolder ?? self).withContent(second) { right in
                if checkMetadata, try DuplicateMetadata(left.fileDescriptor) != DuplicateMetadata(right.fileDescriptor) { return false }
                var firstHash = SHA256()
                var secondHash = SHA256()
                var remaining = first.size
                while remaining > 0 {
                    try Task.checkCancellation()
                    let count = Int(min(128 * 1024, remaining))
                    let a = try left.readExactly(count)
                    let b = try right.readExactly(count)
                    guard a == b else { return false }
                    if rehash {
                        firstHash.update(data: a)
                        secondHash.update(data: b)
                    }
                    remaining -= Int64(count)
                }
                return !rehash || firstHash.finalize() == secondHash.finalize()
            }
        }
    }
}
