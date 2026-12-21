// The colour tokens (`spec/colors.md`, values in the Kit's
// `ColorToken`) as `NSColor` and SwiftUI `Color`. Every colour the app
// paints is one of these or a tint of one (the token at less than full
// alpha); no raw values anywhere else. What the system paints (window
// chrome, menus, the Settings form, the controls' own accent) stays
// the system's.

import AppKit
import MonoplanDnd
import MonoplanMacKit
import SwiftUI

extension ColorToken {
    /// Follows the appearance it is drawn under.
    var nsColor: NSColor { tint(1) }

    /// The token at `amount` of its alpha, following the appearance
    /// as `nsColor` does.
    func tint(_ amount: Double) -> NSColor {
        let dark = Self.srgb(self.dark, alpha: alpha * amount)
        let light = Self.srgb(self.light, alpha: alpha * amount)
        let onSelection = Self.srgb(self.onSelection, alpha: alpha * amount)
        let name = amount == 1 ? rawValue : "\(rawValue)@\(amount)"
        return NSColor(name: NSColor.Name(name)) { appearance in
            if appearance.marksSelection { return onSelection }
            return appearance.isDark ? dark : light
        }
    }

    fileprivate static func srgb(_ hex: Int, alpha: Double) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }
}

extension NSColor {
    static let textPrimary = ColorToken.textPrimary.nsColor
    static let textSecondary = ColorToken.textSecondary.nsColor
    static let textMuted = ColorToken.textMuted.nsColor
    static let surface1 = ColorToken.surface1.nsColor
    static let surfaceNav = ColorToken.surfaceNav.nsColor
    static let surfaceWeekend = ColorToken.surfaceWeekend.nsColor
    static let surfaceLane = ColorToken.surfaceLane.nsColor
    static let surfaceCard = ColorToken.surfaceCard.nsColor
    static let surfaceCardGlass = ColorToken.surfaceCardGlass.nsColor
    static let surface2 = ColorToken.surface2.nsColor
    static let surfaceActive = ColorToken.surfaceActive.nsColor
    static let surface3 = ColorToken.surface3.nsColor
    static let border = ColorToken.border.nsColor
    static let borderSubtle = ColorToken.borderSubtle.nsColor
    static let checkbox = ColorToken.checkbox.nsColor
    static let checkboxHover = ColorToken.checkboxHover.nsColor
    static let selection = ColorToken.selection.nsColor
    static let selectionDormant = ColorToken.selectionDormant.nsColor
    static let selectionControl = ColorToken.selectionControl.nsColor
    static let accent = ColorToken.accent.nsColor
    static let highlight = ColorToken.highlight.nsColor
    static let listMarker = ColorToken.listMarker.nsColor
    static let danger = ColorToken.danger.nsColor
    static let warning = ColorToken.warning.nsColor
    static let today = ColorToken.today.nsColor
    static let star = ColorToken.star.nsColor
    static let starBorder = ColorToken.starBorder.nsColor
    static let scrim = ColorToken.scrim.nsColor
}

/// The same for SwiftUI: `.foregroundStyle(.textSecondary)`,
/// `Color.surface2`. (`Color.selection` wants its type written out:
/// a bare `.selection` is the system's selection style.)
extension ShapeStyle where Self == Color {
    static var textPrimary: Color { Color(nsColor: .textPrimary) }
    static var textSecondary: Color { Color(nsColor: .textSecondary) }
    static var textMuted: Color { Color(nsColor: .textMuted) }
    static var surface1: Color { Color(nsColor: .surface1) }
    static var surfaceNav: Color { Color(nsColor: .surfaceNav) }
    static var surface2: Color { Color(nsColor: .surface2) }
    static var surfaceActive: Color { Color(nsColor: .surfaceActive) }
    static var surface3: Color { Color(nsColor: .surface3) }
    static var border: Color { Color(nsColor: .border) }
    static var borderSubtle: Color { Color(nsColor: .borderSubtle) }
    static var checkbox: Color { Color(nsColor: .checkbox) }
    static var checkboxHover: Color { Color(nsColor: .checkboxHover) }
    static var selection: Color { Color(nsColor: .selection) }
    static var accent: Color { Color(nsColor: .accent) }
    static var danger: Color { Color(nsColor: .danger) }
    static var warning: Color { Color(nsColor: .warning) }
    static var today: Color { Color(nsColor: .today) }
    static var star: Color { Color(nsColor: .star) }
    static var starBorder: Color { Color(nsColor: .starBorder) }
}

