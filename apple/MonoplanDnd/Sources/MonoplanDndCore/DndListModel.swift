import CoreGraphics
import Foundation

public struct DndConfig {
    /// Every row's height. Rows are statically sized.
    public var itemHeight: CGFloat = 32
    /// Rows rendered beyond the viewport, each side.
    public var overscan = 2
    public var multi = true
    /// False: rows still drag (for drops elsewhere), but the list never
    /// reorders itself: no nudge, no placeholder, no ⌘↑ / ⌘↓.
    public var reorder = true
    /// False: rows never drag at all (a list with nothing to reorder
    /// and nowhere to drop).
    public var drag = true
    /// Remaining rows open a one-row gap at the hover slot during a drag.
    public var nudge = true
    /// False: plain arrows are not answered (a list with no visible
    /// selection, like the sidebar).
    public var arrowNavigate = true
    /// A click in the list that hits no row clears the selection.
    public var clearOnBlankClick = false
    public var roundedSelect = true
    /// The list is at least as tall as its viewport.
    public var fillHeight = true
    public var autoscrollBuffer: CGFloat = 32
    public var confineAutoscroll = false
    public var dragStackCount = 3
    /// Pointer travel before a press becomes a drag.
    public var dragSlop: CGFloat = 3
    /// Shaved off the bottom of the placeholder, for gapped rows.
    public var placeholderGap: CGFloat = 0
    /// Height of the slot directly after the last row (the web's
    /// `trailer`), 0 for none. The slot is not a row: no key, no part in
    /// selection, drag or the arrows. The scroll extent covers it.
    public var trailerHeight: CGFloat = 0
    /// The row the trailer slot sits directly above, pushing it and the
    /// rows after it down; nil, or a key not in the order (or one being
    /// dragged), puts it after the last row. A board's draft card below
    /// the selected card.
    public var trailerAbove: String?
    /// Empty space under the last row (under the trailer, with one), so
    /// the end of the list scrolls clear of the viewport's edge. Part
    /// of the scroll extent; nothing is drawn in it.
    public var bottomPadding: CGFloat = 0
    /// What picks the drop slot during a drag (a trial, 2026-12-02; the
    /// web's `HOVER_PROBE`).
    public var hoverProbe: DndHoverProbe = .center

    public init() {}
}

public enum DndHoverProbe {
    /// The centre of the lead dragged row: a row gives way when that
    /// centre crosses its edge.
    case center
    /// The pointer itself.
    case pointer
}

/// The list's one mutation intent: `keys` (in list order) become a
/// contiguous block directly above `before`, or at the end when nil.
/// Shaped as `Engine.reorder_items(ids, before)`. Under a depth policy
/// a drag's move also carries the clamped `depth` it was dropped at
/// (nil for a keyboard move, and with no policy).
public struct DndMove: Equatable {
    public var keys: [String]
    public var before: String?
    public var depth: Int?

    public init(keys: [String], before: String?, depth: Int? = nil) {
        self.keys = keys
        self.before = before
        self.depth = depth
    }

    public func applied(to order: [String]) -> [String] {
        let moving = Set(keys)
        var rest = order.filter { !moving.contains($0) }
        let present = order.filter { moving.contains($0) }
        let at = before.flatMap { rest.firstIndex(of: $0) } ?? rest.count
        rest.insert(contentsOf: present, at: at)
        return rest
    }
}

public struct DndRenderItem: Equatable {
    public var key: String
    /// Index in the current order: collapsed during a drag, full otherwise.
    public var index: Int
    /// Top in list coordinates, nudge applied.
    public var top: CGFloat
    public var height: CGFloat
    public var selected: Bool
    /// First / last row of a contiguous selected run (rounded corners).
    public var selFirst: Bool
    public var selLast: Bool
    /// The row's own depth under a depth policy, 0 without one.
    public var depth: Int = 0
    /// During a drag under a depth policy: the row belongs to the group
    /// the drop would join (its head and the rows under it).
    public var dropGroup = false
    /// The row heading that group, for the host to mark (the sidebar
    /// outlines it).
    public var dropGroupHead = false
}

