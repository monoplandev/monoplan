import XCTest
@testable import MonoplanDndCore

/// Depth from the gap (`DndDepth.swift`, `spec/nested-lists-plan.md`
/// "Drag"): the web's `js/web/test/dndDepth.test.ts` cases, then the
/// model under a policy (riders, the clamp from a press, rails' x
/// bounds, the move's depth, an order change mid-drag).
final class DndDepthTests: XCTestCase {
    // The sidebar's shape: P with children c1, c2; T childless; U childless.
    private static let depths = ["P": 0, "c1": 1, "c2": 1, "T": 0, "U": 0]
    private static let kids = ["P": ["c1", "c2"]]
    private let policy = DndDepthPolicy(
        indent: 24,
        maxDepth: 1,
        depthOf: { DndDepthTests.depths[$0] ?? 0 },
        childrenOf: { DndDepthTests.kids[$0] ?? [] }
    )
    // The collapsed order of a drag of some childless list X (not shown).
    private let order = ["P", "c1", "c2", "T", "U"]

    private func drop(_ index: Int, _ dx: CGFloat, _ startDepth: Int = 0, _ canNest: Bool = true) -> DndDepthDrop {
        dndResolveDepthDrop(order: order, index: index, startDepth: startDepth, dx: dx, canNest: canNest, policy: policy)
    }

    // MARK: resolveDepthDrop

    func testTheTopGapIsAlwaysTopLevel() {
        XCTAssertEqual(drop(0, 200), DndDepthDrop(index: 0, depth: 0, group: []))
    }

    func testBetweenAParentAndItsFirstChildTheDepthIsPinnedToOne() {
        XCTAssertEqual(drop(1, -200, 1), DndDepthDrop(index: 1, depth: 1, group: ["P", "c1", "c2"]))
        XCTAssertEqual(drop(1, 0), DndDepthDrop(index: 1, depth: 1, group: ["P", "c1", "c2"]))
    }

    func testBelowAGroupsLastChildLeftTakesItOutNeutralOrRightKeepsItIn() {
        // A child dragged from inside the group (start depth 1).
        XCTAssertEqual(drop(3, 0, 1).depth, 1)
        XCTAssertEqual(drop(3, 30, 1).depth, 1)
        XCTAssertEqual(drop(3, -24, 1), DndDepthDrop(index: 3, depth: 0, group: []))
        // A top-level list dragged there joins only when moved right.
        XCTAssertEqual(drop(3, 0, 0).depth, 0)
        XCTAssertEqual(drop(3, 13, 0), DndDepthDrop(index: 3, depth: 1, group: ["P", "c1", "c2"]))
    }

    func testBelowAChildlessTopLevelListRightMakesItThatListsFirstChild() {
        XCTAssertEqual(drop(4, 0).depth, 0)
        XCTAssertEqual(drop(4, 24), DndDepthDrop(index: 4, depth: 1, group: ["T"]))
        // Never deeper than maxDepth.
        XCTAssertEqual(drop(4, 500).depth, 1)
    }

    func testAtTheEndBelowAChildlessList() {
        XCTAssertEqual(drop(5, 24), DndDepthDrop(index: 5, depth: 1, group: ["U"]))
        XCTAssertEqual(drop(5, -24, 1).depth, 0)
    }

    func testADragThatCantNestSkipsTheGapsInsideAGroup() {
        // Inside P's group: moved down past it, at top level.
        XCTAssertEqual(drop(1, 0, 0, false), DndDepthDrop(index: 3, depth: 0, group: []))
        XCTAssertEqual(drop(2, 100, 0, false), DndDepthDrop(index: 3, depth: 0, group: []))
        // Elsewhere: top level whatever the sideways movement.
        XCTAssertEqual(drop(4, 100, 0, false), DndDepthDrop(index: 4, depth: 0, group: []))
    }

    func testAnIndexPastTheEndIsClampedToTheEnd() {
        XCTAssertEqual(drop(99, 0).index, 5)
    }

    func testHalfAnIndentRoundsAsTheWebsMathRound() {
        // Math.round(0.5) is 1, Math.round(-0.5) is -0.
        XCTAssertEqual(drop(4, 12).depth, 1)
        XCTAssertEqual(drop(3, -12, 1).depth, 1)
        XCTAssertEqual(drop(3, -13, 1).depth, 0)
    }

    // MARK: withRiders

    func testADraggedParentCarriesItsChildrenInOrderOnce() {
        XCTAssertEqual(dndWithRiders(order: order, selected: ["P"], policy: policy), ["P", "c1", "c2"])
        XCTAssertEqual(dndWithRiders(order: order, selected: ["c2", "P"], policy: policy), ["P", "c1", "c2"])
        XCTAssertEqual(dndWithRiders(order: order, selected: ["T", "c1"], policy: policy), ["c1", "T"])
    }

    func testAFoldedParentTheHostSaysHasChildrenCannotNest() {
        var folded = policy
        folded.childrenOf = { _ in [] }
        XCTAssertTrue(folded.canNest(["P"]))
        folded.hasChildren = { $0 == "P" }
        XCTAssertFalse(folded.canNest(["P"]))
        XCTAssertTrue(folded.canNest(["T"]))
    }

    // MARK: The model under a policy

    /// The full order with X at the end, 32 pt rows in a 200 × 320
    /// viewport, the policy above (X childless, at top level).
    private func model(_ rows: [String] = ["P", "c1", "c2", "T", "U", "X"]) -> DndListModel {
        let m = DndListModel(order: rows)
        m.viewport = DndViewport(scrollTop: 0, width: 200, height: 320)
        m.depthPolicy = policy
        return m
    }

