import SwiftUI

struct WelcomeScreen: View {
    @ObservedObject var model: OrganizerModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Image(systemName: "folder.fill").font(.system(size: 46)).foregroundStyle(.indigo)
                Text("Find files by category").font(.system(size: 34, weight: .semibold))
                Text("Choose one local folder. Review its files, then save category labels on this Mac. Each original keeps its Finder path.")
                    .font(.title3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 10) {
                    Label("Example saved label", systemImage: "tag").font(.headline)
                    HStack {
                        Image(systemName: "doc"); Text("march-invoice-2026.pdf").font(.body.monospaced())
                        Spacer(); Text("Invoices").foregroundStyle(.indigo)
                    }
                    Text("Finder location · Downloads/march-invoice-2026.pdf").font(.callout).foregroundStyle(.secondary)
                }.padding(16).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                HStack { ActionKey("folder", primary: true); ActionKey("sample") }.controlSize(.large)
                if !model.recent.isEmpty { ActionKey("recent") }
            }.frame(maxWidth: 610, alignment: .leading).padding(40).frame(maxWidth: .infinity)
        }.defaultScrollAnchor(.center)
    }
}

struct ScopeScreen: View {
    @ObservedObject var model: OrganizerModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("Folder scope", systemImage: "folder").font(.largeTitle.bold())
                Text(model.folderPath).font(.body.monospaced()).textSelection(.enabled)
                Divider()
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                    GridRow { Text("Files").foregroundStyle(.secondary); Text("Top-level local files. Subfolders are skipped.") }
                    GridRow { Text("Model input").foregroundStyle(.secondary); Text("File names and types") }
                    GridRow { Text("Recent files").foregroundStyle(.secondary); Text(model.graceDays == 0 ? "Include new files" : "Skip files changed within \(model.graceDays) days") }
                    GridRow { Text("Save location").foregroundStyle(.secondary); Text("Sortie’s private label database") }
                }
                Divider()
                Text("Other software can sync or back up this folder. Confirm that this folder is outside your sync jobs.").foregroundStyle(.secondary)
                ActionKey("confirmScope")
                HStack { ActionKey("scan", primary: true); ActionKey("folder"); ActionKey("sample") }
                if !model.skipped.isEmpty { SkipCounts(model: model) }
                ActionKey("home")
            }.frame(maxWidth: 740, alignment: .leading).padding(28).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SkipCounts: View {
    @ObservedObject var model: OrganizerModel
    var body: some View {
        let reasons = model.skipped.keys.sorted().map { "\(model.skipped[$0] ?? 0) \($0.lowercased())" }
        Text("Skipped · " + reasons.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
    }
}

struct CategoryScreen: View {
    @ObservedObject var model: OrganizerModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review category names").font(.largeTitle.bold())
            Text("Approve the categories before classifying \(model.files.count) files. You can change the label for each file during review.").foregroundStyle(.secondary)
            HStack { ActionKey("add"); ActionKey("rename"); ActionKey("merge"); ActionKey("remove"); Spacer(); ActionKey("up"); ActionKey("down") }
            List(selection: Binding<Int?>(get: { model.categoryIndex }, set: { if let value = $0 { model.categoryIndex = value } })) {
                ForEach(Array(model.categories.enumerated()), id: \.element.id) { i, item in
                    Label(item.name, systemImage: "tag").padding(.vertical, 4).tag(i)
                }
            }.listStyle(.inset).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            if !model.skipped.isEmpty { SkipCounts(model: model) }
            HStack { ActionKey("back"); Spacer(); ActionKey("classify", primary: true) }
        }.padding(20)
    }
}

