import AppKit

/// Replaces what is on a pasteboard without ever destroying something another app put there since.
/// Items come from closures, because an `NSPasteboardItem` can be written only once.
public struct PasteboardWriter {
    public enum Outcome: Equatable, Sendable {
        /// The new content is there. Holds the change count that identifies it.
        case written(Int)
        /// Writing failed and the fallback was put back.
        case fellBack
        /// Writing failed because another app copied something. That copy was left alone.
        case takenOver
        /// Writing failed, and so did putting the fallback back.
        case lost
    }

    let pasteboard: NSPasteboard
    /// Swapped out in tests to act out failures.
    var writeItems: (NSPasteboard, [NSPasteboardItem]) -> Bool = { $0.writeObjects($1) }

    public init(_ pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
    }

    /// `claimed` gets Squish's change count before anything is written.
    public func write(
        _ items: () -> [NSPasteboardItem], fallback: () -> [NSPasteboardItem], claimed: (Int) -> Void = { _ in }
    ) -> Outcome {
        // Only this return value is certainly ours. Reading `changeCount` afterwards could pick up another app's copy.
        let mine = pasteboard.clearContents()
        claimed(mine)
        if writeItems(pasteboard, items()) { return .written(mine) }
        guard pasteboard.changeCount == mine else { return .takenOver }
        return writeItems(pasteboard, fallback()) ? .fellBack : .lost
    }
}
