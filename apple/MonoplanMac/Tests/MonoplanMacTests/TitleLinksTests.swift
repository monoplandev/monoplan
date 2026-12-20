import AppKit
import SwiftUI
import XCTest
@testable import MonoplanMac

final class TitleLinksTests: XCTestCase {
    func testLinksUseUTF16RangesAndDropSentencePunctuation() {
        let title = "📝 See (https://example.org/a?q=1#b), then <http://localhost:3000/>."
        let expected = ["https://example.org/a?q=1#b", "http://localhost:3000/"]
        let links = TitleLink.find(in: title)
        XCTAssertEqual(links.map { $0.url.absoluteString }, expected)
        XCTAssertEqual(links.map { (title as NSString).substring(with: $0.range) }, expected)
        XCTAssertTrue(TitleLink.find(in: "example.org file:///tmp/a mailto:x@y.org https://...").isEmpty)
    }

    @MainActor
    func testWrappedLinksLeavePlainClicksToEditor() {
        _ = NSApplication.shared
        let layer = TitleLinkLayer(frame: NSRect(x: 0, y: 0, width: 110, height: 100))
        let title = "https://example.org/very/long/path/to/the/page"
        layer.configure(title, links: TitleLink.find(in: title))
        layer.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(layer.subviews.count, 1)
        XCTAssertNil(layer.hitTest(NSPoint(x: 30, y: 8)))
    }

    @MainActor
    func testCaretShowsOpenWithoutChangingSelectionOrText() throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 320, height: 60)
        let window = NSWindow(contentRect: rect, styleMask: .titled, backing: .buffered, defer: false)
        let title = "Visit https://example.org now"
        let host = NSHostingView(rootView: PanelTitle(text: title, autofocus: true) { _ in
            XCTFail("Moving the caret should not commit an edit")
        })
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        func findLayer(_ view: NSView) -> TitleLinkLayer? {
            if let layer = view as? TitleLinkLayer { return layer }
            return view.subviews.lazy.compactMap(findLayer).first
        }
        let layer = try XCTUnwrap(findLayer(host))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        for (selection, shown) in [(NSRange(location: 8, length: 0), true),
                                   (NSRange(location: 8, length: 2), false),
                                   (NSRange(location: 6, length: 0), true),
                                   (NSRange(location: 25, length: 0), false)] {
            editor.setSelectedRange(selection)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(layer.subviews.contains { $0 is FloatingListAnchor }, shown)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertEqual(editor.string, title)
            // Force a fresh layout and check the rendered heading, including
            // the focused state where the native editor owns the selection.
            if let manager = editor.textLayoutManager {
                manager.invalidateLayout(for: manager.documentRange)
            }
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try XCTUnwrap(bitmap.cgImage)
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            // More blue pixels than the caret or a short selection could supply.
            let count = stride(from: 0, to: image.width * image.height * 4, by: 4).filter {
                Int(bytes[$0 + 2]) - Int(bytes[$0]) > 80
            }.count
            XCTAssertGreaterThan(count, 100)
        }
    }
}
