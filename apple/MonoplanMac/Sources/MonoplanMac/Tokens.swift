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
    /// Follows the appearance it is drawn under, and the tint.
    var nsColor: NSColor { tint(1) }

    /// The token at `amount` of its alpha, following the appearance
    /// and the tint as `nsColor` does. The tint in two ways: the colour
    /// looks it up whenever it is drawn, so one kept by AppKit needs
    /// only a redraw; and each tint has a colour object of its own, so
    /// SwiftUI, which draws again only what has changed, sees a change.
    func tint(_ amount: Double) -> NSColor {
        TintedColors.color("\(rawValue)@\(amount)") {
            func colors(_ setting: Setting) -> [TintPreference: NSColor] {
                Dictionary(uniqueKeysWithValues: TintPreference.allCases.map {
                    ($0, Self.srgb(value(setting, tint: $0), alpha: alpha * amount))
                })
            }
            let dark = colors(.dark), light = colors(.light), onSelection = colors(.onSelection)
            return { appearance, tint in
                let setting: Setting = appearance.marksSelection ? .onSelection : appearance.isDark ? .dark : .light
                if let accent = TintStore.shared.accentInEffect,
                   let color = TintedColors.accented(self, setting, accent, alpha: alpha * amount) {
                    return color
                }
                return (setting == .onSelection ? onSelection : setting == .dark ? dark : light)[tint]!
            }
        }
    }

    /// A shaded area on Glass: a tint of `text_primary`, or of the ink
    /// the colour tint has for it (`TintPreference.shadeInk`).
    static func shade(_ amount: Double) -> NSColor {
        TintedColors.color("shade@\(amount)") {
            { appearance, tint in
                guard !appearance.marksSelection, let ink = tint.shadeInk(dark: appearance.isDark) else {
                    return textPrimary.tint(amount)
                }
                return srgb(ink, alpha: amount)
            }
        }
    }

    static func srgb(_ hex: Int, alpha: Double) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }
}

/// The colours that follow the tint, each made once per tint (and per
/// system accent, where the tint takes it)
/// (`ColorToken.tint` says why).
enum TintedColors {
    typealias Resolve = (NSAppearance, TintPreference) -> NSColor

    private struct Key: Hashable {
        let name: String
        let tint: TintPreference
        let accent: Int?
    }

    private struct AccentKey: Hashable {
        let token: ColorToken
        let setting: ColorToken.Setting
        let accent: Int
        let alpha: Double
    }

    private static let lock = NSLock()
    private static var made: [Key: NSColor] = [:]
    private static var resolvers: [String: Resolve] = [:]
    private static var accents: [AccentKey: NSColor?] = [:]

    /// `token` under the system's accent; nil where it has no part in it.
    static func accented(
        _ token: ColorToken, _ setting: ColorToken.Setting, _ accent: Int, alpha: Double
    ) -> NSColor? {
        let key = AccentKey(token: token, setting: setting, accent: accent, alpha: alpha)
        lock.lock()
        defer { lock.unlock() }
        if let made = accents[key] { return made }
        let color = token.accented(setting, accent).map { ColorToken.srgb($0, alpha: alpha) }
        accents[key] = .some(color)
        return color
    }

    /// The colour called `name` under the tint in effect; `resolver` is
    /// asked for once.
    static func color(_ name: String, resolver: () -> Resolve) -> NSColor {
        let key = Key(name: name, tint: TintStore.shared.tint, accent: TintStore.shared.accentInEffect)
        lock.lock()
        defer { lock.unlock() }
        if let color = made[key] { return color }
        let resolve = resolvers[name] ?? resolver()
        resolvers[name] = resolve
        let color = NSColor(name: NSColor.Name("\(name)/\(key.tint.rawValue)/\(key.accent ?? -1)")) { appearance in
            resolve(appearance, TintStore.shared.tint)
        }
        made[key] = color
        return color
    }
}

