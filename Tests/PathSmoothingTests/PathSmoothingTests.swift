import Foundation
import XCTest
@testable import PathSmoothing

final class PathSmoothingTests: XCTestCase {
    private let frame = 1.0 / 60

    /// Largest gap between a true circle and the line drawn through `points`.
    private func error(_ points: [CGPoint], radius: CGFloat) -> CGFloat {
        zip(points, points.dropFirst()).flatMap { a, b in
            (0...10).map { i -> CGFloat in
                let t = CGFloat(i) / 10
                return abs(radius - hypot(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t))
            }
        }.max() ?? 0
    }

    func testFastCircleIsMuchRounder() {
        // Four turns a second, seen 60 times a second: a 15-sided polygon.
        let radius: CGFloat = 100
        let hover = (0..<30).map { i -> CGPoint in
            let a = Double(i) * 2 * .pi * 4 * frame
            return CGPoint(x: radius * CGFloat(cos(a)), y: radius * CGFloat(sin(a)))
        }
        var smooth = [hover[1]]
        for i in 2..<hover.count {
            smooth += PathSmoothing.points(previous: hover[i - 2], current: hover[i - 1], next: hover[i], gap: frame)
        }
        XCTAssertEqual(smooth.count, 1 + 28 * 4)
        XCTAssertLessThan(error(smooth, radius: radius), error(hover, radius: radius) / 3)
    }

    func testAlwaysEndsAtTheRealPosition() {
        let next = CGPoint(x: 20, y: 12)
        let points = PathSmoothing.points(previous: CGPoint(x: -10, y: 0), current: .zero, next: next, gap: frame)
        XCTAssertEqual(points.last, next)
        XCTAssertEqual(points.count, 4)
    }

    func testStraightLineStaysStraight() {
        let points = PathSmoothing.points(previous: CGPoint(x: -20, y: 0), current: .zero,
                                          next: CGPoint(x: 20, y: 0), gap: frame)
        for p in points { XCTAssertEqual(p.y, 0, accuracy: 1e-9) }
        XCTAssertEqual(points.map(\.x), points.map(\.x).sorted())
    }

    func testLeavesCornersSlowMovesAndFirstMovesAlone() {
        let next = CGPoint(x: 20, y: 0)
        XCTAssertEqual(PathSmoothing.points(previous: nil, current: .zero, next: next, gap: frame), [next])
        XCTAssertEqual(PathSmoothing.points(previous: CGPoint(x: 20, y: 5), current: .zero, next: next, gap: frame), [next])
        let near = CGPoint(x: 2, y: 0)
        XCTAssertEqual(PathSmoothing.points(previous: CGPoint(x: -2, y: 0), current: .zero, next: near, gap: frame), [near])
    }
}
