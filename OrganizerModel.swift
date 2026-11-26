import AppKit
import SwiftUI

enum OrganizerPage { case welcome, scope, categories, review, browse, history }
enum OrganizerSheet: String, Identifiable {
    case add, rename, merge, remove, category, excerpt, preview, discard, settings, revoke, filter, search, recent
    var id: Self { self }
}
enum OrganizerPanel { case commands, shortcuts }

struct FileDraft {
    var category: String?
    var evidence: String
    var pinned = false
    var included = false
    var stale = false
}

struct DraftChange {
    let fileID: String
    let previous: FileDraft
    let filter: String?
}

@MainActor final class OrganizerModel: ObservableObject {
    @Published var page: OrganizerPage = .welcome
    @Published var sheet: OrganizerSheet?
    @Published var panel: OrganizerPanel?
    @Published var toolsMode: FolderToolMode?
    @Published var status = ""
    @Published var busy = false
    @Published var committing = false
    @Published var canReviewNow = false
    @Published var reviewRequested = false
    private var freshGrant = false
    var settingsBaseline: (days: Int, excerpts: Bool, bare: Bool)?
    @Published var confirmed = false
    @Published var root: URL?
    @Published var folder: FolderRecord?
    @Published var recent: [FolderRecord] = []
    @Published var categoryList = CategoryList(revision: 0, items: [])
    @Published var categories: [StoreCategory] = []
    @Published var categoryIndex = 0
    @Published var saved: [String: SavedLabel] = [:]
    @Published var history: [HistoryBatch] = []
    @Published var historyIndex = 0
    @Published var files: [ScannedFile] = []
    @Published var skipped: [String: Int] = [:]
    @Published var drafts: [String: FileDraft] = [:]
    @Published var selected: String?
    @Published var filter: String?
    @Published var search = ""
    @Published var textInput = ""
    @Published var optionIndex = 0
    @Published var previewPage = 0
    @Published var previewPages = 0
    @Published var previewData: Data?
    @Published var previewMessage = ""
    @Published var draftChanges: [DraftChange] = []
    @Published var receipt: String?
    @Published var batchID = UUID().uuidString
    @Published var bareKeys = !UserDefaults.standard.bool(forKey: "disableBareLetters") {
        didSet { UserDefaults.standard.set(!bareKeys, forKey: "disableBareLetters") }
    }
    @Published var graceDays = 3
    @Published var allowExcerpts = true
    @Published var panelQuery = ""
    @Published var panelIndex = 0
    @Published var sheetError = ""
    @Published var menuRefresh = UUID()
    private(set) var store: Store?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var sampleText: [String: String] = [:]
    private var rules: [FolderRule] = []
    private var draftRevisions: [String: Int] = [:]
    private var draftCategoryRevision = 0
    static let sampleID = "sortie-bundled-examples"
    static let unassigned = "@unassigned"
    var isSample: Bool { folder?.id == Self.sampleID }
    var folderName: String { isSample ? "Sample files" : root?.lastPathComponent ?? "Folder" }
    var folderPath: String { isSample ? "Bundled sample files" : root?.path ?? "" }
    var focusedFile: ScannedFile? { selected.flatMap { id in files.first { $0.id == id } } }
    var selectedCount: Int { drafts.values.filter { $0.included && $0.category != nil && !$0.stale }.count }
    var currentCategory: StoreCategory? { categories.indices.contains(categoryIndex) ? categories[categoryIndex] : nil }
    var currentBatch: HistoryBatch? { history.indices.contains(historyIndex) ? history[historyIndex] : nil }
    var visibleFiles: [ScannedFile] {
        files.filter { file in
            let label = categoryFor(file)
            return (filter == nil || (label ?? Self.unassigned) == filter) &&
                (search.isEmpty || file.filename.localizedCaseInsensitiveContains(search))
        }
    }
    func categoryFor(_ file: ScannedFile) -> String? {
        if page == .review { return drafts[file.id]?.category }
        guard let label = saved[file.id], label.version == file.version else { return nil }
        return label.categoryID
    }
    func label(_ id: String?) -> String {
        categoryList.items.first { $0.id == id }?.name ?? "Needs review"
    }