public struct DndRenderState: Equatable {
    public var isDragging: Bool
    /// Height of the scrolled content (the fill-height floor applied).
    public var listHeight: CGFloat
    /// Height of the rows alone, the nudge slot included while dragging.
    public var contentHeight: CGFloat
    public var items: [DndRenderItem]
    /// Placeholder top in viewport coordinates, nil when hidden.
    public var placeholderY: CGFloat?
    /// The slot the placeholder marks (`placeholderY` is its top), nil
    /// when hidden. The view crossfades when it changes.
    public var placeholderSlot: Int?
    /// The drop's clamped depth under a depth policy (the placeholder
    /// is indented by it), 0 otherwise.
    public var placeholderDepth: Int = 0
    /// The trailer slot's top in list coordinates (the rows' end, so it
    /// rides the nudge slot during a drag), nil when there is none.
    public var trailerTop: CGFloat?
}

public enum DndDragPhase: Equatable {
    case began
    case moved
}

/// The list's behaviour with no view attached: the port of the web's
/// `DndController` (`core/dnd-controller.ts`) as a state machine. The
/// view feeds it pointer and key input in viewport coordinates and the
/// viewport's geometry, then draws `renderState()`.
///
/// Not ported: expansion, the native drag type, touch.
public final class DndListModel {
    public var config: DndConfig
    /// Depth from the gap (`DndDepth.swift`, the web's "Depth policy"):
    /// rows carry a depth, a drag carries a row's children with it,
    /// sideways movement picks the drop's depth where the gap allows,
    /// and only leaving the list above or below loses the drop. Nil: a
    /// flat list, nothing of it applies.
    public var depthPolicy: DndDepthPolicy?
    public let selection: DndSelection
    public private(set) var order: [String]
    /// Kept current by the view before any call that reads geometry.
    public var viewport = DndViewport()

    public struct Drag: Equatable {
        /// Dragged keys in list order.
        public var keys: [String]
        /// The row the pointer went down on.
        public var grabKey: String
        /// The order with the dragged keys removed. Hover, nudge and
        /// windowing all work in this collapsed space.
        public var collapsed: [String]
        /// Slot in `collapsed` (0...count), nil off the viewport.
        public var hoverIndex: Int?
        public var pointer: CGPoint
        /// From the pointer's y to the y the hover slot is read at: the
        /// centre of the lead dragged row under `.center`, 0 under
        /// `.pointer`. Fixed at drag start.
        public var probeDy: CGFloat = 0
        /// Under a depth policy: the press's x (sideways movement is
        /// measured from it), the grabbed row's own depth, and whether
        /// the drag may nest (no dragged row has children).
        public var originX: CGFloat = 0
        public var startDepth = 0
        public var canNest = true
        /// The drop's clamped depth and the group it would join, its
        /// head first (`dndResolveDepthDrop`); 0 and empty off the list.
        public var depth = 0
        public var group: [String] = []
        /// Begun by `beginDrag`: the rows are the host's pick, not the
        /// selection, which a drop leaves as it was.
        public var detached = false
    }

    public private(set) var drag: Drag?

    /// A drag from another list over this one (a board's lanes): where
    /// its pointer is, in this list's viewport, and the slot its rows
    /// would land in (0...count). The rows from the slot down step
    /// aside and the placeholder shows there, as for a drag of the
    /// list's own. The web's `setForeignHover`.
    public struct ForeignHover: Equatable {
        public var pointer: CGPoint
        /// As `Drag.probeDy`, the dragging list's.
        public var probeDy: CGFloat
        public var index: Int
    }

    public private(set) var foreignHover: ForeignHover?

    private struct Press {
        var key: String?
        var point: CGPoint
        /// A plain press on a row: may become a drag.
        var armed: Bool
    }

    private var press: Press?

    public init(config: DndConfig = DndConfig(), order: [String] = []) {
        self.config = config
        self.order = order
        self.selection = DndSelection(order: order)
    }

    public var isDragging: Bool { drag != nil }

    private var virtualization: DndVirtualization {
        DndVirtualization(itemHeight: config.itemHeight, overscan: config.overscan)
    }

    // MARK: Order