    private func centre(_ i: Int, x: CGFloat = 100) -> CGPoint {
        CGPoint(x: x, y: CGFloat(i) * 32 + 16)
    }

    /// Press row `i` and drag 4 pt down to start, at the press's x.
    private func grab(_ m: DndListModel, row i: Int, x: CGFloat = 100) {
        m.pointerDown(key: m.order[i], at: centre(i, x: x))
        XCTAssertEqual(m.pointerDragged(to: CGPoint(x: x, y: centre(i).y + 4)), .began)
    }

    func testADraggedParentsChildrenRideAndAreNoGaps() {
        let m = model()
        grab(m, row: 0)
        XCTAssertEqual(m.drag?.keys, ["P", "c1", "c2"])
        XCTAssertEqual(m.drag?.collapsed, ["T", "U", "X"])
        XCTAssertEqual(m.drag?.canNest, false)
        // Over the gap below T, pushed right: it stays at top level.
        _ = m.pointerDragged(to: centre(1, x: 200))
        XCTAssertEqual(m.drag?.hoverIndex, 1)
        XCTAssertEqual(m.drag?.depth, 0)
        XCTAssertEqual(m.endDrag(), DndMove(keys: ["P", "c1", "c2"], before: "U", depth: 0))
        XCTAssertEqual(m.order, ["T", "P", "c1", "c2", "U", "X"])
    }

    func testDepthFollowsTheSidewaysDistanceFromThePressAndTheGroupIsFlagged() {
        let m = model()
        grab(m, row: 5, x: 60)
        // The probe is the lead row's centre: the pointer at a slot's
        // centre reads that slot. Below U (slot 5), 24 pt right of the
        // press: U's first child.
        _ = m.pointerDragged(to: centre(5, x: 84))
        XCTAssertEqual(m.drag?.depth, 1)
        XCTAssertEqual(m.drag?.group, ["U"])
        let state = m.renderState()
        XCTAssertEqual(state.placeholderDepth, 1)
        XCTAssertEqual(state.items.first { $0.key == "U" }?.dropGroupHead, true)
        XCTAssertEqual(state.items.first { $0.key == "c1" }?.depth, 1)
        XCTAssertEqual(state.items.filter(\.dropGroupHead).count, 1)
        // Back to the press's x: top level, nothing flagged.
        _ = m.pointerDragged(to: centre(5, x: 60))
        XCTAssertEqual(m.drag?.depth, 0)
        XCTAssertTrue(m.renderState().items.allSatisfy { !$0.dropGroup && !$0.dropGroupHead })
    }

    func testOnRailsOnlyLeavingAboveOrBelowLosesTheDrop() {
        let m = model()
        grab(m, row: 5)
        _ = m.pointerDragged(to: CGPoint(x: -400, y: centre(2).y))
        XCTAssertEqual(m.drag?.hoverIndex, 2)
        _ = m.pointerDragged(to: CGPoint(x: 900, y: centre(2).y))
        XCTAssertEqual(m.drag?.hoverIndex, 2)
        _ = m.pointerDragged(to: CGPoint(x: 100, y: -20))
        XCTAssertNil(m.drag?.hoverIndex)
        XCTAssertEqual(m.renderState().placeholderDepth, 0)
        _ = m.pointerDragged(to: CGPoint(x: 100, y: 400))
        XCTAssertNil(m.drag?.hoverIndex)
        XCTAssertNil(m.endDrag())
    }

    func testAChildDraggedOutWhereItSatStillReportsTheMove() {
        let m = model()
        // c2 from below c1, back to its own gap and left by an indent.
        grab(m, row: 2)
        _ = m.pointerDragged(to: centre(2, x: 76))
        XCTAssertEqual(m.drag?.hoverIndex, 2)
        XCTAssertEqual(m.drag?.depth, 0)
        XCTAssertEqual(m.endDrag(), DndMove(keys: ["c2"], before: "T", depth: 0))
        XCTAssertEqual(m.order, ["P", "c1", "c2", "T", "U", "X"])
    }

    func testRowsAddedMidDragRederiveTheSlot() {
        // P folded: its children are not shown, then it unfolds.
        var depths = ["P": 0, "T": 0, "X": 0]
        var kids: [String: [String]] = [:]
        let m = DndListModel(order: ["P", "T", "X"])
        m.viewport = DndViewport(scrollTop: 0, width: 200, height: 320)
        m.depthPolicy = DndDepthPolicy(
            indent: 24, maxDepth: 1,
            depthOf: { depths[$0] ?? 0 }, childrenOf: { kids[$0] ?? [] })
        grab(m, row: 2)
        _ = m.pointerDragged(to: centre(1))
        XCTAssertEqual(m.drag?.hoverIndex, 1)
        XCTAssertEqual(m.drag?.depth, 0)
        // The host unfolds P under the still pointer: slot 1 is now
        // between P and c1, pinned at depth 1.
        depths["c1"] = 1
        kids["P"] = ["c1"]
        m.setOrder(["P", "c1", "T", "X"])
        XCTAssertEqual(m.drag?.collapsed, ["P", "c1", "T"])
        XCTAssertEqual(m.drag?.hoverIndex, 1)
        XCTAssertEqual(m.drag?.depth, 1)
        XCTAssertEqual(m.drag?.group, ["P", "c1"])
    }

    func testWithNoPolicyTheMoveCarriesNoDepth() {
        let m = model()
        m.depthPolicy = nil
        grab(m, row: 5)
        _ = m.pointerDragged(to: centre(0))
        XCTAssertEqual(m.endDrag(), DndMove(keys: ["X"], before: "P"))
    }
}
