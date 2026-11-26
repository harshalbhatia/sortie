import Foundation
import UniformTypeIdentifiers

/// Compile the owner's phrase lists once per pass. Free-form criteria go to the
/// on-device model verbatim. Never infer a rule from individual words in prose.
struct FinderFilingGuide: Sendable {
    let instructions: [String: String]
    private let phrases: [String: [String]]

    init(_ instructions: [String: String]) {
        self.instructions = instructions
        phrases = instructions.compactMapValues(Self.matchPhrases)
    }

    static func matchPhrases(_ note: String) -> [String]? {
        var list = note.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["files mentioning ", "files containing "] where list.lowercased().hasPrefix(prefix) {
            list = String(list.dropFirst(prefix.count)).replacingOccurrences(of: " or ", with: ",", options: .caseInsensitive)
            break
        }
        if list.hasSuffix(".") { list.removeLast() }
        let alternatives = list.components(separatedBy: ",")
        let operators: Set<Substring> = ["not","never","no","except","excluding","exclude","unless","without","only","but","and","or","if","instead"]
        let valid = alternatives.allSatisfy { part in
            let words = FinderDocumentEvidence.words(part).split(separator: " ")
            return (1...5).contains(words.count) && words.contains { $0.count >= 2 }
                && operators.isDisjoint(with: words)
                && part.allSatisfy { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" }
        }
        return valid ? alternatives.map { FinderDocumentEvidence.words($0) } : nil
    }

    func sample(for file: ScannedFile, root: URL, readExcerpt: Bool) async -> Sample {
        let ext = (file.filename as NSString).pathExtension.lowercased()
        guard readExcerpt, LocalFolder.textTypes.contains(ext) || ext == "pdf" else {
            return Sample(filename: file.filename, excerpt: "")
        }
        let excerpt = await Task.detached(priority: .utility) { try? LocalFolder.excerpt(file, in: root) }.value
        return Sample(filename: file.filename, excerpt: excerpt ?? "")
    }

    func literalDecision(_ sample: Sample) -> FileDecision? {
        let name = FinderDocumentEvidence.words(sample.filename)
        let body = FinderDocumentEvidence.words(sample.excerpt)
        var result: FileDecision?
        for (destination, alternatives) in phrases {
            guard let phrase = alternatives.first(where: { name.contains($0) || body.contains($0) }) else { continue }
            if result != nil {
                return FileDecision(category: Classifier.review, evidence: "This file matches instructions for more than one folder. Choose a destination.")
            }
            let source = name.contains(phrase) ? "file name" : "local excerpt"
            result = FileDecision(category: destination, evidence: "Your filing instructions · " + source + " matches “" + phrase.trimmingCharacters(in: .whitespaces) + "”.")
        }
        return result
    }

    func decision(_ sample: Sample, names: [String], useModel: Bool, historyHint: FileDecision? = nil) async throws -> FileDecision? {
        let literal = literalDecision(sample)
        guard useModel, literal?.category != Classifier.review,
              literal == nil || phrases.count < instructions.count else { return literal }
        let answer = try await Classifier.decision(sample, categories: names, filingInstructions: instructions, historyHint: historyHint)
        return answer.category == Classifier.review ? nil : answer
    }
}

/// Names and types supply the first category list, even on an offline Mac without model assets.
enum FinderSuggestions {
    static func key(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    static func topic(for file: ScannedFile) -> String? {
        let stem = (file.filename as NSString).deletingPathExtension.lowercased()
        let words = Set(stem.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        if words.contains("screenshot") || stem.hasPrefix("screen shot") { return "Screenshots" }
        if !words.isDisjoint(with: ["invoice", "invoices"]) { return "Invoices" }
        if !words.isDisjoint(with: ["receipt", "receipts"]) { return "Receipts" }
        if !words.isDisjoint(with: ["boarding", "itinerary", "ticket"]) { return "Travel" }
        guard let type = UTType(filenameExtension: (file.filename as NSString).pathExtension) else { return nil }
        if type.conforms(to: .audio) { return "Audio" }
        if type.conforms(to: .movie) { return "Video" }
        if type.conforms(to: .image) { return "Images" }
        if type.conforms(to: .spreadsheet) { return "Spreadsheets" }
        if type.conforms(to: .archive) { return "Archives" }
        return nil
    }

    // Extra type matches apply to a manual batch. Existing schedule permissions keep their original rules.
    private static let reviewTypes: [(names: [String], extensions: Set<String>)] = [
        (["Documents"], ["doc", "docx", "odt", "rtf", "pages", "txt", "md"]),
        (["PDFs", "Documents"], ["pdf"]),
        (["Presentations", "Slides"], ["ppt", "pptx", "key", "odp"]),
        (["Spreadsheets"], ["xls", "xlsx", "ods", "numbers", "csv", "tsv"]),
        (["Installers"], ["pkg", "dmg", "msi", "exe"]),
        (["Archives"], ["zip", "rar", "7z", "tar", "gz", "bz2", "xz"]),
        (["Fonts"], ["ttf", "otf", "woff", "woff2"]),
        (["Books", "Ebooks"], ["epub", "mobi", "azw3"])
    ]

    private static func typeNames(_ filename: String) -> [String] {
        let ext = (filename as NSString).pathExtension.lowercased()
        return reviewTypes.first { $0.extensions.contains(ext) }?.names ?? []
    }

    static func reviewMatch(_ file: ScannedFile, names: [String]) -> FileDecision? {
        let stem = (file.filename as NSString).deletingPathExtension
        let words = FinderDocumentEvidence.words(stem)
        let semantic = FinderDocumentEvidence.filenameMatches(file.filename)
        let literal = SmartFolderState.literalMatch(filename: file.filename, names: names)
        if !FinderDocumentEvidence.isExampleOrInstruction(words), literal.count <= 1, semantic.count <= 1 {
            if let hit = semantic.first, let name = FinderDocumentEvidence.approved(hit.profile, names: names) {
                guard literal.isEmpty || literal.first == name else { return nil }
                return FileDecision(category: name, evidence: "Filename · " + hit.cue)
            }
            if let known = match(file, names: names) { return known }
        }
        // A type-only destination can still be supported when a topic is ambiguous.
        for candidate in typeNames(file.filename) {
            if let name = names.first(where: { key($0) == key(candidate) }) {
                let ext = (file.filename as NSString).pathExtension.uppercased()
                return FileDecision(category: name, evidence: "File type · " + ext)
            }
        }
        return nil
    }

    static func excerptMatch(file: ScannedFile, root: URL, names: [String]) -> FileDecision? {
        guard !FinderDocumentEvidence.isExampleOrInstruction(FinderDocumentEvidence.words((file.filename as NSString).deletingPathExtension)),
              let text = try? LocalFolder.excerpt(file, in: root) else { return nil }
        return FinderDocumentEvidence.contentDecision(text, names: names)
    }

    static func proposedNames(_ files: [ScannedFile]) -> [String] {
        let names = files.compactMap { file -> String? in
            let candidates = FinderDocumentEvidence.filenameMatches(file.filename)
            if !FinderDocumentEvidence.isExampleOrInstruction(FinderDocumentEvidence.words((file.filename as NSString).deletingPathExtension)), candidates.count == 1 {
                return candidates.first?.profile.names.first
            }
            if candidates.isEmpty { return topic(for: file) ?? typeNames(file.filename).first }
            return typeNames(file.filename).first
        }
        let counts = Dictionary(grouping: names, by: { $0 }).mapValues(\.count)
        return counts.keys.sorted { a, b in counts[a] == counts[b] ? a < b : counts[a]! > counts[b]! }
    }

    static func match(_ file: ScannedFile, names: [String]) -> FileDecision? {
        let literal = SmartFolderState.literalMatch(filename: file.filename, names: names)
        if literal.count == 1 {
            return FileDecision(category: literal[0], evidence: "The filename matches the approved folder “\(literal[0])”.")
        }
        guard literal.isEmpty, let topic = topic(for: file), let name = names.first(where: { key($0) == key(topic) }) else { return nil }
        return FileDecision(category: name, evidence: "The filename or file type matches \(name).")
    }

    static func localDecision(for file: ScannedFile, root: URL, names: [String]) async throws -> FileDecision {
        let input = Sample(filename: file.filename, excerpt: "")
        let first = try await Classifier.decision(input, categories: names)
        guard first.category == Classifier.review else { return first }
        try Task.checkCancellation()
        guard let passage = try? LocalFolder.excerpt(file, in: root), !passage.isEmpty else { return first }
        try Task.checkCancellation()
        return try await Classifier.decision(Sample(filename: file.filename, excerpt: passage), categories: names)
    }
}
