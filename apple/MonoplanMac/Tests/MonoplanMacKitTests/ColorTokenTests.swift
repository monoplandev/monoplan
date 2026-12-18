import XCTest
@testable import MonoplanMacKit

/// The tokens against the table in `spec/colors.md`: a value changed
/// in one and not the other fails here.
final class ColorTokenTests: XCTestCase {
    private struct Row {
        var dark: String
        var light: String
    }

    private func specRows() throws -> [String: Row] {
        // Tests/MonoplanMacKitTests/<file> → the repo root.
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let text = try String(contentsOf: root.appendingPathComponent("spec/colors.md"), encoding: .utf8)
        var rows: [String: Row] = [:]
        for line in text.split(separator: "\n") where line.hasPrefix("| `") {
            let cells = line.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "`", with: "") }
            guard cells.count >= 4 else { continue }
            rows[cells[1]] = Row(dark: cells[2], light: cells[3] == "same" ? cells[2] : cells[3])
        }
        return rows
    }

    /// `#abc`, `#aabbcc` or `#aabbccdd` as `0xRRGGBB` and an alpha.
    private func parse(_ hex: String) -> (rgb: Int, alpha: Double)? {
        guard hex.hasPrefix("#") else { return nil }
        var digits = String(hex.dropFirst())
        if digits.count == 3 { digits = digits.map { "\($0)\($0)" }.joined() }
        guard digits.count == 6 || digits.count == 8, let value = Int(digits, radix: 16) else { return nil }
        return digits.count == 6 ? (value, 1) : (value >> 8, Double(value & 0xff) / 255)
    }

    func testEveryTokenMatchesTheSpec() throws {
        let rows = try specRows()
        for token in ColorToken.allCases {
            let row = try XCTUnwrap(rows[token.rawValue], "\(token.rawValue) is not in spec/colors.md")
            let dark = try XCTUnwrap(parse(row.dark), "\(token.rawValue) dark: \(row.dark)")
            let light = try XCTUnwrap(parse(row.light), "\(token.rawValue) light: \(row.light)")
            XCTAssertEqual(token.dark, dark.rgb, "\(token.rawValue) dark")
            XCTAssertEqual(token.light, light.rgb, "\(token.rawValue) light")
            XCTAssertEqual(token.alpha, dark.alpha, accuracy: 0.001, "\(token.rawValue) alpha")
            XCTAssertEqual(token.alpha, light.alpha, accuracy: 0.001, "\(token.rawValue) alpha")
        }
    }

    func testEverySpecColourIsAToken() throws {
        let named = Set(ColorToken.allCases.map(\.rawValue))
        let missing = try specRows().keys.filter { !named.contains($0) && $0 != "shadow" }
        XCTAssertEqual(missing, [])
    }

    func testShadowMatchesTheSpec() throws {
        let spec = try XCTUnwrap(specRows()["shadow"]).dark
        let written = ShadowToken.layers.map { layer -> String in
            let spread = layer.spread == 0 ? "" : " \(Int(layer.spread))px"
            let alpha = String(format: "%02x", Int((layer.alpha * 255).rounded()))
            return "0 \(Int(layer.y))px \(Int(layer.blur))px\(spread) #\(String(format: "%06x", layer.rgb))\(alpha)"
        }.joined(separator: ", ")
        XCTAssertEqual(written, spec)
    }
}
