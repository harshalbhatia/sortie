import AppKit
import Foundation

extension FinderModel {
    // Track only the identities of loose files seen in the owner's chosen folder.
    // A minimal bookmark lets the index find a later manual move without scanning projects.
    func refreshLocations() {
        guard let root, let id = folderID, !accessLost, let store else { return }
        do {
            let previous = try store.finderPaths(folderID: id)
            let loose = Dictionary(uniqueKeysWithValues: inventory.files.map { ($0.id, root.appendingPathComponent($0.filename)) })
            var latest: [String: FinderReceiptRow] = [:]
            for batch in history.sorted(by: { $0.date < $1.date }) {
                for row in batch.rows where [.moved, .trashed, .restored, .blocked, .uncertain].contains(row.status) {
                    latest[row.id] = row
                }
            }
            var updates: [FinderPathMark] = []
            var observed: [String: String] = [:]
            var protected = Set<String>()
            var details: [String] = []
            let prefix = root.standardizedFileURL.path + "/"
            for fileID in Set(previous.keys).union(loose.keys).union(latest.keys) {
                let prior = previous[fileID]
                let operation = latest[fileID]
                let expected = operation.flatMap { row -> URL? in
                    row.status == .restored ? row.restoredLocation : row.destination
                }
                var current = loose[fileID]
                // The top-level inventory can predate a subsequent commit or external edit.
                if let url = current, !sameFile(fileID, at: url, beneath: prefix) { current = nil }
                if current == nil, let expected, sameFile(fileID, at: expected, beneath: prefix) { current = expected }
                if current == nil, let data = prior?.bookmark {
                    var stale = false
                    if let resolved = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting],
                                               relativeTo: nil, bookmarkDataIsStale: &stale),
                       sameFile(fileID, at: resolved, beneath: prefix) { current = resolved }
                }
                guard let current else { continue }
                let path = current.path
                let manuallyMoved = expected.map { $0.path != path } ?? prior.map { $0.path != path } ?? false
                let restored = operation?.status == .restored
                let held = manuallyMoved || restored || prior?.protected == true
                let original = prior?.original ?? operation?.source.path ?? path
                var mark = FinderPathMark(id: fileID, original: original, path: path, bookmark: prior?.bookmark, protected: held)
                if mark.bookmark == nil || mark.path != prior?.path {
                    mark.bookmark = try? current.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
                }
                if mark != prior { updates.append(mark) }
                observed[fileID] = path
                if held {
                    protected.insert(fileID)
                    details.append(path + (restored && !manuallyMoved ? " · restored by you" : " · placed by you"))
                }
            }
            if let known = smart.state(folderID: id)?.protected {
                for (fid, reason) in known where protected.insert(fid).inserted { details.append(reason) }
            }
            try store.saveFinderPaths(updates, folderID: id)
            actualPaths = observed
            protectedIDs = protected
            protectedFiles = details.sorted()
        } catch { status = error.localizedDescription }
    }

    private func sameFile(_ id: String, at url: URL, beneath prefix: String) -> Bool {
        guard url.isFileURL, url.standardizedFileURL.path.hasPrefix(prefix) else { return false }
        return (try? LocalFolder.withFolder(url.deletingLastPathComponent()) { folder in
            try folder.inspect(url.lastPathComponent).id == id
        }) == true
    }

    func searchFiles(_ query: String) -> [FinderSearchItem] {
        var all: [String: (name: String, path: String, old: String, terms: String)] = [:]
        if let root {
            for file in inventory.files {
                let path = root.appendingPathComponent(file.filename).path
                all[file.id] = (file.filename, path, path, path)
            }
        }
        for batch in history.sorted(by: { $0.date < $1.date }) {
            for row in batch.rows {
                let source = row.source.path, target = row.destination?.path
                let location: String
                switch row.status {
                case .moved, .trashed, .blocked: location = target ?? source
                case .restored: location = row.restoredLocation.path
                default: location = source
                }
                let prior = all[row.id]
                let name = row.status == .restored ? row.restoredLocation.lastPathComponent : row.filename
                all[row.id] = (name, location, prior?.old ?? source, [prior?.terms ?? "", source, target ?? "", location].joined(separator: "\n"))
            }
        }
        for (id,path) in actualPaths {
            let prior = all[id]
            all[id] = (URL(fileURLWithPath: path).lastPathComponent, path, prior?.old ?? path, (prior?.terms ?? "") + "\n" + path)
        }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return all.compactMap { id, info in
            guard term.isEmpty || info.terms.localizedCaseInsensitiveContains(term) || info.name.localizedCaseInsensitiveContains(term) else { return nil }
            return FinderSearchItem(id: id, name: info.name, path: info.path, oldPath: info.old)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func revealFiledCopy(_ reference: FiledCopyReference) {
        guard let root, !accessLost else { return }
        let url = root.appendingPathComponent(reference.category).appendingPathComponent(reference.filename)
        guard actualPaths[reference.id] == url.path,
              sameFile(reference.id, at: url, beneath: root.standardizedFileURL.path + "/") else {
            status = "The filed copy changed location. Scan again."
            return
        }
        reveal(path: url.path)
    }

    func reveal(path: String) {
        guard let root, !accessLost, !path.isEmpty else { status = "Reconnect the folder to reveal a file."; return }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let knownTrash = history.contains { batch in batch.rows.contains { $0.status == .trashed && $0.destination?.standardizedFileURL == url } }
        guard url.path.hasPrefix(root.standardizedFileURL.path + "/") || knownTrash else { status = "This path is outside the selected folder."; return }
        guard FileManager.default.fileExists(atPath: url.path) else { status = "That recorded path is no longer available in Finder."; return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
