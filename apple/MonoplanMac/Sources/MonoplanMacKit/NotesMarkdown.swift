// The Markdown of the notes (spec/notes-plan.md §4): what a line is,
// where its inline spans are, and the edits the keys make. The notes
// are the Markdown itself, so nothing here holds a document: a line is
// read from its own characters, on its own, and an edit is a stretch of
// text to replace. Only what the notes draw is read (headings, lists,
// checklists, bold, italic, strikethrough, highlight, code, links);
// anything else is text as typed.
//
// `core/src/notes/` is this, `NotesCells` and `NotesSlash` in Rust, for
// every client; until the Mac runs on it, a rule changed here is changed
// there too.
//
// Offsets are UTF-16, as the text views count.

import Foundation

public enum NotesLineKind: Equatable, Sendable {
    case text
    case heading(Int)
    case bullet
    case number(Int)
    case check(Bool)

    public var isList: Bool {
        switch self {
        case .bullet, .number, .check: return true
        case .text, .heading: return false
        }
    }
}

public enum NotesInline: Equatable, Sendable {
    case bold, italic, strike, highlight, code
    case link(String)
}

/// One inline span: its marks, and what stands between them.
public struct NotesSpan: Equatable, Sendable {
    public let style: NotesInline
    public let open: NSRange
    public let close: NSRange

    /// The marks and all.
    public var range: NSRange { NSRange(location: open.location, length: NSMaxRange(close) - open.location) }
    public var content: NSRange {
        NSRange(location: NSMaxRange(open), length: close.location - NSMaxRange(open))
    }
}

public struct NotesLine: Equatable, Sendable {
    public let kind: NotesLineKind
    /// How deep a list line is nested.
    public let indent: Int
    /// The line without its line break.
    public let range: NSRange
    /// The marks that make it what it is, with the space after them;
    /// empty on a line of text.
    public let prefix: NSRange
    public let spans: [NotesSpan]

    public var content: NSRange {
        NSRange(location: NSMaxRange(prefix), length: NSMaxRange(range) - NSMaxRange(prefix))
    }
}

/// Replace `range` with `text`, then select `selection` (in the text
/// after).
public struct NotesTextEdit: Equatable, Sendable {
    public let range: NSRange
    public let text: String
    public let selection: NSRange

    public init(range: NSRange, text: String, selection: NSRange) {
        self.range = range
        self.text = text
        self.selection = selection
    }

    public func applied(to old: String) -> String {
        (old as NSString).replacingCharacters(in: range, with: text)
    }
}

public enum NotesMarkdown {
    private static let newline: unichar = 10
    private static let space: unichar = 32
    private static let tab: unichar = 9
    private static let star: unichar = 42
    private static let underscore: unichar = 95
    private static let tilde: unichar = 126
    private static let equals: unichar = 61
    private static let tick: unichar = 96
    private static let backslash: unichar = 92
    private static let openBracket: unichar = 91
    private static let closeBracket: unichar = 93
    private static let openParen: unichar = 40
    private static let closeParen: unichar = 41

    /// Deeper than this is drawn no further in.
    private static let deepest = 6

    // MARK: Lines

    /// The line `at` is on, without its line break.
    public static func lineRange(_ text: NSString, at: Int) -> NSRange {
        var start = 0, end = 0, contentsEnd = 0
        text.getLineStart(&start, end: &end, contentsEnd: &contentsEnd,
                          for: NSRange(location: min(at, text.length), length: 0))
        return NSRange(location: start, length: contentsEnd - start)
    }

    /// Every line touching `range`, a last empty one included.
    public static func lines(_ text: NSString, in range: NSRange) -> [NotesLine] {
        var out: [NotesLine] = []
        var at = range.location
        while true {
            let found = line(text, at: at)
            out.append(found)
            var end = 0
            text.getLineStart(nil, end: &end, contentsEnd: nil, for: NSRange(location: found.range.location, length: 0))
            // No line break: that was the last line.
            guard end > NSMaxRange(found.range), end <= NSMaxRange(range) else { return out }
            at = end
        }
    }

