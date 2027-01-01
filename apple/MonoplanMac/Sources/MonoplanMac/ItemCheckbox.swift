// The checkbox an item row leads with, as the iOS app draws it
// (`MonoplanIOS/Monoplan/ItemCheckbox.swift`), its outline the web's
// squircle (`Squircle`, `CheckShape`): an empty box
// while the item is open, ticked once Done, crossed when Cancelled (spec/data-model.md "Lifecycle"). `ItemCheckbox` is the
// SwiftUI drawing, `ItemCheckButton` the control that ticks and
// reopens, `ItemCheckArt` the same box as an image for the item panel's bar.
// A Done box is filled in the accent colour with the tick in the
// ground's, in a row as in the panel's bar and on iOS (2026-12-19; a
// row's used to keep the open box's border and no fill). A Cancelled
// one keeps the open box's border, crossed. A tick of the user's own
// plays the web's check (`CheckMotion`, 2026-12-21): the ring shrinks
// and fades out as the fill grows in past full size and settles, the
// tick drawn along its path; in SwiftUI here, in Core Animation in
// `RowCheckBox` (`ItemList.swift`).

import AppKit
import MonoplanCore
import MonoplanMacKit
import SwiftUI

/// The box's proportions, shared by the view and the image: the web's
/// (`.task-check` in `styles.css`) on a box a point under its 15, the
/// border at 1.5 pt where the web's is a hairline (2026-12-19).
enum CheckMetrics {
    static let side: CGFloat = 14
    /// The corner radius, a share of the side: a squircle well on the
    /// way to a circle (0.5), the web's (`TaskCheck.tsx`; 2026-12-21,
    /// it was 0.32).
    static let radius: CGFloat = 0.42
    static let border: CGFloat = 1.5
    static let nudge: CGFloat = 1
}

/// The check, as the web plays it (styles.css "The check"; 2026-12-21):
/// on the user's own tick the ring shrinks and fades out while the fill
/// fades in, growing from well inside the ring past full size and back,
/// and the tick, scaled with the fill, draws along its path a beat
/// after. `RowCheckBox` (Core Animation) and `ItemCheckbox` (SwiftUI)
/// both read these, so the two stay one motion.
enum CheckMotion {
    /// The ring: to `ringScale`, faded to nothing, evenly.
    static let ring: Double = 0.16
    static let ringScale: CGFloat = 0.7
    /// The fill: from `fillFrom` out to `fillOver`, then back to full
    /// size; `grow` is its whole run, the outward part `growOut` of it,
    /// the fade-in `fadeIn` of it.
    static let grow: Double = 0.24
    static let growOut: Double = 0.6
    static let fadeIn: Double = 0.4
    static let fillFrom: CGFloat = 0.55
    static let fillOver: CGFloat = 1.1
    /// Out to `fillOver`: a slow start, a soft landing.
    static let growOutCurve = (0.35, 0.0, 0.25, 1.0)
    static let growBackCurve = (0.4, 0.0, 0.6, 1.0)
    /// The tick's draw, after `drawDelay`.
    static let draw: Double = 0.12
    static let drawDelay: Double = 0.04
    static let drawCurve = (0.3, 0.0, 0.2, 1.0)
    /// Held down: a touch smaller, quickly; let go: back, easing.
    static let pressScale: CGFloat = 0.92
    static let press: Double = 0.06
    static let release: Double = 0.12
    /// An untick: the fill fades and shrinks to `fillOpen` as the ring
    /// comes back.
    static let untick: Double = 0.12
    static let fillOpen: CGFloat = 0.8

    static func unitCurve(_ c: (Double, Double, Double, Double)) -> UnitCurve {
        .bezier(startControlPoint: UnitPoint(x: c.0, y: c.1), endControlPoint: UnitPoint(x: c.2, y: c.3))
    }

    static func mediaCurve(_ c: (Double, Double, Double, Double)) -> CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: Float(c.0), Float(c.1), Float(c.2), Float(c.3))
    }
}

/// Where the check's layers stand at a moment of `CheckMotion`; at rest,
/// a done box (`settled`).
private struct CheckPhase {
    var ringOpacity: Double = 0
    var ringScale: CGFloat = CheckMotion.ringScale
    var fillOpacity: Double = 1
    var fillScale: CGFloat = 1
    var drawn: CGFloat = 1