extension ShadowToken {
    var nsColor: NSColor { ColorToken.srgb(rgb, alpha: alpha) }
}

extension View {
    /// The `shadow` token under a menu, a popover or a dialog. SwiftUI's
    /// shadow has no spread, so the second layer casts from the whole
    /// shape, not one drawn in by 16 points.
    func tokenShadow() -> some View {
        ShadowToken.layers.reduce(AnyView(self)) { view, layer in
            AnyView(view.shadow(color: Color(nsColor: layer.nsColor), radius: layer.blur / 2, y: layer.y))
        }
    }
}

extension NSAppearance {
    /// What sits on the light `selection` fill draws under this one
    /// (`spec/colors.md`, "On the selection"): a token drawn under it
    /// gives its `onSelection` value, in AppKit and in hosted SwiftUI
    /// alike. AppKit has no custom appearances and tells only four
    /// apart by name, so the marker is vibrant dark, which a light app
    /// never otherwise meets. A dark one does, inside every effect
    /// view (the search panel), so there it marks nothing: in dark the
    /// fill takes the theme's own inks and no row is set to this.
    static let onSelection = NSAppearance(named: .vibrantDark)

    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    /// This is the marker, in an app that is drawing light.
    fileprivate var marksSelection: Bool {
        name == .vibrantDark && NSApp?.effectiveAppearance.isDark == false
    }
}

extension NSColor {
    /// The colour as it reads on the `selection` fill: itself in dark,
    /// its on-selection value in light. For drawing code only.
    var onSelection: NSColor {
        guard !NSAppearance.currentDrawing().isDark else { return self }
        var resolved = self
        NSAppearance.onSelection?.performAsCurrentDrawingAppearance {
            resolved = NSColor(cgColor: cgColor) ?? self
        }
        return resolved
    }
}

extension NSColor {
    /// The colour as a row lit with the `selection` fill draws it,
    /// whatever appearance is current: for SwiftUI, which cannot put a
    /// subtree under `NSAppearance.onSelection` as an AppKit row is.
    /// In a dark app that appearance marks nothing and this is the
    /// dark value, which is what sits on the fill there.
    var selectionInk: NSColor {
        var resolved = self
        NSAppearance.onSelection?.performAsCurrentDrawingAppearance {
            resolved = NSColor(cgColor: cgColor) ?? self
        }
        return resolved
    }
}

extension EnvironmentValues {
    /// The view is on a row lit with the `selection` fill, and its
    /// tokens are to be the on-selection ones (`Color.ink`).
    @Entry var onSelection = false
}

extension Color {
    /// `token`, or what it is on the `selection` fill.
    static func ink(_ token: NSColor, onSelection: Bool) -> Color {
        Color(nsColor: onSelection ? token.selectionInk : token)
    }
}

extension DndListView {
    /// The wash under a right-clicked row outside the selection: a
    /// tint of `selection` (the web's `.row[data-menu-open]`).
    static let menuWashTint: CGFloat = 0.1

    /// The list's colours from the tokens, as the web's dnd takes them:
    /// the selection blue while the keys act here and a neutral fill
    /// once they don't, neither outlined (the web's are), the drop gap
    /// in `border`, the
    /// drag lift's shadow. `ground` is what the rows sit on, painted
    /// under each row of the drag stack.
    func applyTokens(ground: NSColor) {
        selectionColor = .selection
        lightSelectionAppearance = .onSelection
        dormantSelectionColor = .selectionDormant
        selectionBorderColor = nil
        dormantSelectionBorderColor = nil
        placeholderColor = .border
        menuOutlineColor = .accent
        menuWashColor = .selection
        self.menuWashAlpha = Self.menuWashTint
        dragBackgroundColor = ground
        badgeColor = .accent
        badgeTextColor = .surface1
        dragShadow = .token
    }
}

extension [DndShadow] {
    static var token: [DndShadow] {
        ShadowToken.layers.map {
            DndShadow(color: $0.nsColor.cgColor, radius: $0.blur / 2, y: $0.y, spread: $0.spread)
        }
    }
}
