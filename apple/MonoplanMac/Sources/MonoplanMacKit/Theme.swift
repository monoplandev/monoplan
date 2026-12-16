// The Theme preference: how the main window's sidebar is built. Pure
// data here; `MainSplitViewController` and the sidebar apply it.

import Foundation

public enum ThemePreference: String, CaseIterable, Equatable {
    /// A plain, opaque sidebar pane in the web nav's colour.
    case classic
    /// The system's Liquid Glass sidebar, floating over the window.
    case liquidGlass

    /// The `UserDefaults` key; absent or unknown reads as
    /// `.classic`. Written by the General pane's picker.
    public static let defaultsKey = "theme"

    public static func load(from defaults: UserDefaults = .standard) -> ThemePreference {
        guard let raw = defaults.string(forKey: defaultsKey) else { return .classic }
        return ThemePreference(rawValue: raw) ?? .classic
    }
}
