import AppKit
import Testing
@testable import SquishKit

/// Uses a private pasteboard, never the real clipboard.
@MainActor
struct PasteboardWriterTests {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("squish-test-\(UUID().uuidString)"))

    func item(_ text: String) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        return item
    }

    var content: String? { pasteboard.string(forType: .string) }

    @Test func `the returned count identifies what was written, until another copy`() {
        defer { pasteboard.releaseGlobally() }
        var claimed: Int?
        let outcome = PasteboardWriter(pasteboard).write({ [item("small")] }, fallback: { [item("original")] }) { claimed = $0 }
        #expect(outcome == .written(pasteboard.changeCount))
        #expect(claimed == pasteboard.changeCount)
        #expect(content == "small")
        pasteboard.clearContents()
        #expect(outcome != .written(pasteboard.changeCount))
    }

    @Test func `a failed write puts the original back`() {
        defer { pasteboard.releaseGlobally() }
        var writer = PasteboardWriter(pasteboard), attempts = 0
        writer.writeItems = { attempts += 1; return attempts > 1 && $0.writeObjects($1) }
        #expect(writer.write({ [item("small")] }, fallback: { [item("original")] }) == .fellBack)
        #expect(content == "original")
    }

    @Test func `a failed write never touches what another app copied meanwhile`() {
        defer { pasteboard.releaseGlobally() }
        var writer = PasteboardWriter(pasteboard)
        writer.writeItems = { board, _ in
            board.clearContents()
            board.setString("someone else's", forType: .string)
            return false
        }
        #expect(writer.write({ [item("small")] }, fallback: { [item("original")] }) == .takenOver)
        #expect(content == "someone else's")
    }

    @Test func `another copy right after clearing isn't mistaken for Squish's own`() {
        defer { pasteboard.releaseGlobally() }
        var writer = PasteboardWriter(pasteboard)
        writer.writeItems = { _, _ in false }
        let outcome = writer.write({ [item("small")] }, fallback: { [item("original")] }) { _ in
            pasteboard.clearContents()
            pasteboard.setString("someone else's", forType: .string)
        }
        #expect(outcome == .takenOver)
        #expect(content == "someone else's")
    }

    @Test func `nothing is claimed when the fallback fails too`() {
        defer { pasteboard.releaseGlobally() }
        var writer = PasteboardWriter(pasteboard)
        writer.writeItems = { _, _ in false }
        #expect(writer.write({ [item("small")] }, fallback: { [item("original")] }) == .lost)
    }
}
