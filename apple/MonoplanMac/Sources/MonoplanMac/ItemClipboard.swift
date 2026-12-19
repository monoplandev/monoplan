// The item clipboard on the Mac's pasteboard: what `Engine.copyItems`
// renders goes on it, and what a paste finds goes to
// `Engine.pasteItems` / `pasteStarred` (`monoplan_core::clip`, the
// web's `itemClip.ts`). Three types, as the web writes: plain text
// (titles, for any other app), html with the whole payload in its
// `data-monoplan` attribute (what a browser passes on both ways, so a
// copy here pastes on the web and back), and the payload as a type of
// its own for this app.

import AppKit
import MonoplanCore

enum ItemClipboard {
    /// The payload's own type.
    static let itemsType = NSPasteboard.PasteboardType("app.monoplan.items")

    static func write(_ payloads: ClipPayloads, to board: NSPasteboard = .general) {
        board.clearContents()
        var types: [NSPasteboard.PasteboardType] = [.html, itemsType]
        // Every item untitled: no text to give.
        if !payloads.text.isEmpty { types.insert(.string, at: 0) }
        board.declareTypes(types, owner: nil)
        if !payloads.text.isEmpty { board.setString(payloads.text, forType: .string) }
        board.setString(payloads.html, forType: .html)
        board.setString(payloads.json, forType: itemsType)
    }

    /// What the pasteboard holds that a paste can read.
    static func read(from board: NSPasteboard = .general) -> PastedClip {
        PastedClip(
            json: board.string(forType: itemsType),
            html: board.string(forType: .html),
            text: board.string(forType: .string))
    }

    /// Whether there is anything a paste could make items of.
    static func hasContent(_ board: NSPasteboard = .general) -> Bool {
        board.availableType(from: [itemsType, .html, .string]) != nil
    }
}
