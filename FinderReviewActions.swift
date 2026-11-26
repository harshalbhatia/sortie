import AppKit
import Foundation

extension FinderModel {
    private func rememberDraft() {
        undoEdits.append((rows, keepers))
        if undoEdits.count > 40 { undoEdits.removeFirst() }
        canUndoDraft = true
        token = UUID()
    }

    func undoDraft() {
        guard page == .spread, !busy, let previous = undoEdits.popLast() else { return }
        stopClassification()
        rows = previous.rows
        keepers = previous.keepers
        canUndoDraft = !undoEdits.isEmpty
        token = UUID()
        status = "Draft change undone."
    }

    func setCategory(_ category: String?, for id: String) {
        guard page == .spread, !busy, !accessLost, category == nil || approved.items.contains(where: { $0.name == category }),
              let i = rows.firstIndex(where: { $0.id == id }), !rows[i].isStale else { return }
        rememberDraft()
        rows[i].category = category
        rows[i].usesFilingHistory = false
        rows[i].isPinned = true
        rows[i].trash = false
        rows[i].evidence = category.map { "You chose \($0) for this file." } ?? "You chose to keep this file here."
        keepers[id] = nil
        status = ""
    }

    func toggleTrash(_ id: String) {
        guard page == .spread, !busy, !accessLost, let i = rows.firstIndex(where: { $0.id == id }),
              !rows[i].isStale else { return }
        if !rows[i].trash, keepers.values.contains(where: { $0.id == id }) {
            status = "This file is the keeper. Unstage the other copy first."
            return
        }
        rememberDraft()
        rows[i].trash.toggle()
        if !rows[i].trash { keepers[id] = nil }
        status = rows[i].trash ? "Staged for Finder Trash. Approve the batch to apply." : "Removed from the Trash list."
    }

    func cancelDuplicateScan() {
        duplicateTask?.cancel()
        duplicateTask = nil
        checkingCopies = false
        copyRun = UUID()
    }

    func compareDuplicates() {
        guard page == .spread, let root, !accessLost else { return }
        cancelDuplicateScan()
        let run = copyRun, files = rows.map(\.file)
        copyReport = DuplicateReport()
        copyError = nil
        guard !files.isEmpty else { return }
        var filed: [FiledCopyReference] = []
        var seen = Set<String>()
        for batch in history.sorted(by: { $0.date > $1.date }) where batch.folderID == folderID {
            for row in batch.rows where row.status != .kept && row.status != .skipped {
                guard seen.insert(row.id).inserted, row.status == .moved, case .move(let category) = row.action,
                      !protectedIDs.contains(row.id), let destination = row.destination,
                      destination.deletingLastPathComponent().standardizedFileURL.path == root.appendingPathComponent(category).standardizedFileURL.path,
                      actualPaths[row.id] == destination.path else { continue }
                filed.append(FiledCopyReference(id: row.id, category: category, filename: destination.lastPathComponent))
            }
        }
        guard files.count > 1 || !filed.isEmpty else { return }
        checkingCopies = true
        let scan = Task.detached(priority: .utility) { [filed] in
            try LocalFolder.duplicateReport(in: root, files: files, previouslyFiled: filed)
        }
        duplicateTask = Task { [weak self] in
            let result = await withTaskCancellationHandler { await scan.result } onCancel: { scan.cancel() }
            guard let self, self.copyRun == run else { return }
            self.checkingCopies = false
            self.duplicateTask = nil
            switch result {
            case .success(let report): self.copyReport = report
            case .failure(let error): self.copyError = error.localizedDescription
            }
        }
    }

    func chooseDuplicate(keeper: ScannedFile, discard: ScannedFile) {
        guard page == .spread, !busy, let root, !accessLost, keeper.id != discard.id,
              let survivor = rows.first(where: { $0.file == keeper }), !survivor.trash,
              let i = rows.firstIndex(where: { $0.file == discard }), !rows[i].isStale,
              !keepers.values.contains(where: { $0.id == discard.id }),
              duplicateGroups.contains(where: { $0.contains(keeper) && $0.contains(discard) }) else {
            status = "Choose a keeper that will remain on disk."
            return
        }
        do {
            _ = try LocalFolder.verifiedDuplicateURL(keeper: keeper, other: discard, in: root)
            rememberDraft()
            rows[i].trash = true
            keepers[discard.id] = keeper
            status = "One exact copy is staged. The batch approval still applies."
        } catch { status = error.localizedDescription }
    }

