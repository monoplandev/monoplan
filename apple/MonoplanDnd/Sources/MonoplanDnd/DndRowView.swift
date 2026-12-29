#if canImport(AppKit)
import AppKit
import MonoplanDndCore

/// What a row's content is told to draw.
public struct DndRowState: Equatable {
    public var selected: Bool
    /// First / last row of a contiguous selected run.
    public var selFirst: Bool
    public var selLast: Bool
    /// The list has the keyboard: selection is live, not dormant.
    public var emphasized: Bool
    /// The row's depth under the list's depth policy (0 without one):
    /// the content indents itself by it.
    public var depth: Int = 0
    /// During a drag under a depth policy, the row is in the group the
    /// drop would join (`dropGroup`), or heads it (`dropGroupHead`):
    /// the host marks what it wants (the sidebar outlines the head,
    /// `DndListView.outlinesDropGroupHead`).
    public var dropGroup = false
    public var dropGroupHead = false

    public init(
        selected: Bool, selFirst: Bool, selLast: Bool, emphasized: Bool,
        depth: Int = 0, dropGroup: Bool = false, dropGroupHead: Bool = false
    ) {
        self.selected = selected
        self.selFirst = selFirst
        self.selLast = selLast
        self.emphasized = emphasized
        self.depth = depth
        self.dropGroup = dropGroup
        self.dropGroupHead = dropGroupHead
    }
}

/// A view inside a row that takes its own clicks (so a press on it
/// neither selects nor drags the row). Buttons, editable text fields
/// and text views count without it.
public protocol DndInteractiveView: NSView {}

/// The web's `role="option"` container: one fixed-height slot. It owns
/// the slot's frame, its move animation and the selection chrome; the
/// host's content view fills it.
final class DndRowView: NSView {
    var key = ""
    private(set) var state: DndRowState?
    let content: NSView
    var selectionRadius: CGFloat = 4
    /// The selection's margin from the row's left and right edges.
    var selectionInset: CGFloat = 0
    /// The gap left under the row's content inside its slot (cards:
    /// `DndConfig.placeholderGap`). The selection stops short of it,
    /// and so each selected row is rounded on its own: a run of them
    /// does not join.
    var selectionGap: CGFloat = 0 {
        didSet { if selectionGap != oldValue, state?.selected == true { needsDisplay = true } }
    }
    var selectionColor: NSColor = .selectedContentBackgroundColor
    var dormantSelectionColor: NSColor = .unemphasizedSelectedContentBackgroundColor
    /// A hairline round the selection, nil for none. A run of selected
    /// rows is outlined as one, with no line between its rows.
    var selectionBorderColor: NSColor?
    var dormantSelectionBorderColor: NSColor?
    /// The appearance the row and its content draw under while it is
    /// selected in a light list, emphasized or dormant, nil to leave
    /// the row's alone: a saturated fill wants its own inks on it
    /// where the list's are dark ones.
    var lightSelectionAppearance: NSAppearance? {
        didSet { if lightSelectionAppearance != oldValue { syncAppearance() } }
    }
    /// The same in a dark list.
    var darkSelectionAppearance: NSAppearance? {
        didSet { if darkSelectionAppearance != oldValue { syncAppearance() } }
    }
    /// The row a context menu is open for. A right-click leaves the
    /// selection alone, so the row may be outside it: it is outlined
    /// then, over its content in the selection's shape, with a faint
    /// wash. A selected row's menu is the whole selection's, which the
    /// list keeps live instead (`DndListView.render`), so it has none.
    var menuTarget = false {
        didSet { if menuTarget != oldValue { syncOutline() } }
    }
    var menuOutlineColor: NSColor = .controlAccentColor {
        didSet { if menuOutlineColor != oldValue { outline.color = menuOutlineColor } }
    }
    /// The wash under a menu target's outline, drawn at `menuWashAlpha`.
    var menuWashColor: NSColor? {
        didSet { if menuWashColor != oldValue { syncOutline() } }
    }
    var menuWashAlpha: CGFloat = 0.1 {
        didSet { if menuWashAlpha != oldValue { outline.washAlpha = menuWashAlpha } }
    }
    private let outline = DndMenuOutline()
    /// Outline the head of a nesting drop's group (`DndRowState.
    /// dropGroupHead`) as a right-clicked row is, no wash, 1.5 pt.
    var outlinesDropGroupHead = false {
        didSet { if outlinesDropGroupHead != oldValue { syncOutline() } }
    }
    override var isFlipped: Bool { true }