struct FilesScreen: View {
    @ObservedObject var model: OrganizerModel
    @FocusState private var summaryFocused: Bool
    var review: Bool { model.page == .review }
    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 890
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(review ? "Review files" : "Folder view").font(.title.bold())
                        Text(review ? "Draft labels · names and types by default" : model.folderPath).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if !wide || !review { ActionKey("filter") }
                    ActionKey("search")
                    if !review { ActionKey("history") }
                    ActionKey("more")
                }.padding(.horizontal, 14).padding(.vertical, 10)
                Divider()
                if wide {
                    HStack(spacing: 0) {
                        categorySidebar.frame(width: 158)
                        Divider()
                        fileList.frame(minWidth: 255, maxWidth: .infinity)
                        Divider()
                        FileDetails(model: model).frame(width: min(340, geometry.size.width * 0.31))
                    }
                } else {
                    VStack(spacing: 0) {
                        fileList
                        Divider()
                        FileDetails(model: model, compact: true).frame(height: max(112, min(168, geometry.size.height * 0.29)))
                    }
                }
                Divider()
                if review {
                    ViewThatFits(in: .horizontal) {
                        HStack { ActionKey("previous"); ActionKey("next"); ActionKey("preview"); ActionKey("accept"); ActionKey("category"); ActionKey("later"); Spacer(); ActionKey("undo") }
                        HStack { ActionKey("previous"); ActionKey("next"); ActionKey("preview"); ActionKey("accept"); ActionKey("category"); ActionKey("later"); Spacer() }
                    }.padding(.horizontal, 14).padding(.vertical, 8)
                    Divider()
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(model.selectedCount) selected · \(model.files.count - model.selectedCount) left out").font(.headline)
                            Text("Finder location · " + model.folderPath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }.focusable().focused($summaryFocused)
                        Spacer(); ActionKey("cancel"); ActionKey("save", primary: true)
                    }.padding(.horizontal, 14).padding(.vertical, 9)
                } else {
                    HStack { ActionKey("home"); ActionKey("edit"); if model.receipt != nil { ActionKey("undo") }; Spacer(); ActionKey("classify", primary: true) }.padding(10)
                    if wide {
                        HStack { ActionKey("previous"); ActionKey("next"); ActionKey("rules"); ActionKey("dupes"); ActionKey("pause"); Spacer() }.padding(.horizontal, 10).padding(.bottom, 8)
                    }
                }
            }
        }
        .onChange(of: model.selected) { if review && model.selected == nil { summaryFocused = true } }
    }

    var categorySidebar: some View {
        let counts = Dictionary(grouping: model.files, by: { model.categoryFor($0) ?? OrganizerModel.unassigned }).mapValues(\.count)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Categories").font(.headline).padding(.horizontal, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    categoryRow("All files", nil, model.files.count)
                    ForEach(model.categoryList.items) { category in
                        categoryRow(category.name, category.id, counts[category.id] ?? 0)
                    }
                    categoryRow("Needs review", OrganizerModel.unassigned, counts[OrganizerModel.unassigned] ?? 0)
                }
            }
            ActionKey("filter").padding(.horizontal, 4)
        }.padding(8).frame(maxHeight: .infinity, alignment: .topLeading)
    }
    func categoryRow(_ title: String, _ id: String?, _ count: Int) -> some View {
        Button { model.filter = id; model.selected = model.visibleFiles.first?.id } label: {
            HStack { Text(title).lineLimit(2); Spacer(); Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                .padding(.horizontal, 8).padding(.vertical, 5).contentShape(Rectangle())
        }.buttonStyle(.plain)
        .background(model.filter == id ? Color.indigo.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("\(title), \(count) files. Filter categories G.")
    }
    var fileList: some View {
        let visible = model.visibleFiles
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(model.filter.map { model.label($0) } ?? "Files").font(.headline)
                Text("\(visible.count)").foregroundStyle(.secondary)
                if !model.search.isEmpty { Text("· " + model.search).lineLimit(1).foregroundStyle(.secondary) }
                Spacer()
                if review { ActionKey("toggle").controlSize(.small) }
            }.padding(.horizontal, 9).padding(.vertical, 7)
            if visible.isEmpty {
                ContentUnavailableView("No matching files", systemImage: "magnifyingglass", description: Text("Use Search or Filter categories to show other files."))
            } else {
                ScrollViewReader { scroll in
                    List(selection: $model.selected) {
                        ForEach(visible) { file in
                            HStack(spacing: 7) {
                                if review {
                                    let row = model.drafts[file.id]
                                    Button { model.toggle(file) } label: {
                                        Image(systemName: row?.included == true ? "checkmark.square.fill" : "square")
                                    }.buttonStyle(.plain).disabled(row?.category == nil || row?.stale == true)
                                        .accessibilityLabel("Include or exclude " + file.filename)
                                        .accessibilityValue(row?.included == true ? "Included" : "Excluded")
                                } else { Image(systemName: "doc").foregroundStyle(.secondary) }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(file.filename).lineLimit(file.id == model.selected ? nil : 1).truncationMode(.middle)
                                    Text(model.label(model.categoryFor(file))).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if (review ? model.drafts[file.id]?.pinned : model.saved[file.id]?.pinned) == true {
                                    Image(systemName: "pin.fill").font(.caption2).accessibilityLabel("Pinned")
                                }
                            }.padding(.vertical, 3).contentShape(Rectangle()).tag(file.id).id(file.id)
                        }
                    }.listStyle(.inset)
                    .onChange(of: model.selected) { if let id = model.selected { scroll.scrollTo(id) } }
                }
            }
        }
    }
}

