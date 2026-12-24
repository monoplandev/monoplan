// A file in the notes is a card that is selected whole, with no caret
// shown (spec/notes-plan.md §5, "A file is a card"). Where a caret on a
// file's line stands, by the same rules as the web's `fileCaretPlace`,
// `fileEnd` and `underSelectedFile` (`js/web/src/notesState.ts`).

import Foundation
import MonoplanCore

public enum NotesFileCaret {
    /// Where a caret put at `at` stands: on a file's line after the
    /// file, where typing and Return go on under it. Two files keep the
    /// place before them as well. One that leads the notes, which is
    /// the one way to write over it. And one that ends them: there is
    /// no line under it to go on to, so after it is a place of its own
    /// (`isEnd`), and before it is the card selected.
    public static func place(_ text: NSString, at: Int) -> Int {
        let line = NotesRules.lineRange(text, at: at)
        guard at == line.location, line.location > 0, NSMaxRange(line) < text.length, line.length > 0,
              NotesRules.line(text, at: at).kind == .file else { return at }
        return NSMaxRange(line)
    }

    /// Whether a caret at `at` is after the file that ends the notes:
    /// the place where they are gone on with, drawn as a caret on a
    /// line under the card.
    public static func isEnd(_ text: NSString, at: Int) -> Bool {
        guard at == text.length, at > 0 else { return false }
        let line = NotesRules.lineRange(text, at: at)
        return line.length > 0 && NotesRules.line(text, at: at).kind == .file
    }

    /// Whether a caret at `at` is on a file's card: on its line, and
    /// not after the one that ends the notes.
    public static func isOnCard(_ text: NSString, at: Int) -> Bool {
        let line = NotesRules.lineRange(text, at: at)
        return line.length > 0 && NotesRules.line(text, at: at).kind == .file && !isEnd(text, at: at)
    }

    /// Where what is typed with `selection` goes. With a card selected
    /// it goes under it, as everywhere: the card that ends the notes is
    /// selected from before it, where the rules would write over it.
    public static func under(_ text: NSString, _ selection: NSRange) -> NSRange {
        guard selection.length == 0 else { return selection }
        let line = NotesRules.lineRange(text, at: selection.location)
        guard selection.location == line.location, line.location > 0, NSMaxRange(line) == text.length,
              line.length > 0, NotesRules.line(text, at: selection.location).kind == .file else { return selection }
        return NSRange(location: NSMaxRange(line), length: 0)
    }
}