    /// Read off the list's appearance, not the row's own, which this
    /// sets; the list calls it again when its appearance changes.
    func syncAppearance() {
        let light = superview?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua
        let wanted = state?.selected != true ? nil : light ? lightSelectionAppearance : darkSelectionAppearance
        if appearance != wanted { appearance = wanted }
    }

    init(content: NSView) {
        self.content = content
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
        outline.isHidden = true
        addSubview(outline)
    }

    /// The menu is the row's alone even when it is selected (the Mac
    /// sidebar's): it is outlined then too.
    var outlinesSelectedMenuTarget = false {
        didSet { if outlinesSelectedMenuTarget != oldValue { syncOutline() } }
    }
    private var outlined: Bool {
        menuTarget && (outlinesSelectedMenuTarget || state?.selected != true)
    }

    private var groupHeadOutlined: Bool {
        outlinesDropGroupHead && state?.dropGroupHead == true
    }

    private func syncOutline() {
        let menu = outlined
        let shown = menu || groupHeadOutlined
        outline.isHidden = !shown
        guard shown else { return }
        // The menu's look wins when both apply.
        outline.lineWidth = menu ? DndMenuOutline.menuWidth : DndMenuOutline.dropHeadWidth
        outline.wash = menu ? menuWashColor : nil
        layoutOutline()
    }

    /// The selection's rect: inset either side, short of the gap.
    private var selectionRect: NSRect {
        var rect = bounds.insetBy(dx: selectionInset, dy: 0)
        rect.size.height -= selectionGap
        return rect
    }

    private func layoutOutline() {
        outline.frame = selectionRect
        outline.radius = selectionRadius
        outline.needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Returns true when the state changed (the content needs telling).
    func apply(_ next: DndRowState) -> Bool {
        guard next != state else { return false }
        state = next
        syncAppearance()
        syncOutline()
        // Selected rows paint above their neighbours while they slide.
        layer?.zPosition = next.selected ? 1 : 0
        needsDisplay = true
        return true
    }

    /// The layer redraws only when asked (`.onSetNeedsDisplay`), so a
    /// resize would stretch or crop the selection drawn at the old
    /// width: the list widening as a side panel closes, say.
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed, state?.selected == true { needsDisplay = true }
        if changed, outlined || groupHeadOutlined { layoutOutline() }
    }

    func reset() {
        state = nil
        menuTarget = false
        syncAppearance()
        layer?.removeAllAnimations()
        layer?.zPosition = 0
    }

    func move(to frame: NSRect, animated: Bool) {
        dndMove(to: frame, animated: animated)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let state, state.selected else { return }
        (state.emphasized ? selectionColor : dormantSelectionColor).setFill()
        let r = selectionRadius
        let rect = selectionRect
        let apart = selectionGap > 0
        let first = apart || state.selFirst
        let last = apart || state.selLast
        roundedPath(rect, top: first ? r : 0, bottom: last ? r : 0).fill()
        guard let border = state.emphasized ? selectionBorderColor : dormantSelectionBorderColor else { return }
        // Stroked half a point inside the fill. Inside a run a row has
        // no top or bottom line: its path runs past the row there and
        // is cut off.
        var edge = rect.insetBy(dx: 0.5, dy: 0.5)
        if !first {
            edge.origin.y -= 2
            edge.size.height += 2
        }
        if !last { edge.size.height += 2 }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: rect).addClip()
        border.setStroke()
        let outline = roundedPath(edge, top: first ? r : 0, bottom: last ? r : 0)
        outline.lineWidth = 1
        outline.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A rect with its top pair and bottom pair of corners rounded
    /// separately (flipped coordinates: minY is the top).
    private func roundedPath(_ rect: NSRect, top: CGFloat, bottom: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.minX + top, y: rect.minY))
        path.line(to: NSPoint(x: rect.maxX - top, y: rect.minY))
        path.appendArc(from: NSPoint(x: rect.maxX, y: rect.minY), to: NSPoint(x: rect.maxX, y: rect.minY + top), radius: top)
        path.line(to: NSPoint(x: rect.maxX, y: rect.maxY - bottom))
        path.appendArc(from: NSPoint(x: rect.maxX, y: rect.maxY), to: NSPoint(x: rect.maxX - bottom, y: rect.maxY), radius: bottom)
        path.line(to: NSPoint(x: rect.minX + bottom, y: rect.maxY))
        path.appendArc(from: NSPoint(x: rect.minX, y: rect.maxY), to: NSPoint(x: rect.minX, y: rect.maxY - bottom), radius: bottom)
        path.line(to: NSPoint(x: rect.minX, y: rect.minY + top))
        path.appendArc(from: NSPoint(x: rect.minX, y: rect.minY), to: NSPoint(x: rect.minX + top, y: rect.minY), radius: top)
        path.close()
        return path
    }

    /// The row as drawn now, for the drag stack: the part the selection
    /// covers, without the margins either side of it.
    func snapshot() -> CGImage? {
        var rect = bounds.insetBy(dx: selectionInset, dy: 0)
        rect.size.height -= selectionGap
        guard rect.width > 0, rect.height > 0,
              let rep = bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        cacheDisplay(in: rect, to: rep)
        return rep.cgImage
    }
}

