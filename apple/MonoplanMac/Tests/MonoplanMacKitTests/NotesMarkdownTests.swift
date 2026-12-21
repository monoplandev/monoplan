import XCTest
@testable import MonoplanMacKit

/// The Markdown the notes draw, and the edits the keys make. `|` in a
/// text stands for the caret, two of them for a selection.
final class NotesMarkdownTests: XCTestCase {
    private func parse(_ marked: String) -> (NSString, NSRange) {
        let parts = marked.components(separatedBy: "|")
        let start = parts[0].utf16.count
        let length = parts.count > 2 ? parts[1].utf16.count : 0
        return (parts.joined() as NSString, NSRange(location: start, length: length))
    }

    private func show(_ edit: NotesTextEdit?, _ text: NSString) -> String? {
        guard let edit else { return nil }
        let out = NSMutableString(string: edit.applied(to: text as String))
        if edit.selection.length > 0 { out.insert("|", at: NSMaxRange(edit.selection)) }
        out.insert("|", at: edit.selection.location)
        return out as String
    }

    private func check(
        _ from: String, _ to: String?, line: UInt = #line, _ key: (NSString, NSRange) -> NotesTextEdit?
    ) {
        let (text, selection) = parse(from)
        XCTAssertEqual(show(key(text, selection), text), to, line: line)
    }

    private func spans(_ s: String) -> [String] {
        NotesMarkdown.line(s as NSString, at: 0).spans.map {
            "\($0.style):\((s as NSString).substring(with: $0.content))"
        }
    }

    func testLines() {
        func kind(_ s: String) -> NotesLineKind { NotesMarkdown.line(s as NSString, at: 0).kind }
        XCTAssertEqual(kind("# a"), .heading(1))
        XCTAssertEqual(kind("##### a"), .heading(3))
        XCTAssertEqual(kind("#a"), .text)
        XCTAssertEqual(kind("- a"), .bullet)
        XCTAssertEqual(kind("* a"), .bullet)
        XCTAssertEqual(kind("*a*"), .text)
        XCTAssertEqual(kind("-a"), .text)
        XCTAssertEqual(kind("- [ ] a"), .check(false))
        XCTAssertEqual(kind("* [X] a"), .check(true))
        XCTAssertEqual(kind("12. a"), .number(12))
        XCTAssertEqual(kind("1.5 a"), .text)
        XCTAssertEqual(kind(""), .text)
        XCTAssertEqual(NotesMarkdown.line("\t- a" as NSString, at: 0).indent, 1)
        XCTAssertEqual(NotesMarkdown.line("    - a" as NSString, at: 0).indent, 2)
        let all = NotesMarkdown.lines("a\n- b\n" as NSString, in: NSRange(location: 0, length: 6))
        XCTAssertEqual(all.map(\.kind), [.text, .bullet, .text], "the empty last line is one")
    }

    func testInline() {
        XCTAssertEqual(spans("a **b** *c* _d_ __e__"), ["bold:b", "italic:c", "italic:d", "bold:e"])
        XCTAssertEqual(spans("~~a~~ ==b== `*c*`"), ["strike:a", "highlight:b", "code:*c*"])
        XCTAssertEqual(spans("***a***"), ["italic:**a**", "bold:a"])
        XCTAssertEqual(spans("**a *b***"), ["bold:a *b*", "italic:b"])
        XCTAssertEqual(spans("*a **b** c*"), ["italic:a **b** c", "bold:b"])
        XCTAssertEqual(spans("[a *b*](https://x.y/a_b_c)"), ["link(\"https://x.y/a_b_c\"):a *b*", "italic:b"])
        for text in ["2 * 3 * 4", "snake_case_name", "a ** b **", "**a", "****", "a == b == c", "\\*a\\*", "[a] (b)", "[]()", "`a"] {
            XCTAssertEqual(spans(text), [], text)
        }
        XCTAssertEqual(spans("😀 **é**"), ["bold:é"])
    }

