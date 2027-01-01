import XCTest

@testable import MonoplanMacKit

final class RowAdvanceTests: XCTestCase {
    private let order = ["a", "b", "c", "d"]

    func testTheRowBelow() {
        XCTAssertEqual(RowAdvance.next(in: order, leaving: ["b"]), "c")
    }

    func testBelowTheLastOfSeveral() {
        XCTAssertEqual(RowAdvance.next(in: order, leaving: ["a", "c"]), "d")
    }

    func testTheRowAboveAtTheEnd() {
        XCTAssertEqual(RowAdvance.next(in: order, leaving: ["d"]), "c")
        XCTAssertEqual(RowAdvance.next(in: order, leaving: ["c", "d"]), "b")
    }

    func testNothingLeftOrNotThere() {
        XCTAssertNil(RowAdvance.next(in: order, leaving: Set(order)))
        XCTAssertNil(RowAdvance.next(in: order, leaving: ["x"]))
    }
}
