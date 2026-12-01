import AppKit

/// Copies a secret (an agent token or recovery secret) marked concealed and transient, so
/// clipboard managers that honour the nspasteboard.org markers skip it, and clears it after a
/// short time if the clipboard still holds it.
enum SensitivePasteboard {
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    @MainActor
    static func copy(_ value: String, to pasteboard: NSPasteboard = .general, clearAfter seconds: TimeInterval = 60) {
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, concealedType, transientType], owner: nil)
        pasteboard.setString(value, forType: .string)
        pasteboard.setString(value, forType: concealedType)
        pasteboard.setData(Data(), forType: transientType)
        let change = pasteboard.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            clearIfUnchanged(pasteboard, since: change)
        }
    }

    /// Clears only if nothing else was copied in the meantime.
    @MainActor
    static func clearIfUnchanged(_ pasteboard: NSPasteboard, since change: Int) {
        if pasteboard.changeCount == change { pasteboard.clearContents() }
    }
}