    func commit() {
        guard page == .spread, !busy, !accessLost, !waitingForDestinations, let root, let folder, let store else { return }
        cancelDuplicateScan()
        stopClassification()
        let snapshot = rows, categories = approved, reviewedKeepers = keepers, batchID = token, executor = self.executor
        let plan = snapshot.map { row -> FinderPlanItem in
            let action: FinderAction
            if row.isStale { action = .keep }
            else if row.trash { action = .trash }
            else if let category = row.destination { action = .move(category: category) }
            else { action = .keep }
            var feedback: FinderFilingFeedback?
            if case .move(let name) = action, let category = categories.items.first(where: { $0.name == name }) {
                let origin: FinderFilingFeedback.Origin
                if category.id == categories.catchAllID || row.usesFilingHistory { origin = .excluded }
                else { origin = row.isPinned ? .manual : .automatic }
                feedback = FinderFilingFeedback(categoryID: category.id, origin: origin)
            }
            return FinderPlanItem(file: row.file, action: action, duplicateKeeper: reviewedKeepers[row.id], feedback: feedback)
        }
        let pinned = snapshot.filter { row in
            row.isPinned && !row.isStale && !row.trash && (!protectedIDs.contains(row.id) || row.category != nil)
        }
        let edits = pinned.map { row in
            LabelEdit(fileID: row.id, version: row.file.version, name: row.file.filename,
                      categoryID: categories.items.first(where: { $0.name == row.category })?.id,
                      pinned: true, expectedRevision: committedLabels[row.id]?.revision ?? 0)
        }
        work("Applying the approved Finder changes…") { [self] in
            let result = try await Task.detached {
                guard try store.folders().contains(where: { $0.id == folder.id && $0.bookmark == folder.bookmark }),
                      try store.categories(folderID: folder.id) == categories,
                      plan.allSatisfy({ item in
                          if case .move(let name) = item.action { return categories.items.contains { $0.name == name } }
                          return true
                      }) else { throw Problem("Folder access or categories changed. Review the folder again.") }
                // Persist explicit file pins before a subsequent scheduled check can use these files.
                if !edits.isEmpty {
                    let byID = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.id, $0.file) })
                    _ = try store.save(batchID: "finder-pin-" + batchID.uuidString, folderID: folder.id,
                                       categoryRevision: categories.revision, edits: edits, source: "Finder correction") { id in
                        guard let file = byID[id] else { return nil }
                        return (try? LocalFolder.verifiedURL(file, in: root)) == nil ? nil : file.version
                    }
                }
                return try executor.execute(root: root, folderID: folder.id, items: plan, batchID: batchID)
            }.value
            finishDraft(with: result)
            applyReceipt(result)
            committedLabels = try store.assignments(folderID: folder.id)
        }
    }

    func undo(_ receipt: FinderReceipt, fileIDs: Set<String>? = nil) {
        restore(receipt, fileIDs: fileIDs, approvedAlternate: nil)
    }

    func previewRestoreAs(_ receipt: FinderReceipt, rowID: String) throws -> URL {
        guard !busy, !accessLost, let root, receipt.folderID == folderID else {
            throw Problem("Reconnect the original folder before restoring a file.")
        }
        return try executor.previewRestoreAs(root: root, batchID: receipt.id, rowID: rowID)
    }

    func restoreAs(_ receipt: FinderReceipt, rowID: String, approvedURL: URL) {
        restore(receipt, fileIDs: [rowID], approvedAlternate: approvedURL)
    }

    private func restore(_ receipt: FinderReceipt, fileIDs: Set<String>?, approvedAlternate: URL?) {
        guard !busy, !accessLost, let root, receipt.folderID == folderID, fileIDs?.isEmpty != true else { return }
        let executor = self.executor
        work("Restoring the approved files…") { [self] in
            let result = try await Task.detached {
                try executor.restoreFiles(root: root, batchID: receipt.id, fileIDs: fileIDs,
                                          approvedAlternate: approvedAlternate)
            }.value
            applyReceipt(result)
        }
    }

    private func finishDraft(with updated: FinderReceipt) {
        resetDraft()
        let occupied = updated.rows.filter { [.blocked,.uncertain,.skipped].contains($0.status) }
        let completed = Set(updated.rows.filter { [.moved,.trashed,.restored,.blocked,.uncertain].contains($0.status) }.map(\.id))
        inventory.files.removeAll { completed.contains($0.id) }
        rows.removeAll { completed.contains($0.id) }
        for i in rows.indices where occupied.contains(where: { $0.id == rows[i].id }) {
            rows[i].category = nil; rows[i].trash = false; rows[i].isStale = true
            rows[i].evidence = occupied.first { $0.id == rows[i].id }?.message ?? "Review this file again."
        }
    }

    private func applyReceipt(_ updated: FinderReceipt) {
        receipt = updated
        history = [updated] + history.filter { $0.id != updated.id }
        refreshLocations()
        page = .receipt
        let occupied = updated.rows.filter { [.blocked,.uncertain,.skipped].contains($0.status) }
        status = occupied.isEmpty ? "" : "\(occupied.count) item(s) need attention. See the receipt for the affected paths."
    }

    func scheduledChange(_ id: String) {
        guard folderID == id, !busy else { return }
        history = (try? executor.history(folderID: id)) ?? history
        if let issue = smart.state(folderID: id)?.accessProblem, root == nil || (try? LocalFolder.folderID(root!)) != id {
            accessLost = true; stopClassification(); page = .attention; status = issue
        }
        if page == .attention && !accessLost { readFolder(destination: .attention) }
    }
}
