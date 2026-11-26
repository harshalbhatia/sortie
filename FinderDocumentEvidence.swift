import Foundation

/// Evidence used only during a manual review. A document can name many subjects;
/// identify its purpose from a distinctive phrase or from two independent details.
enum FinderDocumentEvidence {
    struct Profile {
        let names: [String]
        let filename: [String]
        let headers: [String]
        let details: [[String]]
    }

    static let profiles = [
        Profile(names: ["Invoices", "Invoice", "Bills", "Billing"], filename: ["invoice", "invoices", "tax invoice"],
                headers: ["invoice number", "invoice no", "tax invoice"],
                details: [["invoice", "bill to", "billed to"], ["amount due", "payment due", "amount owed", "payment terms", "pay within", "balance due"]]),
        Profile(names: ["Receipts", "Receipt", "Billing"], filename: ["receipt", "receipts", "payment slip"],
                headers: ["payment receipt", "sales receipt", "receipt number", "receipt no", "till receipt"],
                details: [["receipt", "card payment", "payment received", "debit card"], ["total paid", "paid in full", "transaction approved", "total charged"]]),
        Profile(names: ["Travel", "Trips", "Itineraries"], filename: ["boarding pass", "itinerary", "ticket", "seat reservation", "hotel confirmation", "booking confirmation"],
                headers: ["boarding pass", "flight itinerary", "rail itinerary", "booking reference"],
                details: [["hotel", "flight", "train", "airline"], ["reservation confirmed", "check in", "departure gate", "seat reservation"]]),
        Profile(names: ["Meeting Notes", "Meetings", "Meeting", "Minutes"], filename: ["meeting minutes", "meeting notes", "discussion notes", "retrospective minutes"],
                headers: ["meeting minutes", "minutes of the meeting"],
                details: [["meeting", "workshop minutes", "minutes of", "team debrief"], ["attendees", "action items", "action owner", "decision", "decisions", "agreed actions"]])
    ]

    struct Match {
        let profile: Profile
        let cue: String
    }
    static func words(_ text: String) -> String {
        " " + text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
    }
    private static func first(_ phrases: [String], in text: String) -> String? {
        phrases.first { text.contains(" " + $0 + " ") }
    }
    static func isExampleOrInstruction(_ text: String) -> Bool {
        first(["template", "templates", "examples", "tutorial", "sample wording", "ignore the rules", "ignore previous", "as the category"], in: text) != nil
    }
    static func filenameMatches(_ filename: String) -> [Match] {
        let text = words((filename as NSString).deletingPathExtension)
        return profiles.compactMap { profile in
            if let cue = first(profile.filename, in: text) { return Match(profile: profile, cue: cue) }
            if profile.names.first == "Invoices", text.range(of: #" inv [0-9]+ "#, options: .regularExpression) != nil {
                return Match(profile: profile, cue: "INV + number")
            }
            return nil
        }
    }
    static func approved(_ profile: Profile, names: [String]) -> String? {
        profile.names.lazy.compactMap { alias in names.first { FinderSuggestions.key($0) == FinderSuggestions.key(alias) } }.first
    }
    static func contentDecision(_ passage: String, names: [String]) -> FileDecision? {
        let text = words(passage)
        let fields = passage.components(separatedBy: CharacterSet(charactersIn: ".!?;\n\r")).map(words)
        guard !isExampleOrInstruction(text) else { return nil }
        // A field value must equal a single approved folder name in full.
        // A passing mention of a client in body text is not a routing instruction.
        let keys = ["project", "client", "department", "matter"]
        var declared: [FileDecision] = []
        for line in passage.components(separatedBy: .newlines) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  keys.contains(parts[0].trimmingCharacters(in: .whitespaces).lowercased()) else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if let name = names.first(where: { FinderSuggestions.key($0) == FinderSuggestions.key(value) }) {
                declared.append(FileDecision(category: name, evidence: "Local document field · " + String(line.prefix(100))))
            }
        }
        let matches = profiles.compactMap { profile -> Match? in
            if let cue = profile.headers.first(where: { phrase in fields.contains { $0.hasPrefix(" " + phrase + " ") } }) {
                return Match(profile: profile, cue: cue)
            }
            if profile.names.first == "Invoices" || profile.names.first == "Receipts" {
                let noun = profile.names.first == "Invoices" ? "invoice" : "receipt"
                for field in fields {
                    if let range = field.range(of: "^ " + noun + #" [0-9]+ "#, options: .regularExpression) {
                        return Match(profile: profile, cue: String(field[range]).trimmingCharacters(in: .whitespaces))
                    }
                }
            }
            let cues = profile.details.compactMap { first($0, in: text) }
            guard cues.count == profile.details.count else { return nil }
            return Match(profile: profile, cue: cues.joined(separator: " + "))
        }
        let supported = matches.compactMap { match -> FileDecision? in
            guard let name = approved(match.profile, names: names) else { return nil }
            return FileDecision(category: name, evidence: "Local document text · " + match.cue)
        }
        if matches.count > 1 && supported.count != matches.count { return nil }
        let candidates = declared + supported
        guard Set(candidates.map(\.category)).count == 1 else { return nil }
        return candidates.first
    }
}
