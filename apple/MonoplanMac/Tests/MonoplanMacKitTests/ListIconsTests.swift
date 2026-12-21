import XCTest
@testable import MonoplanMacKit

/// The list icon's stored form, as the web's `listIcons.test.ts`, and
/// the art against the web's set: an icon added there and not
/// regenerated here (`bun run gen:list-icons`) fails.
final class ListIconsTests: XCTestCase {
    private var root: URL {
        // Tests/MonoplanMacKitTests/<file> → the repo root.
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root
    }

    func testRoundTripsANameAndAColour() {
        XCTAssertEqual(ListIcon(stored: "svg:tree:green"), ListIcon(name: "tree", color: .green))
        XCTAssertEqual(ListIcon(name: "tree", color: .green).stored, "svg:tree:green")
        XCTAssertEqual(ListIcon(name: "dog").stored, "svg:dog")
    }

    func testTheDefaultClearsTheRegister() {
        XCTAssertNil(ListIcon(name: "file").stored)
        XCTAssertEqual(ListIcon(name: "file", color: .red).stored, "svg:file:red")
    }

    func testUnreadableValuesReadAsTheDefault() {
        for value in [nil, "", "🛒", "svg:nope", "svg:"] as [String?] {
            XCTAssertEqual(ListIcon(stored: value), .default, "\(value ?? "nil")")
        }
        XCTAssertEqual(ListIcon(stored: "svg:dog:mauve"), ListIcon(name: "dog"))
    }

    func testTheArtIsTheWebs() throws {
        let registry = try String(
            contentsOf: root.appendingPathComponent("js/web/src/listIcons.ts"), encoding: .utf8)
        let names = try NSRegularExpression(pattern: #"\{ name: "([a-z0-9-]+)", svg: "#)
            .matches(in: registry, range: NSRange(registry.startIndex..., in: registry))
            .map { String(registry[Range($0.range(at: 1), in: registry)!]) }
        XCTAssertEqual(ListIconArt.all.map(\.name), names)
        for (name, svg) in ListIconArt.all {
            let web = try String(
                contentsOf: root.appendingPathComponent("js/web/src/icons/list/\(name).svg"), encoding: .utf8)
            XCTAssertEqual(svg, web.trimmingCharacters(in: .whitespacesAndNewlines), name)
        }
    }

    /// The apps' copy of the acknowledgements is the repo's file.
    func testTheAcknowledgementsAreTheRepos() throws {
        let file = try String(contentsOf: root.appendingPathComponent("ACKNOWLEDGEMENTS.md"), encoding: .utf8)
        XCTAssertEqual(Acknowledgements.markdown, file.hasSuffix("\n") ? String(file.dropLast()) : file)
    }

    /// iOS draws them from its asset catalog: one image set a name.
    func testTheIOSImageSetsAreTheWebs() throws {
        let folder = root.appendingPathComponent("apple/MonoplanIOS/Monoplan/Assets.xcassets/ListIcons")
        let sets = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".imageset") }.sorted()
        XCTAssertEqual(sets, ListIconArt.all.map { "ListIcon-\($0.name).imageset" }.sorted())
        for (name, svg) in ListIconArt.all {
            let file = folder.appendingPathComponent("ListIcon-\(name).imageset/\(name).svg")
            let ios = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(ios.trimmingCharacters(in: .whitespacesAndNewlines), svg, name)
        }
    }
}
