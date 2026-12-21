#if canImport(AppKit)
import AppKit
import MonoplanDndCore

/// The drag stack: snapshots of the first few dragged rows following
/// the pointer, each a little behind the one above, with a count badge.
/// The port of `dom/drag-overlay.ts`.
///
/// The web's full-page `position:fixed` overlay is a borderless,
/// transparent, click-through child window over every screen, so the
/// stack can leave the list and the app's window. Its rows are layers
/// moved once per frame.
///
/// Public for a view that is not a `DndListView` and drags its own rows
/// (the Mac Calendar's table, `AgendaTable.swift`), as the web's agenda
/// uses `DndDragOverlay` without the list.
public final class DndDragOverlay {
    /// Rails (a depth policy's drag, the web's `rail`): the stack's x
    /// is not the pointer's but `left`, eased toward each frame; its
    /// right edge stays at `right`, so it narrows as it indents, as the
    /// placeholder does. `shift` moves the snapshots' content left by
    /// the grabbed row's own indent, so a child dragged out reads at top
    /// level. Screen coordinates.
    public struct Rail: Equatable {
        public var left: CGFloat
        public var right: CGFloat
        public var shift: CGFloat

        public init(left: CGFloat, right: CGFloat, shift: CGFloat) {
            self.left = left
            self.right = right
            self.shift = shift
        }
    }

    /// Per 60 Hz frame, the share of the way to the rail the stack's x
    /// closes: about 120 ms to settle, slower than the vertical lerp so
    /// a change of depth reads as a slide (the web's `RAIL_EASE`).
    static let railEase = 0.3

    private let window: NSWindow
    private let root = CALayer()
    private var items: [CALayer] = []
    /// Each item's clipped face, and the snapshot inside it.
    private var faces: [CALayer] = []
    private var snapshotLayers: [CALayer] = []
    /// Each item's shadow casters (the lead's alone has any).
    private var casters: [[(layer: CALayer, spread: CGFloat)]] = []
    private let radius: CGFloat
    public private(set) var rail: Rail?
    /// Bottom-left of each stack item, in screen coordinates.
    private var positions: [CGPoint] = []
    private var badge: CALayer?
    private var cursor: CGPoint
    private let grabOffset: CGPoint
    private let itemSize: CGSize
    /// Half size, drawn in about the pointer: the stack is over a drop
    /// point outside its list (a sidebar row) and gets out of its way.
    /// Eased in and out by `step`.
    public var shrunk = false
    static let shrunkScale: CGFloat = 0.5
    /// The stack's size now, 1 at rest.
    private var scale: CGFloat = 1

