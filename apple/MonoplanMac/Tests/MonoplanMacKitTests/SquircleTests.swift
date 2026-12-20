import CoreGraphics
import XCTest
@testable import MonoplanMacKit

/// The checkbox's squircle, against the web's path for the same box
/// (`FILL` in `js/web/src/TaskCheck.tsx`: a 15-unit box, radius 6.3).
final class SquircleTests: XCTestCase {
    private let box = CGRect(x: 0, y: 0, width: 15, height: 15)

    private func elements(_ path: CGPath) -> [(CGPathElementType, [CGPoint])] {
        var out: [(CGPathElementType, [CGPoint])] = []
        path.applyWithBlock { element in
            let e = element.pointee
            let count: Int
            switch e.type {
            case .moveToPoint, .addLineToPoint: count = 1
            case .addQuadCurveToPoint: count = 2
            case .addCurveToPoint: count = 3
            default: count = 0
            }
            out.append((e.type, (0..<count).map { e.points[$0] }))
        }
        return out
    }

    private func assertNear(_ a: CGPoint, _ b: CGPoint, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: 0.002, file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: 0.002, file: file, line: line)
    }

    func testStartsAndCurvesAsTheWebPath() {
        let path = Squircle.path(in: box, radius: 15 * 0.42)
        let parts = elements(path)
        // M7.5 0 c1.115 0 1.672 0 2.139 0.07
        XCTAssertEqual(parts.first?.0, .moveToPoint)
        assertNear(parts[0].1[0], CGPoint(x: 7.5, y: 0))
        XCTAssertEqual(parts[1].0, .addCurveToPoint)
        assertNear(parts[1].1[0], CGPoint(x: 8.615, y: 0))
        assertNear(parts[1].1[1], CGPoint(x: 9.172, y: 0))
        assertNear(parts[1].1[2], CGPoint(x: 9.639, y: 0.07))
    }

    func testFillsTheBoxExactly() {
        let bounds = Squircle.path(in: box, radius: 15 * 0.42).boundingBoxOfPath
        XCTAssertEqual(bounds.minX, 0, accuracy: 0.001)
        XCTAssertEqual(bounds.minY, 0, accuracy: 0.001)
        XCTAssertEqual(bounds.maxX, 15, accuracy: 0.001)
        XCTAssertEqual(bounds.maxY, 15, accuracy: 0.001)
    }

    func testCutsTheCornersAndKeepsEverySide() {
        // All four corners are cut (the turns are right), and the middle
        // of every side is inside.
        let path = Squircle.path(in: box, radius: 15 * 0.42)
        XCTAssertFalse(path.contains(CGPoint(x: 0.3, y: 0.3)))
        XCTAssertFalse(path.contains(CGPoint(x: 14.7, y: 14.7)))
        XCTAssertTrue(path.contains(CGPoint(x: 7.5, y: 0.1)))
        XCTAssertTrue(path.contains(CGPoint(x: 14.9, y: 7.5)))
        XCTAssertTrue(path.contains(CGPoint(x: 7.5, y: 14.9)))
        XCTAssertTrue(path.contains(CGPoint(x: 0.1, y: 7.5)))
    }
}