    func testMarksThatTouch() {
        XCTAssertEqual(spans("x**ab***cd*y"), ["bold:ab", "italic:cd"])
        XCTAssertEqual(spans("*a***b**"), ["italic:a", "bold:b"])
        XCTAssertEqual(spans("**[a** b](https://x.y)"), ["link(\"https://x.y\"):a** b"], "none across a link's edge")
    }

    func testReturn() {
        let key = NotesMarkdown.newline
        check("- a|", "- a\n- |", key)
        check("\t- [x] a|b", "\t- [x] a\n\t- [ ] |b", key)
        check("9. a|", "9. a\n10. |", key)
        check("a\n- |", "a\n|", key)
        check("- |a|", "- \n- |", key)
        check("a|", nil, key)
        check("# a|", "# a\n|", key)
        check("# |", "|", key)
        check("# |a", "\n# |a", key)
        check("**a|b**", "**a**\n**|b**", key)
        check("- **a|**", "- **a**\n- |", key)
    }

    func testBackspaceAndIndent() {
        check("- |a", "|a", NotesMarkdown.backspace)
        check("- [ ] |a", "|a", NotesMarkdown.backspace)
        check("# **|a**", "**|a**", NotesMarkdown.backspace)
        check("\t- |a", "- |a", NotesMarkdown.backspace)
        check("- a|", nil, NotesMarkdown.backspace)
        check("**a**\n**|b**", "**a|b**", NotesMarkdown.backspace)
        check("**a|**\n- **b**", "**a|b**", NotesMarkdown.joinNext)
        check("- |a", "\t- |a") { NotesMarkdown.indent($0, $1, by: 1) }
        check("- |a\nb\n- c|", "\t- |a\nb\n\t- c|") { NotesMarkdown.indent($0, $1, by: 1) }
        check("  - a|", "- a|") { NotesMarkdown.indent($0, $1, by: -1) }
        check("a|", nil) { NotesMarkdown.indent($0, $1, by: 1) }
    }

    /// `keys` typed one at a time as the field does: as they are where
    /// that will do. `^` toggles bold, `<` is Backspace.
    private func type(_ from: String, _ keys: String) -> String {
        var (text, selection) = parse(from)
        var style: NotesStyle?
        for key in keys {
            var edit: NotesTextEdit
            if key == "^" {
                var now = style ?? NotesMarkdown.style(text, at: selection.location)
                now.bold.toggle()
                style = now
                continue
            } else if key == "<" {
                let range = NotesMarkdown.character(text, at: selection.location, forward: false)!
                if let (seen, next) = NotesMarkdown.delete(text, range) {
                    edit = seen
                    style = next
                } else {
                    edit = NotesTextEdit(range: range, text: "", selection: NSRange(location: range.location, length: 0))
                }
            } else {
                let (seen, next) = NotesMarkdown.typed(text, selection, String(key), style)
                edit = seen ?? NotesTextEdit(
                    range: selection, text: String(key),
                    selection: NSRange(location: selection.location + String(key).utf16.count, length: 0))
                style = next
            }
            text = edit.applied(to: text as String) as NSString
            selection = edit.selection
        }
        return show(NotesTextEdit(range: NSRange(location: 0, length: 0), text: "", selection: selection), text)!
    }

    func testTypingInFormattedText() {
        XCTAssertEqual(type("**bold|**", "er"), "**bolder|**")
        XCTAssertEqual(type("**bold|**", " "), "**bold** |", "a mark never has a space inside it")
        XCTAssertEqual(type("**bold|**", " as"), "**bold as|**", "and the bold goes on after it")
        XCTAssertEqual(type("**bold|**", " ^as"), "**bold** as|")
        XCTAssertEqual(type("a |", "^b c^ d"), "a **b c** d|")
        XCTAssertEqual(type("**ab|cd**", "^x"), "**ab**x|**cd**")
        XCTAssertEqual(type("|", "**a** b"), "**a** b|", "marks typed by hand")
        XCTAssertEqual(type("_a_|", "b"), "*a*b|")
        XCTAssertEqual(type("[a](https://x.y)|", "b"), "[a](https://x.y)b|")
    }