    /// - Parameters:
    ///   - snapshots: the dragged rows' images, the first `stackCount`.
    ///   - cursor: the pointer, screen coordinates.
    ///   - grabRect: the grabbed row's rect on screen. The stack keeps
    ///     the pointer where it took hold of that row.
    public init(
        parent: NSWindow?,
        snapshots: [CGImage],
        itemSize: CGSize,
        totalCount: Int,
        cursor: CGPoint,
        grabRect: CGRect,
        radius: CGFloat,
        background: CGColor,
        badgeColor: CGColor,
        badgeTextColor: CGColor = NSColor.white.cgColor,
        shadow: [DndShadow] = DndShadow.standard,
        badgeText: String?,
        rail: Rail? = nil
    ) {
        self.cursor = cursor
        self.itemSize = itemSize
        self.radius = radius
        self.rail = rail
        grabOffset = CGPoint(x: grabRect.minX - cursor.x, y: grabRect.minY - cursor.y)

        let frame = NSScreen.screens.reduce(parent?.screen?.frame ?? .zero) { $0.union($1.frame) }
        window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.level = .floating

        let scale = parent?.backingScaleFactor ?? 2
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.layer = root
        view.wantsLayer = true
        window.contentView = view

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // On rails the stack starts where the row sat less its own
        // indent, which the snapshot's shift takes out: nothing jumps.
        let lead = CGPoint(x: rail?.left ?? cursor.x + grabOffset.x, y: cursor.y + grabOffset.y)
        for (i, image) in snapshots.enumerated() {
            // The outer layer casts the shadow, the inner one clips the
            // snapshot to the rounded row.
            let item = CALayer()
            item.anchorPoint = .zero
            item.bounds = CGRect(origin: .zero, size: itemSize)
            item.opacity = Float(1 - Double(i) * 0.1)
            item.zPosition = CGFloat(snapshots.count - i)
            var cast: [(layer: CALayer, spread: CGFloat)] = []
            if i == 0 {
                // One layer a shadow, each casting from the row's shape
                // grown or shrunk by its spread, all under the face.
                for layer in shadow {
                    let caster = CALayer()
                    caster.frame = item.bounds
                    caster.shadowColor = layer.color
                    caster.shadowOpacity = 1
                    caster.shadowRadius = layer.radius
                    caster.shadowOffset = CGSize(width: 0, height: -layer.y)
                    let shape = item.bounds.insetBy(dx: -layer.spread, dy: -layer.spread)
                    let corner = max(0, min(radius + layer.spread, min(shape.width, shape.height) / 2))
                    if shape.width > 0, shape.height > 0 {
                        caster.shadowPath = CGPath(
                            roundedRect: shape, cornerWidth: corner, cornerHeight: corner, transform: nil
                        )
                        item.addSublayer(caster)
                        cast.append((caster, layer.spread))
                    }
                }
            }
            let face = CALayer()
            face.frame = item.bounds
            face.cornerRadius = radius
            face.masksToBounds = true
            face.backgroundColor = background
            // The snapshot keeps the row's whole width inside the face,
            // moved left by the rail's shift: the face clips it.
            let picture = CALayer()
            picture.anchorPoint = .zero
            picture.frame = CGRect(x: -(rail?.shift ?? 0), y: 0, width: itemSize.width, height: itemSize.height)
            picture.contents = image
            picture.contentsScale = scale
            face.addSublayer(picture)
            item.addSublayer(face)
            root.addSublayer(item)
            items.append(item)
            faces.append(face)
            snapshotLayers.append(picture)
            casters.append(cast)
            positions.append(lead)
        }

        if let badgeText {
            let font = NSFont.systemFont(ofSize: 12, weight: .medium)
            let textSize = (badgeText as NSString).size(withAttributes: [.font: font])
            let pill = CALayer()
            pill.anchorPoint = CGPoint(x: 0.5, y: 0)
            pill.bounds = CGRect(x: 0, y: 0, width: ceil(textSize.width) + 16, height: 20)
            pill.cornerRadius = 10
            pill.backgroundColor = badgeColor
            pill.zPosition = CGFloat(snapshots.count + 1)
            let text = CATextLayer()
            text.string = badgeText
            text.font = font
            text.fontSize = 12
            text.foregroundColor = badgeTextColor
            text.alignmentMode = .center
            text.contentsScale = scale
            text.frame = CGRect(
                x: 0, y: (20 - ceil(textSize.height)) / 2,
                width: pill.bounds.width, height: ceil(textSize.height)
            )
            pill.addSublayer(text)
            root.addSublayer(pill)
            badge = pill
        }
        place()
        CATransaction.commit()

        // An off-screen parent (the scripted harness) gets no window on
        // screen; the layers still track.
        if let parent, parent.isVisible {
            parent.addChildWindow(window, ordered: .above)
        }
    }

    public func update(cursor: CGPoint) {
        self.cursor = cursor
    }

    /// Move the rails' x (a new drop depth): the stack eases to it.
    public func setRailLeft(_ left: CGFloat) {
        rail?.left = left
    }

