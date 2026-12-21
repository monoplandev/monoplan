import Foundation
import XCTest
@testable import MonoplanCore

/// `NotesRules` sends the core only the lines a call is about: what it
/// answers is what the core answers of the whole text. The rules
/// themselves are tested in `core/src/notes/tests.rs`.
final class NotesRulesTests: XCTestCase {
    private var seed: UInt64 = 42
    private func random(_ n: Int) -> Int {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Int(seed >> 33) % n
    }

    private static let bits = [
        "\n", "\n", "\n", "- ", "- [ ] ", "- [x] ", "1. ", "# ", "\t", " ", "a", "bc d", "**", "**", "*", "~~", "==", "`",
        "[a](https://x.y)", "**b**", "é", "e\u{301}", "😀", "\r", "\u{2028}", "/", "[] ",
        "\n![a](file:0123456789abcdef0123456789abcdef)\n",
    ]

    private func command() -> NotesCommand {
        let kinds: [NotesLineKind] = [.text, .heading(2), .bullet, .number(1), .check(false)]
        let styles: [NotesInline] = [.bold, .italic, .code, .link("https://z.w")]
        switch random(15) {
        case 0: return .typed(text: ["x", " ", "*", "é"][random(4)], style: nil)
        case 1:
            var style = notesStyleAt(text: "", at: 0)
            style.bold = true
            return .typed(text: "x", style: style)
        case 2: return .newline
        case 3: return .lineBreak
        case 4: return .backspace
        case 5: return .deleteForward
        case 6: return .remove
        case 7: return .indent
        case 8: return .outdent
        case 9: return .setKind(kind: kinds[random(kinds.count)])
        case 10: return .tick
        case 11: return random(2) == 0 ? .shorthand : .paste(text: ["- a\n- **b**", "https://x.y", "q"][random(3)])
        case 13:
            return .file(file: NotesFileRef(id: "0123456789abcdef0123456789abcdef", name: "b", image: false))
        case 12: return .toggle(style: styles[random(3)])
        default: return .link(url: random(2) == 0 ? nil : "https://z.w")
        }
    }

    private func whole(_ r: NSRange) -> NotesRange {
        NotesRange(start: UInt32(r.location), end: UInt32(NSMaxRange(r)))
    }

    private func range(_ r: NotesRange) -> NSRange {
        NSRange(location: Int(r.start), length: Int(r.end - r.start))
    }

    func testAFewLinesAnswerAsTheWholeTextDoes() {
        for _ in 0..<20_000 {
            let string = (0..<random(24)).map { _ in Self.bits[random(Self.bits.count)] }.joined()
            let text = string as NSString
            let a = random(text.length + 1), b = random(3) == 0 ? a + random(text.length - a + 1) : a
            let selection = NSRange(location: a, length: b - a), at = UInt32(a), forward = random(2) == 0
            let command = command()
            let context = "\(string.debugDescription) \(selection) \(command)"

            let edit = NotesRules.run(command, text, selection)
            let expected = notesRun(text: string, selection: whole(selection), command: command)
            XCTAssertEqual(edit?.range, expected.map { range($0.range) }, context)
            XCTAssertEqual(edit?.text, expected?.text, context)
            XCTAssertEqual(edit?.selection, expected.map { range($0.selection) }, context)
            XCTAssertEqual(edit?.asIs, expected?.asIs, context)
            XCTAssertEqual(edit?.next, expected?.next, context)

            XCTAssertEqual(NotesRules.caretPlace(text, at: a), Int(notesCaretPlace(text: string, at: at)), context)
            XCTAssertEqual(NotesRules.step(text, from: a, forward: forward),
                           Int(notesStep(text: string, at: at, forward: forward, extend: false)), context)
            XCTAssertEqual(NotesRules.stepEnd(text, from: a, forward: forward),
                           Int(notesStep(text: string, at: at, forward: forward, extend: true)), context)
            XCTAssertEqual(NotesRules.hasCharacter(text, at: a, forward: forward),
                           notesHasCharacter(text: string, at: at, forward: forward), context)
            XCTAssertEqual(NotesRules.style(text, at: a), notesStyleAt(text: string, at: at), context)
            XCTAssertEqual(NotesRules.styled(.bold, text, selection),
                           notesStyled(text: string, selection: whole(selection), style: .bold), context)
            XCTAssertEqual(NotesRules.markdown(text, in: selection),
                           notesMarkdown(text: string, range: whole(selection)), context)
            let link = NotesRules.link(text, around: a), linked = notesLinkAround(text: string, at: at)
            XCTAssertEqual(link?.label, linked.map { range($0.label) }, context)
            XCTAssertEqual(link?.url, linked?.url, context)
            XCTAssertEqual(NotesRules.slashOpens(text, at: a), notesSlashOpens(text: string, at: at), context)
            let caret = NSRange(location: random(text.length + 1), length: 0)
            XCTAssertEqual(NotesRules.slashFilter(text, at: a, caret),
                           notesSlashFilter(text: string, at: at, selection: whole(caret)), context)
        }
    }

    func testLinesEndAtALineFeedAlone() {
        let text = "- a\rb\r\n\u{2028}# c\n" as NSString
        let lines = NotesRules.lines(text, in: NSRange(location: 0, length: text.length))
        XCTAssertEqual(lines.map(\.range), [
            NSRange(location: 0, length: 6), NSRange(location: 7, length: 4), NSRange(location: 12, length: 0),
        ])
        XCTAssertEqual(lines.map(\.kind), [.bullet, .text, .text])
    }

    /// One accent as one character and as two: equal strings to Swift,
    /// and lines of their own to the cache.
    func testLinesThatSwiftCallsEqualAreReadApart() {
        let one = NotesRules.line("é **b**" as NSString, at: 0)
        let two = NotesRules.line("e\u{301} **b**" as NSString, at: 0)
        XCTAssertEqual(one.spans.first?.open.location, 2)
        XCTAssertEqual(two.spans.first?.open.location, 3)
    }
}
