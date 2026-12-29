import XCTest
@testable import MonoplanMacKit

final class TintTests: XCTestCase {
    private func contrast(_ a: Int, _ b: Int) -> Double {
        func luminance(_ hex: Int) -> Double {
            func linear(_ byte: Int) -> Double {
                let c = Double(byte & 0xff) / 255
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(hex >> 16) + 0.7152 * linear(hex >> 8) + 0.0722 * linear(hex)
        }
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    func testAbsentOrUnknownReadsAsLightCool() {
        let suite = "app.monoplan.mac.tests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        XCTAssertEqual(TintPreference.load(from: d), .lightCool)
        d.set("mauve", forKey: TintPreference.defaultsKey)
        XCTAssertEqual(TintPreference.load(from: d), .lightCool)
        d.set("pink", forKey: TintPreference.defaultsKey)
        XCTAssertEqual(TintPreference.load(from: d), .pink)
        d.removePersistentDomain(forName: suite)
    }

    func testLightCoolIsTheTable() {
        for token in ColorToken.allCases {
            // Dark's surfaces and lines are lighter; Dim cool has the table's.
            XCTAssertEqual(token.value(.dark, tint: .dimCool), token.dark)
            XCTAssertEqual(token.value(.light, tint: .lightCool), token.light)
            XCTAssertEqual(token.value(.onSelection, tint: .lightCool), token.onSelection)
        }
    }

    func testOKLabRoundTrips() {
        for token in ColorToken.allCases { XCTAssertEqual(OKLab(hex: token.light).hex, token.light) }
    }

    func testMeaningfulColoursKeepTheirHue() {
        for tint in TintPreference.allCases {
            for token in [ColorToken.danger, .warning, .today, .star, .listBlue] {
                XCTAssertEqual(token.value(.light, tint: tint), token.light)
                XCTAssertEqual(token.value(.dark, tint: tint), token.dark)
            }
        }
    }

    /// No tint may read much worse than the table it starts from.
    func testTextStaysReadable() {
        for tint in TintPreference.allCases {
            for setting in [ColorToken.Setting.dark, .light] {
                func check(_ ink: ColorToken, _ inkSetting: ColorToken.Setting, on ground: ColorToken) {
                    let was = contrast(ink.value(inkSetting, tint: .lightCool), ground.value(setting, tint: .lightCool))
                    let now = contrast(ink.value(inkSetting, tint: tint), ground.value(setting, tint: tint))
                    XCTAssertGreaterThan(now, was * 0.85, "\(ink) on \(ground), \(tint) \(setting): \(now), was \(was)")
                }
                // A dark app marks its selected rows only on a pastel.
                let on = setting == .light || tint.paleSelection ? ColorToken.Setting.onSelection : .dark
                for ink in [ColorToken.textPrimary, .textSecondary, .textMuted, .accent] { check(ink, setting, on: .surface1) }
                for ink in [ColorToken.textPrimary, .textSecondary] {
                    for fill in [ColorToken.selection, .selectionDormant] {
                        let now = contrast(ink.value(on, tint: tint), fill.value(setting, tint: tint))
                        // The table's own least: 2.67, light's dormant blue.
                        XCTAssertGreaterThan(now, 2.65, "\(ink) on \(fill), \(tint) \(setting): \(now)")
                    }
                }
            }
        }
    }

    /// Pink's grounds are neutral, so its shaded areas carry the pink,
    /// as light as the untinted ones.
    func testPinksShadedAreasArePink() {
        let pink = OKLab(hex: 0xffcff1).hue
        for setting in [ColorToken.Setting.dark, .light] {
            for token in [ColorToken.surface2, .surfaceActive] {
                let shade = OKLab(hex: token.value(setting, tint: .pink))
                XCTAssertEqual(shade.hue, pink, accuracy: 4)
                XCTAssertGreaterThan(shade.chroma, 0.014)
                XCTAssertEqual(shade.l, OKLab(hex: token.value(setting, tint: .lightCool)).l, accuracy: 0.005)
            }
        }
        for tint in TintPreference.allCases {
            for dark in [true, false] { XCTAssertEqual(tint.shadeInk(dark: dark) != nil, tint == .pink) }
        }
    }

    /// macOS 27's, in light: red, orange, yellow, green, purple, pink,
    /// graphite.
    private static let accents = [0xe0383e, 0xf7821b, 0xffc726, 0x62ba46, 0x953d96, 0xf74f9e, 0x8c8c8c]

    func testABlueSystemAccentLeavesTheTablesOwn() {
        for blue in [0x007aff, 0x0088ff, 0x0a84ff] { XCTAssertNil(TintPreference.accent(system: blue)) }
        for accent in Self.accents { XCTAssertEqual(TintPreference.accent(system: accent), accent) }
    }

    func testTheNeutralTintsTakeTheSystemsAccent() {
        for accent in Self.accents {
            for setting in ColorToken.Setting.allCases {
                for tint in TintPreference.allCases {
                    for token in ColorToken.allCases {
                        let was = token.value(setting, tint: tint), now = token.value(setting, tint: tint, accent: accent)
                        if !tint.takesSystemAccent { XCTAssertEqual(now, was) }
                        // As bright, so nothing reads worse.
                        XCTAssertLessThan(contrast(now, was), 1.03, "\(token) \(setting) \(tint)")
                    }
                    for token in [ColorToken.danger, .today, .star, .textPrimary] {
                        XCTAssertEqual(token.value(setting, tint: tint, accent: accent), token.value(setting, tint: tint))
                    }
                }
            }
            let fill = OKLab(hex: ColorToken.selection.value(.light, tint: .lightCool, accent: accent))
            let picked = OKLab(hex: accent)
            if picked.chroma < 0.01 {
                XCTAssertLessThan(fill.chroma, 0.01)
            } else {
                XCTAssertEqual(fill.hue, picked.hue, accuracy: 4)
            }
        }
    }

    /// A selected row draws its fill under its own appearance, so the
    /// fill has to be the same there as beside it.
    func testThePastelSelectionIsOneColour() {
        XCTAssertEqual(ColorToken.selection.value(.light, tint: .pink), 0xffcff1)
        for token in [ColorToken.selection, .selectionDormant] {
            XCTAssertEqual(Set(ColorToken.Setting.allCases.map { token.value($0, tint: .pink) }).count, 1)
        }
    }

    func testEveryTintIsItsOwn() {
        // Pink's grounds are Light cool's.
        for setting in [ColorToken.Setting.dark, .light] {
            for token in [ColorToken.surface1, .surfaceLane, .surfaceCard, .border] {
                XCTAssertEqual(token.value(setting, tint: .pink), token.value(setting, tint: .lightCool))
            }
            XCTAssertEqual(
                Set(TintPreference.allCases.map { ColorToken.surface1.value(setting, tint: $0) }).count,
                TintPreference.allCases.count - 1)
        }
        for dark in [true, false] {
            XCTAssertEqual(TintPreference.pink.glassWash(dark: dark), TintPreference.lightCool.glassWash(dark: dark))
            XCTAssertEqual(
                Set(TintPreference.allCases.map { $0.glassWash(dark: dark) }).count, TintPreference.allCases.count - 1)
        }
    }
}