    /// Take the host's order. During a drag the collapsed order is
    /// rebuilt; the drag is cancelled when none of its rows remain.
    public func setOrder(_ next: [String]) {
        guard next != order else { return }
        order = next
        selection.updateOrder(next)
        guard var d = drag else { return }
        let present = Set(next)
        d.keys = d.keys.filter { present.contains($0) }
        guard !d.keys.isEmpty else {
            cancelDrag()
            return
        }
        let dragged = Set(d.keys)
        d.collapsed = next.filter { !dragged.contains($0) }
        drag = d
        updateHover()
    }

    // MARK: Render

    public func renderState() -> DndRenderState {
        let h = config.itemHeight
        let virt = virtualization

        if let d = drag {
            let count = d.collapsed.count
            let nudging = config.reorder && config.nudge
            let hover = config.reorder ? d.hoverIndex : nil
            let contentHeight = virt.totalHeight(count: count + (nudging && hover != nil ? 1 : 0))
            let gap = trailerGap(in: d.collapsed)
            let range = rowRange(count: count, gap: gap)
            let items = range.map { i -> DndRenderItem in
                var top = virt.top(of: i)
                if let gap, i >= gap.index { top += gap.height }
                if nudging, let hover, i >= hover { top += h }
                let key = d.collapsed[i]
                return DndRenderItem(
                    key: key, index: i, top: top, height: h,
                    selected: false, selFirst: false, selLast: false,
                    depth: depthPolicy?.depthOf(key) ?? 0,
                    dropGroup: d.group.contains(key),
                    dropGroupHead: d.group.first == key
                )
            }
            return DndRenderState(
                isDragging: true,
                listHeight: listHeight(contentHeight),
                contentHeight: contentHeight,
                items: items,
                placeholderY: hover.map { slotTop($0, gap: gap) - viewport.scrollTop },
                placeholderSlot: hover,
                placeholderDepth: hover == nil ? 0 : d.depth,
                trailerTop: trailerTop(contentHeight, gap: gap, opened: nudging ? hover : nil)
            )
        }

        // Another list's drag over this one opens a slot, over the
        // whole order: nothing of this list's is being dragged.
        let foreign = config.nudge ? foreignHover?.index : nil
        let selected = selection.selectedKeySet
        let contentHeight = virt.totalHeight(count: order.count + (foreign != nil ? 1 : 0))
        let gap = trailerGap(in: order)
        let range = rowRange(count: order.count, gap: gap)
        let items = range.map { i -> DndRenderItem in
            let key = order[i]
            let isSelected = selected.contains(key)
            var selFirst = false
            var selLast = false
            if isSelected, config.roundedSelect {
                selFirst = i == 0 || !selected.contains(order[i - 1])
                selLast = i == order.count - 1 || !selected.contains(order[i + 1])
            }
            var top = virt.top(of: i)
            if let gap, i >= gap.index { top += gap.height }
            if let foreign, i >= foreign { top += h }
            return DndRenderItem(
                key: key, index: i, top: top, height: h,
                selected: isSelected, selFirst: selFirst, selLast: selLast,
                depth: depthPolicy?.depthOf(key) ?? 0
            )
        }
        return DndRenderState(
            isDragging: false,
            listHeight: listHeight(contentHeight),
            contentHeight: contentHeight,
            items: items,
            placeholderY: foreignHover.map { slotTop($0.index, gap: gap) - viewport.scrollTop },
            placeholderSlot: foreignHover?.index,
            trailerTop: trailerTop(contentHeight, gap: gap, opened: foreign)
        )
    }

    private func listHeight(_ contentHeight: CGFloat) -> CGFloat {
        let extent = contentHeight + config.trailerHeight + config.bottomPadding
        return config.fillHeight ? max(extent, viewport.height - viewport.topInset) : extent
    }

    /// Where the trailer slot sits, with the rows: after the last row
    /// (`contentHeight`), or at the top of `gap`'s row, below the slot a
    /// drag opened (`opened`) at or above it.
    private func trailerTop(_ contentHeight: CGFloat, gap: (index: Int, height: CGFloat)?, opened: Int?) -> CGFloat? {
        guard config.trailerHeight > 0 else { return nil }
        guard let gap else { return contentHeight }
        let nudge = opened.map { $0 <= gap.index ? config.itemHeight : 0 } ?? 0
        return virtualization.top(of: gap.index) + nudge
    }

