// Editing the notes' Markdown by what is seen (spec/notes-plan.md §4).
// The marks are never shown, so an edit cannot be left to break them: a
// line is read as characters with styles (cells), the edit is made to
// those, and the line is written back as Markdown. Only the lines an
// edit touches are written, and of those only what differs is replaced.

import Foundation

/// How one character is formatted, or what is typed next will be.
public struct NotesStyle: Equatable, Sendable {
    public var bold = false, italic = false, strike = false, highlight = false, code = false
    public var link: String?

    public static let plain = NotesStyle()
    public init() {}

    public subscript(_ style: NotesInline) -> Bool {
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

struct NotesCell: Equatable {
    var unit: unichar
    var style: NotesStyle
}

/// A line apart: its marks, its characters, and its text as it was
/// written when nothing has changed it.
private struct NotesRow {
    var prefix = ""
    var cells: [NotesCell] = []
    var source: String?

    static func + (a: NotesRow, b: NotesRow) -> NotesRow {
        if a.cells.isEmpty { return NotesRow(prefix: a.prefix, cells: b.cells, source: b.source) }
        if b.cells.isEmpty { return a }
        return NotesRow(prefix: a.prefix, cells: a.cells + b.cells)
    }

    /// The line, and where each cell is in it.
    func written() -> (text: String, offsets: [Int]) {
        if let source {
            let text = prefix + source
            let line = NotesMarkdown.line(text as NSString, at: 0)
            let read = NotesMarkdown.cells(text as NSString, line)
            if read.cells.count == cells.count { return (text, read.offsets) }
        }
        let (text, offsets) = NotesMarkdown.write(cells)
        return (prefix + text, offsets.map { $0 + prefix.utf16.count })
    }
}

public extension NotesMarkdown {
    // MARK: Reading

    internal static func cells(_ text: NSString, _ line: NotesLine) -> (cells: [NotesCell], offsets: [Int]) {
        var styles = [NotesStyle](repeating: .plain, count: line.content.length)
        var marks = [Bool](repeating: false, count: line.content.length)
        let base = line.content.location
        for span in line.spans {
            for i in span.content.location..<NSMaxRange(span.content) { styles[i - base][span.style] = true }
            for range in [span.open, span.close] {
                for i in range.location..<NSMaxRange(range) { marks[i - base] = true }
            }
        }
        var cells: [NotesCell] = [], offsets: [Int] = []
        for i in 0..<line.content.length where !marks[i] {
            cells.append(NotesCell(unit: text.character(at: base + i), style: styles[i]))
            offsets.append(base + i)
        }
        return (cells, offsets)
    }

    private static func row(_ text: NSString, _ line: NotesLine) -> NotesRow {
        NotesRow(prefix: text.substring(with: line.prefix), cells: cells(text, line).cells,
                 source: text.substring(with: line.content))
    }

    private static func rows(_ text: String) -> [NotesRow] {
        let text = text as NSString
        return lines(text, in: NSRange(location: 0, length: text.length)).map { row(text, $0) }
    }

    /// How many of the line's characters are before `at`.
    private static func index(_ offsets: [Int], _ at: Int) -> Int { offsets.prefix { $0 < at }.count }

    /// What typing at `at` takes from where it stands.
    static func style(_ text: NSString, at: Int) -> NotesStyle {
        var style = NotesStyle.plain
        for span in line(text, at: at).spans where span.content.location <= at && at <= NSMaxRange(span.content) {
            style[span.style] = true
        }
        return style
    }

    /// Where a caret put at `at` stands among marks that are not
    /// shown: against the character before, so that typing goes on as
    /// it is, but past the end of a link or code; at a line's start,
    /// against the character after.
    static func caretPlace(_ text: NSString, at: Int) -> Int {
        let line = line(text, at: at)
        let content = line.content
        guard at >= content.location else { return content.location }
        guard !line.spans.isEmpty else { return at }
        var marks: [Int: (span: NotesSpan, opens: Bool, length: Int)] = [:]
        for span in line.spans {
            marks[span.open.location] = (span, true, span.open.length)
            marks[span.close.location] = (span, false, span.close.length)
        }
        // The run of marks `at` is in.
        var hidden = Set<Int>()
        for (from, mark) in marks { hidden.formUnion(from..<from + mark.length) }
        var start = at
        while start > content.location, hidden.contains(start - 1) { start -= 1 }
        func closed(_ style: NotesInline) -> Bool {
            if case .link = style { return true }
            return style == .code
        }
        var place = start, walk = start
        while let mark = marks[walk] {
            walk += mark.length
            if start == content.location {
                if mark.opens, closed(mark.span.style) { break }
                place = walk
            } else if !mark.opens, closed(mark.span.style) {
                place = walk
            }
        }
        return place
    }

    // MARK: Writing

    private enum Mark: Equatable {
        case bold, italic, strike, highlight, code
        case link(String)
    }

    private static func marks(_ style: NotesStyle) -> [Mark] {
        var out: [Mark] = []
        if let url = style.link { out.append(.link(url)) }
        if style.bold { out.append(.bold) }
        if style.italic { out.append(.italic) }
        if style.strike { out.append(.strike) }
        if style.highlight { out.append(.highlight) }
        if style.code { out.append(.code) }
        return out
    }

    /// Marks stand against a character, never a space: one that would
    /// have a space inside its edge starts after it, or ends before.
    /// `everywhere`: at the edges of links and code too, where a mark
    /// may have to end and start again.
    private static func trimmed(_ cells: [NotesCell], everywhere: Bool = false) -> [NotesCell] {
        var cells = cells
        for style in [NotesInline.bold, .italic, .strike, .highlight] {
            var i = 0
            while i < cells.count {
                guard cells[i].style[style] else { i += 1; continue }
                var end = i
                while end < cells.count, cells[end].style[style],
                      !everywhere || (cells[end].style.link == cells[i].style.link && cells[end].style.code == cells[i].style.code) {
                    end += 1
                }
                var a = i, b = end
                while a < b, isBlank(cells[a].unit) { cells[a].style[style] = false; a += 1 }
                while b > a, isBlank(cells[b - 1].unit) { b -= 1; cells[b].style[style] = false }
                i = end
            }
        }
        return cells
    }

    internal static func write(_ cells: [NotesCell]) -> (text: String, offsets: [Int]) {
        let all = cells
        let cells = trimmed(all)
        guard cells.contains(where: { $0.style != .plain }) else {
            return (String(utf16CodeUnits: cells.map(\.unit), count: cells.count), Array(cells.indices))
        }
        // `*` beside `**` can be read another way; `_` then is not.
        let ways = [("**", "*"), ("**", "_"), ("__", "*"), ("__", "_")]
        func reads(_ cells: [NotesCell]) -> (text: String, offsets: [Int])? {
            for (bold, italic) in ways {
                let way = emit(cells, bold: bold, italic: italic)
                let text = way.text as NSString
                let whole = NSRange(location: 0, length: text.length)
                let line = NotesLine(kind: .text, indent: 0, range: whole, prefix: NSRange(location: 0, length: 0),
                                     spans: spans(text, in: whole))
                if self.cells(text, line).cells == cells { return way }
            }
            return nil
        }
        if let way = reads(cells) ?? reads(trimmed(all, everywhere: true)) { return way }
        // Styles that meet inside a word in a way Markdown has no
        // writing for: one goes, rather than marks being seen.
        for dropped: [NotesInline] in [[.italic], [.bold], [.italic, .bold]] {
            var fewer = all
            for i in fewer.indices { for style in dropped { fewer[i].style[style] = false } }
            if let way = reads(trimmed(fewer, everywhere: true)) { return way }
        }
        return emit(cells, bold: "**", italic: "*")
    }

    private static func emit(_ cells: [NotesCell], bold: String, italic: String) -> (text: String, offsets: [Int]) {
        var fence = "`"
        while hasRun(cells, of: fence.count) { fence += "`" }
        func open(_ mark: Mark) -> String {
            switch mark {
            case .bold: return bold
            case .italic: return italic
            case .strike: return "~~"
            case .highlight: return "=="
            case .code: return fence
            case .link: return "["
            }
        }
        func close(_ mark: Mark) -> String {
            if case .link(let url) = mark { return "](\(url))" }
            return open(mark)
        }
        func extent(_ mark: Mark, from i: Int) -> Int {
            var end = i
            while end < cells.count, marks(cells[end].style).contains(mark) { end += 1 }
            return end
        }
        var out: [unichar] = [], offsets: [Int] = [], stack: [Mark] = []
        func pop() { out += Array(close(stack.removeLast()).utf16) }
        for (i, cell) in cells.enumerated() {
            let target = marks(cell.style)
            while stack.contains(where: { !target.contains($0) }) { pop() }
            // Nothing opens inside code, and a link is not split where
            // a mark around it ends.
            if stack.last == .code, target.contains(where: { !stack.contains($0) }) { pop() }
            if let link = target.first(where: { if case .link = $0 { return true } else { return false } }),
               !stack.contains(link) {
                let end = extent(link, from: i)
                while stack.contains(where: { extent($0, from: i) < end }) { pop() }
            }
            var missing: [(mark: Mark, end: Int)] = []
            for mark in target where !stack.contains(mark) { missing.append((mark, extent(mark, from: i))) }
            // The longest outermost, code innermost.
            missing.sort { (a, b) -> Bool in
                if a.mark == .code || b.mark == .code { return a.mark != .code }
                return a.end > b.end
            }
            for (mark, _) in missing {
                out += Array(open(mark).utf16)
                stack.append(mark)
            }
            offsets.append(out.count)
            out.append(cell.unit)
        }
        while !stack.isEmpty { pop() }
        return (String(utf16CodeUnits: out, count: out.count), offsets)
    }

    /// Whether some code has a run of exactly `n` backticks in it.
    private static func hasRun(_ cells: [NotesCell], of n: Int) -> Bool {
        var run = 0
        for cell in cells {
            if cell.style.code, cell.unit == 96 { run += 1; continue }
            if run == n { return true }
            run = 0
        }
        return run == n
    }

    private static func isBlank(_ c: unichar) -> Bool { c == 32 || c == 9 || c == 0xA0 }

    // MARK: Editing

    /// Replace what is seen in `range` with `new`, whose first line
    /// joins the text before and last line the text after. The caret
    /// ends after what was put in. `goingOn`: the style of what is put
    /// in, which the spaces before it take when the word before them
    /// has it (a space typed at the end of bold was left outside it).
    private static func splice(_ text: NSString, _ range: NSRange, goingOn: NotesStyle? = nil, _ new: [NotesRow]) -> NotesTextEdit {
        let first = line(text, at: range.location), last = line(text, at: NSMaxRange(range))
        let before = cells(text, first), after = cells(text, last)
        let a = index(before.offsets, range.location), b = index(after.offsets, NSMaxRange(range))

        var head = row(text, first)
        if a < head.cells.count { head = NotesRow(prefix: head.prefix, cells: Array(before.cells[..<a])) }
        if let goingOn { goOn(goingOn, &head) }
        // A selection from before the line's marks takes them too.
        if range.length > 0, range.location < first.content.location { head.prefix = "" }
        var tail = row(text, last)
        if b > 0 { tail = NotesRow(cells: Array(after.cells[b...])) }
        tail.prefix = ""

        var new = new.isEmpty ? [NotesRow()] : new
        if !new[0].prefix.isEmpty {
            if head.cells.isEmpty {
                // Marks pasted on an empty line are the line's.
                head.prefix = new[0].prefix
            } else {
                new[0] = NotesRow(cells: new[0].prefix.utf16.map { NotesCell(unit: $0, style: .plain) } + new[0].cells)
            }
        }
        var out = new
        out[0] = head + new[0]
        let caretAt = out[out.count - 1].cells.count
        out[out.count - 1] = out[out.count - 1] + tail

        let written = out.map { $0.written() }
        let whole = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
        let joined = written.map(\.text).joined(separator: "\n")
        let start = whole.location + written.dropLast().reduce(0) { $0 + $1.text.utf16.count + 1 }
        let end = written[written.count - 1]
        let at = caretAt > 0 ? end.offsets[caretAt - 1] + 1 : out[out.count - 1].prefix.utf16.count
        return smallest(NotesTextEdit(range: whole, text: joined, selection: NSRange(location: start + at, length: 0)), text)
    }

    private static func goOn(_ style: NotesStyle, _ row: inout NotesRow) {
        var end = row.cells.count
        while end > 0, isBlank(row.cells[end - 1].unit) { end -= 1 }
        guard end > 0, end < row.cells.count else { return }
        let word = row.cells[end - 1].style
        var cells = row.cells
        for i in end..<cells.count {
            for mark in [NotesInline.bold, .italic, .strike, .highlight] where style[mark] && word[mark] {
                cells[i].style[mark] = true
            }
        }
        if cells != row.cells { row = NotesRow(prefix: row.prefix, cells: cells) }
    }

    /// The same edit, over only the characters that differ.
    private static func smallest(_ edit: NotesTextEdit, _ text: NSString) -> NotesTextEdit {
        let old = Array(text.substring(with: edit.range).utf16), new = Array(edit.text.utf16)
        let most = min(old.count, new.count)
        var head = 0
        while head < most, old[head] == new[head] { head += 1 }
        if head > 0, UTF16.isLeadSurrogate(old[head - 1]) { head -= 1 }
        var tail = 0
        while tail < most - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        if tail > 0, UTF16.isTrailSurrogate(old[old.count - tail]) { tail -= 1 }
        let kept = Array(new[head..<(new.count - tail)])
        return NotesTextEdit(
            range: NSRange(location: edit.range.location + head, length: old.count - head - tail),
            text: String(utf16CodeUnits: kept, count: kept.count), selection: edit.selection)
    }

    private static func placed(_ edit: NotesTextEdit, _ text: NSString) -> NotesTextEdit {
        let after = edit.applied(to: text as String) as NSString
        return NotesTextEdit(range: edit.range, text: edit.text,
                             selection: NSRange(location: caretPlace(after, at: edit.selection.location), length: 0))
    }

    /// Whether `range` is on lines where taking characters out as they
    /// stand cannot go wrong.
    private static func isPlain(_ text: NSString, _ range: NSRange) -> Bool {
        line(text, at: range.location).spans.isEmpty && line(text, at: NSMaxRange(range)).spans.isEmpty
    }

    /// Something typed over the selection, in `style` when one was
    /// picked for it. `edit` is nil when it can go in as it is; `next`
    /// is the style to go on typing in, when that isn't the one of the
    /// place the caret ends up in (a space typed in bold stands after
    /// the bold's marks; the word after it is bold again).
    static func typed(_ text: NSString, _ selection: NSRange, _ typed: String, _ style: NotesStyle?)
        -> (edit: NotesTextEdit?, next: NotesStyle?) {
        guard !typed.contains(where: \.isNewline) else { return (nil, nil) }
        if style == nil {
            if isPlain(text, selection) { return (nil, nil) }
            // Marks typed by hand go in as they are.
            if selection.length == 0, "*_~=`[]()\\".contains(typed) { return (nil, nil) }
        }
        let first = line(text, at: selection.location)
        let read = cells(text, first)
        let at = index(read.offsets, selection.location)
        let wanted = style ?? (selection.length > 0 && at < read.cells.count
            ? read.cells[at].style : self.style(text, at: selection.location))
        let edit = splice(text, selection, goingOn: wanted, [NotesRow(cells: typed.utf16.map { NotesCell(unit: $0, style: wanted) })])
        let after = edit.applied(to: text as String) as NSString

        if selection.length == 0 {
            let asIs = text.replacingCharacters(in: selection, with: typed) as NSString
            let caret = selection.location + typed.utf16.count
            func seen(_ text: NSString) -> [NotesCell] { cells(text, line(text, at: first.range.location)).cells }
            if seen(asIs) == seen(after), self.style(asIs, at: caret) == wanted { return (nil, nil) }
        }
        return (edit, self.style(after, at: edit.selection.location) == wanted ? nil : wanted)
    }

    /// Take out what is seen in `range`. Nil when it can be taken out
    /// as it stands.
    static func delete(_ text: NSString, _ range: NSRange) -> (edit: NotesTextEdit, next: NotesStyle?)? {
        guard range.length > 0, !isPlain(text, range) else { return nil }
        let was = style(text, at: NSMaxRange(range))
        let edit = placed(splice(text, range, []), text)
        let after = edit.applied(to: text as String) as NSString
        let now = style(after, at: edit.selection.location)
        return (edit, now == .plain && was != .plain && was.link == nil && !was.code ? was : nil)
    }

    /// The character Backspace takes, or Delete: the marks between it
    /// and the caret stepped over. Nil at the line's start (its end).
    static func character(_ text: NSString, at: Int, forward: Bool) -> NSRange? {
        let offsets = cells(text, line(text, at: at)).offsets
        let i = index(offsets, at)
        guard forward ? i < offsets.count : i > 0 else { return nil }
        return text.rangeOfComposedCharacterSequence(at: offsets[forward ? i : i - 1])
    }

    /// Where an arrow key takes the caret: past the next character
    /// that is seen, or on to the next line.
    static func step(_ text: NSString, from at: Int, forward: Bool) -> Int {
        if let next = character(text, at: at, forward: forward) {
            return caretPlace(text, at: forward ? NSMaxRange(next) : next.location)
        }
        let range = lineRange(text, at: at)
        let beside = forward ? NSMaxRange(range) + 1 : range.location - 1
        guard beside >= 0, beside <= text.length else { return at }
        return caretPlace(text, at: beside)
    }

    /// The same for the end of a selection.
    static func stepEnd(_ text: NSString, from at: Int, forward: Bool) -> Int {
        if let next = character(text, at: at, forward: forward) { return forward ? NSMaxRange(next) : next.location }
        let range = lineRange(text, at: at)
        return min(max(0, forward ? NSMaxRange(range) + 1 : range.location - 1), text.length)
    }

    /// Backspace at a line's start: a nested list line comes out a
    /// level, another list line or a heading becomes text, and text
    /// joins the line before. Nil when the caret isn't there.
    static func backspace(_ text: NSString, _ selection: NSRange) -> NotesTextEdit? {
        guard selection.length == 0, character(text, at: selection.location, forward: false) == nil else { return nil }
        let line = line(text, at: selection.location)
        if line.kind.isList, line.indent > 0 {
            return indent(text, NSRange(location: line.content.location, length: 0), by: -1)
        }
        if line.prefix.length > 0 {
            return NotesTextEdit(range: line.prefix, text: "", selection: NSRange(
                location: caretPlace(text, at: line.content.location) - line.prefix.length, length: 0))
        }
        guard line.range.location > 0 else { return nil }
        return placed(splice(text, NSRange(location: line.range.location - 1, length: 1), []), text)
    }

    /// Delete at a line's end: the next line joins it, its own marks
    /// gone. Nil when the caret isn't there.
    static func joinNext(_ text: NSString, _ selection: NSRange) -> NotesTextEdit? {
        guard selection.length == 0, character(text, at: selection.location, forward: true) == nil else { return nil }
        let line = line(text, at: selection.location)
        guard NSMaxRange(line.range) < text.length else { return nil }
        let next = self.line(text, at: NSMaxRange(line.range) + 1)
        let gap = NSRange(location: NSMaxRange(line.range), length: next.content.location - NSMaxRange(line.range))
        return placed(splice(text, gap, []), text)
    }

    /// Return. A list goes on, an empty list line or heading becomes
    /// text, a heading's next line is text, and formatting the caret is
    /// in the middle of is closed and opened again. Nil where it is
    /// only a line break.
    static func newline(_ text: NSString, _ selection: NSRange) -> NotesTextEdit? {
        let line = line(text, at: selection.location)
        if line.prefix.length > 0, line.content.length == 0, selection.length == 0 {
            return NotesTextEdit(range: line.prefix, text: "", selection: NSRange(location: line.range.location, length: 0))
        }
        if case .heading = line.kind, selection.length == 0,
           character(text, at: selection.location, forward: false) == nil {
            // Before a heading: a line above it.
            return NotesTextEdit(range: NSRange(location: line.range.location, length: 0), text: "\n",
                                 selection: NSRange(location: selection.location + 1, length: 0))
        }
        if line.kind == .text, isPlain(text, selection) { return nil }
        return placed(splice(text, selection, [NotesRow(), NotesRow(prefix: continued(text, line))]), text)
    }

    /// The marks of the list line after `line`.
    private static func continued(_ text: NSString, _ line: NotesLine) -> String {
        guard line.kind.isList else { return "" }
        let marks = text.substring(with: line.prefix) as NSString
        switch line.kind {
        case .check(true):
            let box = marks.range(of: "[", options: .backwards).location
            return marks.replacingCharacters(in: NSRange(location: box + 1, length: 1), with: " ")
        case .number(let n):
            return marks.replacingOccurrences(of: "[0-9]+", with: String(n + 1), options: .regularExpression,
                                              range: NSRange(location: 0, length: marks.length))
        default: return marks as String
        }
    }

    /// Markdown pasted over the selection.
    static func paste(_ text: NSString, _ selection: NSRange, _ markdown: String) -> NotesTextEdit {
        splice(text, selection, rows(markdown))
    }

    /// The Markdown of what is seen in `range`: whole marks around a
    /// part of a word, and a line's own marks when it is taken from its
    /// start on to another line.
    static func markdown(_ text: NSString, in range: NSRange) -> String {
        let all = lines(text, in: range)
        return all.enumerated().map { i, line in
            let read = cells(text, line)
            let a = index(read.offsets, range.location), b = index(read.offsets, NSMaxRange(range))
            let whole = a == 0 && b == read.cells.count
            let more = i > 0 || all.count > 1 && a == 0 || range.location <= line.range.location
            let ends = NSMaxRange(range) >= line.content.location
            let prefix = more && ends ? text.substring(with: line.prefix) : ""
            return prefix + (whole ? text.substring(with: line.content) : write(Array(read.cells[a..<max(a, b)])).text)
        }.joined(separator: "\n")
    }

    // MARK: Styles

    /// Whether all that is selected is in `style`, or what is typed at
    /// the caret would be.
    static func styled(_ style: NotesInline, _ text: NSString, _ selection: NSRange) -> Bool {
        guard selection.length > 0 else { return self.style(text, at: selection.location)[style] }
        let some = selected(text, selection).flatMap { $0.cells[$0.from..<$0.to].filter { !isBlank($0.unit) } }
        return !some.isEmpty && some.allSatisfy { $0.style[style] }
    }

    private static func selected(_ text: NSString, _ selection: NSRange)
        -> [(line: NotesLine, cells: [NotesCell], from: Int, to: Int)] {
        lines(text, in: selection).map { line in
            let read = cells(text, line)
            let from = index(read.offsets, selection.location)
            return (line, read.cells, from, max(from, index(read.offsets, NSMaxRange(selection))))
        }
    }

    /// ⌘B and its like over a selection: off when all of it has the
    /// style, on otherwise. It stays selected.
    static func toggle(_ style: NotesInline, _ text: NSString, _ selection: NSRange) -> NotesTextEdit? {
        let on = !styled(style, text, selection)
        return restyle(text, selection) { $0[style] = on }
    }

    /// The selection linked to `url`, or no longer linked. With nothing
    /// selected, the address itself is put in.
    static func link(_ text: NSString, _ selection: NSRange, to url: String?) -> NotesTextEdit? {
        // A bracket in an address would end the link early.
        let label = url
        let url = url?.replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
        guard selection.length > 0 else {
            guard let url, let label else { return nil }
            var style = NotesStyle.plain
            style.link = url
            return placed(splice(text, selection, [
                NotesRow(cells: label.utf16.map { NotesCell(unit: $0, style: style) }),
            ]), text)
        }
        return restyle(text, selection) { $0.link = url }
    }

    /// The link around `at`: its label, and where it goes.
    static func link(_ text: NSString, around at: Int) -> (label: NSRange, url: String)? {
        for span in line(text, at: at).spans {
            if case .link(let url) = span.style, span.range.location <= at, at <= NSMaxRange(span.range) {
                return (span.content, url)
            }
        }
        return nil
    }

    private static func restyle(
        _ text: NSString, _ selection: NSRange, _ change: (inout NotesStyle) -> Void
    ) -> NotesTextEdit? {
        let all = selected(text, selection)
        guard let first = all.first, let last = all.last, all.contains(where: { $0.from < $0.to }) else { return nil }
        let base = first.line.range.location
        var out = "", start: Int?, end = 0
        for (i, part) in all.enumerated() {
            if i > 0 { out += "\n" }
            let at = base + out.utf16.count
            guard part.from < part.to else {
                out += text.substring(with: part.line.range)
                continue
            }
            var cells = part.cells
            for k in part.from..<part.to { change(&cells[k].style) }
            let written = NotesRow(prefix: text.substring(with: part.line.prefix), cells: cells).written()
            if start == nil { start = at + written.offsets[part.from] }
            end = at + written.offsets[part.to - 1] + 1
            out += written.text
        }
        let whole = NSRange(location: base, length: NSMaxRange(last.line.range) - base)
        let from = start ?? selection.location
        return smallest(NotesTextEdit(range: whole, text: out, selection: NSRange(location: from, length: end - from)), text)
    }
}