    /// One frame: the lead item closes most of the distance to the
    /// pointer, each deeper one chases the item above it more slowly.
    public func step(dt: TimeInterval) {
        let target = CGPoint(x: rail?.left ?? cursor.x + grabOffset.x, y: cursor.y + grabOffset.y)
        // On rails x eases more slowly than y, so a change of depth
        // reads as a slide rather than a jump.
        let fx = rail == nil ? nil : dndLerpFactor(perFrame: Self.railEase, dt: dt)
        for i in positions.indices {
            let goal = i == 0 ? target : positions[i - 1]
            let perFrame = i == 0 ? 0.8 : max(0.6 - Double(i) * 0.03, 0.4)
            let f = dndLerpFactor(perFrame: perFrame, dt: dt)
            positions[i].x += (goal.x - positions[i].x) * (fx ?? f)
            positions[i].y += (goal.y - positions[i].y) * f
            if rail != nil, abs(goal.x - positions[i].x) < 0.25 { positions[i].x = goal.x }
        }
        let goal = shrunk ? Self.shrunkScale : 1
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            scale = goal
        } else {
            scale += (goal - scale) * dndLerpFactor(perFrame: 0.3, dt: dt)
            if abs(goal - scale) < 0.002 { scale = goal }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        place()
        CATransaction.commit()
    }

    private func place() {
        let origin = window.frame.origin
        let transform = CATransform3DMakeScale(scale, scale, 1)
        for (i, frame) in itemFrames.enumerated() {
            items[i].position = CGPoint(x: frame.minX - origin.x, y: frame.minY - origin.y)
            items[i].transform = transform
            if rail != nil { narrow(i, to: width(i)) }
        }
        // The badge rides 12 px above the pointer itself, not the stack.
        badge?.position = CGPoint(x: cursor.x - origin.x, y: cursor.y - origin.y + 12)
    }

    public func stop() {
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }

    /// Item `i`'s unscaled width: on rails, from its x to the rails'
    /// right edge.
    private func width(_ i: Int) -> CGFloat {
        guard let rail else { return itemSize.width }
        return max(0, rail.right - positions[i].x)
    }

    /// Item `i` (and its face and shadow) `width` wide; the snapshot
    /// inside keeps its size and is clipped.
    private func narrow(_ i: Int, to width: CGFloat) {
        let bounds = CGRect(x: 0, y: 0, width: width, height: itemSize.height)
        guard items[i].bounds != bounds else { return }
        items[i].bounds = bounds
        faces[i].frame = bounds
        for (caster, spread) in casters[i] {
            caster.frame = bounds
            let shape = bounds.insetBy(dx: -spread, dy: -spread)
            let corner = max(0, min(radius + spread, min(shape.width, shape.height) / 2))
            caster.shadowPath = shape.width > 0 && shape.height > 0
                ? CGPath(roundedRect: shape, cornerWidth: corner, cornerHeight: corner, transform: nil) : nil
        }
    }

    /// Each stack item's rect on screen, lead first: where `place`
    /// puts it, and for the harness.
    var itemFrames: [CGRect] {
        positions.enumerated().map { i, p in
            // Each depth sits 2 px lower than the one above; the whole
            // is scaled about the pointer, which keeps its hold.
            CGRect(
                x: cursor.x + (p.x - cursor.x) * scale,
                y: cursor.y + (p.y - CGFloat(i) * 2 - cursor.y) * scale,
                width: width(i) * scale,
                height: itemSize.height * scale
            )
        }
    }

    var images: [CGImage] {
        snapshotLayers.compactMap { layer in
            guard let contents = layer.contents else { return nil }
            return (contents as! CGImage)
        }
    }
}
#endif

/// One layer of the drag stack's shadow.
public struct DndShadow {
    /// The shadow's colour, its strength in the alpha.
    public var color: CGColor
    /// The blur, as a Core Animation shadow radius.
    public var radius: CGFloat
    /// How far down the screen it falls.
    public var y: CGFloat
    /// Grows (negative: shrinks) the shape that casts it, every side.
    public var spread: CGFloat

    public init(color: CGColor, radius: CGFloat, y: CGFloat, spread: CGFloat = 0) {
        self.color = color
        self.radius = radius
        self.y = y
        self.spread = spread
    }

    public static let standard = [
        DndShadow(color: NSColor.black.withAlphaComponent(0.22).cgColor, radius: 16, y: 8),
    ]
}