    /// The trailer as a gap among the rows of `seq` (the order, or a
    /// drag's collapsed one): rows at `index` and after sit `height`
    /// lower. Nil when it is after the last row, where it moves none.
    private func trailerGap(in seq: [String]) -> (index: Int, height: CGFloat)? {
        guard config.trailerHeight > 0, let above = config.trailerAbove,
              let index = seq.firstIndex(of: above) else { return nil }
        return (index, config.trailerHeight)
    }

    private var currentGap: (index: Int, height: CGFloat)? {
        trailerGap(in: drag?.collapsed ?? order)
    }

    /// The rows to mount: with a gap, those in view on either side of it.
    private func rowRange(count: Int, gap: (index: Int, height: CGFloat)?) -> Range<Int> {
        let g = gap?.height ?? 0
        return virtualization.range(
            scrollTop: viewport.scrollTop - g, viewportHeight: viewport.height + g, count: count)
    }

    /// Top of row `index` in list coordinates at rest: the gap's row
    /// and those after it are under the trailer.
    private func rowTop(_ index: Int, gap: (index: Int, height: CGFloat)?) -> CGFloat {
        let top = virtualization.top(of: index)
        guard let gap, index >= gap.index else { return top }
        return top + gap.height
    }

    /// Top of drop slot `index` in list coordinates: a slot at the gap's
    /// row opens above the trailer, which it pushes down.
    private func slotTop(_ index: Int, gap: (index: Int, height: CGFloat)?) -> CGFloat {
        let top = virtualization.top(of: index)
        guard let gap, index > gap.index else { return top }
        return top + gap.height
    }

    /// Top of drop slot `index` as laid out now: the placeholder's, for
    /// the view.
    public func slotTop(_ index: Int) -> CGFloat {
        slotTop(index, gap: currentGap)
    }

    /// A list y as if the trailer's gap were not there: in the gap, the
    /// top of the row under it; nil there with `blank`.
    private func rowY(_ y: CGFloat, blank: Bool = false) -> CGFloat? {
        guard let gap = currentGap else { return y }
        let top = virtualization.top(of: gap.index)
        if y < top { return y }
        if y < top + gap.height { return blank ? nil : top }
        return y - gap.height
    }

    /// The furthest the list scrolls in its current layout.
    public var maxScrollTop: CGFloat {
        let count = drag.map { $0.collapsed.count + (config.reorder && config.nudge && $0.hoverIndex != nil ? 1 : 0) }
            ?? order.count + (config.nudge && foreignHover != nil ? 1 : 0)
        return max(minScrollTop, virtualization.totalHeight(count: count) + config.trailerHeight + config.bottomPadding
                - viewport.height)
    }

    /// The rest position: the first row just below the top inset.
    public var minScrollTop: CGFloat { -viewport.topInset }

    /// The row under a viewport point in the idle layout, nil for blank
    /// space. The view uses its own mounted rows; this is for callers
    /// with no view.
    public func key(at point: CGPoint) -> String? {
        guard drag == nil, viewport.contains(point),
              let y = rowY(point.y + viewport.scrollTop, blank: true) else { return nil }
        let i = Int((y / config.itemHeight).rounded(.down))
        return order.indices.contains(i) ? order[i] : nil
    }

    // MARK: Pointer

    /// Button down. A plain press on an unselected row selects it alone
    /// straight away and arms a drag; a press on a selected row leaves
    /// the selection for the drag to carry. Shift / ⌘ presses wait for
    /// the release (`pointerUp`), so they never start a drag.
    public func pointerDown(key: String?, at point: CGPoint, modifiers: DndModifiers = []) {
        let modified = !modifiers.isDisjoint(with: [.shift, .command])
        let armed = key != nil && !modified && drag == nil
        if armed, let key, !selection.isSelected(key) {
            selection.selectOnly(key)
        }
        press = Press(key: key, point: point, armed: armed)
    }

