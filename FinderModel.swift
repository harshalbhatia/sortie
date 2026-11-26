import AppKit
import Foundation
import SwiftUI

struct FinderSearchItem: Identifiable {
    let id: String
    let name: String
    let path: String
    let oldPath: String
}

@MainActor final class FinderModel: ObservableObject {
    @Published var page = FinderPage.welcome {
        didSet { if oldValue == .spread && page != .spread { cancelDuplicateScan(); stopClassification() } }
    }
    @Published var root: URL?
    @Published var folder: FolderRecord?
    @Published var recentFolders: [FolderRecord] = []
    @Published var scopeConfirmed = false
    @Published var categories: [String] = []
    @Published var categoryExamples: [String: [String]] = [:]
    @Published var rows: [FinderDraftRow] = []
    @Published var protectedFolders: [String] = []
    @Published var protectedFiles: [String] = []
    @Published var skipCounts: [String: Int] = [:]
    @Published var history: [FinderReceipt] = []
    @Published var receipt: FinderReceipt?
    @Published var busy = false
    @Published var classifying = false
    @Published var status = ""
    @Published var accessLost = false
    @Published var copyReport = DuplicateReport()
    @Published var checkingCopies = false
    @Published var copyError: String?
    var duplicateGroups: [[ScannedFile]] { copyReport.exact }
    var duplicateTask: Task<Void, Never>?
    var copyRun = UUID()
    @Published var smartPresented = false
    @Published var canUndoDraft = false

    let smart: SmartOrganizeController
    let executor: FinderExecutor
    let defaults: UserDefaults
    var store: Store?
    var approved = CategoryList(revision: 0, items: [])
    var inventory = FolderInventory()
    var generation = UUID()
    var inference: Task<Void, Never>?
    var token = UUID()
    var keepers: [String: ScannedFile] = [:]
    var undoEdits: [(rows: [FinderDraftRow], keepers: [String: ScannedFile])] = []
    var committedLabels: [String: SavedLabel] = [:]
    var ownedCategoryNames = Set<String>()
    var actualPaths: [String: String] = [:]
    var protectedIDs = Set<String>()
    var isReconnect = false
    private var folderRead: Task<Void, Never>?
    var scopeHeld = false
    let modelEnabled: Bool
    static let lastFolderKey = "finder-spread.last-folder.v1"
    static let grantedKey = "finder-spread.picked-folders.v1"

    var canGoHome: Bool { !busy || folderRead != nil }
    var preferredRecent: FolderRecord? {
        let last = defaults.string(forKey: Self.lastFolderKey)
        return recentFolders.first { $0.id == last } ?? recentFolders.first
    }
    var folderID: String? { folder?.id }
    var waitingForDestinations: Bool { classifying && (approved.catchAllID != nil || !approved.instructions.isEmpty) }
    var lastCheck: Date? { folder.flatMap { smart.state(folderID: $0.id)?.lastCheck ?? $0.settings.lastCheck } }
    var canOfferSmart: Bool {
        guard let receipt, let folder, !receipt.scheduled, receipt.folderID == folder.id,
              !accessLost, !approved.matchingCategories.isEmpty, !smart.hasPolicy(folderID: folder.id) else { return false }
        return receipt.rows.contains { $0.status == .moved }
    }

    init(store: Store? = nil, executor: FinderExecutor = .shared, smart: SmartOrganizeController? = nil,
         defaults: UserDefaults = .standard, modelEnabled: Bool = Classifier.isAvailable) {
        self.executor = executor
        self.smart = smart ?? .shared
        self.defaults = defaults
        self.modelEnabled = modelEnabled
        do {
            self.store = try store ?? Store()
            try loadRecent()
        } catch { status = error.localizedDescription }
    }

    func loadRecent() throws {
        let accessible = Set(defaults.stringArray(forKey: Self.grantedKey) ?? [])
        recentFolders = try store?.folders().filter { accessible.contains($0.id) && $0.bookmark != nil } ?? []
    }

    func chooseFolder() { selectFolder(reconnecting: false) }
    func reconnect() { selectFolder(reconnecting: true) }

