import SwiftUI

struct FinderRestoreSheet: View {
    let receipt: FinderReceipt
    let reveal: (String) -> Void
    let previewName: (String) throws -> URL
    let restore: (Set<String>) -> Void
    let restoreAs: (String, URL) -> Void
    let close: () -> Void
    @FinderViewState private var checked: Set<String>
    @FinderViewState private var focusedID: String?
    @FinderViewState private var alternate: URL?
    @FinderViewState private var notice: String?

    init(receipt: FinderReceipt, fileID: String?, reveal: @escaping (String) -> Void,
         previewName: @escaping (String) throws -> URL, restore: @escaping (Set<String>) -> Void,
         restoreAs: @escaping (String, URL) -> Void, close: @escaping () -> Void) {
        self.receipt = receipt
        self.reveal = reveal
        self.previewName = previewName
        self.restore = restore
        self.restoreAs = restoreAs
        self.close = close
        let ids = receipt.rows.filter(\.canRestore).map(\.id)
        _checked = FinderViewState(initialValue: fileID.map { Set([$0]).intersection(ids) } ?? Set(ids))
        _focusedID = FinderViewState(initialValue: fileID.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first)
    }

    private var candidates: [FinderReceiptRow] { receipt.rows.filter(\.canRestore) }
    private var focused: FinderReceiptRow? { candidates.first { $0.id == focusedID } }
    private var selection: Set<String> { checked.intersection(candidates.map(\.id)) }
    private func toggle(_ row: FinderReceiptRow) {
        focusedID = row.id
        if !checked.insert(row.id).inserted { checked.remove(row.id) }
    }

    var body: some View {
        FinderModal(title: alternate == nil ? "Restore files" : "Restore with this name?",
                    subtitle: alternate == nil ? "Choose which files to put back." : "The file at the original path keeps its name and contents.",
                    close: { if alternate != nil { alternate = nil } else { close() } }) {
            if let row = focused, let alternate {
                Text("Current location").font(.headline)
                Text(row.destination?.path ?? row.filename).textSelection(.enabled)
                Text("Restore as").font(.headline)
                Text(alternate.path).textSelection(.enabled)
                FilingButton(command: .init("Restore as " + alternate.lastPathComponent, "⌘↩", .return, .command) {
                    restoreAs(row.id, alternate)
                }, primary: true)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(candidates.enumerated()), id: \.element.id) { index, row in
                                Toggle(isOn: Binding(get: { checked.contains(row.id) }, set: { _ in toggle(row) })) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(row.filename).fontWeight(.semibold)
                                            if index < 9 { FilingKey(String(index + 1)) }
                                            if row.status == .trashed { Text("From Finder Trash").foregroundStyle(.secondary) }
                                        }
                                        Text("Now · " + (row.destination?.path ?? row.filename))
                                        Text("Original · " + row.source.path)
                                        if row.status == .blocked { Text(row.message).foregroundStyle(.primary) }
                                    }.font(.callout)
                                }
                                .modifier(OptionNumberKey(number: index + 1))
                                .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                                .background(row.id == focusedID ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 5))
                                .id(row.id)
                            }
                        }
                    }.frame(maxHeight: 330)
                    .onChange(of: focusedID, initial: true) { _, id in if let id { reader.scrollTo(id) } }
                }
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if let row = focused, let occupied = row.blockedRestorePath {
                    Text("Occupied · " + occupied.path).font(.callout).textSelection(.enabled)
                    HStack {
                        FilingButton(command: .init("Reveal obstruction", "⌘R", "r", .command) { reveal(occupied.path) })
                        FilingButton(command: .init("Retry original path", "T", "t") { restore([row.id]) })
                        if row.canRestoreAs {
                            FilingButton(command: .init("Restore as…", "A", "a") {
                                do { alternate = try previewName(row.id); notice = nil }
                                catch { notice = error.localizedDescription }
                            })
                        }
                    }
                }
                HStack {
                    FilingButton(command: .init(selection.count == candidates.count && !selection.isEmpty ? "Clear selection" : "Select all", "⌘A", "a", .command) {
                        checked = selection.count == candidates.count ? [] : Set(candidates.map(\.id))
                    })
                    Spacer()
                    let count = selection.count
                    FilingButton(command: .init("Restore \(count) " + (count == 1 ? "file" : "files"), "⌘↩", .return, .command,
                                                enabled: count > 0) { restore(selection) }, primary: true)
                }
            }
        }
    }
}