    public static func line(_ text: NSString, at: Int) -> NotesLine {
        let range = lineRange(text, at: at)
        let start = range.location, end = NSMaxRange(range)
        func char(_ i: Int) -> unichar { i < end ? text.character(at: i) : 0 }
        func made(_ kind: NotesLineKind, _ indent: Int, _ content: Int) -> NotesLine {
            NotesLine(kind: kind, indent: indent, range: range,
                      prefix: NSRange(location: start, length: content - start),
                      spans: spans(text, in: NSRange(location: content, length: end - content)))
        }

        var i = start
        while char(i) == 35, i - start < 7 { i += 1 }
        if i > start, i - start <= 6, char(i) == space { return made(.heading(min(3, i - start)), 0, i + 1) }

        // A tab is a level, and so are two spaces.
        i = start
        var width = 0
        while char(i) == space || char(i) == tab {
            width += char(i) == tab ? 2 : 1
            i += 1
        }
        let indent = min(deepest, width / 2)
        let mark = char(i)
        if mark == 45 || mark == star || mark == 43, char(i + 1) == space {
            let box = i + 2
            if char(box) == openBracket, char(box + 2) == closeBracket, char(box + 3) == space {
                let inside = char(box + 1)
                if inside == space { return made(.check(false), indent, box + 4) }
                if inside == 120 || inside == 88 { return made(.check(true), indent, box + 4) }
            }
            return made(.bullet, indent, i + 2)
        }
        var digits = i
        var number = 0
        while (48...57).contains(char(digits)), digits - i < 9 {
            number = number * 10 + Int(char(digits)) - 48
            digits += 1
        }
        if digits > i, char(digits) == 46 || char(digits) == closeParen, char(digits + 1) == space {
            return made(.number(number), indent, digits + 2)
        }
        return made(.text, 0, start)
    }

    // MARK: Inline

    /// The spans in a stretch of one line, outer before inner.
    static func spans(_ text: NSString, in range: NSRange) -> [NotesSpan] {
        var chars = [unichar](repeating: 0, count: range.length)
        text.getCharacters(&chars, range: range)
        var scan = InlineScan(chars: chars, base: range.location)
        return scan.run()
    }

    private struct InlineScan {
        let chars: [unichar]
        let base: Int
        /// Characters no emphasis mark is looked for in: code, a
        /// link's address, an escaped character.
        var closed: [Bool] = []
        var found: [NotesSpan] = []
        var labels: [Range<Int>] = []

        init(chars: [unichar], base: Int) {
            self.chars = chars
            self.base = base
            closed = Array(repeating: false, count: chars.count)
        }

        mutating func run() -> [NotesSpan] {
            escapes()
            code()
            links()
            // A link's label is its own: no span runs across its edge.
            for label in labels { emphasis(label) }
            var from = 0
            var outside: [Range<Int>] = []
            for label in labels {
                outside.append(from..<label.lowerBound)
                from = label.upperBound
            }
            emphasis(outside + [from..<chars.count])
            return found.sorted {
                $0.open.location != $1.open.location
                    ? $0.open.location < $1.open.location : $0.range.length > $1.range.length
            }
        }

        private mutating func add(_ style: NotesInline, _ open: Range<Int>, _ close: Range<Int>) {
            found.append(NotesSpan(
                style: style, open: NSRange(location: base + open.lowerBound, length: open.count),
                close: NSRange(location: base + close.lowerBound, length: close.count)))
        }

        private mutating func escapes() {
            var i = 0
            while i + 1 < chars.count {
                let next = chars[i + 1]
                let punctuation = next < 128 && !Self.isWord(next) && next != space && next != tab
                if chars[i] == backslash, punctuation {
                    closed[i] = true
                    closed[i + 1] = true
                    i += 2
                } else {
                    i += 1
                }
            }
        }

        private func length(of c: unichar, at i: Int, before end: Int) -> Int {
            var n = 0
            while i + n < end, chars[i + n] == c, !closed[i + n] { n += 1 }
            return n
        }