    private func selectFolder(reconnecting: Bool) {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = reconnecting ? root?.deletingLastPathComponent() : FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.prompt = reconnecting ? "Reconnect folder" : "Choose folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try prepareSelection(url, reconnecting: reconnecting) }
        catch { status = error.localizedDescription }
    }

    func prepareSelection(_ url: URL, reconnecting: Bool = false) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let id = try LocalFolder.folderID(url)
        if reconnecting && folderID != id { throw Problem("Choose the original folder. Its identity must match the saved folder.") }
        guard FileManager.default.isWritableFile(atPath: url.path) else { throw Problem("Choose a folder where you can move files.") }
        let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        let prior = try store?.folders().first { $0.id == id }
        let record = FolderRecord(id: id, path: url.path, bookmark: bookmark, settings: prior?.settings ?? FolderSettings())
        assignScope(record, url: url)
        isReconnect = reconnecting
        scopeConfirmed = false
        page = .scope
    }

    func goHome() {
        guard canGoHome else { return }
        folderRead?.cancel()
        folderRead = nil
        busy = false
        assignScope(nil, url: nil)
        page = .welcome
    }

    private func assignScope(_ record: FolderRecord?, url: URL?) {
        stopClassification()
        if scopeHeld { root?.stopAccessingSecurityScopedResource() }
        scopeHeld = url?.startAccessingSecurityScopedResource() ?? false
        root = url
        folder = record
        scopeConfirmed = false
        committedLabels = [:]
        rows = []; receipt = nil; history = []; inventory = FolderInventory()
        categories = []; approved = CategoryList(revision: 0, items: []); categoryExamples = [:]
        protectedFiles = []; protectedFolders = []; protectedIDs = []; actualPaths = [:]
        skipCounts = [:]; smartPresented = false
        resetDraft()
        isReconnect = false; accessLost = false; status = ""
    }

    func openRecent(_ record: FolderRecord) {
        guard !busy else { return }
        do {
            guard let bookmark = record.bookmark else { throw Problem("Reconnect this folder to review its files.") }
            var stale = false
            let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale)
            guard !stale, try LocalFolder.folderID(url) == record.id else { throw Problem("Reconnect the original folder to restore access.") }
            assignScope(record, url: url)
            scopeConfirmed = true
            defaults.set(record.id, forKey: Self.lastFolderKey)
            page = .attention
            readFolder(destination: .attention)
        } catch {
            assignScope(record, url: nil)
            accessLost = true; page = .attention; status = error.localizedDescription
            history = (try? executor.history(folderID: record.id)) ?? []
            smart.accessLost(record.id, status)
        }
    }

    func scanFolder() {
        guard scopeConfirmed, !busy, let folder, let store, root != nil else { return }
        do {
            self.folder = try store.approveScope(folder, newGrant: true)
            var granted = defaults.stringArray(forKey: Self.grantedKey) ?? []
            if !granted.contains(folder.id) { granted.append(folder.id) }
            defaults.set(granted, forKey: Self.grantedKey)
            defaults.set(folder.id, forKey: Self.lastFolderKey)
            try loadRecent()
            readFolder(destination: isReconnect ? .attention : .categories)
            isReconnect = false
        } catch { status = error.localizedDescription }
    }

    func work(_ message: String, _ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true; status = message
        Task {
            do { try await operation() } catch { status = error.localizedDescription }
            busy = false
        }
    }

    func readFolder(destination: FinderPage) {
        guard !busy, let root, let folder, let store else { return }
        stopClassification()
        status = "Reading \(root.lastPathComponent)…"
        busy = true
        folderRead = Task {
            defer {
                if !Task.isCancelled { busy = false; folderRead = nil }
            }
            do {
                try Task.checkCancellation()
                let executor = self.executor
                let scanTask = Task.detached {
                    let past = try executor.reconcile(root: root, folderID: folder.id)
                    return (try LocalFolder.scan(root, expectedFolderID: folder.id), past)
                }
                let (scan, past) = try await withTaskCancellationHandler { try await scanTask.value } onCancel: { scanTask.cancel() }
                try Task.checkCancellation()
                inventory = scan; skipCounts = scan.skipped; history = past.sorted { $0.date > $1.date }
                approved = try store.categories(folderID: folder.id)
                committedLabels = try store.assignments(folderID: folder.id)
                ownedCategoryNames = Set(history.flatMap(\.rows).compactMap { row -> String? in
                    guard [.moved,.restored,.blocked].contains(row.status), case .move(let name) = row.action else { return nil }
                    return FinderSuggestions.key(name)
                })
                protectedFolders = scan.protectedFolders.filter { !ownedCategoryNames.contains(FinderSuggestions.key($0)) }
                refreshLocations()
                self.folder = try store.recordScan(scope: folder, at: Date(), readyCount: scan.files.count)
                receipt = history.first
                let known = approved.items.map(\.name)
                categories = known.isEmpty ? FinderSuggestions.proposedNames(scan.files) : known
                if destination == .categories && known.isEmpty && modelEnabled && !scan.files.isEmpty {
                    let names = (try? await Classifier.suggest(scan.files.prefix(12).map { Sample(filename: $0.filename, excerpt: "") })) ?? []
                    try Task.checkCancellation()
                    for name in names where FinderExecutor.validCategory(name) && !categories.contains(where: { FinderSuggestions.key($0) == FinderSuggestions.key(name) }) && categories.count < 8 {
                        categories.append(name)
                    }
                }
                if categories.isEmpty { categories = ["Documents"] }
                if destination == .categories { offerDestinations() }
                setExamples()
                resetDraft()
                prepareRows()
                accessLost = false
                page = destination == .spread && approved.items.isEmpty ? .categories : destination
                status = scan.files.isEmpty ? "No eligible loose files in this folder." : ""
                if page == .spread { compareDuplicates(); beginClassification() }
                else if page == .attention { beginClassification() }
            } catch {
                guard !Task.isCancelled else { return }
                if (try? LocalFolder.folderID(root)) != folder.id {
                    accessLost = true; page = .attention
                    smart.accessLost(folder.id, error.localizedDescription)
                }
                status = error.localizedDescription
            }
        }
    }

    private func setExamples() {
        categoryExamples = [:]
        for category in categories {
            let matched = inventory.files.filter { FinderSuggestions.reviewMatch($0, names: [category]) != nil }.prefix(3).map(\.filename)
            categoryExamples[category] = matched
        }
    }

    // List new destinations for approval. Previously approved names remain checked.
    private func offerDestinations() {
        let blocked = Set(protectedFolders.map(FinderSuggestions.key))
        var seen = Set(categories.map(FinderSuggestions.key))
        let approvedNames = approved.items.map(\.name)
        let unmatched = inventory.files.filter { FinderSuggestions.reviewMatch($0, names: approvedNames) == nil }
        for name in FinderSuggestions.proposedNames(unmatched) {
            let key = FinderSuggestions.key(name)
            if !blocked.contains(key), seen.insert(key).inserted { categories.append(name) }
        }
        categories.removeAll { blocked.contains(FinderSuggestions.key($0)) }
    }
    var checkedDestinations: Set<String> {
        approved.items.isEmpty ? Set(categories) : Set(approved.items.map(\.name)).intersection(categories)
    }

    /// Shortcut numbers belong to a folder, including destinations temporarily unchecked in setup.
    func categoryKeys(for names: [String]) -> [String: Int] {
        let existing = folderID.flatMap { defaults.dictionary(forKey: "sortie.categoryKeys." + $0) as? [String: Int] } ?? [:]
        var slots = existing
        var next = (existing.values.max() ?? 0) + 1
        var result: [String: Int] = [:]
        for name in names {
            let key = FinderSuggestions.key(name)
            if slots[key] == nil { slots[key] = next; next += 1 }
            result[name] = slots[key]
        }
        return result
    }

    func rememberCategoryKeys(_ values: [String: Int]) {
        guard let folderID else { return }
        let defaultsKey = "sortie.categoryKeys." + folderID
        var saved = defaults.dictionary(forKey: defaultsKey) as? [String: Int] ?? [:]
        for (name, number) in values { saved[FinderSuggestions.key(name)] = number }
        defaults.set(saved, forKey: defaultsKey)
    }

    func reviewCategories() {
        guard !busy, !accessLost, folder != nil else { return }
        stopClassification()
        categories = approved.items.map(\.name)
        offerDestinations()
        setExamples()
        page = .categories
    }

    func approveCategories(_ names: [String], catchAll: String? = nil, instructions: [String: String]? = nil) {
        guard !busy, let id = folderID, let store, !names.isEmpty || catchAll != nil else { return }
        do {
            var cleaned = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let fallbackKey = catchAll.map { FinderSuggestions.key($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if let catchAll, !cleaned.contains(where: { FinderSuggestions.key($0) == fallbackKey }) {
                cleaned.append(catchAll.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            guard cleaned.allSatisfy({ FinderExecutor.validCategory($0) && $0.count <= 48 && FinderSuggestions.key($0) != FinderSuggestions.key(Classifier.review) }),
                  Set(cleaned.map(FinderSuggestions.key)).count == cleaned.count else { throw Problem("Use distinct folder names without path separators.") }
            let occupied = Set(protectedFolders.map(FinderSuggestions.key))
            if let conflict = cleaned.first(where: { occupied.contains(FinderSuggestions.key($0)) }) {
                throw Problem("“\(conflict)” is an existing protected folder. Choose a different category name.")
            }
            let chosen = cleaned.map { name in
                var item = approved.items.first { FinderSuggestions.key($0.name) == FinderSuggestions.key(name) } ?? StoreCategory(name: name)
                if let instructions {
                    let note = instructions[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    item.filingInstruction = note.isEmpty ? nil : note
                }
                if FinderSuggestions.key(name) == fallbackKey { item.filingInstruction = nil }
                return item
            }
            let fallback = chosen.first { FinderSuggestions.key($0.name) == fallbackKey }
            approved = try store.approve(folderID: id, categories: chosen, expectedRevision: approved.revision, catchAll: .select(fallback?.id))
            categories = approved.items.map(\.name); setExamples(); resetDraft(); prepareRows()
            receipt = nil; page = .spread; status = ""; compareDuplicates(); beginClassification()
        } catch { status = error.localizedDescription }
    }

    func refreshReview() {
        guard !busy, !accessLost else { return }
        readFolder(destination: .spread)
    }

    func openAttention() {
        guard !busy else { return }
        stopClassification()
        page = .attention
        if let id = folderID {
            history = (try? executor.history(folderID: id)) ?? history
            refreshLocations()
        }
    }

    func openSmartOrganize() {
        guard let id = folderID, canOfferSmart || smart.hasPolicy(folderID: id) else { return }
        smartPresented = true
    }

    func prepareRows() {
        let names = approved.matchingCategories.filter { $0.filingInstruction == nil }.map(\.name)
        let fallback = approved.catchAllName.flatMap { name in
            protectedFolders.contains(where: { FinderSuggestions.key($0) == FinderSuggestions.key(name) }) ? nil : name
        }
        rows = inventory.files.map { file in
            let label = committedLabels[file.id]
            let pinned = label?.pinned == true
            let protected = protectedIDs.contains(file.id)
            let name = label?.categoryID.flatMap { id in approved.items.first { $0.id == id }?.name }
            let known = FinderSuggestions.reviewMatch(file, names: names)
            let category = protected ? nil : pinned ? (label?.version == file.version ? name : nil) : known?.category
            let reason = protected ? "Its location was changed or restored. Review any further move by hand." :
                pinned ? "You set the destination for this file." : known?.evidence ?? "Choose a destination or leave this file here."
            return FinderDraftRow(file: file, category: category, evidence: reason, isPinned: pinned || protected,
                                  isStale: false, trash: false, catchAll: fallback)
        }
    }

    func beginClassification() {
        stopClassification()
        guard let root else { return }
        let labels = approved.matchingNames, run = generation
        guard !labels.isEmpty else { return }
        let useModel = modelEnabled && page == .spread
        let guide = FinderFilingGuide(approved.instructions)
        let hasGuide = !guide.instructions.isEmpty
        let ordinary = labels.filter { guide.instructions[$0] == nil }
        let canRefineDocument = labels.contains { !["documents", "pdfs"].contains(FinderSuggestions.key($0)) }
        let waiting = rows.filter { row in
            guard !row.isPinned, !row.isStale, !row.trash else { return false }
            if hasGuide { return true }
            let ext = (row.file.filename as NSString).pathExtension.lowercased()
            let readable = LocalFolder.textTypes.contains(ext) || ext == "pdf"
            let generic = row.category.map { ["documents", "pdfs"].contains(FinderSuggestions.key($0)) } ?? true
            return (row.category == nil && useModel) || (generic && readable && canRefineDocument)
        }
        let protectedPaths = Dictionary(uniqueKeysWithValues: protectedIDs.map { ($0, actualPaths[$0] ?? "") })
        let preferences = FinderFilingHistory(folderID: folderID ?? "", root: root, categories: approved.matchingCategories,
                                              receipts: history, pins: committedLabels, protectedPaths: protectedPaths)
        for i in rows.indices where !rows[i].isPinned && !rows[i].trash && !rows[i].isStale {
            if let learned = preferences.suggestion(for: rows[i].file, baseline: rows[i].category) {
                rows[i].category = learned.category == Classifier.review ? nil : learned.category
                rows[i].evidence = learned.evidence
                rows[i].usesFilingHistory = true
            }
        }
        guard !waiting.isEmpty else { return }
        classifying = true
        inference = Task { [weak self] in
            var modelAvailable = useModel
            for draft in waiting {
                let file = draft.file
                guard let self, generation == run, !Task.isCancelled else { return }
                do {
                    var result: FileDecision
                    var hasInstructionDecision = false
                    if hasGuide {
                        let sample = await guide.sample(for: file, root: root, readExcerpt: folder?.settings.excerptsAllowed == true)
                        try Task.checkCancellation()
                        var guided: FileDecision?
                        do {
                            let hint = modelAvailable ? preferences.suggestion(for: file, baseline: nil, includeDescribed: true) : nil
                            guided = try await guide.decision(sample, names: labels, useModel: modelAvailable, historyHint: hint)
                        }
                        catch {
                            try Task.checkCancellation()
                            modelAvailable = false
                            status = "The model stopped. Sortie is using local phrase matches."
                            guided = guide.literalDecision(sample)
                        }
                        if let guided { result = guided; hasInstructionDecision = true }
                        else if (draft.category == nil || ["documents","pdfs"].contains(FinderSuggestions.key(draft.category ?? ""))),
                                !FinderDocumentEvidence.isExampleOrInstruction(FinderDocumentEvidence.words(file.filename)),
                                let standard = FinderDocumentEvidence.contentDecision(sample.excerpt, names: ordinary) { result = standard }
                        else { continue }
                    } else {
                        let exact = await Task.detached(priority: .utility) {
                            FinderSuggestions.excerptMatch(file: file, root: root, names: labels)
                        }.value
                        try Task.checkCancellation()
                        if let exact { result = exact }
                        else if draft.category == nil && modelAvailable {
                            result = try await FinderSuggestions.localDecision(for: file, root: root, names: labels)
                        } else { continue }
                    }
                    try Task.checkCancellation()
                    guard generation == run else { return }
                    guard let i = rows.firstIndex(where: { $0.id == file.id }), !rows[i].isPinned, !rows[i].trash else { continue }
                    let learned = hasInstructionDecision ? nil : preferences.suggestion(for: file, baseline: result.category)
                    if let learned { result = learned }
                    let current = (try? LocalFolder.verifiedURL(file, in: root)) != nil
                    rows[i].category = current && labels.contains(result.category) ? result.category : nil
                    rows[i].usesFilingHistory = learned != nil || result.usedHistoryHint
                    if hasInstructionDecision && result.category == Classifier.review { rows[i].catchAll = nil }
                    rows[i].isStale = !current
                    rows[i].evidence = current ? result.evidence : "File changed. Scan again before moving it."
                } catch {
                    if Task.isCancelled || generation != run { return }
                    modelAvailable = false
                    self.status = "The model stopped. Local file rules are still available."
                }
            }
            guard let self, generation == run else { return }
            classifying = false; inference = nil
        }
    }

    func stopClassification() {
        generation = UUID(); inference?.cancel(); inference = nil; classifying = false
    }

    func resetDraft() {
        cancelDuplicateScan(); copyReport = DuplicateReport(); copyError = nil
        token = UUID(); keepers = [:]; undoEdits = []; canUndoDraft = false
    }
}
