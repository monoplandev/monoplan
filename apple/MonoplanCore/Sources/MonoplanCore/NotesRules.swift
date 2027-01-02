// The rules of the notes' Markdown (spec/notes-plan.md §4), as the
// Apple editors call them: what a line is, where its inline spans are,
// and the edit a key or a menu makes. The rules are the core's
// (`core/src/notes/`, over `crates/ffi/src/notes.rs`); this puts them in
// the text views' terms, and no rule is decided here.
//
// A call costs the copying of its text into Rust: 2 ms for notes of
// 100 KB, several times a keystroke. Every rule but the slash menu's
// reads whole lines, and none further than the line beside the ones it
// is about, so only those are sent (`Window`), and a line read is kept
// by its characters.
//
// Offsets are UTF-16, as the text views count. A line ends at `\n` and
// nothing else: `NSString`'s own line functions, which end one at `\r`
// and Unicode's separators too, are not for use beside these.

import Foundation

public extension NotesLineKind {
    var isList: Bool {
        switch self {
        case .bullet, .number, .check: return true
        case .text, .heading, .file: return false
        }
    }

    /// The same type of line, whatever its number or tick.
    func isSame(as other: NotesLineKind) -> Bool {
        switch (self, other) {
        case (.check, .check), (.number, .number): return true
        default: return self == other
        }
    }
}

public extension NotesStyle {
    subscript(_ style: NotesInline) -> Bool {
        get {
            switch style {
            case .bold: return bold
            case .italic: return italic
            case .strike: return strike
            case .highlight: return highlight
            case .code: return code
            case .link: return link != nil
            }
        }
        set {
            switch style {
            case .bold: bold = newValue
            case .italic: italic = newValue
            case .strike: strike = newValue
            case .highlight: highlight = newValue
            case .code: code = newValue
            case .link(let url): link = newValue ? url : nil
            }
        }
    }
}

/// One inline span: its marks, and what stands between them.
public struct NotesSpan: Equatable {
    public let style: NotesInline
    public let open: NSRange
    public let close: NSRange

    /// The marks and all.
    public var range: NSRange { NSRange(location: open.location, length: NSMaxRange(close) - open.location) }
    public var content: NSRange {
        NSRange(location: NSMaxRange(open), length: close.location - NSMaxRange(open))
    }
}

public struct NotesLine: Equatable {
    public let kind: NotesLineKind
    /// How deep a list line is nested.
    public let indent: Int
    /// The line without its line break.
    public let range: NSRange
    /// The marks that make it what it is, with the space after them;
    /// empty on a line of text.
    public let prefix: NSRange
    public let spans: [NotesSpan]
    /// The attachment the line is, when it is one (`kind` is `.file`).
    public let file: NotesFileRef?

    public var content: NSRange {
        NSRange(location: NSMaxRange(prefix), length: NSMaxRange(range) - NSMaxRange(prefix))
    }

    fileprivate init(_ line: NotesLineRecord, at base: Int) {
        kind = line.kind
        indent = Int(line.indent)
        range = NSRange(line.range, at: base)
        prefix = NSRange(line.prefix, at: base)
        file = line.file
        spans = line.spans.map {
            NotesSpan(style: $0.style, open: NSRange($0.open, at: base), close: NSRange($0.close, at: base))
        }
    }
}

/// Replace `range` with `text`, then select `selection` (in the text
/// after).
public struct NotesEdit: Equatable {
    public let range: NSRange
    public let text: String
    public let selection: NSRange
    /// It is what the text view does of the key by itself, and is best
    /// left to it: its typing is then one Undo as it always is.
    public let asIs: Bool
    /// The style to go on typing in, when it isn't the one of the place
    /// the caret ends up in.
    public let next: NotesStyle?

    public func applied(to old: String) -> String {
        (old as NSString).replacingCharacters(in: range, with: text)
    }
}

public enum NotesRules {
    // MARK: Lines