        private mutating func code() {
            var i = 0
            while i < chars.count {
                let n = length(of: tick, at: i, before: chars.count)
                guard n > 0 else { i += 1; continue }
                var j = i + n
                var end: Int?
                while j < chars.count {
                    let m = length(of: tick, at: j, before: chars.count)
                    if m == n { end = j; break }
                    j += max(1, m)
                }
                guard let end else { i += n; continue }
                add(.code, i..<i + n, end..<end + n)
                for k in i..<end + n { closed[k] = true }
                i = end + n
            }
        }

        private mutating func links() {
            var i = 0
            while i < chars.count {
                guard chars[i] == openBracket, !closed[i], let link = link(at: i) else { i += 1; continue }
                add(.link(link.url), i..<i + 1, link.close..<link.end)
                labels.append(i + 1..<link.close)
                closed[i] = true
                for k in link.close..<link.end { closed[k] = true }
                i = link.end
            }
        }

        private func link(at i: Int) -> (url: String, close: Int, end: Int)? {
            var depth = 0
            var j = i
            while j < chars.count {
                if !closed[j], chars[j] == openBracket { depth += 1 }
                if !closed[j], chars[j] == closeBracket {
                    depth -= 1
                    if depth == 0 { break }
                }
                j += 1
            }
            guard j > i + 1, j + 1 < chars.count, chars[j + 1] == openParen else { return nil }
            var k = j + 2
            var parens = 1
            while k < chars.count {
                if chars[k] == space || chars[k] == tab { return nil }
                if chars[k] == openParen { parens += 1 }
                if chars[k] == closeParen {
                    parens -= 1
                    if parens == 0 { break }
                }
                k += 1
            }
            guard k < chars.count, k > j + 2 else { return nil }
            return (String(utf16CodeUnits: Array(chars[(j + 2)..<k]), count: k - j - 2), j, k + 1)
        }

        /// A run of marks: what is left of it, and what it can do.
        private struct Run {
            let char: unichar
            var start: Int
            var count: Int
            let whole: Int
            let opens: Bool
            let closes: Bool
        }

        private mutating func emphasis(_ range: Range<Int>) { emphasis([range]) }

        /// CommonMark's way of pairing marks ("process emphasis"), so
        /// that what is bold here is bold elsewhere; `~~` and `==` are
        /// paired beside them. One leniency: a mark may stand between a
        /// letter and punctuation, where CommonMark has it be text.
        private mutating func emphasis(_ ranges: [Range<Int>]) {
            var runs: [Run] = []
            for range in ranges {
                var i = range.lowerBound
                while i < range.upperBound {
                    let c = chars[i]
                    guard !closed[i], c == star || c == underscore || c == tilde || c == equals else { i += 1; continue }
                    let n = length(of: c, at: i, before: range.upperBound)
                    let before = i > 0 ? chars[i - 1] : space, after = i + n < chars.count ? chars[i + n] : space
                    var opens = !Self.isSpace(after), closes = !Self.isSpace(before)
                    if c == underscore {
                        opens = opens && !Self.isWord(before)
                        closes = closes && !Self.isWord(after)
                    }
                    if (c == star || c == underscore || n == 2), opens || closes {
                        runs.append(Run(char: c, start: i, count: n, whole: n, opens: opens, closes: closes))
                    }
                    i += n
                }
            }
            var at = 0
            while at < runs.count {
                let close = runs[at]
                guard close.closes, close.count > 0, let from = runs[..<at].lastIndex(where: { Self.pairs($0, close) }) else {
                    at += 1
                    continue
                }
                let open = runs[from]
                let size = min(2, min(open.count, close.count))
                let style: NotesInline = close.char == tilde ? .strike : close.char == equals ? .highlight
                    : size == 2 ? .bold : .italic
                let inner = open.start + open.count - size
                add(style, inner..<inner + size, close.start..<close.start + size)
                runs[from].count -= size
                runs[at].start += size
                runs[at].count -= size
                runs.removeSubrange(from + 1..<at)
                at = from + 1
                if runs[from].count == 0 {
                    runs.remove(at: from)
                    at -= 1
                }
            }
        }

