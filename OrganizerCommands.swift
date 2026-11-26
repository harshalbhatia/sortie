import AppKit
import PDFKit
import SwiftUI

struct OrganizerCommand: Identifiable {
    let id: String
    let title: String
    let key: String
    let modifiers: NSEvent.ModifierFlags
    let hint: String
    let enabled: Bool
    let keywords: String
    let action: () -> Void
}

struct OrganizerOption: Identifiable {
    let id: String
    let title: String
}

extension OrganizerModel {
    func openSheet(_ next: OrganizerSheet) {
        textInput = ""; optionIndex = 0; sheetError = ""
        if next == .rename { textInput = currentCategory?.name ?? "" }
        if next == .search { textInput = search }
        if next == .settings {
            settingsBaseline = (graceDays, allowExcerpts, bareKeys)
            graceDays = folder?.settings.graceDays ?? 3
            allowExcerpts = folder?.settings.excerptsAllowed ?? true
        }
        sheet = next
    }
    func closeSheet() {
        if let baseline = settingsBaseline {
            graceDays = baseline.days; allowExcerpts = baseline.excerpts; bareKeys = baseline.bare
            settingsBaseline = nil
        }
        sheet = nil; sheetError = ""; previewData = nil; previewMessage = ""
    }
    func showPanel(_ next: OrganizerPanel) {
        panelQuery = ""; panelIndex = 0; panel = next
    }
    var options: [OrganizerOption] {
        let source: [OrganizerOption]
        switch sheet {
        case .category: source = categoryList.items.map { OrganizerOption(id: $0.id, title: $0.name) }
        case .merge: source = categories.filter { $0.id != currentCategory?.id }.map { OrganizerOption(id: $0.id, title: $0.name) }
        case .filter:
            source = [OrganizerOption(id: "", title: "All files")] + categoryList.items.map { OrganizerOption(id: $0.id, title: $0.name) } + [OrganizerOption(id: Self.unassigned, title: "Needs review")]
        case .recent: source = recent.map { OrganizerOption(id: $0.id, title: $0.path) }
        default: return []
        }
        return source.filter { textInput.isEmpty || $0.title.localizedCaseInsensitiveContains(textInput) }
    }
    func chooseOption(_ entry: OrganizerOption) {
        switch sheet {
        case .category:
            stage(category: entry.id, evidence: "You chose this category. Saving pins this choice for this file.", pinned: true, included: true, advance: true)
        case .merge:
            guard let old = currentCategory else { return }
            // Approved categories with active assignments cannot be removed by a vocabulary edit.
            guard !saved.values.contains(where: { $0.categoryID == old.id }) else {
                sheetError = "Reassign files with this saved category before merging it."; return
            }
            categories.remove(at: categoryIndex); categoryIndex = categories.firstIndex { $0.id == entry.id } ?? 0
        case .filter: filter = entry.id.isEmpty ? nil : entry.id; selected = visibleFiles.first?.id
        case .recent:
            if let item = recent.first(where: { $0.id == entry.id }) { openRecent(item) }
            return
        default: return
        }
        closeSheet()
    }
    func confirmName() {
        guard let name = cleanNames([textInput]).first else { sheetError = "Enter a category name of 1 to 48 characters. Needs Review is reserved."; return }
        let currentID = sheet == .rename ? currentCategory?.id : nil
        guard !categories.contains(where: { $0.id != currentID && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            sheetError = "A category already has this name."; return
        }
        if sheet == .rename, let currentID { categories[categoryIndex] = StoreCategory(id: currentID, name: name) }
        else if categories.count < 24 { categories.append(StoreCategory(name: name)); categoryIndex = categories.count - 1 }
        closeSheet()
    }
    func applySettings() {
        if var item = folder {
            item.settings.graceDays = graceDays; item.settings.excerptsAllowed = allowExcerpts
            do {
                // A new folder is persisted only after scope approval.
                if let store, try store.folders().contains(where: { $0.id == item.id }) {
                    let changedDays = settingsBaseline?.days == graceDays ? nil : graceDays
                    let changedConsent = settingsBaseline?.excerpts == allowExcerpts ? nil : allowExcerpts
                    let updated = try store.updateSettings(folderID: item.id, graceDays: changedDays, excerptsAllowed: changedConsent)
                    item.settings = updated.settings
                    graceDays = updated.settings.graceDays; allowExcerpts = updated.settings.excerptsAllowed
                }
                folder = item; try loadRecent()
            } catch { sheetError = error.localizedDescription; return }
        }
        settingsBaseline = nil
        closeSheet(); status = "Settings saved."
    }
    func pause(_ item: FolderRecord) {
        do {
            guard let store else { return }
            let changed = try store.setPaused(folderID: item.id, paused: !item.settings.paused)
            if folder?.id == item.id { folder = changed }
            try loadRecent()
            status = changed.settings.paused ? "Scheduled rules are paused for this folder." : "Scheduled rules can run for this folder."
        } catch { status = error.localizedDescription }
    }
    func openPreview() {
        guard let file = focusedFile else { return }
        openSheet(.preview); previewPage = 0; previewPages = 0; previewMessage = "Opening the local preview…"
        if isSample { previewMessage = samplePreview(file.filename); return }
        guard let location = root else { return }
        Task {
            do {
                let data = try await Task.detached { try LocalFolder.previewData(file, in: location) }.value
                guard sheet == .preview, selected == file.id else { return }
                previewPages = file.filename.lowercased().hasSuffix(".pdf") ? (PDFDocument(data: data)?.pageCount ?? 0) : 0
                previewData = data; previewMessage = ""
            } catch { if sheet == .preview, selected == file.id { previewMessage = error.localizedDescription } }
        }
    }
    func reveal() {
        guard let file = focusedFile, let root else { return }
        do { try LocalFolder.withVerifiedURL(file, in: root) { NSWorkspace.shared.activateFileViewerSelecting([$0]) } }
        catch { status = error.localizedDescription }
    }
    func useExcerpt() {
        guard let file = focusedFile, allowExcerpts, Classifier.isAvailable else { return }
        closeSheet()
        let location = root
        begin("Reading the approved excerpt from \(file.filename)…") { [self] run in
            let text: String
            if let location {
                guard let folder, let store else { throw Problem("Choose the folder again.") }
                let current = try store.approveScope(folder)
                guard current.settings.excerptsAllowed else { allowExcerpts = false; throw Problem("Excerpt requests are off for this folder.") }
                text = try await Task.detached { try LocalFolder.excerpt(file, in: location) }.value
            } else { text = samplePreview(file.filename, placeholder: "") }
            try stillCurrent(run)
            guard !text.isEmpty else { status = "No readable excerpt. Choose a category or leave this file for later."; return }
            let result = try await Classifier.decision(Sample(filename: file.filename, excerpt: text), categories: categoryList.items.map(\.name))
            try stillCurrent(run)
            if let location { _ = try LocalFolder.verifiedURL(file, in: location) }
            let category = categoryList.items.first { $0.name == result.category }
            stage(category: category?.id, evidence: "Approved excerpt · " + result.evidence, pinned: false, included: category != nil, advance: false)
            status = "Reviewed one approved excerpt from \(file.filename)."
        }
    }
    func exitReview() {
        if selectedCount > 0 || !draftChanges.isEmpty { openSheet(.discard) }
        else { finishDiscard() }
    }
    func finishDiscard() {
        closeSheet(); drafts = [:]; draftChanges = []; filter = nil; search = ""
        page = .browse; selected = files.first?.id; status = "Draft closed."
    }
    func command(_ id: String, _ title: String, _ key: String, _ mods: NSEvent.ModifierFlags = [], enabled: Bool = true, words: String = "", _ action: @escaping () -> Void) -> OrganizerCommand {
        let modified = !bareKeys && mods.isEmpty && key.count == 1 && key.first?.isLetter == true
        let activeMods: NSEvent.ModifierFlags = modified ? .control : mods
        let symbols = (activeMods.contains(.control) ? "⌃" : "") + (activeMods.contains(.option) ? "⌥" : "") + (activeMods.contains(.shift) ? "⇧" : "") + (activeMods.contains(.command) ? "⌘" : "")
        let keyName = ["return": "↩", "escape": "Esc", "space": "Space", "up": "↑", "down": "↓"][key] ?? key.uppercased()
        return OrganizerCommand(id: id, title: title, key: key, modifiers: activeMods, hint: symbols + keyName, enabled: enabled, keywords: words, action: action)
    }
    var activeCommands: [OrganizerCommand] {
        var result: [OrganizerCommand] = []
        if busy {
            if canReviewNow {
                result.append(command("reviewNow", "Review now", "v", enabled: !reviewRequested) {
                    self.reviewRequested = true; self.status = "Finishing the current file. The remaining files will be ready for manual review."
                })
            }
            if !committing { result.append(command("cancelWork", "Cancel", "escape") { self.cancelWork(); self.status = "Run canceled." }) }
        } else if let sheet {
            result.append(command("close", sheet == .discard ? "Keep reviewing" : "Close", "escape", words: "cancel back") { self.closeSheet() })
            switch sheet {
            case .add, .rename: result.append(command("name", sheet == .add ? "Add category" : "Rename category", "return") { self.confirmName() })
            case .remove: result.append(command("removeOK", "Remove from list", "return", .command) {
                self.categories.remove(at: self.categoryIndex); self.categoryIndex = self.bounded(self.categoryIndex, count: self.categories.count); self.closeSheet()
            })
            case .merge, .category, .filter, .recent:
                result += arrows(options.count)
                result.append(command("choose", sheet == .merge ? "Merge categories" : "Choose", "return", enabled: options.indices.contains(optionIndex)) {
                    if self.options.indices.contains(self.optionIndex) { self.chooseOption(self.options[self.optionIndex]) }
                })
            case .excerpt:
                result.append(command("excerptOK", "Use this file’s excerpt", "return", .command, enabled: Classifier.isAvailable && allowExcerpts) { self.useExcerpt() })
            case .preview:
                result.append(command("hidePreview", "Close preview", "space") { self.closeSheet() })
                if previewPages > 1 {
                    result += [command("prevPage", "Previous page", "up", enabled: previewPage > 0) { self.previewPage -= 1 },
                               command("nextPage", "Next page", "down", enabled: previewPage + 1 < previewPages) { self.previewPage += 1 }]
                }
            case .discard: result.append(command("discard", "Discard draft", "d", .command) { self.finishDiscard() })
            case .search: result.append(command("find", "Apply search", "return") { self.search = self.textInput; self.selected = self.visibleFiles.first?.id; self.closeSheet() })
            case .settings:
                result.append(command("bare", bareKeys ? "Turn off letter shortcuts" : "Turn on letter shortcuts", "b") { self.bareKeys.toggle() })
                if folder != nil {
                    result += [
                        command("less", "One day less", "-", enabled: graceDays > 0) { self.graceDays -= 1 },
                        command("moreDays", "One day more", "+", enabled: graceDays < 365) { self.graceDays += 1 },
                        command("allow", allowExcerpts ? "Turn off excerpt requests" : "Allow excerpt requests", "e") { self.allowExcerpts.toggle() }
                    ]
                    if let item = folder, item.bookmark != nil, recent.contains(where: { $0.id == item.id }) {
                        result.append(command("revoke", "Revoke folder access…", "r") { self.openSheet(.revoke) })
                    }
                }
                result.append(command("saveSettings", "Save settings", "return", .command) { self.applySettings() })
            case .revoke:
                result.append(command("revokeOK", "Revoke access", "return", .command) {
                    do {
                        guard let id = self.folder?.id else { return }
                        try self.store?.revoke(folderID: id); self.closeSheet(); self.goHome(); self.status = "Folder access revoked."
                    } catch { self.sheetError = error.localizedDescription }
                })
            }
        } else {
            switch page {
            case .welcome:
                result += [command("folder", "Choose local folder…", "o", .command) { self.chooseFolder() },
                           command("sample", "Try sample files", "t") { self.trySamples() },
                           command("recent", "Open saved folder…", "r", enabled: !recent.isEmpty) { self.openSheet(.recent) }]
            case .scope:
                result += [command("confirmScope", confirmed ? "Outside sync jobs ✓" : "Confirm outside sync jobs", "v") { self.confirmed.toggle() },
                           command("scan", "Preview groups on this Mac", "return", .command, enabled: confirmed) { self.startScan() },
                           command("folder", "Choose another folder…", "o", .command) { self.chooseFolder() },
                           command("sample", "Try sample files", "t") { self.trySamples() },
                           command("home", "Back", "escape") { self.goHome() }]
            case .categories:
                result += arrows(categories.count)
                result += [command("add", "Add", "n", enabled: categories.count < 24) { self.openSheet(.add) },
                           command("rename", "Rename", "r", enabled: currentCategory != nil) { self.openSheet(.rename) },
                           command("merge", "Merge…", "m", enabled: categories.count > 1) { self.openSheet(.merge) },
                           command("remove", "Remove…", "d", enabled: currentCategory != nil) { self.openSheet(.remove) },
                           command("classify", "Use \(categories.count) categories and classify", "return", .command, enabled: !categories.isEmpty) { self.approveAndClassify() },
                           command("back", "Back", "escape") {
                               self.categories = self.categoryList.items
                               self.page = self.categoryList.items.isEmpty ? .scope : .browse
                           }]
            case .review, .browse:
                let review = page == .review, file = focusedFile, row = file.flatMap { drafts[$0.id] }
                result += [command("previous", "Previous", "k", enabled: !visibleFiles.isEmpty) { self.selectStep(-1) },
                           command("next", "Next", "j", enabled: !visibleFiles.isEmpty) { self.selectStep(1) },
                           command("preview", "Preview", "space", enabled: file != nil) { self.openPreview() },
                           command("reveal", "Reveal in Finder", "r", .command, enabled: file != nil && !isSample) { self.reveal() },
                           command("search", "Search", "f", .command) { self.openSheet(.search) },
                           command("filter", "Filter categories", "g") { self.openSheet(.filter) },
                           command("more", "More", "m", words: "actions") { self.showPanel(.commands) }]
                if review {
                    result += [command("accept", "Accept", "a", enabled: row?.category != nil && row?.stale == false) { self.stage(category: row?.category, included: true, advance: true) },
                               command("category", "Category…", "c", enabled: file != nil && row?.stale == false, words: "change category correct assign") { self.openSheet(.category) },
                               command("later", "Later", "l", enabled: file != nil && row?.stale == false, words: "defer skip") { self.stage(category: row?.category, included: false, advance: true) },
                               command("toggle", "Include / exclude", "x", enabled: row?.category != nil && row?.stale == false) { if let file { self.toggle(file) } },
                               command("excerpt", "Use excerpt…", "e", enabled: file != nil && row?.stale == false && allowExcerpts && Classifier.isAvailable) { self.openSheet(.excerpt) },
                               command("save", "Save \(selectedCount) \(selectedCount == 1 ? "label" : "labels")", "return", .command, enabled: selectedCount > 0) { self.save() },
                               command("undo", "Undo decision", "z", .command, enabled: !draftChanges.isEmpty) { self.undoDraft() },
                               command("cancel", "Cancel", "escape") { self.exitReview() }]
                } else {
                    result += [command("classify", "Preview with saved categories", "return", .command) { self.classify() },
                               command("edit", "Edit categories", "c") { self.categories = self.categoryList.items; self.categoryIndex = 0; self.page = .categories },
                               command("history", "History", "h") { self.refresh(); self.historyIndex = 0; self.page = .history },
                               command("undo", "Undo this batch", "z", .command, enabled: receipt != nil) { self.undoSaved() },
                               command("rules", "Rules and schedules", "u", enabled: !isSample) { self.toolsMode = .rules },
                               command("dupes", "Exact duplicates", "d", enabled: !isSample) { self.toolsMode = .duplicates },
                               command("pause", folder?.settings.paused == true ? "Resume schedule" : "Pause schedule", "p", enabled: !isSample) { if let item = self.folder { self.pause(item) } },
                               command("home", "Folders", "escape") { self.goHome() }]
                }
            case .history:
                result += arrows(history.count)
                result += [command("undo", "Undo this batch", "z", .command, enabled: currentBatch?.canUndo == true && currentBatch?.undone == false) { self.undoSaved() },
                           command("back", "Folder view", "escape") { self.page = .browse }]
            }
            result.append(command("settings", "Settings", ",", .command) { self.openSheet(.settings) })
        }
        result += [command("commands", "Commands", "k", .command) { self.showPanel(.commands) },
                   command("shortcuts", "Shortcuts", "?") { self.showPanel(.shortcuts) }]
        return result
    }
    func arrows(_ count: Int) -> [OrganizerCommand] {
        [command("up", "Previous", "up", enabled: count > 0) { self.selectStep(-1) },
         command("down", "Next", "down", enabled: count > 0) { self.selectStep(1) }]
    }
    var panelCommands: [OrganizerCommand] {
        activeCommands.filter { cmd in
            !["commands", "shortcuts", "more"].contains(cmd.id) &&
            (panelQuery.isEmpty || (cmd.title + " " + cmd.keywords).localizedCaseInsensitiveContains(panelQuery))
        }
    }
    func invokePanel() {
        guard panelCommands.indices.contains(panelIndex) else { return }
        let item = panelCommands[panelIndex]
        guard item.enabled else { return }
        panel = nil; item.action()
    }
    func handle(_ event: NSEvent) -> Bool {
        guard toolsMode == nil else { return false }
        let text = event.window?.firstResponder as? NSTextView
        if text?.hasMarkedText() == true { return false }
        let base = event.charactersIgnoringModifiers?.lowercased() ?? ""
        var mods = event.modifierFlags.intersection([.shift, .control, .command, .option])
        let key: String
        switch event.keyCode {
        case 36, 76: key = "return"
        case 53: key = "escape"
        case 125: key = "down"
        case 126: key = "up"
        case 49: key = "space"
        default:
            if base == "?" || base == "+" { mods.remove(.shift) }
            key = base
        }
        if panel != nil {
            if mods.isEmpty {
                switch key {
                case "escape": if !event.isARepeat { panel = nil }; return true
                case "return": if !event.isARepeat { invokePanel() }; return true
                case "up", "down": selectStep(key == "up" ? -1 : 1); return true
                default: break
                }
            }
            return false
        }
        if text?.isEditable == true {
            if key == "z", mods == .command { return false }
            if key.count == 1, mods.isEmpty { return false }
            if key == "space" { return false }
        }
        if mods.isEmpty, sheet == nil, !busy, page == .review || page == .browse, ["up", "down"].contains(key) {
            selectStep(key == "up" ? -1 : 1); return true
        }
        guard let item = activeCommands.first(where: { $0.key == key && $0.modifiers == mods }) else { return false }
        if item.enabled && (!event.isARepeat || ["up", "down", "previous", "next"].contains(item.id)) { item.action() }
        return true
    }
}
