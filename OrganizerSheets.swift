import SwiftUI
import PDFKit
import ImageIO

struct OrganizerSheetView: View {
    @ObservedObject var model: OrganizerModel
    @FocusState private var inputFocused: Bool
    var title: String {
        switch model.sheet {
        case .add: return "Add a category"
        case .rename: return "Rename category"
        case .merge: return "Merge categories"
        case .remove: return "Remove category"
        case .category: return "Choose a category"
        case .excerpt: return "Use one file’s excerpt?"
        case .preview: return "Local preview"
        case .discard: return "Discard this review?"
        case .settings: return "Settings"
        case .revoke: return "Revoke folder access?"
        case .filter: return "Filter categories"
        case .search: return "Search file names"
        case .recent: return "Saved folders"
        case nil: return ""
        }
    }
    var takesText: Bool { [.add, .rename, .merge, .category, .filter, .search, .recent].contains(model.sheet) }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack { Text(title).font(.title2.bold()); Spacer(); ActionKey("commands"); ActionKey("shortcuts") }
            Divider()
            switch model.sheet {
            case .add, .rename:
                TextField("Category name", text: $model.textInput).textFieldStyle(.roundedBorder).focused($inputFocused)
            case .merge, .category, .filter, .recent:
                if model.sheet == .merge { Text("Combine “" + (model.currentCategory?.name ?? "") + "” with the category you choose.") }
                if model.sheet == .category, let file = model.focusedFile { Text(file.filename).fontWeight(.medium) }
                TextField("Search", text: $model.textInput).textFieldStyle(.roundedBorder).focused($inputFocused)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(model.options.enumerated()), id: \.element.id) { index, entry in
                                Button { model.optionIndex = index; model.chooseOption(entry) } label: {
                                    HStack { Text(entry.title); Spacer(); if index == model.optionIndex { Image(systemName: "return").foregroundStyle(.secondary) } }
                                        .padding(8).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                .background(index == model.optionIndex ? Color.indigo.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 5))
                                .id(index)
                            }
                            if model.options.isEmpty { Text("No matches.").foregroundStyle(.secondary).padding() }
                        }
                    }.frame(minHeight: 110, maxHeight: 220)
                    .onChange(of: model.optionIndex) { proxy.scrollTo(model.optionIndex) }
                }
                .onChange(of: model.textInput) { model.optionIndex = 0 }
            case .remove:
                Text("Remove “" + (model.currentCategory?.name ?? "") + "” from this proposed list? The revised list takes effect when you approve the categories.")
            case .excerpt:
                if let file = model.focusedFile {
                    Text(model.path(file)).font(.body.monospaced()).textSelection(.enabled)
                    Text("Allow Apple’s on-device model to read up to 800 characters from this file for one suggestion. For PDFs, the reader uses text from the first page. This approval applies to this file once.")
                }
            case .preview:
                if let file = model.focusedFile {
                    Text(model.path(file)).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    PreviewContent(model: model, filename: file.filename)
                }
            case .discard:
                Text("Discard the draft decisions for " + model.folderName + "? You have \(model.selectedCount) labels selected.")
            case .settings:
                VStack(alignment: .leading, spacing: 12) {
                    Text("Keyboard").font(.headline)
                    Text(model.bareKeys ? "Letter shortcuts are on." : "Hold Control for letter shortcuts.").foregroundStyle(.secondary)
                    ActionKey("bare")
                    if model.folder != nil {
                        Divider(); Text(model.folderPath).font(.callout.monospaced()).textSelection(.enabled)
                        Text("Skip files changed within \(model.graceDays) days. A value of zero includes new files.")
                        HStack { ActionKey("less"); ActionKey("moreDays") }
                        Text(model.allowExcerpts ? "Each model excerpt requires approval for one file." : "Model excerpt requests are off.").foregroundStyle(.secondary)
                        ActionKey("allow"); ActionKey("revoke")
                    }
                }
            case .revoke:
                Text(model.folderPath).font(.body.monospaced()).textSelection(.enabled)
                Text("Remove the saved bookmark and stop scheduled access to this folder. Choose the folder again to restore access.")
            case .search:
                TextField("File name contains", text: $model.textInput).textFieldStyle(.roundedBorder).focused($inputFocused)
                Text("Leave the search empty to show all file names.").foregroundStyle(.secondary)
            case nil: EmptyView()
            }
            if !model.sheetError.isEmpty { Text(model.sheetError).foregroundStyle(.red).accessibilityLabel("Error. " + model.sheetError) }
            Divider()
            HStack {
                ActionKey("close"); ActionKey("hidePreview"); ActionKey("prevPage"); ActionKey("nextPage"); Spacer()
                ActionKey("up"); ActionKey("down")
                ForEach(["name", "choose", "removeOK", "excerptOK", "discard", "find", "saveSettings", "revokeOK"], id: \.self) { id in
                    ActionKey(id, primary: true)
                }
            }
        }.padding(22).frame(width: model.sheet == .preview ? 620 : 540)
        .onAppear { inputFocused = takesText }
        .onChange(of: model.sheet) { inputFocused = takesText }
    }
}

