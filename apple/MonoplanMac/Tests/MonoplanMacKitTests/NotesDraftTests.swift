import XCTest
@testable import MonoplanMacKit

/// The notes editor's bookkeeping around `Engine.editNotes`: one write
/// at a time, each from the text the engine last had, and notes from
/// elsewhere taken only when nothing typed is unsent.
final class NotesDraftTests: XCTestCase {
    func testAWriteGoesFromTheBaseAndItsAnswerBecomesTheBase() {
        var draft = NotesDraft(notes: "milk")
        XCTAssertNil(draft.next("milk"))
        let write = draft.next("milk, eggs")
        XCTAssertEqual(write?.base, "milk")
        XCTAssertEqual(write?.text, "milk, eggs")
        XCTAssertNil(draft.wrote("milk, eggs", text: "milk, eggs"))
        XCTAssertEqual(draft.base, "milk, eggs")
        XCTAssertNil(draft.next("milk, eggs"))
    }

    func testOneWriteAtATimeAndTheRestGoesFromWhatWasSent() {
        var draft = NotesDraft(notes: "")
        XCTAssertNotNil(draft.next("a"))
        // Typed on while it is under way.
        XCTAssertNil(draft.next("ab"))
        XCTAssertNil(draft.wrote("a", text: "ab"))
        let write = draft.next("ab")
        XCTAssertEqual(write?.base, "a")
        XCTAssertEqual(write?.text, "ab")
    }

    func testAMergedAnswerIsShownOnlyWhenNothingWasTypedSince() {
        var draft = NotesDraft(notes: "milk")
        _ = draft.next("oat milk")
        XCTAssertEqual(draft.wrote("oat milk today", text: "oat milk"), "oat milk today")
        XCTAssertEqual(draft.base, "oat milk today")

        _ = draft.next("oat milk today!")
        // Typed on: the editor keeps its text, and the next write is
        // from what the engine had from it.
        XCTAssertNil(draft.wrote("an oat milk today!", text: "oat milk today!?"))
        XCTAssertEqual(draft.next("oat milk today!?")?.base, "oat milk today!")
    }

    func testAFailedWriteIsSentAgain() {
        var draft = NotesDraft(notes: "a")
        _ = draft.next("ab")
        XCTAssertNil(draft.wrote(nil, text: "ab"))
        let again = draft.next("ab")
        XCTAssertEqual(again?.base, "a")
        XCTAssertEqual(again?.text, "ab")
    }

    func testNotesFromElsewhereAreTakenOnlyOverNothingUnsent() {
        var draft = NotesDraft(notes: "a")
        XCTAssertEqual(draft.heard("a, theirs", text: "a"), "a, theirs")
        XCTAssertEqual(draft.base, "a, theirs")
        // Unsent typing: left alone, and the write merges later.
        XCTAssertNil(draft.heard("a, theirs, more", text: "a, theirs + mine"))
        // A write under way: its answer brings the news.
        _ = draft.next("a, theirs + mine")
        XCTAssertNil(draft.heard("a, theirs, more", text: "a, theirs + mine"))
        XCTAssertNil(draft.heard("a, theirs", text: "a, theirs"))
    }

    func testUnsentIsAgainstTheWriteUnderWay() {
        var draft = NotesDraft(notes: "a")
        XCTAssertNil(draft.unsent("a"))
        XCTAssertEqual(draft.unsent("ab")?.base, "a")
        _ = draft.next("ab")
        XCTAssertNil(draft.unsent("ab"))
        XCTAssertEqual(draft.unsent("abc")?.base, "ab")
    }

    func testASessionLastsUntilTheCaretLeaves() {
        var draft = NotesDraft(notes: "")
        let first = draft.next("a")?.session
        _ = draft.wrote("a", text: "a")
        XCTAssertEqual(draft.next("ab")?.session, first)
        _ = draft.wrote("ab", text: "ab")
        draft.endSession()
        XCTAssertNotEqual(draft.next("abc")?.session, first)
    }

    func testTheCaretMovesWithTextChangedBeforeIt() {
        XCTAssertEqual(NotesDraft.caret(2, from: "hello", to: "hello world"), 2)
        XCTAssertEqual(NotesDraft.caret(5, from: "hello", to: "oh hello"), 8)
        XCTAssertEqual(NotesDraft.caret(5, from: "hello", to: "hell"), 4)
        // Inside the stretch that changed: to its end.
        XCTAssertEqual(NotesDraft.caret(3, from: "abcdef", to: "aXYf"), 3)
        XCTAssertEqual(NotesDraft.caret(0, from: "", to: "new"), 0)
    }
}
