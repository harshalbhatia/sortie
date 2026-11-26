import AppKit
import SwiftUI

@MainActor enum FinderRestoreSheetKeyTests {
    static func run() throws {
        let root = URL(fileURLWithPath: "/synthetic/Downloads")
        func row(_ id: String, blocked: Bool = false) -> FinderReceiptRow {
            let name = id + ".txt", source = root.appendingPathComponent(name)
            return FinderReceiptRow(id: id, filename: name, source: source,
                                    destination: root.appendingPathComponent("Receipts").appendingPathComponent(name),
                                    action: .move(category: "Receipts"), status: blocked ? .blocked : .moved,
                                    message: "", blockedRestorePath: blocked ? source : nil)
        }
        let receipt = FinderReceipt(id: UUID(), folderID: "fixture", date: Date(), scheduled: false,
                                   rows: [row("one"), row("two", blocked: true), row("three")])
        var requests: [Set<String>] = [], previews: [String] = [], approved: [URL] = [], reveals: [String] = []
        let preview = root.appendingPathComponent("two 2.txt")
        let sheet = FinderRestoreSheet(receipt: receipt, fileID: "two", reveal: { reveals.append($0) },
                                      previewName: { previews.append($0); return preview },
                                      restore: { requests.append($0) },
                                      restoreAs: { _, url in approved.append(url) }, close: {})
        let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 700, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentViewController = NSHostingController(rootView: sheet)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.12)) }
        func key(_ text: String, _ code: UInt16, command: Bool = false) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: command ? .command : [],
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                        context: nil, characters: text, charactersIgnoringModifiers: text,
                                        isARepeat: false, keyCode: code)!
            if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
            settle()
        }
        settle()
        key("\r", 36, command: true)
        guard requests == [Set(["two"])] else { throw Problem("Opening from a file must preselect just that file.") }
        key("1", 18)
        key("\r", 36, command: true)
        guard requests.last == Set(["one", "two"]) else { throw Problem("Restore must submit the checked rows.") }
        key("2", 19)
        key("r", 15, command: true)
        guard reveals == [root.appendingPathComponent("two.txt").path] else { throw Problem("Reveal must identify the occupied path.") }
        key("a", 0)
        guard previews == ["two"], approved.isEmpty else { throw Problem("Restore as must wait for separate confirmation.") }
        key("\u{1B}", 53)
        guard approved.isEmpty else { throw Problem("Cancel must discard the proposed name.") }
        key("a", 0)
        key("\r", 36, command: true)
        guard approved == [preview] else { throw Problem("Restore as must use the exact approved URL.") }
        print("PASS: native restore sheet preselection, checkbox shortcuts, occupied path, cancel and exact-name approval.")
    }
}