    static let settled = CheckPhase()
}

extension EnvironmentValues {
    /// The pointer is over the checkbox control this box is the label
    /// of (`CheckPressStyle` sets it): the border darkens a step, as
    /// the web's `input.task-check:hover`.
    @Entry var checkHovered = false
}

struct ItemCheckbox: View {
    let state: ItemState
    /// Bumped by the control on the user's own tick (`ItemCheckButton`):
    /// plays the check (`CheckMotion`). A box that changes any other way
    /// (a reread, a sync, an Undo) just shows its state.
    var ticks = 0
    @Environment(\.checkHovered) private var hovered
    /// On a row lit with the `selection` fill (a search result): the
    /// on-selection inks, the outline `selection_control`.
    @Environment(\.onSelection) private var onSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The outline goes by the theme (`PaneColor.checkbox`).
    @AppStorage(ThemePreference.defaultsKey) private var theme = ThemePreference.initial

    /// Drawn rather than an SF Symbol, whose corner radius and stroke
    /// are not ours to set. Sized with the text.
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = CheckMetrics.side

    var body: some View {
        KeyframeAnimator(initialValue: CheckPhase.settled, trigger: ticks) { phase in
            layers(reduceMotion ? .settled : phase)
        } keyframes: { _ in
            KeyframeTrack(\.ringOpacity) {
                MoveKeyframe(1)
                LinearKeyframe(0, duration: CheckMotion.ring)
            }
            KeyframeTrack(\.ringScale) {
                MoveKeyframe(1)
                LinearKeyframe(CheckMotion.ringScale, duration: CheckMotion.ring)
            }
            KeyframeTrack(\.fillOpacity) {
                MoveKeyframe(0)
                LinearKeyframe(1, duration: CheckMotion.grow * CheckMotion.fadeIn)
            }
            KeyframeTrack(\.fillScale) {
                MoveKeyframe(CheckMotion.fillFrom)
                LinearKeyframe(
                    CheckMotion.fillOver, duration: CheckMotion.grow * CheckMotion.growOut,
                    timingCurve: CheckMotion.unitCurve(CheckMotion.growOutCurve))
                LinearKeyframe(
                    1, duration: CheckMotion.grow * (1 - CheckMotion.growOut),
                    timingCurve: CheckMotion.unitCurve(CheckMotion.growBackCurve))
            }
            KeyframeTrack(\.drawn) {
                MoveKeyframe(0)
                LinearKeyframe(0, duration: CheckMotion.drawDelay)
                LinearKeyframe(
                    1, duration: CheckMotion.draw, timingCurve: CheckMotion.unitCurve(CheckMotion.drawCurve))
            }
        }
        .frame(width: side, height: side)
        // An untick eases back to the open box; a tick is the keyframes'.
        .animation(state == .done || reduceMotion ? nil : .easeOut(duration: CheckMotion.untick), value: state)
        // A shape has no baseline of its own: sit the box so its middle
        // is level with the middle of the first line's capitals, then a
        // touch lower, where it looks centred on the line as a whole.
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - side * 0.2 - CheckMetrics.nudge }
    }

    /// The box's three layers, as the web's (`TaskCheck.tsx`): the fill,
    /// the ring over it (so a ring on its way out stays in view), the
    /// mark. Done takes `phase`; an open or cancelled box is the ring.
    private func layers(_ phase: CheckPhase) -> some View {
        let done = state == .done
        let shape = CheckShape()
        let ring =
            onSelection
            ? Color.ink(.selectionControl, onSelection: true)
            : Color(nsColor: PaneColor.checkbox(theme, hovered: hovered))
        return ZStack {
            shape.fill(Color.ink(.accent, onSelection: onSelection))
                .scaleEffect(done ? phase.fillScale : CheckMotion.fillOpen)
                .opacity(done ? phase.fillOpacity : 0)
            shape.strokeBorder(ring, lineWidth: CheckMetrics.border)
                .scaleEffect(done ? phase.ringScale : 1)
                .opacity(done ? phase.ringOpacity : 1)
            if done {
                CheckGlyph(cancelled: false)
                    .trim(from: 0, to: phase.drawn)
                    .stroke(style: CheckGlyph.style(side))
                    .foregroundStyle(Color.ink(.surface1, onSelection: onSelection))
                    .scaleEffect(phase.fillScale)
            } else if state == .cancelled {
                CheckGlyph(cancelled: true).stroked(side)
                    .foregroundStyle(Color.ink(.textMuted, onSelection: onSelection))
            }
        }
    }
}

