// When the notes' `/` menu opens, what it filters on and when it closes
// (spec/notes-plan.md §4). No view in here.

import Foundation

/// The `/` menu's rules over the text (UTF-16 offsets, as `NSString`
/// has them).
public enum NotesSlash {
    /// Whether a `/` just typed at `at` opens the menu: at a line's
    /// start or after a space.
    public static func opens(at: Int, in text: NSString) -> Bool {
        guard at < text.length, text.character(at: at) == 0x2F else { return false }
        guard at > 0 else { return true }
        let before = text.character(at: at - 1)
        return before == 0x0A || before == 0x20
    }

    /// The open menu's filter for the text and caret now: what was
    /// typed between the `/` at `at` and the caret. Nil closes it: the
    /// `/` is gone, the caret is before it or on another line, or
    /// there is a selection.
    public static func filter(at: Int, in text: NSString, selection: NSRange) -> String? {
        guard selection.length == 0, at < text.length, text.character(at: at) == 0x2F,
              selection.location > at, selection.location <= text.length
        else { return nil }
        let typed = text.substring(with: NSRange(location: at + 1, length: selection.location - at - 1))
        return typed.contains("\n") ? nil : typed
    }

    /// The entries (indices into `labels`) whose label holds `filter`,
    /// case and accents ignored, in the menu's order.
    public static func matches(_ labels: [String], filter: String) -> [Int] {
        let f = filter.trimmingCharacters(in: .whitespaces)
        guard !f.isEmpty else { return Array(labels.indices) }
        return labels.indices.filter {
            labels[$0].range(of: f, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    /// A space with nothing left to match closes the menu, what was
    /// typed kept.
    public static func closes(_ labels: [String], filter: String) -> Bool {
        filter.last?.isWhitespace == true && matches(labels, filter: filter).isEmpty
    }
}
