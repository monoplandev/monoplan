import MonoplanMacKit
import XCTest

final class QuickEntryShortcutTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "QuickEntryShortcutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func testUnsetIsTheDefault() {
        XCTAssertEqual(QuickEntryShortcut.load(from: defaults()), .defaultValue)
    }

    func testSavedRoundTrips() {
        let d = defaults()
        let shortcut = QuickEntryShortcut(
            keyCode: 45, modifiers: QuickEntryShortcut.command | QuickEntryShortcut.shift, key: "N")
        QuickEntryShortcut.save(shortcut, to: d)
        XCTAssertEqual(QuickEntryShortcut.load(from: d), shortcut)
    }

    func testClearedStaysCleared() {
        let d = defaults()
        QuickEntryShortcut.save(nil, to: d)
        XCTAssertNil(QuickEntryShortcut.load(from: d))
    }

    func testDisplayOrdersModifiersAsMenusDo() {
        let all = QuickEntryShortcut.command | QuickEntryShortcut.shift
            | QuickEntryShortcut.option | QuickEntryShortcut.control
        XCTAssertEqual(QuickEntryShortcut(keyCode: 45, modifiers: all, key: "N").display, "⌃⌥⇧⌘N")
        XCTAssertEqual(QuickEntryShortcut.defaultValue.display, "⌃⌥Space")
    }

    func testShiftAloneIsNotAcceptable() {
        XCTAssertFalse(QuickEntryShortcut.acceptable(modifiers: QuickEntryShortcut.shift))
        XCTAssertFalse(QuickEntryShortcut.acceptable(modifiers: 0))
        XCTAssertTrue(QuickEntryShortcut.acceptable(modifiers: QuickEntryShortcut.option))
    }

    func testMenuKey() {
        func menuKey(_ label: String) -> String? {
            QuickEntryShortcut(keyCode: 0, modifiers: QuickEntryShortcut.command, key: label).menuKey
        }
        XCTAssertEqual(QuickEntryShortcut.defaultValue.menuKey, " ")
        // Lowercase: an uppercase key equivalent means Shift as well.
        XCTAssertEqual(menuKey("N"), "n")
        XCTAssertEqual(menuKey("F"), "f")
        XCTAssertEqual(menuKey("F1"), "\u{F704}")
        XCTAssertEqual(menuKey("F12"), "\u{F70F}")
        XCTAssertEqual(menuKey("←"), "\u{F702}")
        XCTAssertNil(menuKey(""))
    }
}
