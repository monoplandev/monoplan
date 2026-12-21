import XCTest
@testable import MonoplanMacKit

/// `ListTree` (`spec/nested-lists-plan.md`): the web's
/// `js/web/test/nestedLists.test.ts` cases for `listTree` and
/// `listDrop`.
final class ListTreeTests: XCTestCase {
    private func shape(_ rows: [ListTreeRow]) -> [String] {
        rows.map { "\($0.id) \($0.depth) \($0.childCount)" }
    }

    // MARK: rows

    func testChildrenFollowTheirParentWhereverTheirRowsSit() {
        // Archived lists are the caller's to leave out.
        let lists = [
            ListTreeEntry(id: "c1", parent: "p"),
            ListTreeEntry(id: "p"),
            ListTreeEntry(id: "t"),
            ListTreeEntry(id: "c2", parent: "p"),
        ]
        XCTAssertEqual(shape(ListTree.rows(lists)), ["p 0 2", "c1 1 0", "c2 1 0", "t 0 0"])
        XCTAssertEqual(ListTree.rows(lists)[1].parent, "p")
    }

    func testAFoldKeepsTheParentRowAndDropsTheChildren() {
        let lists = [ListTreeEntry(id: "p"), ListTreeEntry(id: "c", parent: "p")]
        XCTAssertEqual(shape(ListTree.rows(lists, folded: { $0 == "p" })), ["p 0 1"])
    }

    func testAParentNotShownAtTopLevelLeavesTheChildAtTopLevel() {
        let lists = [
            ListTreeEntry(id: "a", parent: "gone"),
            ListTreeEntry(id: "b", parent: "a"),
            // Its parent archived, so left out by the caller.
            ListTreeEntry(id: "c", parent: "p"),
        ]
        XCTAssertEqual(shape(ListTree.rows(lists)), ["a 0 0", "b 0 0", "c 0 0"])
    }

    // MARK: drop

    // P with children c1, c2; T; U.
    private let rows = [
        ListTreeRow(id: "P", depth: 0),
        ListTreeRow(id: "c1", depth: 1, parent: "P"),
        ListTreeRow(id: "c2", depth: 1, parent: "P"),
        ListTreeRow(id: "T", depth: 0),
        ListTreeRow(id: "U", depth: 0),
    ]
    private let childless: (String) -> Bool = { _ in false }

    private func place(_ id: String, _ parent: String?, _ before: String?) -> ListTree.Placement {
        ListTree.Placement(id: id, parent: parent, before: before)
    }

    func testADragAtDepthOneJoinsTheGroupAboveBeforeTheRowUnderTheGap() {
        XCTAssertEqual(
            ListTree.drop(rows: rows, keys: ["U"], before: "c2", depth: 1, hasChildren: childless),
            [place("U", "P", "c2")])
    }

    func testADragAtDepthOneBelowAGroupsLastChildGoesToTheGroupsEnd() {
        XCTAssertEqual(
            ListTree.drop(rows: rows, keys: ["U"], before: "T", depth: 1, hasChildren: childless),
            [place("U", "P", nil)])
    }

    func testADragAtDepthOneBelowAChildlessListMakesItTheParent() {
        XCTAssertEqual(
            ListTree.drop(rows: rows, keys: ["c1"], before: "U", depth: 1, hasChildren: childless),
            [place("c1", "T", nil)])
        // At the very end, under U.
        XCTAssertEqual(
            ListTree.drop(rows: rows, keys: ["c1"], before: nil, depth: 1, hasChildren: childless),
            [place("c1", "U", nil)])
    }

    func testADragAtDepthZeroGoesToTopLevelAboveTheRowUnderTheGap() {
        XCTAssertEqual(
            ListTree.drop(rows: rows, keys: ["c2"], before: "T", depth: 0, hasChildren: childless),
            [place("c2", nil, "T")])
        XCTAssertEqual(
            ListTree.drop(rows: rows, keys: ["c1"], before: nil, depth: 0, hasChildren: childless),
            [place("c1", nil, nil)])
    }

    func testAParentDraggedWithItsChildrenIsOneCallTheChildrenRide() {
        XCTAssertEqual(
            ListTree.drop(rows: rows, keys: ["P", "c1", "c2"], before: nil, depth: 0, hasChildren: { $0 == "P" }),
            [place("P", nil, nil)])
    }

    func testAMultiDragKeepsItsOrder() {
        XCTAssertEqual(
            ListTree.drop(rows: rows, keys: ["T", "U"], before: "c1", depth: 1, hasChildren: childless),
            [place("T", "P", "c1"), place("U", "P", "c1")])
    }

    func testAKeyboardMoveLandsInTheGroupOfTheRowUnderTheGap() {
        XCTAssertEqual(
            ListTree.drop(rows: rows, keys: ["U"], before: "c2", depth: nil, hasChildren: childless),
            [place("U", "P", "c2")])
        XCTAssertEqual(
            ListTree.drop(rows: rows, keys: ["c1"], before: "T", depth: nil, hasChildren: childless),
            [place("c1", nil, "T")])
    }

    func testAKeyboardMoveOfAListWithChildrenInsideAGroupLandsAfterIt() {
        let withQ = rows + [ListTreeRow(id: "Q", depth: 0)]
        XCTAssertEqual(
            ListTree.drop(rows: withQ, keys: ["Q"], before: "c2", depth: nil, hasChildren: { $0 == "Q" }),
            [place("Q", nil, "T")])
    }
}