    func testDeletingFormattedText() {
        XCTAssertEqual(type("**a|** b", "<"), "| b", "no empty marks are left")
        XCTAssertEqual(type("**ab** |c", "<"), "**ab|**c")
        XCTAssertEqual(type("**ab c|**", "<"), "**ab** |")
        XCTAssertEqual(type("**ab c|**", "<d"), "**ab d|**")
        XCTAssertEqual(type("**a**b|", "<<"), "|")
        let cut = { NotesMarkdown.delete($0, $1)?.edit }
        check("a |b **c|d** e", "a |**d** e", cut)
        check("**a|b**\n- c **d|e**", "**a|e**", cut)
        check("|# **a**\nb|", "|", cut)
        check("a |b| c", nil, cut)
    }

    /// Whatever is done, no mark is left that is not one: what is read
    /// back is what was meant.
    func testWhatIsWrittenReadsBack() {
        var seed: UInt64 = 42
        func random(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 33) % n
        }
        var wrong: [String] = []
        for _ in 0..<5000 {
            let cells = (0..<(1 + random(6))).flatMap { _ -> [NotesCell] in
                var style = NotesStyle.plain
                style.bold = random(3) == 0
                style.italic = random(4) == 0
                style.strike = random(6) == 0
                style.code = random(8) == 0
                style.link = random(8) == 0 ? "https://x.y" : nil
                return ["ab", "c d", " e", "f "][random(4)].utf16.map { NotesCell(unit: $0, style: style) }
            }
            let text = NotesMarkdown.write(cells).text as NSString
            let read = NotesMarkdown.cells(text, NotesMarkdown.line(text, at: 0)).cells
            if read.map(\.unit) != cells.map(\.unit) { wrong.append(text as String) }
        }
        XCTAssertEqual(wrong.count, 0, wrong.prefix(12).joined(separator: "   |   "))
    }

    func testTheCaretsPlace() {
        func place(_ marked: String) -> String {
            let (text, at) = parse(marked)
            return show(NotesTextEdit(range: NSRange(location: 0, length: 0), text: "", selection: NSRange(
                location: NotesMarkdown.caretPlace(text, at: at.location), length: 0)), text)!
        }
        XCTAssertEqual(place("a **b**| c"), "a **b|** c")
        XCTAssertEqual(place("a *|*b** c"), "a |**b** c")
        XCTAssertEqual(place("|**b**"), "**|b**")
        XCTAssertEqual(place("|- [ ] b"), "- [ ] |b")
        XCTAssertEqual(place("|# b"), "# |b")
        XCTAssertEqual(place("[a|](https://x.y) b"), "[a](https://x.y)| b")
        XCTAssertEqual(place("`a|`"), "`a`|")
    }

    func testLineTypes() {
        check("a|b", "- [ ] a|b") { NotesMarkdown.set(.check(false), $0, $1) }
        check("- [x] a|", "a|") { NotesMarkdown.set(.check(false), $0, $1) }
        check("|a\n\n- b|", "1. |a\n\n2. b|") { NotesMarkdown.set(.number(1), $0, $1) }
        check("- a|", "## a|") { NotesMarkdown.set(.heading(2), $0, $1) }
        check("# a|", "a|") { NotesMarkdown.set(.text, $0, $1) }
        check("|", "# |") { NotesMarkdown.set(.heading(1), $0, $1) }
    }

    func testTickAndShorthand() {
        XCTAssertEqual(NotesMarkdown.tick("- [ ] a", at: 6)?.applied(to: "- [ ] a"), "- [x] a")
        XCTAssertEqual(NotesMarkdown.tick("\t- [X] a", at: 0)?.applied(to: "\t- [X] a"), "\t- [ ] a")
        XCTAssertNil(NotesMarkdown.tick("- a", at: 0))
        check("[] |", "- [ ] |", NotesMarkdown.shorthand)
        check("[ ] |a", "- [ ] |a", NotesMarkdown.shorthand)
        check("- [] |", "- [ ] |", NotesMarkdown.shorthand)
        check("a [] |", nil, NotesMarkdown.shorthand)
    }

    func testStyles() {
        let bold = { NotesMarkdown.toggle(.bold, $0, $1) }
        check("a |b| c", "a **|b|** c", bold)
        check("a **|b|** c", "a |b| c", bold)
        check("**a|b|c**", "**a**|b|**c**", bold)
        check("**a|b**c|", "**a|bc|**", bold)
        check("|a \n- b|", "**|a** \n- **b|**", bold)
        check("***|a|***", "*|a|*", bold)
        check("**|a|**", "***|a|***") { NotesMarkdown.toggle(.italic, $0, $1) }
        XCTAssertTrue(NotesMarkdown.styled(.bold, "**a b**" as NSString, NSRange(location: 2, length: 3)))
    }

    func testLinksCopyAndPaste() {
        check("a |b|", "a [|b|](https://x.y)") { NotesMarkdown.link($0, $1, to: "https://x.y") }
        check("a [|b|](https://x.y)", "a |b|") { NotesMarkdown.link($0, $1, to: nil) }
        check("**a |b** c|", "**a** [**|b** c|](https://x.y)") { NotesMarkdown.link($0, $1, to: "https://x.y") }
        check("a |", "a [https://x.y](https://x.y)|") { NotesMarkdown.link($0, $1, to: "https://x.y") }
        check("|b|", "[|b|](https://x.y/%28a)") { NotesMarkdown.link($0, $1, to: "https://x.y/(a") }
        XCTAssertEqual(NotesMarkdown.address(" https://x.y/a \n"), "https://x.y/a")
        XCTAssertNil(NotesMarkdown.address("note: this"))
        XCTAssertNil(NotesMarkdown.address("javascript:alert(1)"))

        check("- |", "- a\n- b|") { NotesMarkdown.paste($0, $1, "- a\n- b") }
        check("**a|b**", "**a**x *y|***b**") { NotesMarkdown.paste($0, $1, "x *y*") }
        check("a|b", "a**x**\n- y|b") { NotesMarkdown.paste($0, $1, "__x__\n- y") }

        func copied(_ marked: String) -> String {
            let (text, range) = parse(marked)
            return NotesMarkdown.markdown(text, in: range)
        }
        XCTAssertEqual(copied("- |a\n- b|"), "- a\n- b")
        XCTAssertEqual(copied("- |a|"), "a")
        XCTAssertEqual(copied("**a|b**|"), "**b**")
        XCTAssertEqual(copied("**a|b**\n- c|d"), "**b**\n- c")
        XCTAssertEqual(copied("a|b\n|- c"), "b\n")
        XCTAssertEqual(copied("|# __a__\n|b"), "# __a__\n")
    }

    func testHTML() {
        XCTAssertEqual(
            NotesMarkdown.html("# A & B\n**a** [b](https://x.y)\n- c\n\t- d\n- [x] e\n1. f\n\ng"),
            "<h1>A &amp; B</h1><p><strong>a</strong> <a href=\"https://x.y\">b</a></p>"
                + "<ul><li>c<ul><li>d</li></ul></li><li>\u{2611} e</li></ul><ol><li>f</li></ol><p>g</p>")
        XCTAssertEqual(NotesMarkdown.html("[a](javascript:x)"), "<p>a</p>")
        XCTAssertEqual(NotesMarkdown.html("<b>"), "<p>&lt;b&gt;</p>")
    }
}
