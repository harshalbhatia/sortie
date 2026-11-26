import Foundation

/// Rebuild from successful, current receipts so retries and Undo need no separate training write.
struct FinderFilingHistory {
    private struct Example {
        let id: String
        let destination: String
        let manual: Bool
        let words: Set<String>
        let ext: String
    }
    private struct Support {
        var manual = 0
        var automatic = 0
        var manualPoints = 0
        var typeOnly = 0
        var score: Int { manualPoints + min(4, automatic) + (typeOnly >= 3 ? 4 : 0) }
    }
    private var examples: [Example] = []
    private var byFeature: [String: [Int]] = [:]
    private var described: Set<String> = []
    private static let noise = Set("file document download downloaded copy final revised revision draft new old scan scanned img dsc screenshot untitled report page version the for and from with jan january feb february mar march apr april may jun june jul july aug august sep sept september oct october nov november dec december".components(separatedBy: " "))
    private static let specificTypes: Set<String> = ["wav","aif","aiff","flac","als","logicx","mid","midi","fig","sketch","indd","psd","stl","step","dwg","blend","epub","mobi","ttf","otf"]

    init() {}

    init(folderID: String, root: URL, categories: [StoreCategory], receipts: [FinderReceipt],
         pins: [String: SavedLabel], protectedPaths: [String: String]) {
        let eligible = Dictionary(uniqueKeysWithValues: categories.map { ($0.name, $0.id) })
        described = Set(categories.filter { $0.filingInstruction != nil }.map(\.name))
        guard !eligible.isEmpty else { return }
        var latest: [String: FinderReceiptRow] = [:]
        for batch in receipts.sorted(by: { $0.date > $1.date }) where batch.folderID == folderID {
            for row in batch.rows where latest[row.id] == nil && row.status != .skipped && row.status != .kept {
                latest[row.id] = row
            }
        }
        // Finder placements must have a verified identity and end directly inside an approved folder.
        for (id, path) in protectedPaths {
            guard !path.isEmpty else { latest[id] = nil; continue }
            if let status = latest[id]?.status, [.uncertain, .blocked, .trashed].contains(status) { continue }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            if let old = latest[id], old.status == .moved, old.destination?.standardizedFileURL.path == url.path { continue }
            latest[id] = nil
            let parent = url.deletingLastPathComponent()
            guard parent.deletingLastPathComponent().path == root.standardizedFileURL.path, eligible[parent.lastPathComponent] != nil else { continue }
            add(id, name: url.lastPathComponent, destination: parent.lastPathComponent, manual: true)
        }
        for row in latest.values {
            guard row.status == .moved, case .move(let destination) = row.action, let categoryID = eligible[destination] else { continue }
            let manual: Bool
            if let feedback = row.feedback {
                guard feedback.categoryID == categoryID, feedback.origin != .excluded else { continue }
                manual = feedback.origin == .manual
            } else {
                // Older receipts did not distinguish a default, catch-all, or explicit choice.
                guard let pin = pins[row.id], pin.pinned, pin.categoryID == categoryID, pin.name == row.filename else { continue }
                manual = true
            }
            add(row.id, name: row.filename, destination: destination, manual: manual)
        }
    }

    private static func words(_ filename: String) -> Set<String> {
        let stem = (filename as NSString).deletingPathExtension
        let words = FinderDocumentEvidence.words(stem).split(separator: " ").map(String.init)
        return Set(words.filter { (3...40).contains($0.count) && $0.allSatisfy(\.isLetter) && !noise.contains($0) })
    }

    private mutating func add(_ id: String, name: String, destination: String, manual: Bool) {
        let words = Self.words(name), ext = (name as NSString).pathExtension.lowercased()
        let index = examples.count
        for word in words { byFeature[word, default: []].append(index) }
        if manual && Self.specificTypes.contains(ext) { byFeature["." + ext, default: []].append(index) }
        examples.append(Example(id: id, destination: destination, manual: manual, words: words, ext: ext))
    }

    /// A close manual match is six points, a partial match two. Each independent
    /// automatic example contributes one point, capped at four per destination.
    func suggestion(for file: ScannedFile, baseline: String?, includeDescribed: Bool = false) -> FileDecision? {
        guard !examples.isEmpty else { return nil }
        let words = Self.words(file.filename), ext = (file.filename as NSString).pathExtension.lowercased()
        let candidates = Set((Array(words) + ["." + ext]).flatMap { byFeature[$0] ?? [] })
        var counts: [String: Support] = [:]
        for index in candidates {
            let example = examples[index]
            guard example.id != file.id, includeDescribed || !described.contains(example.destination) else { continue }
            let overlap = words.intersection(example.words).count
            let sameType = !ext.isEmpty && ext == example.ext
            if overlap == 0 {
                if example.manual && sameType { counts[example.destination, default: Support()].typeOnly += 1 }
                continue
            }
            guard sameType || overlap >= 2 else { continue }
            let close = overlap >= 2 || (sameType && words == example.words)
            if example.manual {
                counts[example.destination, default: Support()].manualPoints += close ? 6 : 2
                counts[example.destination, default: Support()].manual += 1
            } else {
                counts[example.destination, default: Support()].automatic += 1
            }
        }
        let ranked = counts.sorted { $0.value.score > $1.value.score }
        guard let (folder, support) = ranked.first, support.score >= 4 else { return nil }
        if let runner = ranked.dropFirst().first, runner.value.score >= 4 && support.score - runner.value.score < 2 {
            return FileDecision(category: Classifier.review, evidence: "Similar files went to both " + [folder, runner.key].sorted().joined(separator: " and ") + ". Choose a destination.")
        }
        // A current name, type, document or model match also counts independently.
        guard folder != baseline else { return nil }
        let competing = baseline.map { (counts[$0]?.score ?? 0) + 2 } ?? 0
        guard support.score >= competing + 2 else { return nil }
        let manual = support.manual + (support.typeOnly >= 3 ? support.typeOnly : 0)
        var evidence: [String] = []
        if manual > 0 { evidence.append(String(manual) + (manual == 1 ? " manual choice" : " manual choices")) }
        if support.automatic > 0 { evidence.append(String(support.automatic) + (support.automatic == 1 ? " automatic match" : " automatic matches")) }
        return FileDecision(category: folder, evidence: "Similar files in " + folder + " · " + evidence.joined(separator: ", ") + ".")
    }
}
