import Foundation
import AppKit

enum FolderToolMode { case rules, duplicates }
enum ToolStep { case home, draft, allowCompare, comparing, sets, approveSchedule, approveApply, approveDelete }

@MainActor final class FolderToolsModel: ObservableObject {
    let mode: FolderToolMode
    let folder: FolderRecord
    let root: URL
    let store: Store
    @Published private(set) var files: [ScannedFile]
    @Published private(set) var vocabulary: CategoryList
    @Published var step: ToolStep = .home
    @Published private(set) var rules: [FolderRule] = []
    @Published var ruleIndex = 0
    @Published var title = ""
    @Published var token = ""
    @Published var ext = ""
    @Published var days = ""
    @Published var bytes = ""
    @Published var target = ""
    @Published var preview: [LabelEdit]?
    @Published var interval = 60
    @Published var message = ""
    @Published var sets: [[ScannedFile]] = []
    @Published var groupIndex = 0
    @Published var copyIndex = 0
    @Published var keeper: ScannedFile?
    @Published var palette = false
    @Published var query = ""
    private var job: Task<Void, Never>?
    private var editedRuleID: String?

    init(mode: FolderToolMode, folder: FolderRecord, root: URL, files: [ScannedFile], categories: CategoryList, store: Store) {
        self.mode = mode; self.folder = folder; self.root = root; self.files = files
        self.vocabulary = categories; self.store = store
    }

    var rule: FolderRule? { rules.indices.contains(ruleIndex) ? rules[ruleIndex] : nil }
    var group: [ScannedFile] { sets.indices.contains(groupIndex) ? sets[groupIndex] : [] }
    var copy: ScannedFile? { group.indices.contains(copyIndex) ? group[copyIndex] : nil }
    var other: ScannedFile? {
        guard let keeper else { return nil }
        if let copy, copy.id != keeper.id { return copy }
        return group.count == 2 ? group.first { $0.id != keeper.id } : nil
    }

    func reload() throws {
        vocabulary = try store.categories(folderID: folder.id)
        rules = try store.rules(folderID: folder.id)
        ruleIndex = min(max(0, rules.count - 1), ruleIndex)
    }
    func checked(_ action: () throws -> Void) {
        do { try action() } catch { message = error.localizedDescription }
    }

    func beginRule(edit: Bool) {
        guard !vocabulary.items.isEmpty else { message = "Approve at least one category first."; return }
        let existing = edit ? rule : nil
        editedRuleID = existing?.id
        title = existing?.name ?? ""; token = existing?.nameContains ?? ""; ext = existing?.fileExtension ?? ""
        days = existing?.minimumAgeDays.map(String.init) ?? ""; bytes = existing?.minimumBytes.map(String.init) ?? ""
        target = existing?.categoryID ?? vocabulary.items[0].id
        message = ""; preview = nil; step = .draft
    }

    func draft() throws -> FolderRule {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = ext.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let age = Int(days); let size = Int64(bytes)
        guard !name.isEmpty, vocabulary.items.contains(where: { $0.id == target }),
              days.isEmpty || age.map({ (0...36500).contains($0) }) == true,
              bytes.isEmpty || size.map({ $0 >= 0 }) == true,
              !text.isEmpty || !suffix.isEmpty || age != nil || size != nil else {
            throw Problem("Enter a rule name, category, and at least one valid condition. Use whole numbers for days and bytes.")
        }
        return FolderRule(id: editedRuleID ?? UUID().uuidString, name: name, categoryID: target, nameContains: text,
                          fileExtension: suffix, minimumBytes: size, minimumAgeDays: age)
    }

    private func matches(_ test: FolderRule) throws -> [LabelEdit] {
        let all = rules.filter { $0.id != test.id } + [test]
        return try RuleEngine.edits(files: files, rules: all, eligibleIDs: [test.id],
                  labels: store.assignments(folderID: folder.id), categories: vocabulary, now: Date())
    }

