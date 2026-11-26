import Foundation

struct Example: Codable {
    let sample: Sample
    let expected: String
    let instructions: [String: String]?
    let historyHint: String?
}

@main struct Evaluation {
    static func main() async throws {
        let cases = try JSONDecoder().decode([Example].self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        struct Result: Codable {
            let expected: String
            let actual: String?
            let seconds: Double
            let error: String?
        }
        var results: [Result] = []
        for item in cases {
            let start = Date()
            do {
                let labels = item.instructions.map { $0.keys.sorted() } ?? Classifier.defaults
                let hint = item.historyHint.map { FileDecision(category: $0, evidence: "Similar files in the synthetic fixture.") }
                let answer = try await Classifier.decision(item.sample, categories: labels, filingInstructions: item.instructions ?? [:], historyHint: hint).category
                results.append(.init(expected: item.expected, actual: answer, seconds: Date().timeIntervalSince(start), error: nil))
            } catch {
                results.append(.init(expected: item.expected, actual: nil, seconds: Date().timeIntervalSince(start), error: error.localizedDescription))
            }
        }
        print(String(decoding: try JSONEncoder().encode(results), as: UTF8.self))
    }
}