        private static func pairs(_ open: Run, _ close: Run) -> Bool {
            guard open.char == close.char, open.opens, open.count > 0 else { return false }
            if open.char == tilde || open.char == equals { return true }
            // CommonMark's "multiple of 3" rule.
            return !(open.closes || close.opens) || (open.whole + close.whole) % 3 != 0
                || (open.whole % 3 == 0 && close.whole % 3 == 0)
        }

        private static func isSpace(_ c: unichar) -> Bool { c == space || c == tab || c == 0xA0 }
        private static func isWord(_ c: unichar) -> Bool {
            c >= 128 || (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
        }
    }

    // MARK: Lines' marks

    /// Tab and ⇧Tab on list lines. Nil when none of the lines is one.
    public static func indent(_ text: NSString, _ selection: NSRange, by step: Int) -> NotesTextEdit? {
        rewrite(text, selection) { line in
            guard line.kind.isList else { return nil }
            let old = text.substring(with: line.prefix)
            if step > 0 { return line.indent < deepest ? "\t" + old : old }
            if old.hasPrefix("\t") { return String(old.dropFirst()) }
            return String(old.dropFirst(min(2, old.prefix { $0 == " " }.count)))
        }
    }

    /// Make the selected lines `kind`; they become text when they all
    /// are that already.
    public static func set(_ kind: NotesLineKind, _ text: NSString, _ selection: NSRange) -> NotesTextEdit? {
        let all = lines(text, in: selection)
        let off = kind == .text || all.allSatisfy { same($0.kind, kind) }
        var n = 0
        return rewrite(text, selection) { line in
            // A blank line among several stays one.
            if all.count > 1, line.range.length == 0 { return "" }
            if off { return "" }
            let lead = text.substring(with: line.prefix).prefix { $0 == " " || $0 == "\t" }
            switch kind {
            case .text: return ""
            case .heading(let level): return String(repeating: "#", count: level) + " "
            case .bullet: return lead + "- "
            case .check: return lead + "- [ ] "
            case .number:
                n += 1
                return lead + "\(n). "
            }
        }
    }

    public static func same(_ a: NotesLineKind, _ b: NotesLineKind) -> Bool {
        switch (a, b) {
        case (.check, .check), (.number, .number): return true
        default: return a == b
        }
    }

    /// Give the selected lines the marks `prefix` answers, nil leaving
    /// one as it is, the selection staying on the characters it was on.
    private static func rewrite(
        _ text: NSString, _ selection: NSRange, _ prefix: (NotesLine) -> String?
    ) -> NotesTextEdit? {
        let all = lines(text, in: selection)
        guard let first = all.first, let last = all.last else { return nil }
        let whole = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
        var out = "", at = whole.location, any = false
        var start = selection.location, end = NSMaxRange(selection), shift = 0
        for line in all {
            let new = prefix(line)
            if new != nil { any = true }
            let marks = new ?? text.substring(with: line.prefix)
            out += text.substring(with: NSRange(location: at, length: line.range.location - at)) + marks
            out += text.substring(with: line.content)
            at = NSMaxRange(line.range)
            let grew = marks.utf16.count - line.prefix.length
            func moved(_ old: Int, _ now: Int) -> Int {
                guard old >= line.range.location, old <= NSMaxRange(line.range) else { return now }
                return max(old + shift + grew, line.range.location + shift + marks.utf16.count)
            }
            start = moved(selection.location, start)
            end = moved(NSMaxRange(selection), end)
            shift += grew
        }
        guard any else { return nil }
        return NotesTextEdit(range: whole, text: out, selection: NSRange(location: start, length: max(0, end - start)))
    }