extension NSView {
    /// Put a layer-backed slot (a row, the trailer) at `frame`. Animated,
    /// it is at its new frame at once and slides there from where it
    /// was: an additive animation on the layer's position, so a second
    /// move mid-slide composes with the first instead of restarting it
    /// (the web's `transition: top 0.15s`).
    func dndMove(to frame: NSRect, animated: Bool) {
        guard frame != self.frame else { return }
        // AppKit moves the backing layer with the frame, in the parent's
        // (flipped) coordinates: the layer's own delta is the slide.
        let from = layer?.position.y
        self.frame = frame
        guard animated, let layer, let from else { return }
        let delta = from - layer.position.y
        guard delta != 0 else { return }
        // Whole-pixel steps, 120 a second (`dndSlideSteps` says why).
        let steps = Int(DndListView.moveDuration * 120)
        let slide = CAKeyframeAnimation(keyPath: "position.y")
        slide.values = dndSlideSteps(delta: delta, steps: steps, scale: window?.backingScaleFactor ?? 2)
        slide.keyTimes = (0...steps).map { NSNumber(value: Double($0) / Double(steps)) }
        slide.calculationMode = .discrete
        slide.isAdditive = true
        slide.duration = DndListView.moveDuration
        layer.add(slide, forKey: nil)
    }
}

/// The web's `.dnd-trailer`: the slot directly after the last row, as
/// tall as the host says, holding the host's view. Not a row: presses
/// inside it are its content's own, and one the content leaves alone
/// climbs to the listbox as a blank click.
/// The context-menu outline over a row: a 2 pt line inside its frame,
/// rounded as the selection is, over a faint wash if it has one. Takes
/// no clicks.
final class DndMenuOutline: NSView {
    var color: NSColor = .controlAccentColor {
        didSet { needsDisplay = true }
    }
    /// Filled at `washAlpha` (resolved at draw time, so a dynamic token
    /// follows the appearance), nil for none.
    var wash: NSColor? {
        didSet { needsDisplay = true }
    }
    var washAlpha: CGFloat = 0.1 {
        didSet { needsDisplay = true }
    }
    var radius: CGFloat = 4
    /// The line: `menuWidth` round a menu's row, `dropHeadWidth` round
    /// the row a nesting drop goes under.
    var lineWidth: CGFloat = DndMenuOutline.menuWidth {
        didSet { if lineWidth != oldValue { needsDisplay = true } }
    }
    static let menuWidth: CGFloat = 2
    static let dropHeadWidth: CGFloat = 1.5
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        if let wash, let context = NSGraphicsContext.current {
            context.saveGraphicsState()
            context.cgContext.setAlpha(washAlpha)
            wash.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
            context.restoreGraphicsState()
        }
        let width = lineWidth
        let rect = bounds.insetBy(dx: width / 2, dy: width / 2)
        let r = max(0, radius - width / 2)
        let path = NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r)
        path.lineWidth = width
        color.setStroke()
        path.stroke()
    }
}

final class DndTrailerSlot: NSView {
    let content: NSView
    /// False until the first layout pass has placed it.
    var placed = false
    override var isFlipped: Bool { true }

    init(content: NSView) {
        self.content = content
        super.init(frame: .zero)
        wantsLayer = true
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// The web's `role="listbox"`: the scrolled document view. It takes
/// every click in a row that is not on an interactive view, so rows
/// select and drag from anywhere on them. The trailer slot keeps its own.
final class DndListbox: NSView {
    weak var owner: DndListView?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var view: NSView? = hit
        while let current = view, current !== self {
            if current is DndTrailerSlot || Self.isInteractive(current) { return hit }
            view = current.superview
        }
        return self
    }

    static func isInteractive(_ view: NSView) -> Bool {
        if view is DndInteractiveView || view is NSButton || view is NSTextView { return true }
        if let field = view as? NSTextField { return field.isEditable || field.isSelectable }
        return false
    }

    override func mouseDown(with event: NSEvent) { owner?.mouseDown(with: event) }
    override func mouseDragged(with event: NSEvent) { owner?.mouseDragged(with: event) }
    override func mouseUp(with event: NSEvent) { owner?.mouseUp(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? { owner?.contextMenu(for: event) }
}
#endif
