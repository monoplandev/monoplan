// `AppearancePreference` applied: the whole app's appearance, so the
// tray menu, the windows and their sheets all agree. Set at launch from the saved preference and
// again from the General pane.

import AppKit
import SwiftUI
import MonoplanMacKit

extension AppearancePreference {
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    /// Save and apply.
    func activate() {
        save()
        NSApp.appearance = nsAppearance
    }

    static func applySaved() {
        NSApp.appearance = load().nsAppearance
    }
}

/// The sidebar rows' ink, which is not one token: the web's nav reads
/// in `text_primary` in light and `text_secondary` in dark (`.nav`,
/// `js/web/src/styles.css`); and their fills, which go by the theme.
/// Everything else takes its token directly
/// (`Tokens.swift`).
enum PaneColor {
    /// A sidebar row's label in the key window. On the
    /// Glass sidebar `text_primary` in dark too: the glass is
    /// lighter than `surface_nav`, and `text_secondary` reads weak on it.
    static func navText(_ theme: ThemePreference) -> NSColor {
        theme == .glass ? .textPrimary : navTextPaper
    }

    /// The same in a window that is not key: a step dimmer.
    static func navTextInactive(_ theme: ThemePreference) -> NSColor {
        theme == .glass ? .textSecondary : navTextInactivePaper
    }

    /// A sidebar row's glyph (a list's with no colour of its own): a
    /// step quieter than its label. The row shown has its glyph in the
    /// label's ink instead, as the web's.
    static func navIcon(_ theme: ThemePreference, active: Bool, selected: Bool) -> NSColor {
        guard active else { return .textMuted }
        if selected { return .textPrimary }
        return theme == .glass ? .textSecondary : navIconPaper
    }

    private static var navIconPaper: NSColor {
        TintedColors.color("navIconPaper") { { appearance, _ in appearance.isDark ? .textMuted : .textSecondary } }
    }

    private static var navTextPaper: NSColor {
        TintedColors.color("navTextPaper") { { appearance, _ in appearance.isDark ? .textSecondary : .textPrimary } }
    }

    private static var navTextInactivePaper: NSColor {
        TintedColors.color("navTextInactivePaper") { { appearance, _ in appearance.isDark ? .textMuted : .textSecondary } }
    }

    /// Under the nav row shown. Paper: `surface_active`, as the web
    /// nav's. Glass: a tint of `text_primary`, since an opaque
    /// surface a step from the nav's ground is lost on the glass, and
    /// neutral where the surfaces lean blue; darker than the glass in
    /// light, lighter in dark.
    static func navSelected(_ theme: ThemePreference) -> NSColor {
        theme == .glass ? navGlassSelected : .surfaceActive
    }

    /// Under the nav row the pointer is on: `surface_2`, or on the
    /// glass half the selected row's tint.
    static func navHover(_ theme: ThemePreference) -> NSColor {
        theme == .glass ? navGlassHover : .surface2
    }

    // Glass has lines of its own. The tokens' are opaque greys picked
    // against `surface_1`; on the see-through ground they can land on
    // the wrong side of it (darker than a dark ground). A tint of
    // the text's inks cannot: it is darker than the ground in light and
    // brighter in dark, whatever is behind the window. Paper keeps the
    // tokens.

    /// Glass's one line: between the window's panes (Paper's go by
    /// the appearance, `PaneSplitView`), between rows and across the
    /// item's panel. A tint of `text_muted`, the step past
    /// `text_secondary` on the way from the ink to the ground, so the
    /// line is quieter than any text (it was `text_primary` at 0.18
    /// until 2026-12-19, which stood out).
    static var glassDivider: NSColor { ColorToken.textMuted.tint(0.16) }

    /// Over Glass's material everywhere in the window, so what is
    /// behind it comes through quietened: `surface_1` at a half in
    /// light (white); in dark `surface_2` at 0.7, a dark cool grey
    /// where `surface_1` read as black.
    /// Tinted in its own right (`TintPreference.glassWash`).
    static var glassWash: NSColor {
        TintedColors.color("glassWash") {
            { appearance, tint in
                let dark = appearance.isDark
                return ColorToken.srgb(tint.glassWash(dark: dark), alpha: dark ? 0.7 : 0.5)
            }
        }
    }

