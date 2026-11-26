import AppKit
import CoreText
import Foundation

/// Check the release review path against both checked-in, labelled document collections.
@main @MainActor enum FinderQualityTests {
    struct Example: Decodable { let sample: Sample; let expected: String }
    struct Result: Codable {
        var files = 0
        var correctSuggestions = 0
        var wrongSuggestions = 0
        var leftForReview = 0
        var correctAbstentions = 0
    }

    static func main() async throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("sortie-quality-" + UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let db = base.appendingPathComponent("fixture.sqlite")
        let store = try Store(url: db)
        let executor = FinderExecutor(directory: base.appendingPathComponent("journal"))
        let smart = SmartOrganizeController(directory: base.appendingPathComponent("schedule"),
                                            openStore: { try Store(url: db) }, executor: executor)
        let suite = "sortie.quality." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let names = ["Invoices", "Receipts", "Travel", "Meeting Notes"]
        var result = Result()
        for name in ["acceptance", "holdout"] {
            let folder = base.appendingPathComponent(name)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = URL(fileURLWithPath: "Tests/classifier-" + name + ".json")
            let examples = try JSONDecoder().decode([Example].self, from: Data(contentsOf: url))
            for example in examples {
                let file = folder.appendingPathComponent(example.sample.filename)
                let text = example.sample.excerpt
                if file.pathExtension == "pdf" { try pdf(text).write(to: file) }
                else { try Data(text.utf8).write(to: file) }
            }
            let model = FinderModel(store: store, executor: executor, smart: smart, defaults: defaults,
                                    modelEnabled: false)
            model.root = folder
            model.inventory = try LocalFolder.scan(folder)
            model.approved = CategoryList(revision: 1, items: names.map { StoreCategory(name: $0) })
            model.page = .spread
            model.prepareRows()
            model.beginClassification()
            await model.inference?.value
            for example in examples {
                guard let row = model.rows.first(where: { $0.file.filename == example.sample.filename }) else {
                    throw Problem("Fixture missing from review.")
                }
                result.files += 1
                if let actual = row.category {
                    if actual == example.expected { result.correctSuggestions += 1 }
                    else { result.wrongSuggestions += 1 }
                } else {
                    result.leftForReview += 1
                    if example.expected == Classifier.review { result.correctAbstentions += 1 }
                }
            }
        }
        for passage in ["Please send the invoice number when you get a chance.",
                        "We should discuss the boarding pass design tomorrow.",
                        "The guide includes a payment receipt example.",
                        "Invoice number 109. Payment receipt number 77."] {
            guard FinderDocumentEvidence.contentDecision(passage, names: names) == nil else {
                throw Problem("A mention or a conflicting document type got a specific destination.")
            }
        }
        guard FinderDocumentEvidence.contentDecision("Client: Cedar Grove\nBoarding pass", names: names + ["Cedar Grove"]) == nil,
              FinderDocumentEvidence.contentDecision("Client: Oak\nProject: Cedar Grove", names: ["Oak", "Cedar Grove"]) == nil,
              FinderDocumentEvidence.contentDecision("Department: Studio Ops", names: ["Studio"]) == nil else {
            throw Problem("Conflicting fields or a partial name got a destination.")
        }
        guard result.correctSuggestions >= 32, result.wrongSuggestions == 0, result.correctAbstentions == 10 else {
            throw Problem("Release suggestions failed the coverage or accuracy check: \(result)")
        }
        print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
    }

    static func pdf(_ text: String) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 1600, height: 200)
        guard let sink = CGDataConsumer(data: data), let page = CGContext(consumer: sink, mediaBox: &box, nil) else {
            throw Problem("Could not create the PDF fixture.")
        }
        page.beginPDFPage(nil)
        page.textPosition = CGPoint(x: 8, y: 100)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)])), page)
        page.endPDFPage()
        page.closePDF()
        return data as Data
    }
}