    /// Pointer moved with the button down. Returns `.began` on the move
    /// that crosses the slop and starts the drag, `.moved` for every
    /// later one, nil while still a click.
    public func pointerDragged(to point: CGPoint) -> DndDragPhase? {
        if drag != nil {
            drag?.pointer = point
            updateHover()
            return .moved
        }
        guard config.drag, let press, press.armed, let grabKey = press.key else { return nil }
        let dx = point.x - press.point.x
        let dy = point.y - press.point.y
        guard (dx * dx + dy * dy).squareRoot() >= config.dragSlop else { return nil }

        let selected = selection.selectedKeys
        guard !selected.isEmpty else { return nil }
        start(selected, grabKey: grabKey, from: press.point, at: point)
        return .began
    }

    /// Start a drag of `keys` with no press before it and no slop: for
    /// a host that decides for itself when a touch has become a drag
    /// (the touch list's hold, `MonoplanDndTouch`). The selection is
    /// not read and not changed: `keys` are what is dragged, in any
    /// order, those not in the list dropped. `origin` is where the
    /// touch went down, `point` where it is now. False, and no drag,
    /// when dragging is off, one is in flight, or no key is the list's.
    @discardableResult
    public func beginDrag(keys: [String], grabKey: String, from origin: CGPoint, at point: CGPoint) -> Bool {
        guard config.drag, drag == nil else { return false }
        let wanted = Set(keys)
        let present = order.filter { wanted.contains($0) }
        guard present.contains(grabKey) else { return false }
        press = nil
        // The row is held where the touch went down, however far the
        // touch has come since: the probe is fixed against `origin`.
        start(present, grabKey: grabKey, from: origin, at: origin)
        drag?.detached = true
        drag?.pointer = point
        updateHover()
        return true
    }

    private func start(_ selected: [String], grabKey: String, from origin: CGPoint, at point: CGPoint) {
        // Under a depth policy a row's children ride along with it.
        let keys = depthPolicy.map { dndWithRiders(order: order, selected: selected, policy: $0) } ?? selected
        let dragged = Set(keys)
        drag = Drag(
            keys: keys,
            grabKey: grabKey,
            collapsed: order.filter { !dragged.contains($0) },
            hoverIndex: nil,
            pointer: point,
            probeDy: probeOffset(grabKey: grabKey, pointer: point)
        )
        if let policy = depthPolicy {
            drag?.originX = origin.x
            drag?.startDepth = policy.depthOf(grabKey)
            drag?.canNest = policy.canNest(selected)
            drag?.depth = policy.depthOf(grabKey)
        }
        updateHover()
    }

    /// Button up with no drag in flight: the click. Blank space clears
    /// (when configured), shift extends, ⌘ toggles, plain selects only.
    public func click(modifiers: DndModifiers = []) {
        guard let press, drag == nil else { return }
        self.press = nil
        guard let key = press.key else {
            if config.clearOnBlankClick { selection.clear() }
            return
        }
        if config.multi, modifiers.contains(.shift) {
            selection.extendActive(key)
        } else if config.multi, modifiers.contains(.command) {
            selection.toggle(key)
        } else {
            selection.selectOnly(key)
        }
    }

    /// Button up on a drag. Unless a foreign target `consumed` it, the
    /// rows land at the hover slot: the order is updated here
    /// (optimistically, the host confirms with `setOrder`) and the move
    /// returned. Nil when nothing moved.
    public func endDrag(consumed: Bool = false) -> DndMove? {
        guard let d = drag else { return nil }
        drag = nil
        press = nil
        guard !consumed, config.reorder, let hover = d.hoverIndex else { return nil }
        let move = DndMove(
            keys: d.keys, before: hover < d.collapsed.count ? d.collapsed[hover] : nil,
            depth: depthPolicy == nil ? nil : d.depth)
        // Under a depth policy a drop in place may still change the
        // depth (a child dragged out to top level where it sat): the
        // move is always the host's to map, as on the web.
        if move.depth != nil, move.applied(to: order) == order { return move }
        return commit(move, keepSelection: d.detached)
    }

