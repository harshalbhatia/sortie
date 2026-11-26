import Foundation

enum RuleMatch: Equatable {
    case none
    case category(String)
    case conflict
}

enum RuleEngine {
    static func match(_ file: ScannedFile, rules: [FolderRule], now: Date = Date()) -> RuleMatch {
        let matches = rules.filter { $0.matches(name: file.filename, byteCount: file.size, modified: file.modified, now: now) }
        guard let target = matches.first?.categoryID else { return .none }
        return matches.allSatisfy { $0.categoryID == target } ? .category(target) : .conflict
    }

    /// Only stable, unassigned items can be filed by automation. A conflicting
    /// manual rule also keeps the file out of an unattended run.
    static func edits(files: [ScannedFile], rules: [FolderRule], eligibleIDs: Set<String>,
                      labels: [String: SavedLabel], categories: CategoryList, now: Date) -> [LabelEdit] {
        let active = rules.filter { eligibleIDs.contains($0.id) }
        let allowed = Set(categories.items.map(\.id))
        return files.compactMap { file in
            let old = labels[file.id]
            guard old?.pinned != true, old?.categoryID == nil,
                  case let .category(category) = match(file, rules: rules, now: now),
                  allowed.contains(category), match(file, rules: active, now: now) == .category(category) else { return nil }
            return LabelEdit(fileID: file.id, version: file.version, name: file.filename, categoryID: category,
                             pinned: false, expectedRevision: old?.revision ?? 0)
        }
    }
}

enum FolderScheduler {
    static let didSave = Notification.Name("SortieRulesDidSave")

    // Retained by the application task. macOS suspends this during sleep.
    // The first tick after wake or launch reconciles any missed interval once.
    static func run() async {
        while !Task.isCancelled {
            if let store = try? Store(), let folders = try? store.folders() {
                for folder in folders where !folder.settings.paused {
                    guard !Task.isCancelled else { return }
                    do {
                        if try tick(folder, store: store) {
                            await MainActor.run { NotificationCenter.default.post(name: didSave, object: folder.id) }
                        }
                    } catch {
                        // Never log a path, filename or model input. A failed pass
                        // leaves lastRun unchanged and is eligible for a later retry.
                        await MainActor.run {
                            NotificationCenter.default.post(name: Notification.Name("SortieRuleCheckFailed"), object: folder.id)
                        }
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    static func tick(_ folder: FolderRecord, store: Store, now: Date = Date()) throws -> Bool {
        guard !folder.settings.paused, let bookmark = folder.bookmark else { return false }
        let rules = try store.rules(folderID: folder.id)
        let due = Set(rules.filter { rule in
            guard let interval = rule.scheduleMinutes, interval > 0, let last = rule.lastRun else { return false }
            return now.timeIntervalSince(last) >= Double(interval) * 60
        }.map(\.id))
        guard !due.isEmpty else { return false }
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale, url.startAccessingSecurityScopedResource() else { throw Problem("Choose the folder again to resume its schedule.") }
        defer { url.stopAccessingSecurityScopedResource() }
        guard try LocalFolder.folderID(url) == folder.id else { throw Problem("Folder identity changed.") }
        let inventory = try LocalFolder.scan(url, gracePeriod: TimeInterval(folder.settings.graceDays) * 86400, expectedFolderID: folder.id)
        let labels = try store.assignments(folderID: folder.id)
        let categories = try store.categories(folderID: folder.id)
        let edits = RuleEngine.edits(files: inventory.files, rules: rules, eligibleIDs: due, labels: labels, categories: categories, now: now)
        let byID = Dictionary(uniqueKeysWithValues: inventory.files.map { ($0.id, $0) })
        let remaining = inventory.files.filter { labels[$0.id]?.categoryID == nil && labels[$0.id]?.pinned != true }.count - edits.count
        let check = StoreScheduleCheck(folder: folder, rules: rules, dueRuleIDs: due, checkedAt: now, readyCount: max(0, remaining))
        _ = try store.save(batchID: UUID().uuidString, folderID: folder.id, categoryRevision: categories.revision,
                           edits: edits, source: "Scheduled rule", schedule: check) { id in
            guard let file = byID[id], (try? LocalFolder.verifiedURL(file, in: url)) != nil else { return nil }
            return file.version
        }
        return true
    }
}
