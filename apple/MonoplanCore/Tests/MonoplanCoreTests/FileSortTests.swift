import XCTest
@testable import MonoplanCore

final class FileSortTests: XCTestCase {
    private func entry(_ id: String, _ name: String, size: UInt64 = 1, at: Int64 = 0, doc: String? = nil) -> FileEntry {
        FileEntry(
            file: ItemFile(id: id, name: name, mime: "", size: size, createdAt: at, width: nil, height: nil),
            suffix: "", previewable: false, items: [], docId: doc)
    }

    private func ids(_ sort: FileSort, _ files: [FileEntry]) -> [String] {
        sort.sorted(files) { $0 == "team" ? "Team" : "Personal" }.map(\.file.id)
    }

    func testNamesReadAsTheFindersDo() {
        let files = [entry("ten", "scan 10"), entry("b", "Beta"), entry("two", "scan 2"), entry("a", "alpha")]
        XCTAssertEqual(ids(FileSort(.name), files), ["a", "b", "two", "ten"])
        XCTAssertEqual(ids(FileSort(.name, ascending: false), files), ["ten", "two", "b", "a"])
    }

    func testAddedAndSizeStartFromTheTop() {
        let files = [entry("a", "a", size: 5, at: 1), entry("b", "b", size: 9, at: 2), entry("c", "c", size: 1, at: 3)]
        XCTAssertEqual(ids(.newest, files), ["c", "b", "a"])
        XCTAssertEqual(ids(FileSort(.added, ascending: true), files), ["a", "b", "c"])
        XCTAssertEqual(ids(FileSort(.size), files), ["b", "a", "c"])
        XCTAssertEqual(ids(FileSort(.size, ascending: true), files), ["c", "a", "b"])
    }

    func testEqualFilesAreNewestFirstEitherWay() {
        let files = [
            entry("old", "x", at: 1, doc: "team"), entry("home", "x", at: 2), entry("new", "x", at: 3, doc: "team"),
            entry("also", "x", at: 3, doc: "team"),
        ]
        XCTAssertEqual(ids(FileSort(.workspace), files), ["home", "also", "new", "old"])
        XCTAssertEqual(ids(FileSort(.workspace, ascending: false), files), ["also", "new", "old", "home"])
        XCTAssertEqual(ids(FileSort(.name, ascending: false), files), ["also", "new", "home", "old"])
    }

    func testPickingAgainTurnsItRound() {
        let name = FileSort.newest.picking(.name)
        XCTAssertEqual(name, FileSort(.name, ascending: true))
        XCTAssertEqual(name.picking(.name), FileSort(.name, ascending: false))
        XCTAssertEqual(name.picking(.size), FileSort(.size, ascending: false))
        XCTAssertEqual(name.picking(.added), .newest)
    }

    func testStoredRoundTrip() {
        for key in FileSort.Key.allCases {
            for ascending in [true, false] {
                let sort = FileSort(key, ascending: ascending)
                XCTAssertEqual(FileSort(stored: sort.stored), sort)
            }
        }
        XCTAssertNil(FileSort(stored: "colour"))
        XCTAssertNil(FileSort(stored: ""))
    }
}
