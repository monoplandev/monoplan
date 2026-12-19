// The Theme preference: how the main window's sidebar is built. Pure
// data here; `MainSplitViewController` and the sidebar apply it.

import Foundation

public enum ThemePreference: String, CaseIterable, Equatable {
    /// Every pane on one see-through ground, the system's sidebar
    /// material ("Liquid Glass" until 2026-12-19).
    case glass
    /// A plain, opaque sidebar pane on the same ground as the list
    /// and the item panel (`surface_1`): one sheet across the window.
    case paper

    /// The theme of a Mac that has not picked one (Glass since
    /// 2026-12-19, Paper before).
    public static let initial = ThemePreference.glass

    /// The `UserDefaults` key; absent or unknown reads as
    /// `initial`. Written by the General pane's picker.
    public static let defaultsKey = "theme"

    public static func load(from defaults: UserDefaults = .standard) -> ThemePreference {
        guard let raw = defaults.string(forKey: defaultsKey) else { return initial }
        return ThemePreference(rawValue: raw) ?? initial
    }
}
