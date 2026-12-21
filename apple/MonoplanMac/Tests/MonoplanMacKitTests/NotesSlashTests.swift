import XCTest
@testable import MonoplanMacKit

final class NotesSlashTests: XCTestCase {
    func testTheSlashOpensAtALineStartOrAfterASpace() {
        XCTAssertTrue(NotesSlash.opens(at: 0, in: "/" as NSString))
        XCTAssertTrue(NotesSlash.opens(at: 3, in: "ab\n/" as NSString))
        XCTAssertTrue(NotesSlash.opens(at: 2, in: "a /" as NSString))
        XCTAssertFalse(NotesSlash.opens(at: 1, in: "a/" as NSString))
        XCTAssertFalse(NotesSlash.opens(at: 0, in: "x" as NSString))
    }

    func testTheFilterIsWhatFollowsTheSlashUpToTheCaret() {
        let text = "a /hea" as NSString
        XCTAssertEqual(NotesSlash.filter(at: 2, in: text, selection: NSRange(location: 6, length: 0)), "hea")
        XCTAssertEqual(NotesSlash.filter(at: 2, in: text, selection: NSRange(location: 3, length: 0)), "")
        // The caret before the slash, a selection, the slash gone.
        XCTAssertNil(NotesSlash.filter(at: 2, in: text, selection: NSRange(location: 2, length: 0)))
        XCTAssertNil(NotesSlash.filter(at: 2, in: text, selection: NSRange(location: 3, length: 2)))
        XCTAssertNil(NotesSlash.filter(at: 2, in: "a hea" as NSString, selection: NSRange(location: 5, length: 0)))
        // On another line.
        XCTAssertNil(NotesSlash.filter(at: 0, in: "/h\nx" as NSString, selection: NSRange(location: 4, length: 0)))
    }

    func testMatchesIgnoreCaseAndAccents() {
        let labels = ["Título 1", "Lista con viñetas", "Texto"]
        XCTAssertEqual(NotesSlash.matches(labels, filter: "titulo"), [0])
        XCTAssertEqual(NotesSlash.matches(labels, filter: "T"), [0, 1, 2])
        XCTAssertEqual(NotesSlash.matches(labels, filter: ""), [0, 1, 2])
    }

    func testASpaceWithNothingMatchingCloses() {
        let labels = ["Heading 1", "Bulleted list"]
        XCTAssertTrue(NotesSlash.closes(labels, filter: "foo "))
        XCTAssertFalse(NotesSlash.closes(labels, filter: "bulleted "))
        XCTAssertFalse(NotesSlash.closes(labels, filter: "foo"))
    }
}