    /// The line `at` is on, without its line break.
    public static func lineRange(_ text: NSString, at: Int) -> NSRange {
        let at = min(max(0, at), text.length)
        // Literally: `\r\n` is one character to a search that isn't.
        let before = text.range(of: "\n", options: [.literal, .backwards], range: NSRange(location: 0, length: at))
        let after = text.range(of: "\n", options: .literal, range: NSRange(location: at, length: text.length - at))
        let start = before.location == NSNotFound ? 0 : NSMaxRange(before)
        let end = after.location == NSNotFound ? text.length : after.location
        return NSRange(location: start, length: end - start)
    }

    public static func line(_ text: NSString, at: Int) -> NotesLine {
        read(text, lineRange(text, at: at))
    }

    /// Every line touching `range`, a last empty one included.
    public static func lines(_ text: NSString, in range: NSRange) -> [NotesLine] {
        var out: [NotesLine] = []
        var at = range.location
        while true {
            let found = lineRange(text, at: at)
            out.append(read(text, found))
            at = NSMaxRange(found) + 1
            guard at <= text.length, at <= NSMaxRange(range) else { return out }
        }
    }

    private final class Read {
        let line: NotesLineRecord
        init(_ line: NotesLineRecord) { self.line = line }
    }

    /// Lines as they were read, by their characters. Not a dictionary
    /// of `String`: to one of those an accent written as one character
    /// or as two is the same key, and the offsets are not the same.
    private static let known: NSCache<NSString, Read> = {
        let cache = NSCache<NSString, Read>()
        cache.countLimit = 8192
        return cache
    }()

    private static func read(_ text: NSString, _ range: NSRange) -> NotesLine {
        let characters = text.substring(with: range) as NSString
        if let read = known.object(forKey: characters) { return NotesLine(read.line, at: range.location) }
        let read = Read(notesLine(text: characters as String))
        known.setObject(read, forKey: characters)
        return NotesLine(read.line, at: range.location)
    }

    /// The ids of the attachments the notes name.
    public static func files(_ text: String) -> [String] { notesFiles(text: text) }

    // MARK: Edits

    /// The edit `command` makes; nil when it does nothing there.
    public static func run(_ command: NotesCommand, _ text: NSString, _ selection: NSRange) -> NotesEdit? {
        let window = Window(text, selection, beside: true)
        guard let done = notesRun(text: window.text, selection: window.range(selection), command: command) else { return nil }
        return NotesEdit(range: NSRange(done.range, at: window.base), text: done.text,
                         selection: NSRange(done.selection, at: window.base), asIs: done.asIs, next: done.next)
    }

    // MARK: The caret

    /// Where a caret put at `at` stands among marks that are not shown.
    public static func caretPlace(_ text: NSString, at: Int) -> Int {
        let window = Window(text, at: at)
        return window.base + Int(notesCaretPlace(text: window.text, at: window.offset(at)))
    }

    /// Where an arrow key takes the caret: past the next character that
    /// is seen, or on to the next line.
    public static func step(_ text: NSString, from at: Int, forward: Bool) -> Int {
        step(text, at, forward, extend: false)
    }

    /// The same for the end of a selection, which goes on to the very
    /// edge of the notes.
    public static func stepEnd(_ text: NSString, from at: Int, forward: Bool) -> Int {
        step(text, at, forward, extend: true)
    }

    private static func step(_ text: NSString, _ at: Int, _ forward: Bool, extend: Bool) -> Int {
        let window = Window(text, at: at, beside: true)
        return window.base + Int(notesStep(text: window.text, at: window.offset(at), forward: forward, extend: extend))
    }

    /// Whether a character is seen between `at` and its line's end, or
    /// its start.
    public static func hasCharacter(_ text: NSString, at: Int, forward: Bool) -> Bool {
        let window = Window(text, at: at)
        return notesHasCharacter(text: window.text, at: window.offset(at), forward: forward)
    }

    // MARK: Styles and links

