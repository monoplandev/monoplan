// A notes editor's side of `Engine.editNotes` (spec/notes-plan.md
// "Native clients"). The engine takes a write as two texts, the notes
// as the editor last had them from it (`base`) and what the editor
// holds now, and merges the change between them onto the notes as they
// stand. This keeps the `base`: which text the engine has had from the
// editor, with one write under way at a time, and when notes that
// changed elsewhere may be put into the editor (only while it holds
// nothing the engine has not had, so nothing typed is ever replaced).
//
// No engine and no view in here: the Mac's notes field
// (`NotesField.swift`) drives it, and it is tested as it is.

import Foundation

/// One write of a notes editor, as `Engine.editNotes` takes it.
public struct NotesWrite: Equatable, Sendable {
    /// The notes as the engine last had them from this editor.
    public let base: String
    /// What the editor holds.
    public let text: String
    /// The stretch of editing it belongs to: one Undo once the caret
    /// has left.
    public let session: UInt64
}

public struct NotesDraft {
    /// The notes as the engine has had them from this editor, or as
    /// the editor took them from it.
    public private(set) var base: String
    /// The text of the write under way, if one is.
    public private(set) var sending: String?
    public private(set) var session: UInt64

    public init(notes: String) {
        base = notes
        session = .random(in: .min ... .max)
    }

    /// The write to make for what the editor holds, marked as under
    /// way; nil when one is already, or there is nothing to send.
    public mutating func next(_ text: String) -> NotesWrite? {
        guard sending == nil, text != base else { return nil }
        sending = text
        return NotesWrite(base: base, text: text, session: session)
    }

    /// The write under way came back with the notes as it left them
    /// (nil: it failed, and what it carried is still to send). The
    /// text the editor should now show instead of its own, when the
    /// merge brought in something from elsewhere and nothing has been
    /// typed since the write was made.
    public mutating func wrote(_ merged: String?, text: String) -> String? {
        guard let sent = sending else { return nil }
        sending = nil
        guard let merged else { return nil }
        guard text == sent else {
            // Typed on since: what was sent is the base of the rest.
            base = sent
            return nil
        }
        base = merged
        return merged == text ? nil : merged
    }

    /// The engine's notes were read again. The text the editor should
    /// show instead of its own: only when it holds nothing unsent and
    /// no write is under way (whose answer brings the same news).
    public mutating func heard(_ notes: String, text: String) -> String? {
        guard sending == nil, text == base, notes != text else { return nil }
        base = notes
        return notes
    }

    /// What is unsent, whether or not a write is under way: for the
    /// one made as the app quits, which cannot wait its turn. Against
    /// the text of the write under way when there is one; the engine
    /// merges the two whichever lands first.
    public func unsent(_ text: String) -> NotesWrite? {
        let from = sending ?? base
        return text == from ? nil : NotesWrite(base: from, text: text, session: session)
    }

    /// The caret left the editor: what is written from here on is
    /// another Undo.
    public mutating func endSession() {
        session = .random(in: .min ... .max)
    }

    /// Where a caret at `offset` (UTF-16) in `old` belongs in `new`:
    /// unmoved before the stretch that changed, carried along after
    /// it, and at its end when it was inside.
    public static func caret(_ offset: Int, from old: String, to new: String) -> Int {
        let a = Array(old.utf16), b = Array(new.utf16)
        let most = min(a.count, b.count)
        var prefix = 0
        while prefix < most, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < most - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        if offset <= prefix { return offset }
        if offset >= a.count - suffix { return min(b.count, offset + b.count - a.count) }
        return b.count - suffix
    }
}