/// The checkbox's place on a Calendar row that has none (an event's):
/// empty, as wide as the box, so the texts stay in one column.
/// `EventPill` is drawn over it.
struct EventSlot: View {
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = CheckMetrics.side

    var body: some View {
        Color.clear
            .frame(width: side, height: 1)
            .accessibilityHidden(true)
    }
}

/// What an event's Calendar row leads with instead of a checkbox: the
/// short upright bar a calendar leads an event with, grey, as tall as
/// the row and centred in the box's column. Blue while the event is
/// selected, on each of its rows (a span's other days too), as the
/// web's `.upcoming-row[data-picked]`. Display only; the item's panel
/// still marks it done.
struct EventPill: View {
    /// The bar's size on a one-line row, and as the item panel's Event
    /// icon; a taller row's bar grows with it.
    static let width: CGFloat = 3
    static let minHeight: CGFloat = 14

    var picked = false
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = CheckMetrics.side

    var body: some View {
        Capsule()
            .fill(picked ? Color.accent : Color.textMuted)
            .frame(width: Self.width)
            .frame(minHeight: Self.minHeight)
            .padding(.vertical, 3)
            .frame(width: side)
            .accessibilityHidden(true)
    }
}

/// The checkbox as a control: a click ticks an open item and reopens a
/// closed one (`toggle` gets the new "done").
struct ItemCheckButton: View {
    let state: ItemState
    let toggle: (Bool) -> Void
    /// The ticks this control has made: each plays the check.
    @State private var ticks = 0

    var body: some View {
        Button {
            if !state.isClosed { ticks += 1 }
            toggle(!state.isClosed)
        } label: {
            ItemCheckbox(state: state, ticks: ticks).contentShape(Rectangle())
        }
        .buttonStyle(CheckPressStyle())
        .accessibilityLabel(
            state == .cancelled ? Text("Reopen") : state.isClosed ? Text("Mark as not done") : Text("Mark as done"))
    }
}

/// A checkbox button's press, as the web's (`.task-check-slot[data-pressed]`
/// in `styles.css`, and `RowCheck` in `ItemList.swift`): held down, the
/// box shrinks a touch, quickly; let go, it eases back (`CheckMotion`).
/// In place of `.plain`'s dimming. Under the pointer the box's border
/// darkens (`checkHovered`).
struct CheckPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        CheckPressBody(configuration: configuration)
    }
}

private struct CheckPressBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        configuration.label
            .environment(\.checkHovered, hovered)
            .onHover { hovered = $0 }
            .scaleEffect(configuration.isPressed && !reduceMotion ? CheckMotion.pressScale : 1)
            .animation(
                .easeOut(duration: configuration.isPressed ? CheckMotion.press : CheckMotion.release),
                value: configuration.isPressed)
    }
}