    func testDraft() { checked {
        preview = try matches(draft())
        message = "\(preview?.count ?? 0) eligible files. Pinned, assigned and conflicting files are skipped."
    } }
    func saveRule() { checked {
        guard preview != nil else { throw Problem("Test the current conditions first.") }
        let saved = try draft()
        try store.saveRule(folderID: folder.id, rule: saved)
        try reload()
        ruleIndex = rules.firstIndex { $0.id == saved.id } ?? 0
        preview = nil; step = .home; message = "Rule saved for manual use. Scheduling requires separate approval."
    } }
    func chooseRule(_ delta: Int) {
        ruleIndex = max(0, min(rules.count - 1, ruleIndex + delta)); message = ""
    }
    func previewManual() { checked {
        guard let rule else { return }
        preview = try matches(rule); step = .approveApply; message = ""
    } }
    func applyManual() { checked {
        guard let original = rule, let preview else { return }
        let currentRules = try store.rules(folderID: folder.id)
        guard currentRules == rules else { throw Problem("Rules changed. Close and reopen the rule preview.") }
        let selected = Set(preview.map(\.fileID))
        let edits = try matches(original).filter { selected.contains($0.fileID) }
        guard edits.count == selected.count else { throw Problem("This selection changed. Test the rule again.") }
        let indexed = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0) })
        let n = try store.save(batchID: UUID().uuidString, folderID: folder.id, categoryRevision: vocabulary.revision,
                               edits: edits, source: "Rule · " + original.name) { id in
            guard let f = indexed[id], (try? LocalFolder.verifiedURL(f, in: root)) != nil else { return nil }
            return f.version
        }
        self.preview = nil; step = .home; message = "\(n) labels saved. Finder paths are unchanged."
    } }
    func saveSchedule() { checked {
        guard let rule else { return }
        try store.setSchedule(folderID: folder.id, ruleID: rule.id, minutes: interval,
                              expectedRule: rule, expectedGraceDays: folder.settings.graceDays)
        try reload(); step = .home; message = "Schedule enabled while Sortie is running."
    } }
    func disableSchedule() { checked {
        guard let rule else { return }
        try store.setSchedule(folderID: folder.id, ruleID: rule.id, minutes: nil)
        try reload(); message = "Schedule paused."
    } }
    func deleteRule() { checked {
        guard let rule else { return }
        try store.deleteRule(folderID: folder.id, ruleID: rule.id)
        try reload(); step = .home; message = "Rule removed. Existing labels were preserved."
    } }
    func compare() {
        step = .comparing; message = ""; keeper = nil; groupIndex = 0; copyIndex = 0
        let url = root, scope = folder, database = store
        let worker = Task.detached(priority: .userInitiated) {
            guard let current = try database.folders().first(where: { $0.id == scope.id }),
                  current.bookmark == scope.bookmark else { throw Problem("Choose the folder again before comparing its contents.") }
            let inventory = try LocalFolder.scan(url, gracePeriod: Double(current.settings.graceDays) * 86_400, expectedFolderID: current.id)
            let groups = try LocalFolder.findDuplicates(in: url, files: inventory.files)
            return (inventory.files, groups)
        }
        job = Task {
            do {
                let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                files = result.0; sets = result.1; step = .sets
                message = sets.isEmpty ? "No verified exact copies among the eligible files." : "Select the copy to keep."
            } catch {
                guard !Task.isCancelled else { return }
                step = .home; message = error.localizedDescription
            }
        }
    }
    func changeGroup(_ delta: Int) {
        groupIndex = max(0, min(sets.count - 1, groupIndex + delta)); copyIndex = 0; keeper = nil; message = ""
    }
    func selectCopy(_ delta: Int) { copyIndex = max(0, min(group.count - 1, copyIndex + delta)) }
    func reveal() {
        guard let kept = keeper, let candidate = other else { return }
        let url = root
        let worker = Task.detached(priority: .userInitiated) { try LocalFolder.verifiedDuplicateURL(keeper: kept, other: candidate, in: url) }
        step = .comparing; message = "Verifying both copies again…"
        job = Task {
            do {
                let target = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                _ = try LocalFolder.verifiedURL(kept, in: url)
                _ = try LocalFolder.verifiedURL(candidate, in: url)
                NSWorkspace.shared.activateFileViewerSelecting([target])
                try store.recordHandoff(folderID: folder.id, keeper: kept.filename, candidate: candidate.filename)
                message = "Revealed in Finder. You control Trash. Undo in this app covers labels only."; step = .sets
            } catch {
                guard !Task.isCancelled else { return }
                self.keeper = nil; sets = []; step = .home; message = "Handoff stopped. " + error.localizedDescription
            }
        }
    }
    func cancelWork() { job?.cancel(); job = nil }
}
