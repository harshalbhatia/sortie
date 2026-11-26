import SwiftUI
import AppKit

@main struct SortieApp: App {
    @StateObject private var model: FinderModel
    @NSApplicationDelegateAdaptor(FinderDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow

    init() {
        let workspace = FinderModel()
        _model = StateObject(wrappedValue: workspace)
        workspace.smart.isReviewing = { [weak workspace] id in
            guard let workspace, workspace.folderID == id else { return false }
            return workspace.busy || workspace.page == .spread || workspace.page == .categories || workspace.canUndoDraft
        }
        Task { await workspace.smart.run() }
    }

    var body: some Scene {
        Window("Sortie", id: "organizer") {
            FinderWorkspaceView(model: model)
                .onAppear {
                    delegate.digest = { id in
                        openWindow(id: "organizer")
                        if model.folderID != id, let folder = model.recentFolders.first(where: { $0.id == id }) {
                            model.openRecent(folder)
                        }
                        if model.folderID == id { model.openSmartOrganize() }
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    delegate.didCheck = { model.scheduledChange($0) }
                }
        }
        .defaultSize(width: 1110, height: 750)
        MenuBarExtra {
            FinderMenuItems(model: model, smart: model.smart)
        } label: {
            Image(nsImage: SortieMark.template)
                .renderingMode(.template)
                .accessibilityLabel("Sortie")
        }
    }
}

@MainActor final class FinderDelegate: NSObject, NSApplicationDelegate {
    var digest: ((String) -> Void)?
    var didCheck: ((String) -> Void)?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.addObserver(self, selector: #selector(openDigest(_:)), name: SmartOrganizeController.openDigest, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(check(_:)), name: SmartOrganizeController.didCheck, object: nil)
    }
    @objc private func openDigest(_ n: Notification) { if let id = n.object as? String { digest?(id) } }
    @objc private func check(_ n: Notification) { if let id = n.object as? String { didCheck?(id) } }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

private struct FinderMenuItems: View {
    @ObservedObject var model: FinderModel
    @ObservedObject var smart: SmartOrganizeController
    @Environment(\.openWindow) private var openWindow
    private func showWindow() {
        openWindow(id: "organizer")
        NSApp.activate(ignoringOtherApps: true)
    }
    var body: some View {
        Button("Open Sortie   ↩") { showWindow() }.keyboardShortcut(.return, modifiers: [])
        if let folder = model.folder {
            Text(URL(fileURLWithPath: folder.path).lastPathComponent)
            Text(smart.status(folderID: folder.id))
            if smart.hasPolicy(folderID: folder.id) {
                Button("Smart Organize…   ⌘,") { showWindow(); model.openSmartOrganize() }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
        Divider()
        Button("Quit Sortie   ⌘Q") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

private struct CommandCatalog: EnvironmentKey { static let defaultValue: [String: OrganizerCommand] = [:] }
extension EnvironmentValues {
    var organizerCommands: [String: OrganizerCommand] {
        get { self[CommandCatalog.self] }
        set { self[CommandCatalog.self] = newValue }
    }
}

struct ActionKey: View {
    @Environment(\.organizerCommands) var commands
    let id: String
    var primary = false
    init(_ id: String, primary: Bool = false) { self.id = id; self.primary = primary }
    var body: some View {
        if let item = commands[id] {
            let button = Button(action: item.action) {
                HStack(spacing: 5) {
                    Text(item.title)
                    Text(item.hint).font(.system(.caption, design: .monospaced)).opacity(0.75)
                }.fixedSize()
            }
            .disabled(!item.enabled)
            .accessibilityLabel(item.title + ", " + item.hint)
            .help(item.title + " (" + item.hint + ")")
            if primary { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(.bordered) }
        }
    }
}

struct Organizer: View {
    @ObservedObject var model: OrganizerModel
    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    SortieMark()
                    Text("Sortie").fontWeight(.semibold)
                    if model.page != .welcome {
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                        Text(model.folderName).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(); ActionKey("settings"); ActionKey("commands"); ActionKey("shortcuts")
                }.padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
                Group {
                    if model.busy {
                        VStack(alignment: .leading, spacing: 16) {
                            ProgressView().controlSize(.regular)
                            Text(model.status).font(.title2)
                            HStack { ActionKey("cancelWork"); ActionKey("reviewNow", primary: true) }
                        }.padding(36).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    } else {
                        switch model.page {
                        case .welcome: WelcomeScreen(model: model)
                        case .scope: ScopeScreen(model: model)
                        case .categories: CategoryScreen(model: model)
                        case .review, .browse: FilesScreen(model: model)
                        case .history: HistoryScreen(model: model)
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                if !model.status.isEmpty && !model.busy {
                    Divider()
                    HStack {
                        Image(systemName: "info.circle").foregroundStyle(.secondary)
                        Text(model.status).font(.callout).textSelection(.enabled)
                        Spacer()
                    }.padding(.horizontal, 16).padding(.vertical, 8)
                }
            }
            .disabled(model.panel != nil)
            .accessibilityHidden(model.panel != nil)
            if model.panel != nil && model.sheet == nil { CommandOverlay(model: model) }
        }
        .frame(minWidth: 635, minHeight: 480)
        .tint(.indigo)
        .background(KeyRouting(model: model).frame(width: 0, height: 0))
        .sheet(isPresented: Binding(get: { model.sheet != nil }, set: { if !$0 { model.closeSheet() } })) {
            ZStack {
                OrganizerSheetView(model: model).disabled(model.panel != nil).accessibilityHidden(model.panel != nil)
                if model.panel != nil { CommandOverlay(model: model) }
            }
            .environment(\.organizerCommands, catalog)
            .interactiveDismissDisabled()
        }
        .sheet(isPresented: Binding(get: { model.toolsMode != nil }, set: { if !$0 { model.toolsMode = nil } }), onDismiss: { model.refresh() }) {
            if let mode = model.toolsMode, let folder = model.folder, let root = model.root, let store = model.store {
                FolderToolsView(mode: mode, folder: folder, root: root, files: model.files, categories: model.categoryList,
                                store: store, bareKeys: model.bareKeys, close: { model.toolsMode = nil })
            }
        }
        .environment(\.organizerCommands, catalog)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SortieRulesDidSave"))) { notification in
            if model.page == .review || model.busy {
                // Save checks the original revisions for this draft.
                try? model.loadRecent()
            } else if (notification.object as? String) == model.folder?.id { model.refresh() }
            else { try? model.loadRecent() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SortieRuleCheckFailed"))) { notification in
            if let id = notification.object as? String, id == model.folder?.id, !model.busy {
                model.status = "The scheduled check could not finish. Check the folder’s access and rules. Choose the folder again if access expired."
            }
        }
        .onChange(of: model.status) {
            if !model.busy && !model.status.isEmpty {
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                     userInfo: [.announcement: model.status, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
        }
    }
    var catalog: [String: OrganizerCommand] { Dictionary(uniqueKeysWithValues: model.activeCommands.map { ($0.id, $0) }) }
}

struct KeyRouting: NSViewRepresentable {
    let model: OrganizerModel
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.install(view: view, model: model)
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator() }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.remove() }
    @MainActor final class Coordinator {
        var monitor: Any?
        func install(view: NSView, model: OrganizerModel) {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view, weak model] event in
                guard let model, let owner = view?.window, let window = event.window,
                      window === owner || (model.sheet != nil && window.sheetParent === owner),
                      NSApp.modalWindow == nil || NSApp.modalWindow === window else { return event }
                return model.handle(event) ? nil : event
            }
        }
        func remove() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }
}