    /// Under a hovered or focused field in the item's panel, a hovered
    /// control or a lit row on a pane: `surface_2`. On Glass a tint of
    /// `text_primary` near the nav's selected row's: `surface_2` is
    /// opaque, heavy on the see-through ground in light and the very
    /// colour of the wash in dark, where it vanished.
    static func shade(_ theme: ThemePreference) -> NSColor {
        theme == .glass ? glassShade : .surface2
    }

    /// Also a lit row on a floating list's glass (`FloatingList`),
    /// whatever the theme.
    static var glassShade: NSColor { ColorToken.shade(0.1) }

    /// Where dragged rows would land, in every theme: a tint, so darker
    /// than the ground in light and brighter in dark. `border`, the
    /// web's, is opaque: lost on Glass in light, darker than the ground
    /// in dark. On Paper in light the two look alike.
    static var dropGap: NSColor { ColorToken.shade(0.12) }

    /// A board lane's ground: `surface_lane`. On Glass a faint tint of
    /// `text_primary`: a step darker than the ground in light and a
    /// step brighter in dark, where `surface_lane` went the other way.
    /// The dark one is the stronger: a tint lighter on the dark ground.
    static func lane(_ theme: ThemePreference, dark: Bool) -> NSColor {
        guard theme == .glass else { return .surfaceLane }
        return dark ? glassLaneDark : glassLane
    }

    private static var glassLane: NSColor { ColorToken.textPrimary.tint(0.03) }
    private static var glassLaneDark: NSColor { ColorToken.textPrimary.tint(0.05) }

    /// A hairline between rows or across the item's panel:
    /// `border_subtle`, on Glass the panes' own line.
    static func rule(_ theme: ThemePreference) -> NSColor {
        theme == .glass ? glassDivider : .borderSubtle
    }

    /// An open checkbox's outline: `checkbox`, `checkbox_hover` under
    /// the pointer; on Glass tints.
    static func checkbox(_ theme: ThemePreference, hovered: Bool) -> NSColor {
        if theme == .glass { return hovered ? glassCheckboxHover : glassCheckbox }
        return hovered ? .checkboxHover : .checkbox
    }

    private static var glassCheckbox: NSColor { ColorToken.textPrimary.tint(0.45) }
    private static var glassCheckboxHover: NSColor { ColorToken.textPrimary.tint(0.65) }

    private static var navGlassSelected: NSColor { ColorToken.shade(0.14) }
    private static var navGlassHover: NSColor { ColorToken.shade(0.07) }
}

extension Color {
    /// `PaneColor.shade` under the theme in effect.
    static var paneShade: Color { Color(nsColor: PaneColor.shade(.load())) }
}

/// A pane's ground in the main window and in Settings, to the window's
/// edges. Paper:
/// `surface_1`. Glass: the system's sidebar material, see-through to
/// what is behind the window, under a wash that quiets it
/// (`PaneColor.glassWash`); the three panes' pieces of it meet as
/// one surface, with the split view's lines between them.
struct PaneGround: View {
    let theme: ThemePreference

    var body: some View {
        Group {
            if theme == .glass {
                Material().overlay(Color(nsColor: PaneColor.glassWash))
            } else {
                Color.surface1
            }
        }
        .ignoresSafeArea()
    }

    private struct Material: NSViewRepresentable {
        func makeNSView(context: Context) -> NSVisualEffectView {
            let view = NSVisualEffectView()
            view.material = .sidebar
            view.blendingMode = .behindWindow
            view.state = .followsWindowActiveState
            return view
        }

        func updateNSView(_ view: NSVisualEffectView, context: Context) {}
    }
}

/// A horizontal rule in the item's panel: `border_subtle`, just
/// perceptible.
struct PanelRule: View {
    @AppStorage(ThemePreference.defaultsKey) private var theme = ThemePreference.initial

    var body: some View {
        Rectangle().fill(Color(nsColor: PaneColor.rule(theme))).frame(height: 1)
    }
}
