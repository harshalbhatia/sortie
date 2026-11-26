import Darwin
import Foundation
import PDFKit
import UniformTypeIdentifiers

struct ScannedFile: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let version: String
    let filename: String
    let size: Int64
    let modified: Date
    let folderID: String
}

struct FolderInventory: Sendable {
    var files: [ScannedFile] = []
    var skipped: [String: Int] = [:]
    var protectedFolders: [String] = []
}

enum FolderSkip: String, LocalizedError {
    case hidden = "Hidden items"
    case directory = "Subfolders"
    case package = "Packages"
    case link = "Links and aliases"
    case partial = "Incomplete downloads"
    case provider = "Cloud or provider items"
    case special = "Other file types"
    case mounted = "Other volumes"
    case recent = "Recently changed"
    case unavailable = "Unavailable metadata or access"
    case changed = "Changed or missing files"

    var errorDescription: String? { rawValue + ". Scan the folder again." }
}

enum LocalFolder {
    static let textTypes: Set<String> = ["txt", "md", "csv", "tsv", "log", "json", "yaml", "yml", "xml"]
    private static let imageTypes: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "gif", "webp", "bmp"]

    static func check(_ root: URL) throws {
        try withFolder(root) { _ in }
    }

    static func folderID(_ root: URL) throws -> String {
        try withFolder(root) { $0.id }
    }

    static func scan(_ root: URL, gracePeriod: TimeInterval = 0, expectedFolderID: String? = nil) throws -> FolderInventory {
        try withFolder(root) { folder in
            guard expectedFolderID == nil || expectedFolderID == folder.id else {
                throw Problem("The selected folder changed. Choose it again.")
            }
            var result = FolderInventory()
            let cutoff = Date().addingTimeInterval(-max(0, gracePeriod))
            let fd = dup(folder.fd)
            guard fd >= 0 else { throw FolderSkip.unavailable }
            guard let directory = fdopendir(fd) else {
                close(fd)
                throw Problem("Could not list the selected folder. Choose it again.")
            }
            defer { closedir(directory) }
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { throw Problem("Folder access stopped during the scan. Choose the folder again.") }
                    break
                }
                guard let name = withUnsafeBytes(of: entry.pointee.d_name, {
                    String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
                }) else {
                    result.skipped[FolderSkip.unavailable.rawValue, default: 0] += 1
                    continue
                }
                if name == "." || name == ".." { continue }
                do {
                    // Use the directory entry before any lookup that could cross a mounted subfolder.
                    if entry.pointee.d_type == DT_DIR {
                        if !name.hasPrefix(".") { result.protectedFolders.append(name) }
                        throw OpenFolder.isPackageName(name) ? FolderSkip.package : FolderSkip.directory
                    }
                    let file = try folder.inspect(name)
                    guard gracePeriod <= 0 || file.modified <= cutoff else { throw FolderSkip.recent }
                    result.files.append(file)
                } catch let reason as FolderSkip {
                    result.skipped[reason.rawValue, default: 0] += 1
                }
            }
            // The second pass catches files that changed while we collected the inventory.
            var seen = Set<String>()
            result.files = try result.files.filter {
                try Task.checkCancellation()
                guard folder.stillNames($0) else {
                    result.skipped[FolderSkip.changed.rawValue, default: 0] += 1
                    return false
                }
                return seen.insert($0.id).inserted
            }
            result.files.sort { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending }
            result.protectedFolders.sort { $0.localizedStandardCompare($1) == .orderedAscending }
            return result
        }
    }

    static func verifiedURL(_ file: ScannedFile, in root: URL) throws -> URL {
        try withVerifiedURL(file, in: root) { $0 }
    }

    static func withVerifiedURL<T>(_ file: ScannedFile, in root: URL, perform: (URL) throws -> T) throws -> T {
        try withFolder(root) { folder in
            try folder.verify(file)
            return try perform(root.appendingPathComponent(file.filename))
        }
    }

    static func previewData(_ file: ScannedFile, in root: URL) throws -> Data {
        let ext = (file.filename as NSString).pathExtension.lowercased()
        guard textTypes.contains(ext) || imageTypes.contains(ext) || ext == "pdf" else {
            throw Problem("Preview supports local text, PDF and image files. Reveal this file in Finder.")
        }
        guard file.size <= 16 * 1024 * 1024 else { throw Problem("Preview supports files up to 16 MiB. Reveal this file in Finder.") }
        return try withFolder(root) { folder in
            try folder.withContent(file) { try $0.readExactly(Int(file.size)) }
        }
    }

    static func excerpt(_ file: ScannedFile, in root: URL) throws -> String {
        let ext = (file.filename as NSString).pathExtension.lowercased()
        guard textTypes.contains(ext) || ext == "pdf" else {
            throw Problem("Excerpts support local text and PDF files. Choose a category or leave this file for later.")
        }
        let isPDF = ext == "pdf"
        guard !isPDF || file.size <= 2_000_000 else { throw Problem("This PDF exceeds the 2 MB excerpt limit.") }
        let data = try withFolder(root) { folder in
            try folder.withContent(file) { try $0.readExactly(Int(min(file.size, isPDF ? 2_000_000 : 4_096))) }
        }
        let text: String?
        if isPDF {
            let page = PDFDocument(data: data)?.page(at: 0)
            let characters = min(800, page?.numberOfCharacters ?? 0)
            text = characters > 0 ? page?.selection(for: NSRange(location: 0, length: characters))?.string : nil
        } else {
            // The byte bound can cut through the last UTF-8 character.
            text = (0...min(3, data.count)).lazy.compactMap { String(data: data.dropLast($0), encoding: .utf8) }.first
        }
        guard let text, !text.utf8.contains(0) else { throw Problem("This file has no readable text excerpt.") }
        let passage = String(text.prefix(800)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !passage.isEmpty else { throw Problem("This file has no readable text excerpt.") }
        return passage
    }

    // These closures are synchronous. The thread's I/O policy stays in force until every read finishes.
    static func withFolder<T>(_ root: URL, perform: (OpenFolder) throws -> T) throws -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        guard previous >= 0, setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw Problem("Could not prevent downloads for this scan.")
        }
        defer { _ = setiopolicy_np(type, IOPOL_SCOPE_THREAD, previous) }

        let atime = getiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD)
        guard atime >= 0, setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD, IOPOL_ATIME_UPDATES_OFF) == 0 else {
            throw Problem("Could not protect file access dates for this scan.")
        }
        defer { _ = setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD, atime) }

        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let folder = try OpenFolder(root)
        let result = try perform(folder)
        try folder.checkRoot()
        return result
    }
}