    init(store override: Store? = nil) {
        do { store = try override ?? Store(); try loadRecent() }
        catch { status = error.localizedDescription }
    }
    func loadRecent() throws { recent = try store?.folders().filter { $0.bookmark != nil && $0.id != Self.sampleID } ?? [] }
    func refresh() {
        guard let folder, let store else { return }
        do {
            saved = try store.assignments(folderID: folder.id)
            history = try store.history(folderID: folder.id)
            rules = try store.rules(folderID: folder.id)
            try loadRecent()
            if let updated = recent.first(where: { $0.id == folder.id }) { self.folder = updated }
            menuRefresh = UUID()
        } catch { status = error.localizedDescription }
    }
    func path(_ file: ScannedFile) -> String {
        isSample ? "Sample files/" + file.filename : root?.appendingPathComponent(file.filename).path ?? file.filename
    }
    func chooseFolder() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true; picker.canChooseFiles = false
        picker.allowsMultipleSelection = false; picker.prompt = "Choose folder"
        guard picker.runModal() == .OK, let url = picker.url else { return }
        do {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            try LocalFolder.check(url)
            let id = try LocalFolder.folderID(url)
            let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                includingResourceValuesForKeys: nil, relativeTo: nil)
            let prior = try store?.folders().first { $0.id == id }
            openScope(FolderRecord(id: id, path: url.path, bookmark: bookmark, settings: prior?.settings ?? FolderSettings()), url: url, newGrant: true)
        } catch { status = error.localizedDescription }
    }
    func openRecent(_ item: FolderRecord) {
        guard let data = item.bookmark else { status = "Choose this folder again to restore access."; return }
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            guard !stale, try LocalFolder.folderID(url) == item.id else { throw Problem("Folder access expired. Choose this folder again.") }
            closeSheet()
            openScope(item, url: url)
        } catch { closeSheet(); status = error.localizedDescription }
    }
    func openScope(_ item: FolderRecord, url: URL?, newGrant: Bool = false) {
        cancelWork()
        root = url; folder = item; confirmed = false; freshGrant = newGrant
        files = []; drafts = [:]; history = []; saved = [:]; categoryList = CategoryList(revision: 0, items: [])
        categories = []; draftChanges = []; skipped = [:]; receipt = nil; filter = nil; search = ""; selected = nil
        graceDays = item.settings.graceDays; allowExcerpts = item.settings.excerptsAllowed
        page = .scope; status = ""
    }
    func samplePreview(_ filename: String, placeholder: String = "This sample contains no preview text.") -> String {
        let content = sampleText[filename] ?? ""
        return content.isEmpty ? placeholder : content
    }
    func trySamples() {
        guard let store else { status = "The local label store is unavailable."; return }
        do {
            guard let url = Bundle.main.url(forResource: "examples", withExtension: "json") else { throw Problem("The bundled sample files are missing.") }
            struct Example: Decodable { let sample: Sample }
            let data = try JSONDecoder().decode([Example].self, from: Data(contentsOf: url))
            sampleText = Dictionary(uniqueKeysWithValues: data.map { ($0.sample.filename, $0.sample.excerpt) })
            let item = try store.folders().first { $0.id == Self.sampleID } ?? FolderRecord(id: Self.sampleID, path: "Bundled sample files", bookmark: nil)
            openScope(item, url: nil)
            confirmed = true
            startScan()
        } catch { status = error.localizedDescription }
    }
    func begin(_ message: String, work: @escaping @MainActor (UUID) async throws -> Void) {
        guard !busy else { return }
        let run = UUID()
        generation = run; busy = true; status = message
        task = Task {
            do { try await work(run) }
            catch where Task.isCancelled { }
            catch { if generation == run { status = error.localizedDescription } }
            if generation == run { busy = false; task = nil }
        }
    }
    func stillCurrent(_ id: UUID) throws {
        try Task.checkCancellation()
        guard generation == id else { throw CancellationError() }
    }
    func cancelWork() {
        generation = UUID(); task?.cancel(); task = nil; busy = false; canReviewNow = false; reviewRequested = false
    }
    func startScan() {
        guard confirmed, var item = folder, let store else { return }
        let location = root
        begin("Reading top-level names and types…") { [self] run in
            item.settings.graceDays = graceDays
            item.settings.excerptsAllowed = allowExcerpts
            item = try store.approveScope(item, newGrant: freshGrant)
            freshGrant = false
            folder = item
            graceDays = item.settings.graceDays; allowExcerpts = item.settings.excerptsAllowed
            if let location {
                let grace = Double(graceDays) * 86_400
                let expectedID = item.id
                let scanner = Task.detached { try LocalFolder.scan(location, gracePeriod: grace, expectedFolderID: expectedID) }
                let result = try await withTaskCancellationHandler { try await scanner.value } onCancel: { scanner.cancel() }
                try stillCurrent(run)
                files = result.files; skipped = result.skipped
            } else {
                files = sampleText.keys.sorted().map { name in
                    ScannedFile(id: name, version: "sample-v1", filename: name, size: Int64(sampleText[name]?.utf8.count ?? 0), modified: Date(timeIntervalSince1970: 0), folderID: Self.sampleID)
                }
            }
            let prior = try store.assignments(folderID: item.id)
            let ready = files.filter { file in
                guard let old = prior[file.id], old.version == file.version else { return true }
                return old.categoryID == nil && !old.pinned
            }.count
            item = try store.recordScan(scope: item, at: Date(), readyCount: ready)
            folder = item
            allowExcerpts = item.settings.excerptsAllowed
            categoryList = try store.categories(folderID: item.id)
            refresh()
            guard !files.isEmpty else { status = "No eligible files in this folder. See the skipped files below or change the grace period in Settings."; return }
            if !categoryList.items.isEmpty {
                categories = categoryList.items
                page = .browse; selected = visibleFiles.first?.id
                status = "Saved categories are available. Start a preview to review this scan."
            } else {
                var names = Classifier.defaults
                var note = "Use these starting categories or edit the list."
                if Classifier.isAvailable {
                    status = "Proposing categories from file names and types…"
                    do {
                        let result = try await Classifier.suggest(files.prefix(8).map { Sample(filename: $0.filename, excerpt: "") })
                        let clean = cleanNames(result)
                        if !clean.isEmpty { names = clean; note = "Apple’s local model proposed these categories from file names." }
                    } catch { note = "Category suggestions are unavailable. Edit these starting categories." }
                } else { note = "The on-device model is unavailable. You can create categories and assign files manually." }
                try stillCurrent(run)
                categories = names.map { StoreCategory(name: $0) }
                categoryIndex = 0; page = .categories; status = note
            }
        }
    }
    func cleanNames(_ names: [String]) -> [String] {
        var result = [String]()
        for raw in names {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, name.count <= 48, name.caseInsensitiveCompare(Classifier.review) != .orderedSame,
               !result.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }), result.count < 24 { result.append(name) }
        }
        return result
    }
    func approveAndClassify() {
        guard let folder, let store, !categories.isEmpty else { return }
        do {
            categoryList = try store.approve(folderID: folder.id, categories: categories, expectedRevision: categoryList.revision)
            classify()
        } catch { status = error.localizedDescription }
    }
    func classify() {
        refresh()
        let choices = categoryList.items
        guard let approvedFolder = folder, let store else { return }
        let expectedID = approvedFolder.id
        let revision = categoryList.revision
        let priorLabels = saved
        let priorRules = rules
        let location = root
        let grace = Double(graceDays) * 86_400
        guard !choices.isEmpty else { status = "Add a category before you review files."; return }
        begin("Checking saved labels and rules…") { [self] run in
            if let location {
                _ = try store.approveScope(approvedFolder)
                let scanner = Task.detached { try LocalFolder.scan(location, gracePeriod: grace, expectedFolderID: expectedID) }
                let scan = try await withTaskCancellationHandler { try await scanner.value } onCancel: { scanner.cancel() }
                try stillCurrent(run)
                files = scan.files; skipped = scan.skipped
            }
            guard !files.isEmpty else { page = .scope; status = "No eligible files. Check the grace period and skipped files."; return }
            var result = [String: FileDraft]()
            let available = Classifier.isAvailable
            canReviewNow = available; reviewRequested = false
            defer { if generation == run { canReviewNow = false; reviewRequested = false } }
            var failed = 0
            for (i, file) in files.enumerated() {
                try stillCurrent(run)
                if !reviewRequested && (available || i.isMultiple(of: 32)) { status = "Reviewing file \(i + 1) of \(files.count)…" }
                let previous = priorLabels[file.id]
                let draft: FileDraft
                if let previous, previous.version == file.version, previous.pinned, previous.categoryID == nil || choices.contains(where: { $0.id == previous.categoryID }) {
                    draft = FileDraft(category: previous.categoryID, evidence: previous.categoryID == nil ? "Your saved correction leaves this file unassigned." : "Your saved correction pins this category.", pinned: true)
                } else if let previous, previous.version != file.version {
                    draft = FileDraft(evidence: "The file changed since its label was saved. Choose a category to review this version.")
                } else {
                    switch RuleEngine.match(file, rules: priorRules) {
                    case .category(let id) where choices.contains(where: { $0.id == id }):
                        draft = FileDraft(category: id, evidence: "An approved folder rule matched the file metadata.", included: id != previous?.categoryID)
                    case .conflict:
                        draft = FileDraft(evidence: "Matching rules assign different categories. Choose a category.")
                    default:
                        if available && !reviewRequested {
                            do {
                                let decision = try await Classifier.decision(Sample(filename: file.filename, excerpt: ""), categories: choices.map(\.name))
                                let id = choices.first { $0.name == decision.category }?.id
                                draft = FileDraft(category: id, evidence: decision.evidence, included: id != nil && id != previous?.categoryID)
                            } catch {
                                failed += 1
                                draft = FileDraft(category: previous?.categoryID, evidence: "A local suggestion is unavailable. Choose a category.")
                            }
                        } else {
                            let evidence = reviewRequested ? "Model preview stopped before this file. Choose a category manually." : "The on-device model is unavailable. Choose a category manually."
                            draft = FileDraft(category: previous?.categoryID, evidence: evidence)
                        }
                    }
                }
                result[file.id] = draft
                if i.isMultiple(of: 32) { await Task.yield() }
            }
            try stillCurrent(run)
            drafts = result; draftChanges = []; batchID = UUID().uuidString
            draftRevisions = priorLabels.mapValues(\.revision); draftCategoryRevision = revision
            filter = nil; search = ""; selected = files.first?.id; page = .review; receipt = nil
            status = reviewRequested ? "Partial preview ready. You can assign the remaining files manually." : failed > 0 ? "The model could not suggest a category for \(failed) files. You can assign them manually." : "Review the evidence before saving your labels."
        }
    }
    func selectStep(_ step: Int) {
        if panel != nil { panelIndex = bounded(panelIndex + step, count: panelCommands.count); return }
        if sheet != nil { optionIndex = bounded(optionIndex + step, count: options.count); return }
        switch page {
        case .categories: categoryIndex = bounded(categoryIndex + step, count: categories.count)
        case .history: historyIndex = bounded(historyIndex + step, count: history.count)
        default:
            let list = visibleFiles
            guard !list.isEmpty else { selected = nil; return }
            let index = list.firstIndex { $0.id == selected } ?? (step < 0 ? list.count : -1)
            selected = list[bounded(index + step, count: list.count)].id
        }
    }
    func bounded(_ index: Int, count: Int) -> Int { max(0, min(index, count - 1)) }
    func stage(category: String?, evidence: String? = nil, pinned: Bool? = nil, included: Bool, advance: Bool) {
        guard let file = focusedFile, var row = drafts[file.id], !row.stale else { return }
        let list = visibleFiles
        let index = list.firstIndex { $0.id == file.id }
        draftChanges.append(DraftChange(fileID: file.id, previous: row, filter: filter))
        row.category = category; row.included = included
        if let evidence { row.evidence = evidence }
        if let pinned { row.pinned = pinned }
        drafts[file.id] = row
        if advance, let index { selected = list.dropFirst(index + 1).first?.id }
        if selected == nil { status = "End of this list. \(selectedCount) labels selected for saving." }
    }
    func toggle(_ file: ScannedFile) {
        selected = file.id
        guard let row = drafts[file.id], row.category != nil, !row.stale else { return }
        stage(category: row.category, included: !row.included, advance: false)
    }
    func undoDraft() {
        guard let edit = draftChanges.popLast(), drafts[edit.fileID]?.stale != true else { return }
        drafts[edit.fileID] = edit.previous; filter = edit.filter; selected = edit.fileID; status = "Draft decision undone."
    }
    func save() {
        guard !busy, let folder, let store else { return }
        let chosen = files.filter { drafts[$0.id]?.included == true && drafts[$0.id]?.category != nil && drafts[$0.id]?.stale == false }
        guard !chosen.isEmpty else { return }
        let location = root
        let indexed = Dictionary(uniqueKeysWithValues: chosen.map { ($0.id, $0) })
        let edits = chosen.compactMap { file -> LabelEdit? in
            guard let row = drafts[file.id] else { return nil }
            return LabelEdit(fileID: file.id, version: file.version, name: file.filename, categoryID: row.category, pinned: row.pinned,
                             expectedRevision: draftRevisions[file.id] ?? 0)
        }
        let committingID = batchID
        let revision = draftCategoryRevision
        let total = files.count
        committing = true
        begin("Saving the selected labels…") { [self] _ in
            defer { committing = false }
            do {
                let count = try await Task.detached {
                    try store.save(batchID: committingID, folderID: folder.id, categoryRevision: revision, edits: edits) { id in
                        guard let file = indexed[id] else { return nil }
                        if let location { guard (try? LocalFolder.verifiedURL(file, in: location)) != nil else { return nil } }
                        return file.version
                    }
                }.value
                receipt = count == 0 ? nil : committingID; drafts = [:]; draftChanges = []
                filter = nil; search = ""; refresh(); page = .browse; selected = files.first?.id
                status = "\(count) \(count == 1 ? "label" : "labels") saved · \(total - chosen.count) left out of this batch."
            } catch {
                if let location {
                    let stale = await Task.detached { chosen.filter { (try? LocalFolder.verifiedURL($0, in: location)) == nil } }.value
                    for file in stale {
                        drafts[file.id]?.included = false; drafts[file.id]?.stale = true
                        drafts[file.id]?.evidence = "The file changed or disappeared. Scan the folder again."
                    }
                    if let selected, drafts[selected]?.stale == true { self.selected = visibleFiles.first { drafts[$0.id]?.stale == false }?.id }
                }
                status = error.localizedDescription
            }
        }
    }
    func undoSaved() {
        guard let id = page == .history ? currentBatch?.id : receipt, let folder, let store else { return }
        do {
            let count = try store.undo(batchID: id, folderID: folder.id)
            receipt = nil; refresh(); status = "Restored \(count) previous labels."
        } catch { status = error.localizedDescription }
    }
    func goHome() {
        cancelWork(); page = .welcome; root = nil; folder = nil; selected = nil
        drafts = [:]; files = []; sampleText = [:]; draftChanges = []; receipt = nil; status = ""
        try? loadRecent()
    }
}
