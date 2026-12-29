// The Tint setting (`spec/colors.md`, "Tint"): the tint in effect, and
// the slider in Settings › Appearance that picks it.

import AppKit
import MonoplanDnd
import MonoplanMacKit
import Observation
import SwiftUI

/// The tint in effect. The tokens' getters (`Tokens.swift`) read it, so
/// a SwiftUI view that paints with a token is drawn again by a change
/// with nothing said to it; AppKit's are told here.
@Observable
final class TintStore {
    static let shared = TintStore()

    private(set) var tint = TintPreference.load()
    /// The accent colour picked in System Settings, nil for Multicolour
    /// or a blue (`TintPreference.accent(system:)`).
    private(set) var accent = TintStore.systemAccent()

    /// The system's accent, where the tint takes it.
    var accentInEffect: Int? { tint.takesSystemAccent ? accent : nil }

    @ObservationIgnored private var watch: NSObjectProtocol?

    private init() {
        watch = NotificationCenter.default.addObserver(
            forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.set(accent: Self.systemAccent()) }
        }
    }

    private static func systemAccent() -> Int? {
        var hex: Int?
        // One appearance's: the two differ in shade, not in hue.
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            guard let c = NSColor.controlAccentColor.usingColorSpace(.sRGB) else { return }
            hex = [c.redComponent, c.greenComponent, c.blueComponent].reduce(0) {
                $0 << 8 | Int((min(max($1, 0), 1) * 255).rounded())
            }
        }
        return hex.flatMap(TintPreference.accent(system:))
    }

    @MainActor
    func set(accent next: Int?) {
        guard next != accent else { return }
        accent = next
        if tint.takesSystemAccent { repaint() }
    }

    @MainActor
    func set(_ next: TintPreference) {
        guard next != tint else { return }
        tint = next
        UserDefaults.standard.set(next.rawValue, forKey: TintPreference.defaultsKey)
        repaint()
    }

    @MainActor
    private func repaint() {
        func redraw(_ view: NSView) {
            view.needsDisplay = true
            // The inks of the selected rows; the sidebar's lists take
            // none (`SidebarLists`).
            if let list = view as? DndListView, list.lightSelectionAppearance != nil {
                list.darkSelectionAppearance = .onSelection(dark: true)
            }
            (view as? TintedView)?.tintChanged()
            view.subviews.forEach(redraw)
        }
        for window in NSApp.windows {
            // The frame's view, over the content's: the toolbar too.
            if let root = window.contentView?.superview ?? window.contentView { redraw(root) }
        }
    }
}

/// A view that keeps something worked out from the tint, which a redraw
/// alone does not renew: a table's row with an appearance of its own
/// while selected, a checkbox's shape layers.
@MainActor
protocol TintedView: NSView {
    func tintChanged()
}

/// A stop per tint on a bar that runs through their colours. The knob
/// follows the pointer while held, pulled towards each stop, with a tap
/// on the trackpad as it passes from one to the next, and springs onto
/// the nearest when let go: it only ever rests on a stop. Liquid Glass
/// where there is any (macOS 26), clear while held.
struct TintSlider: View {
    @Binding var tint: TintPreference
    /// Where the knob is while held, in stops from the first.
    @State private var held: Double?
    /// How far the knob is drawn out along its way by its speed.
    @State private var stretch = 0.0
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let tints = TintPreference.allCases
    private static let last = Double(tints.count - 1)
    private static let bar = 22.0
    private static let knob = NSSize(width: 30, height: bar)
    private static let heldKnob = NSSize(width: 40, height: 30)
    /// A stop's least distance from the bar's end: the resting knob
    /// fills the end.
    private static let inset = knob.width / 2

    private var index: Int { Self.tints.firstIndex(of: tint) ?? 0 }

    var body: some View {
        GeometryReader { box in
            let step = (box.size.width - Self.inset * 2) / Self.last
            let middle = box.size.height / 2
            ZStack {
                bar(width: box.size.width, step: step)
                ForEach(Self.tints.indices, id: \.self) { i in
                    Circle().fill(Color.black.opacity(0.35)).frame(width: 4, height: 4)
                        .position(x: Self.inset + Double(i) * step, y: middle)
                }
                knob.position(x: Self.inset + (held ?? Double(index)) * step, y: middle)
            }
            .contentShape(Rectangle())
            .gesture(drag(step: step))
        }
        .frame(width: 240, height: Self.heldKnob.height + 4)
        .focusable(interactions: .activate)
        .focused($focused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            switch direction {
            case .left: move(by: -1)
            case .right: move(by: 1)
            default: break
            }
        }
        .help(name)
        .accessibilityElement()
        .accessibilityLabel(Text("Tint"))
        .accessibilityValue(name)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: move(by: 1)
            case .decrement: move(by: -1)
            @unknown default: break
            }
        }
    }

    private var name: Text {
        switch tint {
        case .lightCool: return Text("Light cool")
        case .dimCool: return Text("Dim cool")
        case .blue: return Text("Blue")
        case .green: return Text("Green")
        case .pink: return Text("Shampoo")
        }
    }

    private func bar(width: Double, step: Double) -> some View {
        LinearGradient(
            stops: Self.tints.enumerated().map { i, tint in
                .init(color: Color(nsColor: ColorToken.srgb(tint.swatch, alpha: 1)),
                      location: (Self.inset + Double(i) * step) / width)
            },
            startPoint: .leading, endPoint: .trailing)
            .frame(height: Self.bar)
            .clipShape(Capsule())
            .overlay { Capsule().strokeBorder(focused ? Color.accent : .black.opacity(0.1), lineWidth: focused ? 2 : 0.5) }
    }

    private var knob: some View {
        let down = held != nil
        let size = down ? Self.heldKnob : Self.knob
        return KnobGlass(down: down)
            .frame(width: size.width + stretch, height: size.height - stretch * 0.25)
            .shadow(color: .black.opacity(0.2), radius: down ? 6 : 2, y: down ? 3 : 1)
    }

    private struct KnobGlass: View {
        let down: Bool

        var body: some View {
            if #available(macOS 26, *) {
                Capsule().fill(.white.opacity(down ? 0.04 : 0.92))
                    .glassEffect(.clear.interactive(), in: .capsule)
            } else {
                Capsule().fill(.white.opacity(down ? 0.6 : 1))
                    .overlay { Capsule().strokeBorder(.black.opacity(0.1), lineWidth: 0.5) }
            }
        }
    }

    private func drag(step: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let raw = min(max((value.location.x - Self.inset) / step, 0), Self.last)
                let near = raw.rounded()
                // Slow by a stop and quick between two.
                let off = raw - near
                withAnimation(reduceMotion ? nil : .interactiveSpring(response: 0.18, dampingFraction: 0.8)) {
                    held = near + off * pow(abs(off) * 2, 0.8)
                    stretch = reduceMotion ? 0 : min(abs(value.velocity.width) / 90, 12)
                }
                pick(Int(near), tap: true)
            }
            .onEnded { _ in
                withAnimation(reduceMotion ? nil : .bouncy(duration: 0.4, extraBounce: 0.1)) {
                    held = nil
                    stretch = 0
                }
            }
    }

    private func move(by step: Int) {
        withAnimation(reduceMotion ? nil : .bouncy(duration: 0.35)) { pick(index + step, tap: false) }
    }

    private func pick(_ i: Int, tap: Bool) {
        guard Self.tints.indices.contains(i), i != index else { return }
        tint = Self.tints[i]
        // Felt on a Force Touch trackpad with a finger on it.
        if tap { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
    }
}