struct OpenFolder {
    let url: URL
    let handle: FileHandle
    let device: dev_t
    let volume: String
    let id: String
    var fd: Int32 { handle.fileDescriptor }

    init(_ url: URL) throws {
        let components = url.pathComponents
        guard url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost",
              components.first == "/", !components.contains(".."),
              !components.contains(where: Self.isProviderComponent),
              !components.contains(where: Self.isPackageName) else {
            throw Problem("Choose a local folder outside packages and sync folders.")
        }
        try Self.checkCachedMount(for: url.path)
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Problem("Choose the original folder. Check its location and read access.") }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)

        var mount = statfs()
        var info = stat()
        guard fstatfs(fd, &mount) == 0, mount.f_flags & UInt32(MNT_LOCAL) != 0,
              withUnsafeBytes(of: mount.f_fstypename, { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }) == "apfs",
              fstat(fd, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
              !FileManager.default.isUbiquitousItem(at: url) else {
            throw Problem("Choose a downloaded folder on a local APFS disk.")
        }
        let attributes = try Self.attributeNames(fd)
        let folderFlags = try Self.finderFlags(fd, attributes: attributes)
        guard !attributes.contains(where: Self.isProviderAttribute),
              !Self.isAlias(folderFlags), folderFlags & 0x2000 == 0 else {
            throw Problem("Choose a local folder outside providers, packages and aliases.")
        }
        self.url = url
        device = info.st_dev
        // ATTR_VOL_UUID is stable across remounts. st_dev is for checks during this scan only.
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.volattr = ATTR_VOL_INFO | UInt32(ATTR_VOL_UUID)
        var bytes = [UInt8](repeating: 0, count: 20)
        guard fgetattrlist(fd, &request, &bytes, bytes.count, 0) == 0,
              bytes.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) == bytes.count,
              bytes.suffix(16).contains(where: { $0 != 0 }) else {
            throw Problem("Could not identify this local volume.")
        }
        volume = NSUUID(uuidBytes: Array(bytes.suffix(16))).uuidString
        id = Self.identity(info, volume: volume)
    }

    // MNT_NOWAIT reads the kernel mount table without calling a remote file server.
    // Check again with fstatfs once the no-follow directory descriptor is open.
    private static func checkCachedMount(for path: String) throws {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { throw FolderSkip.unavailable }
        var mounts = Array(repeating: statfs(), count: Int(count) + 1)
        let bytes = Int32(mounts.count * MemoryLayout<statfs>.stride)
        let found = getfsstat(&mounts, bytes, MNT_NOWAIT)
        guard found > 0, found < mounts.count else { throw FolderSkip.unavailable }
        var longest = -1
        var localAPFS = false
        for mount in mounts.prefix(Int(found)) {
            let point = withUnsafeBytes(of: mount.f_mntonname) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            guard point.count > longest, point == "/" || path == point || path.hasPrefix(point + "/") else { continue }
            longest = point.count
            let type = withUnsafeBytes(of: mount.f_fstypename) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            localAPFS = mount.f_flags & UInt32(MNT_LOCAL) != 0 && type == "apfs"
        }
        guard localAPFS else { throw Problem("Choose a folder on a local APFS disk.") }
    }

    static func isPackageName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return !ext.isEmpty && (UTType(filenameExtension: ext)?.conforms(to: .package) == true ||
            ["app", "bundle", "framework", "photoslibrary", "photolibrary", "xcodeproj", "xcworkspace"].contains(ext))
    }

    static func isProviderComponent(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["cloudstorage", "mobile documents", ".fileprovider", "file provider storage", "dropbox",
                "onedrive", "google drive", "googledrive", "box sync", "icloud drive"].contains(lower)
            || ["onedrive - ", "dropbox (", "google drive (", "googledrive-"].contains(where: lower.hasPrefix)
    }

    static func isProviderAttribute(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["com.apple.fileprovider", "com.apple.file-provider", "com.apple.icloud", "com.apple.ubiquity"].contains(where: lower.hasPrefix)
    }

    static func attributeNames(_ fd: Int32) throws -> [String] {
        let count = flistxattr(fd, nil, 0, 0)
        guard (0...65536).contains(count) else { throw FolderSkip.unavailable }
        guard count > 0 else { return [] }
        var names = [CChar](repeating: 0, count: count)
        guard flistxattr(fd, &names, count, 0) == count else { throw FolderSkip.changed }
        return try names.withUnsafeBytes { buffer in
            try buffer.split(separator: 0).map {
                guard let name = String(bytes: $0, encoding: .utf8) else { throw FolderSkip.unavailable }
                return name
            }
        }
    }

    private static func finderFlags(_ fd: Int32, attributes: [String]) throws -> UInt16 {
        guard attributes.contains("com.apple.FinderInfo") else { return 0 }
        var data = [UInt8](repeating: 0, count: 32)
        guard fgetxattr(fd, "com.apple.FinderInfo", &data, data.count, 0, 0) == data.count else { throw FolderSkip.unavailable }
        return UInt16(data[8]) << 8 | UInt16(data[9])
    }

    private static func isAlias(_ flags: UInt16) -> Bool { flags & 0x8000 != 0 }

    private static func identity(_ info: stat, volume: String) -> String {
        "\(volume)/\(info.st_ino)/\(info.st_birthtimespec.tv_sec).\(info.st_birthtimespec.tv_nsec)"
    }

    private static func version(_ info: stat) -> String {
        "\(info.st_size)/\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)/\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    func checkRoot() throws {
        let current = open(url.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard current >= 0 else { throw FolderSkip.changed }
        defer { close(current) }
        var info = stat()
        guard fstat(current, &info) == 0, info.st_dev == device, Self.identity(info, volume: volume) == id,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { throw FolderSkip.changed }
    }

    func inspect(_ name: String) throws -> ScannedFile {
        guard Self.validName(name) else { throw FolderSkip.unavailable }
        let ext = (name as NSString).pathExtension.lowercased()
        if ["download", "crdownload", "part", "partial", "opdownload", "filepart"].contains(ext) { throw FolderSkip.partial }
        if ext == "icloud" { throw FolderSkip.provider }
        if name.hasPrefix(".") { throw FolderSkip.hidden }
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw FolderSkip.changed }
        if info.st_dev != device { throw FolderSkip.mounted }
        if info.st_flags & UInt32(SF_DATALESS) != 0 { throw FolderSkip.provider }
        if info.st_flags & UInt32(UF_HIDDEN) != 0 { throw FolderSkip.hidden }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: throw FolderSkip.link
        case S_IFDIR: throw Self.isPackageName(name) ? FolderSkip.package : FolderSkip.directory
        case S_IFREG: break
        default: throw FolderSkip.special
        }
        // A hard link can name an object outside the chosen folder.
        if info.st_nlink != 1 || ext == "alias" { throw FolderSkip.link }
        guard faccessat(fd, name, R_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 else { throw FolderSkip.unavailable }
        let child = openat(fd, name, O_EVTONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw FolderSkip.unavailable }
        defer { close(child) }
        let attributes = try Self.attributeNames(child)
        if attributes.contains(where: Self.isProviderAttribute) { throw FolderSkip.provider }
        let flags = try Self.finderFlags(child, attributes: attributes)
        if Self.isAlias(flags) { throw FolderSkip.link }
        if flags & 0x4000 != 0 { throw FolderSkip.hidden }
        let file = ScannedFile(id: Self.identity(info, volume: volume), version: Self.version(info), filename: name,
                               size: info.st_size, modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                                    + Double(info.st_mtimespec.tv_nsec) / 1e9), folderID: id)
        try verifyDescriptor(child, file)
        return file
    }

    private func matches(_ info: stat, _ file: ScannedFile) -> Bool {
        file.folderID == id && info.st_dev == device && info.st_mode & S_IFMT == S_IFREG &&
            info.st_nlink == 1 && info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0 &&
            file.size == info.st_size && file.id == Self.identity(info, volume: volume) && file.version == Self.version(info)
    }

    func stillNames(_ file: ScannedFile) -> Bool {
        var info = stat()
        return Self.validName(file.filename) && fstatat(fd, file.filename, &info, AT_SYMLINK_NOFOLLOW) == 0 && matches(info, file)
    }

    func verify(_ file: ScannedFile) throws {
        try checkRoot()
        guard try inspect(file.filename) == file, stillNames(file) else { throw FolderSkip.changed }
    }

    func verifyDescriptor(_ fd: Int32, _ file: ScannedFile) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, matches(info, file) else { throw FolderSkip.changed }
    }

    func withContent<T>(_ file: ScannedFile, perform: (FileHandle) throws -> T) throws -> T {
        try verify(file)
        let child = openat(fd, file.filename, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw FolderSkip.unavailable }
        let input = FileHandle(fileDescriptor: child, closeOnDealloc: true)
        try verifyDescriptor(child, file)
        let result = try perform(input)
        try verifyDescriptor(child, file)
        guard stillNames(file) else { throw FolderSkip.changed }
        return result
    }
}

extension FileHandle {
    func readExactly(_ count: Int) throws -> Data {
        if count == 0 { return Data() }
        var data = Data()
        while data.count < count {
            try Task.checkCancellation()
            guard let chunk = try read(upToCount: min(128 * 1024, count - data.count)), !chunk.isEmpty else { throw FolderSkip.changed }
            data.append(chunk)
        }
        return data
    }
}