extension NSColor {
    static var textPrimary: NSColor { ColorToken.textPrimary.nsColor }
    static var textSecondary: NSColor { ColorToken.textSecondary.nsColor }
    static var textMuted: NSColor { ColorToken.textMuted.nsColor }
    static var surface1: NSColor { ColorToken.surface1.nsColor }
    static var surfaceNav: NSColor { ColorToken.surfaceNav.nsColor }
    static var surfaceWeekend: NSColor { ColorToken.surfaceWeekend.nsColor }
    static var surfaceLane: NSColor { ColorToken.surfaceLane.nsColor }
    static var surfaceCard: NSColor { ColorToken.surfaceCard.nsColor }
    static var surfaceCardGlass: NSColor { ColorToken.surfaceCardGlass.nsColor }
    static var surface2: NSColor { ColorToken.surface2.nsColor }
    static var surfaceActive: NSColor { ColorToken.surfaceActive.nsColor }
    static var surface3: NSColor { ColorToken.surface3.nsColor }
    static var border: NSColor { ColorToken.border.nsColor }
    static var borderSubtle: NSColor { ColorToken.borderSubtle.nsColor }
    static var checkbox: NSColor { ColorToken.checkbox.nsColor }
    static var checkboxHover: NSColor { ColorToken.checkboxHover.nsColor }
    static var selection: NSColor { ColorToken.selection.nsColor }
    static var selectionDormant: NSColor { ColorToken.selectionDormant.nsColor }
    static var selectionControl: NSColor { ColorToken.selectionControl.nsColor }
    static var accent: NSColor { ColorToken.accent.nsColor }
    static var highlight: NSColor { ColorToken.highlight.nsColor }
    static var listMarker: NSColor { ColorToken.listMarker.nsColor }
    static var danger: NSColor { ColorToken.danger.nsColor }
    static var warning: NSColor { ColorToken.warning.nsColor }
    static var today: NSColor { ColorToken.today.nsColor }
    static var star: NSColor { ColorToken.star.nsColor }
    static var starBorder: NSColor { ColorToken.starBorder.nsColor }
    static var scrim: NSColor { ColorToken.scrim.nsColor }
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

    /// The same mark in a dark app, for a tint whose `selection` is
    /// pale and so wants dark inks: vibrant light, which a dark app
    /// never otherwise meets.
    private static let onPaleSelection = NSAppearance(named: .vibrantLight)

    /// What a selected row is set to in a light or dark list; nil where
    /// the theme's own inks read on the fill.
    static func onSelection(dark: Bool) -> NSAppearance? {
        guard dark else { return onSelection }
        return TintStore.shared.tint.paleSelection ? onPaleSelection : nil
    }

    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    /// This is the marker for the app as it is drawn, light or dark.
    fileprivate var marksSelection: Bool {
        switch name {
        case .vibrantDark: return NSApp?.effectiveAppearance.isDark == false
        case .vibrantLight: return NSApp?.effectiveAppearance.isDark == true
        default: return false
        }
    }
}

extension NSColor {
    /// The colour as it reads on the `selection` fill: its on-selection
    /// value where rows take one (`NSAppearance.onSelection(dark:)`),
    /// else itself. For drawing code only.
    var onSelection: NSColor {
        guard let marker = NSAppearance.onSelection(dark: NSAppearance.currentDrawing().isDark) else { return self }
        return resolved(under: marker)
    }

    /// The colour as a row lit with the `selection` fill draws it,
    /// whatever appearance is current: for SwiftUI, which cannot put a
    /// subtree under `NSAppearance.onSelection` as an AppKit row is.
    /// In a dark app that appearance marks nothing and this is the
    /// dark value, which is what sits on the fill there, unless the
    /// tint's selection is pale.
    var selectionInk: NSColor {
        let dark = NSApp?.effectiveAppearance.isDark == true
        guard let marker = NSAppearance.onSelection(dark: dark) ?? NSAppearance.onSelection else { return self }
        return resolved(under: marker)
    }

    private func resolved(under appearance: NSAppearance) -> NSColor {
        var resolved = self
        appearance.performAsCurrentDrawingAppearance {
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
    /// a tint (`PaneColor.dropGap`), the drag lift's shadow. `ground` is what the rows sit on, painted
    /// under each row of the drag stack.
    func applyTokens(ground: NSColor) {
        selectionColor = .selection
        lightSelectionAppearance = .onSelection
        darkSelectionAppearance = .onSelection(dark: true)
        dormantSelectionColor = .selectionDormant
        selectionBorderColor = nil
        dormantSelectionBorderColor = nil
        placeholderColor = PaneColor.dropGap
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