    /// Abort the drag with no reorder. False when none was in flight.
    @discardableResult
    public func cancelDrag() -> Bool {
        guard drag != nil else { return false }
        drag = nil
        press = nil
        return true
    }

    /// The viewport scrolled under a still pointer (autoscroll, wheel):
    /// the hover slot depends on `scrollTop` as much as on the pointer.
    public func scrolled() {
        updateHover()
        if let f = foreignHover { foreignHover = foreignSlot(pointer: f.pointer, probeDy: f.probeDy) }
    }

    // MARK: Another list's drag

    /// Another list's drag is at `pointer` (this list's viewport): its
    /// rows would land in the slot returned, which the next render
    /// shows. Nil, and nothing shown, off the viewport or while this
    /// list is dragging its own.
    @discardableResult
    public func setForeignHover(pointer: CGPoint, probeDy: CGFloat = 0) -> Int? {
        foreignHover = drag == nil && viewport.contains(pointer)
            ? foreignSlot(pointer: pointer, probeDy: probeDy) : nil
        return foreignHover?.index
    }

    public func clearForeignHover() {
        foreignHover = nil
    }

    private func foreignSlot(pointer: CGPoint, probeDy: CGFloat) -> ForeignHover {
        let y = rowY(pointer.y + probeDy + viewport.scrollTop) ?? 0
        let slot = Int((y / config.itemHeight).rounded(.down))
        return ForeignHover(pointer: pointer, probeDy: probeDy, index: min(max(slot, 0), order.count))
    }

    /// The grabbed row has not moved yet when the drag starts, so its
    /// centre sits where the order puts it; the overlay holds the row at
    /// that offset from the pointer for the rest of the drag.
    private func probeOffset(grabKey: String, pointer: CGPoint) -> CGFloat {
        guard config.hoverProbe == .center, let index = order.firstIndex(of: grabKey) else { return 0 }
        let top = rowTop(index, gap: trailerGap(in: order)) - viewport.scrollTop
        return top + (config.itemHeight - config.placeholderGap) / 2 - pointer.y
    }

    private func updateHover() {
        guard var d = drag else { return }
        // The pointer decides whether the drag is over the list at all,
        // the probe decides which slot. On rails (a depth policy) the
        // stack never leaves the list sideways, so neither does the
        // drop: only leaving above or below clears it.
        let over = depthPolicy == nil
            ? viewport.contains(d.pointer)
            : d.pointer.y >= 0 && d.pointer.y <= viewport.height
        if over {
            let y = rowY(d.pointer.y + d.probeDy + viewport.scrollTop) ?? 0
            let slot = Int((y / config.itemHeight).rounded(.down))
            d.hoverIndex = min(max(slot, 0), d.collapsed.count)
            if let policy = depthPolicy, let index = d.hoverIndex {
                // Clamp the drop to what its gap allows: may move the
                // gap down past a group the drag can't join.
                let drop = dndResolveDepthDrop(
                    order: d.collapsed, index: index, startDepth: d.startDepth,
                    dx: d.pointer.x - d.originX, canNest: d.canNest, policy: policy)
                d.hoverIndex = drop.index
                d.depth = drop.depth
                d.group = drop.group
            }
        } else {
            d.hoverIndex = nil
            d.depth = 0
            d.group = []
        }
        drag = d
    }

    private func commit(_ move: DndMove, keepSelection: Bool = false) -> DndMove? {
        let next = move.applied(to: order)
        guard next != order else { return nil }
        let kept = selection.selectedKeys
        order = next
        selection.updateOrder(next)
        // The moved rows are one run now; re-merge the blocks over it.
        // A drag begun by `beginDrag` may carry rows that are not the
        // selection, which is then kept as it was.
        selection.setSelectedKeys(keepSelection ? kept : move.keys)
        return move
    }

    // MARK: Keyboard

    public struct KeyResult: Equatable {
        /// The row to scroll into view: the leading edge of the change.
        public var scrollTo: String?
        /// A reorder the host must persist (⌘↑ / ⌘↓).
        public var move: DndMove?
    }

