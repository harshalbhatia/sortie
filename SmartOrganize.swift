import AppKit
import Darwin
import Foundation
import UserNotifications

struct SmartMove: Identifiable, Sendable {
    let file: ScannedFile
    let category: String
    var origin = FinderFilingFeedback.Origin.automatic
    var id: String { file.id }
}

struct SmartBacklog: Sendable {
    let folderID: String
    let generation: UUID
    let moves: [SmartMove]
    let eligible: [ScannedFile]
}

private final class SmartPolicyDisk {
    let url: URL
    let lock: Int32

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        url = directory.appendingPathComponent("SmartOrganize-v1.json")
        let fd = open(directory.appendingPathComponent("SmartOrganize.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Problem("Cannot open the local Smart Organize policy store.") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw Problem("Another copy of Sortie is managing Smart Organize.")
        }
        lock = fd
    }
    deinit { Darwin.close(lock) }

    func load() throws -> [String: SmartFolderState] {
        do {
            let policies = try JSONDecoder().decode([String: SmartFolderState].self, from: Data(contentsOf: url))
            for (id, policy) in policies {
                guard id == policy.folderID, !id.isEmpty, policy.timing.valid,
                      (1...24).contains(policy.allowed.count),
                      policy.allowed.allSatisfy({ SmartFolderState.safeName($0.name) && FinderExecutor.validCategory($0.name) }),
                      Set(policy.allowed.map { FinderSuggestions.key($0.name) }).count == policy.allowed.count else {
                    throw Problem("The saved folder policy contains an invalid destination or schedule.")
                }
            }
            return policies
        }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
    }

    func write(_ policies: [String: SmartFolderState]) throws {
        try JSONEncoder().encode(policies).write(to: url, options: .atomic)
        let file = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw Problem("Could not verify the saved policy.") }
        defer { Darwin.close(file) }
        guard fcntl(file, F_FULLFSYNC) == 0 || fsync(file) == 0 else { throw Problem("Could not write the policy to disk.") }
        let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw Problem("Could not verify the policy directory.") }
        defer { Darwin.close(parent) }
        guard fsync(parent) == 0 else { throw Problem("Could not finish saving the policy.") }
    }
}

private final class SmartNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let id = response.notification.request.content.userInfo["folderID"] as? String {
            let day = response.notification.request.content.userInfo["day"] as? Double
            Task { @MainActor in
                SmartOrganizeController.shared.requestedDigestDay = day.map(Date.init(timeIntervalSince1970:))
                NotificationCenter.default.post(name: SmartOrganizeController.openDigest, object: id)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        completionHandler()
    }
}

@MainActor final class SmartOrganizeController: ObservableObject {
    static let shared = SmartOrganizeController()
    static let openDigest = Notification.Name("SortieOpenSmartDigest")
    static let didCheck = Notification.Name("SortieSmartDidCheck")
    @Published private(set) var policies: [String: SmartFolderState] = [:]
    @Published private(set) var unavailable: String?
    @Published private(set) var working: Set<String> = []
    @Published var requestedDigestDay: Date?
    var isReviewing: (String) -> Bool = { _ in false }

    private let notificationDelegate = SmartNotificationDelegate()
    private let openStore: () throws -> Store
    private let executor: FinderExecutor
    private var disk: SmartPolicyDisk?
    private var running = false

    init(directory: URL? = nil, openStore: @escaping () throws -> Store = { try Store() }, executor: FinderExecutor = .shared) {
        self.openStore = openStore
        self.executor = executor
        do {
            let storage: URL
            if let directory { storage = directory } else {
                storage = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("Sortie", isDirectory: true)
            }
            let persistence = try SmartPolicyDisk(directory: storage)
            policies = try persistence.load()
            disk = persistence
        } catch {
            unavailable = "Smart Organize could not read its private policy store. " + error.localizedDescription
        }
        if directory == nil && Bundle.main.bundleURL.pathExtension == "app" { UNUserNotificationCenter.current().delegate = notificationDelegate }
    }

