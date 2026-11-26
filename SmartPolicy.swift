import Foundation

struct SmartTiming: Codable, Equatable, Sendable {
    var weekly = false
    /// Calendar weekday, Sunday = 1.
    var weekday = 2
    var hour = 18
    var minute = 0

    var valid: Bool { (0...23).contains(hour) && (0...59).contains(minute) && (1...7).contains(weekday) }

    func next(after date: Date, calendar: Calendar = .autoupdatingCurrent) -> Date {
        var match = DateComponents()
        if weekly { match.weekday = weekday }
        match.hour = hour
        match.minute = minute
        match.second = 0
        return calendar.nextDate(after: date, matching: match, matchingPolicy: .nextTime,
                                 repeatedTimePolicy: .first, direction: .forward) ?? .distantFuture
    }
}

struct SmartObservation: Codable, Equatable, Sendable {
    var firstSeen: Date
    var version: String
    var name: String
    var held = false
}

struct SmartProposedFile: Codable, Equatable, Sendable {
    let id: String
    let version: String
    let name: String
}

struct SmartCategoryProposal: Codable, Equatable, Identifiable, Sendable {
    var name: String
    var files: [SmartProposedFile]
    var id: String { name }
}

struct SmartDigest: Codable, Equatable, Identifiable, Sendable {
    var day: Date
    var filed: Int = 0
    var skipped: Int = 0
    var rows: [String] = []
    var id: Date { day }
}

struct SmartFolderState: Codable, Equatable, Sendable {
    let folderID: String
    var generation = UUID()
    var timing: SmartTiming
    var model: Bool
    var notify: Bool
    var useFilingHistory: Bool?
    var allowed: [StoreCategory]
    var nextCheck: Date
    var zone = TimeZone.current.identifier
    var paused = false
    var accessProblem: String?
    var lastCheck: Date?
    var notifiedDay: Date?
    var seen: [String: SmartObservation] = [:]
    var protected: [String: String] = [:]
    var issues: [String: String] = [:]
    var proposals: [SmartCategoryProposal] = []
    var accepted: [String: String] = [:]
    var digests: [SmartDigest] = []

    /// Enabling covers arrivals after consent. Use observed arrival rather than the
    /// document creation time: an old PDF copied into Downloads today is new.
    mutating func observe(_ files: [ScannedFile], at now: Date, baseline: Bool = false) {
        let present = Set(files.map(\.id))
        let names = Dictionary(files.map { ($0.filename, $0.id) }, uniquingKeysWith: { first, _ in first })
        for (id, observation) in seen where !present.contains(id) {
            protected[id] = observation.name + " · left its original path"
            if let replacement = names[observation.name], replacement != id {
                protected[replacement] = observation.name + " · replaced an earlier item"
                paused = true
                accessProblem = "A file was replaced at its original path. Review the backlog before resuming."
                generation = UUID()
            }
        }
        seen = seen.filter { present.contains($0.key) }
        issues = issues.filter { present.contains($0.key) }
        for file in files {
            let old = seen[file.id]
            guard old?.version != file.version || old?.name != file.filename else { continue }
            if let old, old.name != file.filename {
                protected[file.id] = file.filename + " · renamed in Finder"
            }
            seen[file.id] = SmartObservation(firstSeen: now, version: file.version, name: file.filename,
                                             held: baseline || old?.held == true)
            issues[file.id] = nil
            accepted[file.id] = nil
        }
        for index in proposals.indices {
            proposals[index].files.removeAll { seen[$0.id]?.version != $0.version || seen[$0.id]?.held == true }
        }
        proposals.removeAll { $0.files.isEmpty }
    }

    func eligible(_ file: ScannedFile, at now: Date, calendar: Calendar = .autoupdatingCurrent) -> Bool {
        guard let item = seen[file.id], !item.held, protected[file.id] == nil, item.version == file.version,
              let end = calendar.date(byAdding: .day, value: 3, to: item.firstSeen) else { return false }
        return now >= end
    }

    mutating func addDigest(_ result: [String], filed: Int, skipped: Int, at now: Date, calendar: Calendar = .autoupdatingCurrent) {
        let day = calendar.startOfDay(for: now)
        var digest = digests.first { $0.day == day } ?? SmartDigest(day: day)
        digest.filed += filed
        digest.skipped += skipped
        digest.rows.append(contentsOf: result)
        digests.removeAll { $0.day == day }
        digests.insert(digest, at: 0)
        // Full path history is retained in the file executor journal.
        digests = Array(digests.prefix(31))
    }

    static func safeName(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 48 && !value.hasPrefix(".") && !value.contains("/") &&
            !value.contains(":") && value != "." && value != ".." &&
            value.rangeOfCharacter(from: .controlCharacters) == nil &&
            value != Classifier.review && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The name match is displayed in setup. Require a complete token or token
    /// phrase and exactly one matching approved folder.
    static func literalMatch(filename: String, names: [String]) -> [String] {
        func words(_ value: String) -> [Substring] {
            value.lowercased().split { !$0.isLetter && !$0.isNumber }
        }
        let tokens = words((filename as NSString).deletingPathExtension)
        return names.filter { name in
            var phrase = words(name)
            guard !phrase.isEmpty, phrase.count <= tokens.count else { return false }
            let exact = phrase
            if let last = phrase.last, last.count > 3, last.hasSuffix("s"), !last.hasSuffix("ss") {
                phrase[phrase.count - 1] = last.dropLast()
            }
            return (0...(tokens.count - phrase.count)).contains { index in
                let candidate = tokens[index..<(index + phrase.count)]
                return candidate.elementsEqual(exact) || candidate.elementsEqual(phrase)
            }
        }
    }
}
