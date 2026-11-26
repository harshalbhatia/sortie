import Foundation

extension FinderModelTests {
    static func checkLearning(in base: URL, makeWindow: () -> FinderModel) async throws {
        let fm = FileManager.default
        let root = base.appendingPathComponent("Learning fixture")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let source = "Northwind retainer 01.txt", arrival = "Northwind retainer 02.txt", third = "Northwind retainer 03.txt"
        func write(_ name: String) throws { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        try write(source)
        try write("invoice-202.txt")
        let model = makeWindow()
        try model.prepareSelection(root)
        model.scopeConfirmed = true
        model.scanFolder()
        try await settle(model)
        model.approveCategories(["Client work", "Invoices", "Documents"])
        try await settle(model)
        let seed = try row(source, in: model)
        model.setCategory("Client work", for: seed.id)
        model.commit()
        try await settle(model)
        let seedBatch = try receipt(model, seed.id, .moved)
        try check(seedBatch.rows.first(where: { $0.filename == source })?.feedback?.origin == .manual, "Missing manual origin")
        try check(seedBatch.rows.first(where: { $0.filename == "invoice-202.txt" })?.feedback?.origin == .automatic, "An automatic suggestion became a manual choice")
        guard let folder = model.folder else { throw Failure("Missing fixture folder") }
        try write(arrival)
        let reopened = makeWindow()
        reopened.openRecent(folder)
        try await settle(reopened)
        reopened.refreshReview()
        try await settle(reopened)
        let learned = try row(arrival, in: reopened)
        try check(learned.category == "Client work" && learned.usesFilingHistory && learned.explanation.contains("manual choice"), "Local preference failed across relaunch")
        reopened.commit()
        try await settle(reopened)
        let learnedBatch = try receipt(reopened, learned.id, .moved)
        try check(learnedBatch.rows.first(where: { $0.id == learned.id })?.feedback?.origin == .excluded, "A prediction became evidence for itself")
        reopened.undo(seedBatch)
        try await settle(reopened)
        try write(third)
        reopened.refreshReview()
        try await settle(reopened)
        try check(try row(third, in: reopened).category == "Documents", "Undone move still taught the destination")

        let invoices = root.appendingPathComponent("Invoices")
        try fm.createDirectory(at: invoices, withIntermediateDirectories: true)
        try fm.moveItem(at: root.appendingPathComponent(source), to: invoices.appendingPathComponent(source))
        reopened.refreshReview()
        try await settle(reopened)
        try check(try row(third, in: reopened).category == "Invoices", "Manual Finder placement was not recognized")
        reopened.reviewCategories()
        reopened.approveCategories(["Client work", "Invoices", "Documents"], instructions: ["Client work": "northwind"])
        try await settle(reopened)
        try check(try row(third, in: reopened).category == "Client work" && !row(third, in: reopened).usesFilingHistory, "History overrode a written instruction")
        try checkWeights(root: root)
        print("PASS: completed manual and automatic choices, local learning across relaunch, Finder placement, written instructions, weighting, conflicting examples, Undo and feedback-loop prevention.")
    }

    private static func checkWeights(root: URL) throws {
        let work = StoreCategory(name: "Work"), home = StoreCategory(name: "Home")
        func example(_ file: String, _ category: StoreCategory, _ origin: FinderFilingFeedback.Origin) -> FinderReceiptRow {
            FinderReceiptRow(id: UUID().uuidString, filename: file, source: root.appendingPathComponent(file),
                             action: .move(category: category.name), status: .moved, message: "",
                             feedback: FinderFilingFeedback(categoryID: category.id, origin: origin))
        }
        let file = ScannedFile(id: "new", version: "1", filename: "Cedar retainer May.pdf", size: 1, modified: Date(), folderID: "A")
        func decide(_ rows: [FinderReceiptRow], folder: String = "A", file candidate: ScannedFile? = nil) -> String? {
            let batch = FinderReceipt(id: UUID(), folderID: "A", date: Date(), scheduled: false, rows: rows)
            return FinderFilingHistory(folderID: folder, root: root, categories: [work, home], receipts: [batch], pins: [:], protectedPaths: [:])
                .suggestion(for: candidate ?? file, baseline: nil)?.category
        }
        let close = example("Cedar retainer March.pdf", work, .manual)
        let partial = example("Cedar forecast.pdf", work, .manual)
        let automatic = (1...10).map { example("Cedar retainer " + String($0) + ".pdf", home, .automatic) }
        try check(decide([close] + automatic) == work.name, "Many automatic moves drowned out a close manual choice")
        try check(decide([partial]) == nil && decide([partial, example("Cedar bid.pdf", work, .automatic), example("Cedar budget.pdf", work, .automatic)]) == work.name, "Weak automatic examples did not contribute")
        try check(decide([close, example("Cedar retainer July.pdf", home, .manual)]) == Classifier.review, "Conflicting manual choices were resolved arbitrarily")
        try check(decide([close], folder: "B") == nil, "History crossed source folders")
        let unrelated = ScannedFile(id: "newer", version: "2", filename: "scan_1034.pdf", size: 1, modified: Date(), folderID: "A")
        try check(decide([close] + automatic, file: unrelated) == nil, "A common extension taught a rule")
    }
}