    /// True when a plain ↓ has nowhere to go: the selection's bottom is
    /// the last row, or the list is empty. The host may take the key on
    /// to whatever follows the rows.
    public var navigateDownIsPastEnd: Bool {
        order.isEmpty || selection.bottom == order.last
    }

    /// Apply a key action. Nil when the list does not answer it (so the
    /// view passes the event on).
    public func handleKey(_ action: DndKeyAction) -> KeyResult? {
        var result = KeyResult()
        let sel = selection
        func edge(_ dir: DndDirection) -> String? { dir == .down ? order.first : order.last }
        func only(_ key: String?) {
            guard let key else { return }
            sel.selectOnly(key)
            result.scrollTo = key
        }
        func extend(_ key: String?) {
            guard let key else { return }
            if config.multi { sel.extendActive(key) } else { sel.selectOnly(key) }
            result.scrollTo = key
        }

        switch action {
        case .selectOnlyFirst:
            only(order.first)
        case .selectOnlyLast:
            only(order.last)
        case .navigate(let dir):
            guard config.arrowNavigate else { return nil }
            if !sel.hasSelection {
                only(edge(dir))
            } else if dir == .down, let bottom = sel.bottom {
                only(sel.next(bottom))
            } else if let top = sel.top {
                only(sel.prev(top))
            }
        case .extend(let dir):
            if let active = sel.activeBlock {
                extend(dir == .down ? sel.next(active.to) : sel.prev(active.to))
            } else {
                only(edge(dir))
            }
        case .extendToFirst:
            extend(order.first)
        case .extendToLast:
            extend(order.last)
        case .selectAll:
            if config.multi { sel.selectAll() }
        case .clear:
            sel.clear()
        case .moveSelection(let dir):
            guard config.reorder else { return result }
            result.move = moveSelection(dir)
            if result.move != nil {
                result.scrollTo = dir == .up ? sel.top : sel.bottom
            }
        }
        return result
    }

    /// ⌘↑ / ⌘↓: the selection moves one row past its neighbour, as one
    /// block. Nil at the list's edge.
    private func moveSelection(_ dir: DndDirection) -> DndMove? {
        let keys = selection.selectedKeys
        guard !keys.isEmpty, drag == nil else { return nil }
        let moving = Set(keys)
        let rest = order.filter { !moving.contains($0) }
        let before: String?
        switch dir {
        case .up:
            guard let top = selection.top, let idx = order.firstIndex(of: top), idx > 0 else { return nil }
            let above = order[idx - 1]
            guard !moving.contains(above) else { return nil }
            before = above
        case .down:
            guard let bottom = selection.bottom, let idx = order.firstIndex(of: bottom),
                  idx < order.count - 1 else { return nil }
            let below = order[idx + 1]
            guard !moving.contains(below), let at = rest.firstIndex(of: below) else { return nil }
            before = at + 1 < rest.count ? rest[at + 1] : nil
        }
        return commit(DndMove(keys: keys, before: before))
    }

    /// Where to scroll so `key` is in view, nil when it already is. The
    /// last row scrolls to the end of the content.
    public func scrollOffset(toReveal key: String) -> CGFloat? {
        guard let idx = order.firstIndex(of: key) else { return nil }
        let top = rowTop(idx, gap: trailerGap(in: order))
        let bottom = top + config.itemHeight
        if top < viewport.scrollTop + viewport.topInset {
            return top - viewport.topInset
        }
        guard bottom > viewport.scrollTop + viewport.height else { return nil }
        return idx == order.count - 1 ? maxScrollTop : bottom - viewport.height
    }

    /// Where to scroll so the trailer slot is in view, nil when it
    /// already is (or there is none).
    public func scrollOffsetToRevealTrailer() -> CGFloat? {
        guard config.trailerHeight > 0, drag == nil else { return nil }
        let top = trailerGap(in: order).map { virtualization.top(of: $0.index) }
            ?? virtualization.totalHeight(count: order.count)
        if top + config.trailerHeight > viewport.scrollTop + viewport.height {
            return maxScrollTop
        }
        return top < viewport.scrollTop + viewport.topInset ? top - viewport.topInset : nil
    }
}
