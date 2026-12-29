// The quick entry's keyboard shortcut (spec/quick-entry.md): a device
// setting held in `UserDefaults`, registered system-wide by the app
// (`GlobalHotKey`). Pure data here so it can be tested: the key code
// and the modifiers are Carbon's (`RegisterEventHotKey` takes them as
// they are stored), written out below rather than imported, as the Kit
// is Foundation-only.

import Foundation

public struct QuickEntryShortcut: Codable, Equatable, Sendable {
    /// The virtual key code (`kVK_*`), layout-independent.
    public var keyCode: UInt32
    /// Carbon modifier bits: `cmdKey`, `shiftKey`, `optionKey`, `controlKey`.
    public var modifiers: UInt32
    /// The key's label as typed when it was recorded ("Space", "N"),
    /// for display: the code alone does not say what the layout prints.
    public var key: String

    public init(keyCode: UInt32, modifiers: UInt32, key: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.key = key
    }

    public static let command: UInt32 = 0x0100
    public static let shift: UInt32 = 0x0200
    public static let option: UInt32 = 0x0800
    public static let control: UInt32 = 0x1000

    /// ⌃⌥Space.
    public static let defaultValue = QuickEntryShortcut(
        keyCode: 49, modifiers: control | option, key: "Space")

    /// The `UserDefaults` key. Absent is the default; an empty value is
    /// "no shortcut", so turning it off survives a relaunch.
    public static let key = "quickEntryShortcut"

    /// The shortcut this Mac has, nil when it was cleared.
    public static func load(from defaults: UserDefaults = .standard) -> QuickEntryShortcut? {
        guard let data = defaults.data(forKey: key) else { return defaultValue }
        if data.isEmpty { return nil }
        return (try? JSONDecoder().decode(QuickEntryShortcut.self, from: data)) ?? defaultValue
    }

    public static func save(_ shortcut: QuickEntryShortcut?, to defaults: UserDefaults = .standard) {
        let data = shortcut.flatMap { try? JSONEncoder().encode($0) } ?? Data()
        defaults.set(data, forKey: key)
    }

    /// A global shortcut needs ⌘, ⌃ or ⌥: Shift alone, or no modifier,
    /// would take a key away from typing everywhere.
    public static func acceptable(modifiers: UInt32) -> Bool {
        modifiers & (command | control | option) != 0
    }

    /// The key as an `NSMenuItem.keyEquivalent`, from its label; nil for
    /// a label with no such form.
    public var menuKey: String? {
        // AppKit's function-key characters (`NSUpArrowFunctionKey` on).
        let named = [
            "Space": " ", "↩": "\r", "⇥": "\t", "⌫": "\u{8}", "⎋": "\u{1b}", "⌦": "\u{F728}",
            "↑": "\u{F700}", "↓": "\u{F701}", "←": "\u{F702}", "→": "\u{F703}",
        ]
        if let character = named[key] { return character }
        if key.count == 1 { return key.lowercased() }
        if key.hasPrefix("F"), let number = UInt32(key.dropFirst()), (1...35).contains(number) {
            return UnicodeScalar(0xF703 + number).map { String(Character($0)) }
        }
        return nil
    }

    /// As menus write it: ⌃⌥⇧⌘ then the key.
    public var display: String {
        var text = ""
        if modifiers & Self.control != 0 { text += "⌃" }
        if modifiers & Self.option != 0 { text += "⌥" }
        if modifiers & Self.shift != 0 { text += "⇧" }
        if modifiers & Self.command != 0 { text += "⌘" }
        return text + key
    }
}
