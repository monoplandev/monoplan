import XCTest
@testable import MonoplanMacKit

final class TitleLinkTests: XCTestCase {
    func testLinksUseUTF16RangesAndDropSentencePunctuation() {
        let title = "📝 See (https://example.org/a?q=1#b), then <http://localhost:3000/>."
        let expected = ["https://example.org/a?q=1#b", "http://localhost:3000/"]
        let links = TitleLink.find(in: title)
        XCTAssertEqual(links.map { $0.url.absoluteString }, expected)
        XCTAssertEqual(links.map { (title as NSString).substring(with: $0.range) }, expected)
        XCTAssertTrue(TitleLink.find(in: "example.org file:///tmp/a mailto:x@y.org https://...").isEmpty)
    }
}