struct FileDetails: View {
    @ObservedObject var model: OrganizerModel
    var compact = false
    var body: some View {
        ScrollView {
            if let file = model.focusedFile {
                if compact {
                    HStack(alignment: .top) {
                        details(file).frame(maxWidth: .infinity, alignment: .leading)
                        VStack(alignment: .trailing, spacing: 4) {
                            ActionKey("preview"); ActionKey("reveal"); ActionKey("excerpt")
                        }
                    }.padding(10)
                } else {
                    VStack(alignment: .leading, spacing: 9) {
                        details(file)
                        ViewThatFits(in: .horizontal) {
                            HStack { ActionKey("preview"); ActionKey("reveal") }
                            VStack(alignment: .leading) { ActionKey("preview"); ActionKey("reveal") }
                        }
                        if model.page == .review { HStack { ActionKey("category"); ActionKey("excerpt") } }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { Text("Select a file to see its path and evidence.").foregroundStyle(.secondary).padding() }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    func details(_ file: ScannedFile) -> some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 9) {
            Text(file.filename).font(.title3.bold()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Text(model.path(file)).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if !compact { Divider() }
            Label(model.label(model.categoryFor(file)), systemImage: "tag").font(.headline)
            if model.page == .review {
                Text(model.drafts[file.id]?.evidence ?? "").font(.callout).textSelection(.enabled)
            } else if let saved = model.saved[file.id], saved.version != file.version {
                Text("The file changed since its last saved label. Start a preview to review it.").font(.callout)
            } else if model.saved[file.id]?.pinned == true { Text("Pinned by your saved correction.").font(.callout) }
        }
    }
}

struct HistoryScreen: View {
    @ObservedObject var model: OrganizerModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Folder history").font(.largeTitle.bold()); Spacer(); ActionKey("up"); ActionKey("down") }
            if model.history.isEmpty {
                ContentUnavailableView("No saved batches", systemImage: "clock", description: Text("Save a batch of category labels to see it here."))
            } else {
                HSplitView {
                    List(selection: Binding<Int?>(get: { model.historyIndex }, set: { if let i = $0 { model.historyIndex = i } })) {
                        ForEach(Array(model.history.enumerated()), id: \.element.id) { index, entry in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.source + (entry.undone ? " · Undone" : ""))
                                Text(entry.date.formatted()).font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 3).tag(index)
                        }
                    }.frame(minWidth: 165)
                    if let batch = model.currentBatch {
                        List(Array(batch.changes.enumerated()), id: \.offset) { _, change in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(change.name).fontWeight(.medium)
                                Text((change.before ?? "No label") + " → " + (change.after ?? "No label") + (change.afterPinned ? " · Pinned" : "")).foregroundStyle(.secondary)
                            }.textSelection(.enabled).padding(.vertical, 3)
                        }.frame(minWidth: 240)
                    }
                }
            }
            HStack { ActionKey("back"); Spacer(); ActionKey("undo") }
        }.padding(18)
    }
}