    func state(folderID: String) -> SmartFolderState? { policies[folderID] }
    func hasPolicy(folderID: String) -> Bool { policies[folderID] != nil }
    func status(folderID: String) -> String {
        guard let policy = policies[folderID] else { return unavailable ?? "Smart Organize is off." }
        if let problem = policy.accessProblem { return "Paused · " + problem }
        if policy.paused { return "Paused · review the backlog to resume." }
        return "Next check · " + policy.nextCheck.formatted(date: .abbreviated, time: .shortened)
    }

    private func persist(_ replacement: [String: SmartFolderState]) throws {
        guard let disk, unavailable == nil else { throw Problem(unavailable ?? "The policy store is unavailable.") }
        do { try disk.write(replacement); policies = replacement }
        catch { unavailable = "Could not save the policy. Automatic checks have stopped."; throw error }
    }
    private func save(_ policy: SmartFolderState) throws {
        var all = policies
        all[policy.folderID] = policy
        try persist(all)
    }
    private func liveFolder(_ id: String, store: Store) throws -> FolderRecord {
        guard let current = try store.folders().first(where: { $0.id == id }), current.bookmark != nil else {
            throw Problem("Folder access is unavailable. Reconnect the original folder.")
        }
        return current
    }
    private func resolve(_ folder: FolderRecord) throws -> URL {
        guard let data = folder.bookmark else { throw Problem("Reconnect the original folder.") }
        var stale = false
        let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale, try LocalFolder.folderID(url) == folder.id else { throw Problem("Reconnect the original folder.") }
        return url
    }
    private func storeAndRoot(_ id: String) throws -> (Store, FolderRecord, URL) {
        let store = try openStore()
        let folder = try liveFolder(id, store: store)
        return (store, folder, try resolve(folder))
    }

    func enable(folder: FolderRecord, timing: SmartTiming, model: Bool, notify: Bool, now: Date = Date(), expectedCategories: [StoreCategory]? = nil, useFilingHistory: Bool = false) async throws {
        guard policies[folder.id] == nil, !working.contains(folder.id) else { throw Problem("This folder already has a policy or a check in progress.") }
        guard timing.valid else { throw Problem("Choose a valid check time and weekday.") }
        working.insert(folder.id)
        defer { working.remove(folder.id) }
        let (store, current, root) = try storeAndRoot(folder.id)
        guard current.bookmark == folder.bookmark else { throw Problem("The folder grant changed. Reopen setup.") }
        let history = try executor.history(folderID: folder.id)
        guard history.contains(where: { !$0.scheduled && $0.rows.contains { $0.status == .moved } }) else {
            throw Problem("File at least one original in a manual batch before enabling Smart Organize.")
        }
        let categories = try store.categories(folderID: folder.id)
        if let expectedCategories, expectedCategories != categories.matchingCategories {
            throw Problem("The destinations or filing instructions changed. Reopen Smart Organize to review them.")
        }
        guard !categories.matchingCategories.isEmpty, categories.matchingCategories.allSatisfy({ SmartFolderState.safeName($0.name) && FinderExecutor.validCategory($0.name) }) else {
            throw Problem("Approve at least one regular destination for Smart Organize.")
        }
        let baseline = try await Task.detached(priority: .utility) { try LocalFolder.scan(root, expectedFolderID: folder.id).files }.value
        if notify {
            let permitted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
            guard permitted else { throw Problem("Notifications are disabled in macOS. Turn off the optional notification or allow it in System Settings.") }
        }
        guard policies[folder.id] == nil, try liveFolder(folder.id, store: store).bookmark == current.bookmark,
              try store.categories(folderID: folder.id) == categories else { throw Problem("Folder access or categories changed during setup.") }
        var policy = SmartFolderState(folderID: folder.id, timing: timing, model: model, notify: notify, allowed: categories.matchingCategories, nextCheck: timing.next(after: now))
        policy.useFilingHistory = useFilingHistory
        policy.observe(baseline, at: now, baseline: true)
        try save(policy)
    }

