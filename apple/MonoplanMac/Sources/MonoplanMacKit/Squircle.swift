import CoreGraphics
import Foundation

/// A squircle: a square with smoothed corners, the curvature easing in
/// along each side instead of starting abruptly where a circular corner
/// does. The checkbox's shape, the same path the web draws
/// (`js/web/src/TaskCheck.tsx`): Figma's corner smoothing, which at 60%
/// is the usual stand-in for Apple's continuous corners.
///
/// Each corner is a cubic, a circular arc and a cubic; how much of the
/// corner each takes is Figma's (the open-source `figma-squircle`
/// algorithm). The smoothing is cut back where the side is too short to
/// hold it, as Figma does, so a radius near half the side still draws.
public enum Squircle {
    /// The path of a square `rect` (its shorter side if not square) with
    /// corners of `radius`, in the rect's own coordinates. Symmetric
    /// both ways, so it reads the same with y up or y down.
    public static func path(in rect: CGRect, radius: CGFloat, smoothing: CGFloat = 0.6) -> CGPath {
        let side = min(rect.width, rect.height)
        let square = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        let path = CGMutablePath()
        let r = min(max(radius, 0), side / 2)
        guard r > 0 else {
            path.addRect(square)
            return path
        }
        let budget = side / 2
        let smooth = min(smoothing, budget / r - 1)
        let p = min((1 + smooth) * r, budget)
        let arcMeasure = 90 * (1 - smooth)
        let arcLength = sin(radians(arcMeasure / 2)) * r * 2.squareRoot()
        let alpha = (90 - arcMeasure) / 2
        let p3ToP4 = r * tan(radians(alpha / 2))
        let beta = 45 * smooth
        let c = p3ToP4 * cos(radians(beta))
        let d = c * tan(radians(beta))
        let b = (p - arcLength - c - d) / 3
        let a = 2 * b

        // The top-right corner in offsets from the square's middle, with
        // y growing towards the bottom edge (the top edge is at -h). The
        // other three are it turned a quarter at a time about the middle.
        let h = side / 2
        let start = CGPoint(x: h - p, y: -h)
        let c1a = CGPoint(x: start.x + a, y: start.y)
        let c1b = CGPoint(x: start.x + a + b, y: start.y)
        let arcStart = CGPoint(x: start.x + a + b + c, y: start.y + d)
        let arcEnd = CGPoint(x: arcStart.x + arcLength, y: arcStart.y + arcLength)
        let c2a = CGPoint(x: arcEnd.x + d, y: arcEnd.y + c)
        let c2b = CGPoint(x: arcEnd.x + d, y: arcEnd.y + b + c)
        let end = CGPoint(x: h, y: -h + p)
        let centre = CGPoint(x: h - r, y: -h + r)
        let from = atan2(arcStart.y - centre.y, arcStart.x - centre.x)
        let to = atan2(arcEnd.y - centre.y, arcEnd.x - centre.x)

        let mid = CGPoint(x: square.midX, y: square.midY)
        for quarter in 0..<4 {
            // A quarter turn takes (x, y) to (-y, x): with y down, the
            // top-right corner to the bottom-right, and so on round.
            func turned(_ q: CGPoint) -> CGPoint {
                var q = q
                for _ in 0..<quarter { q = CGPoint(x: -q.y, y: q.x) }
                return CGPoint(x: mid.x + q.x, y: mid.y + q.y)
            }
            let turn = CGFloat(quarter) * .pi / 2
            if quarter == 0 { path.move(to: turned(start)) } else { path.addLine(to: turned(start)) }
            path.addCurve(to: turned(arcStart), control1: turned(c1a), control2: turned(c1b))
            path.addArc(
                center: turned(centre), radius: r, startAngle: from + turn, endAngle: to + turn,
                clockwise: false)
            path.addCurve(to: turned(end), control1: turned(c2a), control2: turned(c2b))
        }
        path.closeSubpath()
        return path
    }

    private static func radians(_ degrees: CGFloat) -> CGFloat { degrees * .pi / 180 }
}