    /// What typing at `at` takes from where it stands.
    public static func style(_ text: NSString, at: Int) -> NotesStyle {
        let window = Window(text, at: at)
        return notesStyleAt(text: window.text, at: window.offset(at))
    }

    /// Whether all that is selected is in `style`, or what is typed at
    /// the caret would be.
    public static func styled(_ style: NotesInline, _ text: NSString, _ selection: NSRange) -> Bool {
        let window = Window(text, selection)
        return notesStyled(text: window.text, selection: window.range(selection), style: style)
    }

    /// The link around `at`: its label, and where it goes.
    public static func link(_ text: NSString, around at: Int) -> (label: NSRange, url: String)? {
        let window = Window(text, at: at)
        return notesLinkAround(text: window.text, at: window.offset(at))
            .map { (NSRange($0.label, at: window.base), $0.url) }
    }

    /// `text` when it is one web or mail address and nothing else.
    public static func address(_ text: String) -> String? { notesAddress(text: text) }

    /// What was typed as an address, `https://` or `mailto:` put before
    /// a bare one.
    public static func typedAddress(_ typed: String) -> String? { notesTypedAddress(typed: typed) }

    // MARK: Copying

    /// The Markdown of what is seen in `range`.
    public static func markdown(_ text: NSString, in range: NSRange) -> String {
        let window = Window(text, range)
        return notesMarkdown(text: window.text, range: window.range(range))
    }

    /// The Markdown as HTML, for a copy into an app that takes
    /// formatted text.
    public static func html(_ markdown: String) -> String { notesHtml(markdown: markdown) }

    // MARK: The `/` menu

    /// Whether a `/` just typed at `at` opens the menu.
    public static func slashOpens(_ text: NSString, at: Int) -> Bool {
        let window = Window(text, at: at)
        return notesSlashOpens(text: window.text, at: window.offset(at))
    }

    /// The open menu's filter: what was typed between the `/` at `at`
    /// and the caret. Nil closes it.
    public static func slashFilter(_ text: NSString, at: Int, _ selection: NSRange) -> String? {
        guard at < text.length, selection.location > at else { return nil }
        let window = Window(text, NSRange(location: at, length: NSMaxRange(selection) - at))
        return notesSlashFilter(text: window.text, at: window.offset(at), selection: window.range(selection))
    }

    /// The entries (indices into `labels`) that `filter` leaves, in the
    /// menu's order. Nil closes the menu.
    public static func slashMatches(_ labels: [String], filter: String) -> [Int]? {
        notesSlashMatches(labels: labels, filter: filter)?.map(Int.init)
    }
}

/// The lines a call is about, apart from the rest of the text.
private struct Window {
    let text: String
    /// Where it starts in the whole.
    let base: Int
    private let length: Int

    /// `beside`: with the line before and the line after.
    init(_ whole: NSString, _ range: NSRange, beside: Bool = false) {
        var first = NotesRules.lineRange(whole, at: range.location)
        var last = NotesRules.lineRange(whole, at: NSMaxRange(range))
        if beside, first.location > 0 { first = NotesRules.lineRange(whole, at: first.location - 1) }
        if beside, NSMaxRange(last) < whole.length { last = NotesRules.lineRange(whole, at: NSMaxRange(last) + 1) }
        base = first.location
        length = NSMaxRange(last) - base
        text = whole.substring(with: NSRange(location: base, length: length))
    }

    init(_ whole: NSString, at: Int, beside: Bool = false) {
        self.init(whole, NSRange(location: at, length: 0), beside: beside)
    }

    func offset(_ at: Int) -> UInt32 { UInt32(min(max(0, at - base), length)) }

    func range(_ range: NSRange) -> NotesRange {
        NotesRange(start: offset(range.location), end: offset(NSMaxRange(range)))
    }
}

private extension NSRange {
    init(_ range: NotesRange, at base: Int) {
        self.init(location: base + Int(range.start), length: Int(range.end - range.start))
    }
}