    func edit(folderID id: String, timing: SmartTiming, model: Bool, notify: Bool, now: Date = Date(), useFilingHistory: Bool? = nil) async throws {
        guard var p = policies[id], !working.contains(id),
              timing.valid else {
            throw Problem("Wait for the check to finish and choose a valid time.")
        }
        working.insert(id)
        defer { working.remove(id) }
        if notify && !p.notify {
            guard try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) else {
                throw Problem("Allow notifications in macOS or turn off the daily digest.")
            }
        }
        try requireCurrent(id, generation: p.generation)
        p.timing = timing
        p.model = model
        p.notify = notify
        if let useFilingHistory { p.useFilingHistory = useFilingHistory }
        p.nextCheck = timing.next(after: now)
        p.generation = UUID()
        try save(p)
    }

    func accessLost(_ id: String, _ reason: String) {
        guard let current = policies[id] else { return }
        pauseForFailure(id, generation: current.generation, error: Problem(reason))
    }

    func pause(_ id: String) throws {
        guard var p = policies[id] else { return }
        p.paused = true
        p.generation = UUID()
        try save(p)
    }
    func remove(_ id: String) throws {
        var all = policies
        all[id] = nil
        try persist(all)
    }
    private func requireCurrent(_ id: String, generation: UUID) throws {
        try Task.checkCancellation()
        guard policies[id]?.generation == generation, unavailable == nil else { throw Problem("The policy changed. Review it again.") }
    }

    func run() async {
        guard !running else { return }
        running = true
        defer { running = false }
        while !Task.isCancelled {
            for id in Array(policies.keys) where !Task.isCancelled && unavailable == nil && !working.contains(id) {
                let now = Date()
                // A missed check during quit or sleep must not run at a surprise time.
                if var p = policies[id], !p.paused, now.timeIntervalSince(p.nextCheck) > 75 {
                    p.nextCheck = p.timing.next(after: now)
                    do { try save(p) } catch { return }
                }
                await poll(id, now: now)
            }
            await notifyIfDue(now: Date())
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
        }
    }

    private func pauseForFailure(_ id: String, generation: UUID, error: Error) {
        guard var p = policies[id], p.generation == generation, !(error is CancellationError) else { return }
        p.paused = true
        p.accessProblem = error.localizedDescription
        p.generation = UUID()
        if (try? save(p)) != nil { NotificationCenter.default.post(name: Self.didCheck, object: id) }
    }

    func poll(_ id: String, now: Date) async {
        guard var p = policies[id], !working.contains(id), p.accessProblem == nil else { return }
        working.insert(id)
        defer { working.remove(id) }
        let generation = p.generation
        do {
            let (store, folder, root) = try storeAndRoot(id)
            if folder.settings.paused && !p.paused {
                p.paused = true
                try save(p)
            }
            if p.zone != TimeZone.current.identifier {
                p.zone = TimeZone.current.identifier; p.nextCheck = p.timing.next(after: now)
            }
            let files = try await Task.detached(priority: .utility) { try LocalFolder.scan(root, expectedFolderID: id).files }.value
            try requireCurrent(id, generation: generation)
            let before = p
            p.observe(files, at: now)
            if before != p || policies[id] != p {
                try save(p)
                if before.paused != p.paused { NotificationCenter.default.post(name: Self.didCheck, object: id) }
            }
            // Continue measuring arrivals during an explicit pause. Resume must preview them.
            if !p.paused && p.nextCheck <= now && !isReviewing(id) {
                let plan = try await prepare(&p, files: files, root: root, store: store, now: now)
                try requireCurrent(id, generation: generation)
                guard !isReviewing(id) else { return }
                try validate(folder: folder, policy: p, store: store)
                try commit(&p, moves: plan, folder: folder, root: root, now: now)
            }

        } catch { pauseForFailure(id, generation: generation, error: error) }
    }

    private func validate(folder: FolderRecord, policy: SmartFolderState, store: Store) throws {
        let current = try liveFolder(folder.id, store: store)
        guard current.bookmark == folder.bookmark, !current.settings.paused else { throw Problem("Folder access or its pause status changed. Reconnect the folder and review the backlog.") }
        let categories = Set(try store.categories(folderID: folder.id).items)
        guard Set(policy.allowed).isSubset(of: categories) else { throw Problem("A destination or its filing instructions changed. Stop Smart Organize and approve the new setup.") }
    }

    private func prepare(_ p: inout SmartFolderState, files: [ScannedFile], root: URL, store: Store, now: Date) async throws -> [SmartMove] {
        let existing = try store.categories(folderID: p.folderID)
        guard Set(p.allowed).isSubset(of: Set(existing.items)) else { throw Problem("A destination or its filing instructions changed. Stop Smart Organize and approve the new setup.") }
        let labels = try store.assignments(folderID: p.folderID)
        let protected = try store.finderPaths(folderID: p.folderID).values.filter(\.protected)
        var filedIDs = Set(protected.map(\.id))
        let receipts = try executor.history(folderID: p.folderID)
        for receipt in receipts {
            for row in receipt.rows where [.moved, .restored, .trashed, .blocked, .uncertain].contains(row.status) { filedIDs.insert(row.id) }
        }
        let names = p.allowed.map(\.name)
        let guide = FinderFilingGuide(StoreCategory.instructions(for: p.allowed))
        let ordinary = names.filter { guide.instructions[$0] == nil }
        var preferences = FinderFilingHistory()
        if p.useFilingHistory == true {
            let allowed = p.allowed.filter { $0.id != existing.catchAllID }
            var paths: [String: String] = [:]
            for mark in protected {
                let url = URL(fileURLWithPath: mark.path).standardizedFileURL
                let parent = url.deletingLastPathComponent()
                paths[mark.id] = ""
                guard parent.deletingLastPathComponent().path == root.standardizedFileURL.path,
                      allowed.contains(where: { $0.name == parent.lastPathComponent }),
                      (try? LocalFolder.withFolder(parent) { try $0.inspect(url.lastPathComponent).id }) == mark.id else { continue }
                paths[mark.id] = url.path
            }
            preferences = FinderFilingHistory(folderID: p.folderID, root: root, categories: allowed,
                                             receipts: receipts, pins: labels, protectedPaths: paths)
        }
        var moves: [SmartMove] = []
        for file in files {
            if filedIDs.contains(file.id) || labels[file.id]?.pinned == true {
                p.protected[file.id] = file.filename + " · previous filing or manual placement"
                continue
            }
            guard p.eligible(file, at: now) else { continue }
            try requireCurrent(p.folderID, generation: p.generation)
            if let name = p.accepted[file.id], names.contains(name) { moves.append(SmartMove(file: file, category: name, origin: .manual)); continue }
            if p.proposals.contains(where: { $0.files.contains { $0.id == file.id && $0.version == file.version } }) { continue }
            var input = Sample(filename: file.filename, excerpt: "")
            if !guide.instructions.isEmpty {
                let modelAllowed = p.model && Classifier.isAvailable
                let mayRead = try modelAllowed && liveFolder(p.folderID, store: store).settings.excerptsAllowed
                input = await guide.sample(for: file, root: root, readExcerpt: mayRead)
                let decision: FileDecision?
                do {
                    let hint = modelAllowed ? preferences.suggestion(for: file, baseline: nil, includeDescribed: true) : nil
                    decision = try await guide.decision(input, names: names, useModel: modelAllowed, historyHint: hint)
                }
                catch { p.issues[file.id] = file.filename + " · review filing instructions"; continue }
                try requireCurrent(p.folderID, generation: p.generation)
                if let decision {
                    if names.contains(decision.category) {
                        moves.append(SmartMove(file: file, category: decision.category, origin: decision.usedHistoryHint ? .excluded : .automatic))
                    }
                    else { p.issues[file.id] = file.filename + " · " + decision.evidence }
                    continue
                }
            }
            let match = FinderSuggestions.match(file, names: ordinary)
            if let learned = preferences.suggestion(for: file, baseline: match?.category) {
                if names.contains(learned.category) { moves.append(SmartMove(file: file, category: learned.category, origin: .excluded)) }
                else { p.issues[file.id] = file.filename + " · " + learned.evidence }
                continue
            }
            if let match {
                moves.append(SmartMove(file: file, category: match.category)); continue
            }
            let named = SmartFolderState.literalMatch(filename: file.filename, names: names)
            if named.count > 1 { p.issues[file.id] = file.filename + " · conflicting destination names"; continue }
            if let name = FinderSuggestions.topic(for: file), !names.contains(where: { FinderSuggestions.key($0) == FinderSuggestions.key(name) }) {
                propose(name, for: file, policy: &p)
                p.issues[file.id] = file.filename + " · approve the proposed category"
                continue
            }
            guard p.model && Classifier.isAvailable else { p.issues[file.id] = file.filename + " · choose a destination"; continue }
            do {
                if guide.instructions.isEmpty {
                    var decision = try await Classifier.decision(input, categories: names)
                    try requireCurrent(p.folderID, generation: p.generation)
                    if decision.category == Classifier.review, try liveFolder(p.folderID, store: store).settings.excerptsAllowed, let content = try? LocalFolder.excerpt(file, in: root) {
                        input = Sample(filename: file.filename, excerpt: content)
                        decision = try await Classifier.decision(input, categories: names)
                    }
                    if names.contains(decision.category) { moves.append(SmartMove(file: file, category: decision.category)); continue }
                }
                try requireCurrent(p.folderID, generation: p.generation)
                if let suggested = try await Classifier.suggest([input]).first(where: { value in
                    SmartFolderState.safeName(value) && !names.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame })
                }) {
                    try requireCurrent(p.folderID, generation: p.generation)
                    let supporting = try await Classifier.decision(input, categories: [suggested])
                    if supporting.category == suggested {
                        propose(suggested, for: file, policy: &p)
                    }
                }
                p.issues[file.id] = file.filename + " · needs a decision"
            } catch {
                try requireCurrent(p.folderID, generation: p.generation)
                p.issues[file.id] = file.filename + " · local model unavailable or unclear"
            }
        }
        return moves
    }

    private func propose(_ name: String, for file: ScannedFile, policy: inout SmartFolderState) {
        guard SmartFolderState.safeName(name), FinderExecutor.validCategory(name) else { return }
        let example = SmartProposedFile(id: file.id, version: file.version, name: file.filename)
        if let index = policy.proposals.firstIndex(where: { FinderSuggestions.key($0.name) == FinderSuggestions.key(name) }) {
            policy.proposals[index].files.append(example)
        } else { policy.proposals.append(SmartCategoryProposal(name: name, files: [example])) }
    }

    private func commit(_ p: inout SmartFolderState, moves: [SmartMove], folder: FolderRecord, root: URL, now: Date) throws {
        try requireCurrent(folder.id, generation: p.generation)
        let store = try openStore()
        try validate(folder: folder, policy: p, store: store)
        let pins = try store.assignments(folderID: folder.id)
        let history = try executor.reconcile(root: root, folderID: folder.id)
        guard !history.flatMap(\.rows).contains(where: { $0.status == .uncertain }) else {
            throw Problem("A previous Finder move has an uncertain result. Inspect the receipt before resuming.")
        }
        let tracked = try store.finderPaths(folderID: folder.id)
        let priorIDs = Set(history.flatMap(\.rows).filter { [.moved, .restored, .trashed, .blocked].contains($0.status) }.map(\.id))
        let destinations = Dictionary(uniqueKeysWithValues: p.allowed.map { ($0.name, $0.id) })
        var items: [FinderPlanItem] = []
        for move in moves {
            guard let categoryID = destinations[move.category], p.eligible(move.file, at: now) else { throw Problem("The approved move changed. Review the backlog again.") }
            guard !priorIDs.contains(move.id) && pins[move.id]?.pinned != true && tracked[move.id]?.protected != true else {
                p.protected[move.id] = move.file.filename + " · manual placement"
                continue
            }
            items.append(FinderPlanItem(file: move.file, action: .move(category: move.category),
                                        feedback: FinderFilingFeedback(categoryID: categoryID, origin: move.origin)))
        }
        var rows: [FinderReceiptRow] = []
        if !items.isEmpty {
            rows = try executor.execute(root: root, folderID: folder.id, items: items, scheduled: true).rows
        }
        for row in rows {
            p.seen[row.id]?.held = true
            if row.status == .moved {
                p.seen[row.id] = nil
                p.issues[row.id] = nil
            } else {
                p.issues[row.id] = row.filename + " · " + row.message
                p.paused = true
                p.accessProblem = "A planned move changed or was blocked. Inspect the file and review the backlog."
                p.generation = UUID()
            }
        }
        let detail = rows.map { row in
            row.status == .moved ? row.source.path + " → " + (row.destination?.path ?? row.filename) : row.filename + " · " + row.message
        }
        let filed = rows.filter { $0.status == .moved }.count
        p.addDigest(detail, filed: filed, skipped: rows.count - filed, at: now)
        p.lastCheck = now
        p.nextCheck = p.timing.next(after: now)
        try save(p)
        NotificationCenter.default.post(name: Self.didCheck, object: folder.id)
    }

    func prepareBacklog(folderID id: String, now: Date = Date()) async throws -> SmartBacklog {
        guard var p = policies[id], p.paused, !working.contains(id) else { throw Problem("Pause this folder and wait for its check to finish.") }
        working.insert(id)
        defer { working.remove(id) }
        let generation = p.generation
        do {
            let (store, _, root) = try storeAndRoot(id)
            let files = try await Task.detached(priority: .utility) { try LocalFolder.scan(root, expectedFolderID: id).files }.value
            try requireCurrent(id, generation: generation)
            p.observe(files, at: now)
            try save(p)
            let moves = try await prepare(&p, files: files, root: root, store: store, now: now)
            try requireCurrent(id, generation: p.generation)
            try save(p)
            return SmartBacklog(folderID: id, generation: p.generation, moves: moves, eligible: files.filter { p.eligible($0, at: now) })
        } catch { pauseForFailure(id, generation: generation, error: error); throw error }
    }

    func resume(_ backlog: SmartBacklog, apply: Bool, now: Date = Date()) throws {
        let id = backlog.folderID
        try requireCurrent(id, generation: backlog.generation)
        guard var p = policies[id], p.paused, !working.contains(id) else { throw Problem("Review the backlog again.") }
        do {
            let (store, folder, root) = try storeAndRoot(id)
            // This is an explicit resume. A stale grant must be reconnected first.
            let current = folder.settings.paused ? try store.setPaused(folderID: id, paused: false) : folder
            try validate(folder: current, policy: p, store: store)
            if !apply {
                for file in backlog.eligible where p.seen[file.id]?.version == file.version {
                    p.seen[file.id]?.held = true
                    p.issues[file.id] = nil
                    p.accepted[file.id] = nil
                }
                p.proposals = p.proposals.compactMap { old in
                    var proposal = old
                    proposal.files.removeAll { p.seen[$0.id]?.held == true }
                    return proposal.files.isEmpty ? nil : proposal
                }
            }
            p.paused = false
            p.accessProblem = nil
            try commit(&p, moves: apply ? backlog.moves : [], folder: current, root: root, now: now)
        } catch { pauseForFailure(id, generation: backlog.generation, error: error); throw error }
    }

    func approveProposal(folderID id: String, name: String) throws {
        guard var p = policies[id], !working.contains(id), let proposal = p.proposals.first(where: { $0.name == name }),
              FinderExecutor.validCategory(name), SmartFolderState.safeName(name) else { throw Problem("Review the current proposal again.") }
        let (store, _, root) = try storeAndRoot(id)
        let existingDirectories = try LocalFolder.scan(root, expectedFolderID: id).protectedFolders.map(FinderSuggestions.key)
        if existingDirectories.contains(FinderSuggestions.key(name)) {
            let previouslyFiled = try executor.history(folderID: id).flatMap(\.rows).contains { row in
                guard case .move(let category) = row.action, [.moved, .restored, .blocked].contains(row.status) else { return false }
                return FinderSuggestions.key(name) == FinderSuggestions.key(category)
            }
            guard previouslyFiled else { throw Problem("This name belongs to an existing protected folder. Choose another destination in manual review.") }
        }
        let list = try store.categories(folderID: id)
        guard Set(p.allowed).isSubset(of: Set(list.items)) else { throw Problem("The destination list changed. Review the folder policy.") }
        let category: StoreCategory
        if let existing = list.items.first(where: { FinderSuggestions.key($0.name) == FinderSuggestions.key(name) }) {
            category = existing
        } else {
            category = StoreCategory(name: name)
            _ = try store.approve(folderID: id, categories: list.items + [category], expectedRevision: list.revision)
        }
        if !p.allowed.contains(category) { p.allowed.append(category) }
        for sample in proposal.files where p.seen[sample.id]?.version == sample.version {
            p.accepted[sample.id] = category.name
            p.issues[sample.id] = nil
        }
        p.proposals.removeAll { $0.name == name }
        p.generation = UUID()
        try save(p)
    }

    private func notifyIfDue(now: Date) async {
        let calendar = Calendar.autoupdatingCurrent
        let day = calendar.startOfDay(for: now)
        let enabled = policies.values.filter(\.notify).sorted { $0.folderID < $1.folderID }
        guard unavailable == nil, !enabled.isEmpty, !enabled.contains(where: { $0.notifiedDay == day }),
              Bundle.main.bundleURL.pathExtension == "app" else { return }
        let dailyTotals = enabled.compactMap { policy in policy.digests.first(where: { $0.day == day }) }
        guard !dailyTotals.isEmpty else { return }
        let latestCheck = enabled.filter { !$0.paused && (!$0.timing.weekly || $0.timing.weekday == calendar.component(.weekday, from: now)) }
            .compactMap { calendar.date(bySettingHour: $0.timing.hour, minute: $0.timing.minute, second: 0, of: now) }.max()
        if let latestCheck, now < latestCheck { return }
        let filed = dailyTotals.reduce(0) { $0 + $1.filed }
        let skipped = dailyTotals.reduce(0) { $0 + $1.skipped }
        let unclear = enabled.reduce(0) { $0 + $1.issues.count }
        guard let primary = enabled.first(where: { $0.digests.contains(where: { $0.day == day }) }) else { return }
        let content = UNMutableNotificationContent()
        content.title = "Smart Organize"
        content.body = "\(filed) filed · \(skipped) skipped · \(unclear) need a decision. Open the daily receipt."
        content.userInfo = ["folderID": primary.folderID, "day": day.timeIntervalSince1970]
        let request = UNNotificationRequest(identifier: "SortieDaily.\(day.timeIntervalSince1970)", content: content, trigger: nil)
        do { try await UNUserNotificationCenter.current().add(request) } catch { return }
        var fresh = policies
        for id in fresh.keys where fresh[id]?.notify == true { fresh[id]?.notifiedDay = day }
        try? persist(fresh)
    }
}
