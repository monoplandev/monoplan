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
    /// A sidebar row's label and glyph in the key window. On the
    /// Liquid Glass sidebar `text_primary` in dark too: the glass is
    /// lighter than `surface_nav`, and `text_secondary` reads weak on it.
    static func navText(_ theme: ThemePreference) -> NSColor {
        theme == .liquidGlass ? .textPrimary : navTextClassic
    }

    /// The same in a window that is not key: a step dimmer.
    static func navTextInactive(_ theme: ThemePreference) -> NSColor {
        theme == .liquidGlass ? .textSecondary : navTextInactiveClassic
    }

    private static let navTextClassic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .textSecondary : .textPrimary
    }

    private static let navTextInactiveClassic = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .textMuted : .textSecondary
    }

    /// Under the nav row shown. Classic: `surface_active`, as the web
    /// nav's. Liquid Glass: a tint of `text_primary`, since an opaque
    /// surface a step from the nav's ground is lost on the glass, and
    /// neutral where the surfaces lean blue; darker than the glass in
    /// light, lighter in dark.
    static func navSelected(_ theme: ThemePreference) -> NSColor {
        theme == .liquidGlass ? navGlassSelected : .surfaceActive
    }

    /// Under the nav row the pointer is on: `surface_2`, or on the
    /// glass half the selected row's tint.
    static func navHover(_ theme: ThemePreference) -> NSColor {
        theme == .liquidGlass ? navGlassHover : .surface2
    }

    private static let navGlassSelected = ColorToken.textPrimary.tint(0.14)
    private static let navGlassHover = ColorToken.textPrimary.tint(0.07)
}

/// A horizontal rule in the item's panel: `border_subtle`, just
/// perceptible.
struct PanelRule: View {
    var body: some View {
        Rectangle().fill(.borderSubtle).frame(height: 1)
    }
}