enum ItemCheckArt {
    /// The box as an image for an AppKit control. Drawn on demand, so
    /// it follows the appearance.
    static func image(_ state: ItemState, hovered: Bool = false, accessibilityDescription: String?) -> NSImage {
        let side = CheckMetrics.side
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let radius = side * CheckMetrics.radius
            // On the toolbar, not a row's ground: `checkbox` is too
            // faint there, so the box starts a step up, at the hovered
            // outline, and goes to the secondary text under the pointer.
            let stroke = hovered ? NSColor.textSecondary : PaneColor.checkbox(.load(), hovered: true)
            if state == .done {
                NSColor.accent.setFill()
                squircle(rect, radius: radius).fill()
                mark(cancelled: false, colour: .surface1, in: rect)
            } else {
                let inset = rect.insetBy(dx: CheckMetrics.border / 2, dy: CheckMetrics.border / 2)
                let path = squircle(inset, radius: radius - CheckMetrics.border / 2)
                path.lineWidth = CheckMetrics.border
                stroke.setStroke()
                path.stroke()
                if state == .cancelled { mark(cancelled: true, colour: stroke, in: rect) }
            }
            return true
        }
        image.accessibilityDescription = accessibilityDescription
        return image
    }

    /// A row's box (`ItemCheckbox`), drawn
    /// centred in `bounds` in the current context, y up. For rows that
    /// are AppKit: a hosted SwiftUI box per row costs frames when a
    /// list recycles a windowful of rows at once.
    static func drawRowBox(
        _ state: ItemState, hovered: Bool = false, onSelection: Bool = false, in bounds: NSRect
    ) {
        let side = CheckMetrics.side
        let rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        if state == .done {
            NSColor.accent.setFill()
            squircle(rect, radius: side * CheckMetrics.radius).fill()
            mark(cancelled: false, colour: .surface1, in: rect)
            return
        }
        let path = squircle(
            rect.insetBy(dx: CheckMetrics.border / 2, dy: CheckMetrics.border / 2),
            radius: side * CheckMetrics.radius - CheckMetrics.border / 2)
        path.lineWidth = CheckMetrics.border
        // The web's `.task-check`: on a selected row the outline is
        // `selection_control`, pointer or no.
        (onSelection ? NSColor.selectionControl : PaneColor.checkbox(.load(), hovered: hovered)).setStroke()
        path.stroke()
        if state == .cancelled { mark(cancelled: true, colour: .textMuted, in: rect) }
    }

    /// The box's squircle (`Squircle`) as AppKit draws it: the ring on
    /// the centre line of its stroke, the fill on the whole box.
    private static func squircle(_ rect: NSRect, radius: CGFloat) -> NSBezierPath {
        NSBezierPath(cgPath: Squircle.path(in: rect, radius: radius))
    }

    /// `CheckGlyph`'s strokes, flipped into AppKit's y-up drawing.
    private static func mark(cancelled: Bool, colour: NSColor, in rect: NSRect) {
        let unit = rect.width / 16
        let path = NSBezierPath()
        for stroke in CheckGlyph.strokes(cancelled: cancelled) {
            for (i, point) in stroke.enumerated() {
                let p = NSPoint(x: rect.minX + point.x * unit, y: rect.maxY - point.y * unit)
                if i == 0 { path.move(to: p) } else { path.line(to: p) }
            }
        }
        path.lineWidth = rect.width / 8
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        colour.setStroke()
        path.stroke()
    }
}

/// The web's tick and cross (`js/web/src/icons/check.svg`, and the
/// `.task-check` cross in `styles.css`): strokes on a 16-unit grid
/// that spans the whole box, stroked an eighth of its side, rounded.
struct CheckGlyph: Shape {
    let cancelled: Bool

    /// The strokes as polylines in grid units, y down.
    static func strokes(cancelled: Bool) -> [[CGPoint]] {
        cancelled
            ? [[CGPoint(x: 5, y: 5), CGPoint(x: 11, y: 11)], [CGPoint(x: 11, y: 5), CGPoint(x: 5, y: 11)]]
            : [[CGPoint(x: 3.5, y: 8.5), CGPoint(x: 6.5, y: 11.5), CGPoint(x: 12.5, y: 5.5)]]
    }

    func path(in rect: CGRect) -> Path {
        let unit = rect.width / 16
        var path = Path()
        for stroke in Self.strokes(cancelled: cancelled) {
            path.addLines(stroke.map { CGPoint(x: rect.minX + $0.x * unit, y: rect.minY + $0.y * unit) })
        }
        return path
    }

    /// Stroked for a box `side` across.
    func stroked(_ side: CGFloat) -> some Shape {
        stroke(style: Self.style(side))
    }

    /// An eighth of the box, rounded.
    static func style(_ side: CGFloat) -> StrokeStyle {
        StrokeStyle(lineWidth: side / 8, lineCap: .round, lineJoin: .round)
    }
}

/// The box's outline as a SwiftUI shape: the squircle the web and the
/// AppKit rows draw (`Squircle`), its corners `CheckMetrics.radius` of
/// the side. Insettable, so `strokeBorder` keeps the ring inside the box.
struct CheckShape: InsettableShape {
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let box = rect.insetBy(dx: inset, dy: inset)
        return Path(Squircle.path(in: box, radius: side * CheckMetrics.radius - inset))
    }

    func inset(by amount: CGFloat) -> CheckShape {
        CheckShape(inset: inset + amount)
    }
}
