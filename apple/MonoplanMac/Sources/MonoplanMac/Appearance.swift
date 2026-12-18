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
/// `js/web/src/styles.css`). Everything else takes its token directly
/// (`Tokens.swift`).
enum PaneColor {
    /// A sidebar row's label and glyph in the key window.
    static let navText = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .textSecondary : .textPrimary
    }

    /// The same in a window that is not key: a step dimmer.
    static let navTextInactive = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .textMuted : .textSecondary
    }
}

/// A horizontal rule in the item's panel: `border_subtle`, just
/// perceptible.
struct PanelRule: View {
    var body: some View {
        Rectangle().fill(.borderSubtle).frame(height: 1)
    }
}
