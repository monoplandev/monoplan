// The checkbox an item row leads with, as the iOS app draws it
// (`MonoplanIOS/Monoplan/ItemCheckbox.swift`), its outline the web's
// squircle (`Squircle`, `CheckShape`): an empty box
// while the item is open, ticked once Done, crossed when Cancelled (spec/data-model.md "Lifecycle"). `ItemCheckbox` is the
// SwiftUI drawing, `ItemCheckButton` the control that ticks and
// reopens, `ItemCheckArt` the same box as an image for the item panel's bar.
// A Done box is filled in the accent colour with the tick in the
// ground's, in a row as in the panel's bar and on iOS (2026-12-19; a
// row's used to keep the open box's border and no fill). A Cancelled
// one keeps the open box's border, crossed.

import AppKit
import MonoplanCore
import MonoplanMacKit
import SwiftUI

/// The box's proportions, shared by the view and the image: the web's
/// (`.task-check` in `styles.css`) on a box a point under its 15, the
/// border at 1.5 pt where the web's is a hairline (2026-12-19).
private enum CheckMetrics {
    static let side: CGFloat = 14
    /// The corner radius, a share of the side: a squircle well on the
    /// way to a circle (0.5), the web's (`TaskCheck.tsx`; 2026-12-21,
    /// it was 0.32).
    static let radius: CGFloat = 0.42
    static let border: CGFloat = 1.5
    static let nudge: CGFloat = 1
}

extension EnvironmentValues {
    /// The pointer is over the checkbox control this box is the label
    /// of (`CheckPressStyle` sets it): the border darkens a step, as
    /// the web's `input.task-check:hover`.
    @Entry var checkHovered = false
}

struct ItemCheckbox: View {
    let state: ItemState
    @Environment(\.checkHovered) private var hovered
    /// On a row lit with the `selection` fill (a search result): the
    /// on-selection inks, the outline `selection_control`.
    @Environment(\.onSelection) private var onSelection
    /// The outline goes by the theme (`PaneColor.checkbox`).
    @AppStorage(ThemePreference.defaultsKey) private var theme = ThemePreference.initial

    /// Drawn rather than an SF Symbol, whose corner radius and stroke
    /// are not ours to set. Sized with the text.
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = CheckMetrics.side

    var body: some View {
        let shape = CheckShape()
        ZStack {
            if state == .done {
                shape.fill(Color.ink(.accent, onSelection: onSelection))
                mark(cancelled: false).foregroundStyle(Color.ink(.surface1, onSelection: onSelection))
            } else {
                shape.strokeBorder(
                    onSelection
                        ? Color.ink(.selectionControl, onSelection: true)
                        : Color(nsColor: PaneColor.checkbox(theme, hovered: hovered)),
                    lineWidth: CheckMetrics.border)
                if state == .cancelled {
                    mark(cancelled: true).foregroundStyle(Color.ink(.textMuted, onSelection: onSelection))
                }
            }
        }
        .frame(width: side, height: side)
        // A shape has no baseline of its own: sit the box so its middle
        // is level with the middle of the first line's capitals, then a
        // touch lower, where it looks centred on the line as a whole.
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - side * 0.2 - CheckMetrics.nudge }
    }

    private func mark(cancelled: Bool) -> some View {
        CheckGlyph(cancelled: cancelled).stroked(side)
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
    var picked = false
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = CheckMetrics.side

    var body: some View {
        Capsule()
            .fill(picked ? Color.accent : Color.textMuted)
            .frame(width: 3)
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

    var body: some View {
        Button {
            toggle(!state.isClosed)
        } label: {
            ItemCheckbox(state: state).contentShape(Rectangle())
        }
        .buttonStyle(CheckPressStyle())
        .accessibilityLabel(
            state == .cancelled ? Text("Reopen") : state.isClosed ? Text("Mark as not done") : Text("Mark as done"))
    }
}

/// A checkbox button's press, as the web's (`input.task-check[data-pressed]`
/// in `styles.css`, and `RowCheck` in `ItemList.swift`): held down, the
/// box swells to 1.15 in 0.08 s; let go, it springs back over 0.22 s
/// with a little overshoot. In place of `.plain`'s dimming. Under the
/// pointer the box's border darkens (`checkHovered`).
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
            .scaleEffect(configuration.isPressed && !reduceMotion ? 1.15 : 1)
            .animation(
                configuration.isPressed
                    ? .easeOut(duration: 0.08)
                    : .timingCurve(0.34, 1.56, 0.64, 1, duration: 0.22),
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
        stroke(style: StrokeStyle(lineWidth: side / 8, lineCap: .round, lineJoin: .round))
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
