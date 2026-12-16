import XCTest
@testable import MonoplanMacKit

final class ThemeTests: XCTestCase {
    func testAbsentOrUnknownReadsAsClassic() {
        let suite = "app.monoplan.mac.tests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        XCTAssertEqual(ThemePreference.load(from: d), .classic)
        d.set("brushedMetal", forKey: ThemePreference.defaultsKey)
        XCTAssertEqual(ThemePreference.load(from: d), .classic)
        d.set("liquidGlass", forKey: ThemePreference.defaultsKey)
        XCTAssertEqual(ThemePreference.load(from: d), .liquidGlass)
    }
}
