import XCTest
@testable import MonoplanMacKit

final class ThemeTests: XCTestCase {
    func testAbsentOrUnknownReadsAsGlass() {
        let suite = "app.monoplan.mac.tests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        XCTAssertEqual(ThemePreference.load(from: d), .glass)
        d.set("brushedMetal", forKey: ThemePreference.defaultsKey)
        XCTAssertEqual(ThemePreference.load(from: d), .glass)
        d.set("paper", forKey: ThemePreference.defaultsKey)
        XCTAssertEqual(ThemePreference.load(from: d), .paper)
        d.removePersistentDomain(forName: suite)
    }
}