struct PreviewContent: View {
    @ObservedObject var model: OrganizerModel
    let filename: String
    var body: some View {
        if let data = model.previewData {
            let ext = (filename as NSString).pathExtension.lowercased()
            if ext == "pdf", let doc = PDFDocument(data: data), let page = doc.page(at: model.previewPage) {
                VStack {
                    Image(nsImage: page.thumbnail(of: NSSize(width: 960, height: 960), for: .cropBox)).resizable().scaledToFit()
                    Text("Page \(model.previewPage + 1) of \(doc.pageCount)").font(.caption)
                }.frame(height: 340)
            } else if let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                          kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 1100] as CFDictionary) {
                Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 350).accessibilityLabel(filename)
            } else if let text = String(data: data, encoding: .utf8) {
                ScrollView { Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 340)
            } else { Text("This file has no supported text or image preview.") }
        } else {
            ScrollView { Text(model.previewMessage).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 220)
        }
    }
}

struct CommandOverlay: View {
    @ObservedObject var model: OrganizerModel
    @FocusState private var active: Bool
    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.12)).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(model.panel == .commands ? "Commands" : "Keyboard shortcuts").font(.title3.bold())
                    Spacer()
                    Button("Close   Esc") { model.panel = nil }
                }
                TextField("Search actions", text: $model.panelQuery).textFieldStyle(.roundedBorder).focused($active)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(model.panelCommands.enumerated()), id: \.element.id) { i, item in
                                Button { model.panelIndex = i; model.invokePanel() } label: {
                                    HStack { Text(item.title); Spacer(); Text(item.hint).font(.body.monospaced()).foregroundStyle(.secondary) }
                                        .padding(.horizontal, 9).padding(.vertical, 5).contentShape(Rectangle())
                                }.buttonStyle(.plain).disabled(!item.enabled)
                                .background(i == model.panelIndex ? Color.indigo.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 5))
                                .id(i)
                            }
                            if model.panelCommands.isEmpty { Text("No matching actions.").foregroundStyle(.secondary).padding() }
                        }
                    }.onChange(of: model.panelIndex) { proxy.scrollTo(model.panelIndex) }
                }
                HStack {
                    Button("Previous   ↑") { model.selectStep(-1) }
                    Button("Next   ↓") { model.selectStep(1) }
                    Spacer()
                    Button("Run   ↩") { model.invokePanel() }.disabled(!model.panelCommands.indices.contains(model.panelIndex) || !model.panelCommands[model.panelIndex].enabled)
                }
            }.padding(16).frame(maxWidth: 460, maxHeight: 385)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
            .shadow(radius: 15).padding(12)
        }
        .onAppear { active = true }
        .onChange(of: model.panelQuery) { model.panelIndex = 0 }
    }
}