    /// Tick or untick the check line at `at`: one character.
    public static func tick(_ text: NSString, at: Int) -> NotesTextEdit? {
        let line = line(text, at: at)
        guard case .check(let done) = line.kind else { return nil }
        let inside = NSRange(location: NSMaxRange(line.prefix) - 3, length: 1)
        return NotesTextEdit(range: inside, text: done ? " " : "x", selection: caret(NSMaxRange(inside)))
    }

    /// `[] ` and `[ ] ` typed at the start of a line: a checklist line,
    /// without its dash. Asked once the space has been typed.
    public static func shorthand(_ text: NSString, _ selection: NSRange) -> NotesTextEdit? {
        guard selection.length == 0 else { return nil }
        let line = line(text, at: selection.location)
        guard line.kind == .text || line.kind == .bullet else { return nil }
        let typed = NSRange(location: line.content.location, length: selection.location - line.content.location)
        guard typed.length >= 0, ["[] ", "[ ] "].contains(text.substring(with: typed)) else { return nil }
        let marks = line.kind == .bullet ? "[ ] " : "- [ ] "
        guard text.substring(with: typed) != marks else { return nil }
        return NotesTextEdit(range: typed, text: marks, selection: caret(typed.location + marks.utf16.count))
    }

    /// `text` when it is one web or mail address and nothing else.
    public static func address(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains(where: { $0.isWhitespace }), let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) else { return nil }
        return text
    }

    private static func caret(_ at: Int) -> NSRange { NSRange(location: at, length: 0) }

    // MARK: HTML

    /// The Markdown as HTML, for a copy into an app that takes
    /// formatted text.
    public static func html(_ markdown: String) -> String {
        let text = markdown as NSString
        var out = ""
        /// The lists open, outermost first.
        var open: [String] = []
        func close(to depth: Int) {
            while open.count > depth { out += "</li></\(open.removeLast())>" }
        }
        for line in lines(text, in: NSRange(location: 0, length: text.length)) {
            let inside = inline(text, line.content, line.spans)
            guard line.kind.isList else {
                close(to: 0)
                if case .heading(let level) = line.kind {
                    out += "<h\(level)>\(inside)</h\(level)>"
                } else if line.range.length > 0 {
                    out += "<p>\(inside)</p>"
                }
                continue
            }
            var tag = "ul", box = "", start = ""
            if case .number(let n) = line.kind {
                tag = "ol"
                if n != 1 { start = " start=\"\(n)\"" }
            }
            if case .check(let done) = line.kind { box = done ? "\u{2611} " : "\u{2610} " }
            let depth = min(line.indent, open.count) + 1
            close(to: depth)
            if open.count == depth {
                if open[depth - 1] == tag { out += "</li>" } else { close(to: depth - 1) }
            }
            if open.count < depth {
                open.append(tag)
                out += "<\(tag)\(start)>"
            }
            out += "<li>\(box)\(inside)"
        }
        close(to: 0)
        return out
    }

    private static func inline(_ text: NSString, _ range: NSRange, _ spans: [NotesSpan]) -> String {
        var tags: [Int: (length: Int, html: String)] = [:]
        for span in spans {
            let tag: (String, String)
            switch span.style {
            case .bold: tag = ("<strong>", "</strong>")
            case .italic: tag = ("<em>", "</em>")
            case .strike: tag = ("<s>", "</s>")
            case .highlight: tag = ("<mark>", "</mark>")
            case .code: tag = ("<code>", "</code>")
            case .link(let url):
                tag = address(url) == nil ? ("", "") : ("<a href=\"\(escaped(url))\">", "</a>")
            }
            tags[span.open.location] = (span.open.length, tag.0)
            tags[span.close.location] = (span.close.length, tag.1)
        }
        var out = "", at = range.location, plain = range.location
        while at < NSMaxRange(range) {
            guard let tag = tags[at] else { at += 1; continue }
            out += escaped(text.substring(with: NSRange(location: plain, length: at - plain))) + tag.html
            at += tag.length
            plain = at
        }
        return out + escaped(text.substring(with: NSRange(location: plain, length: NSMaxRange(range) - plain)))
    }

    private static func escaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
