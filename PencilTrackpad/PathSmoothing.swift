import Foundation

/// Fills in the curve between Pencil hover positions. iPadOS reports hover only
/// once per screen refresh, so fast circles would otherwise become polygons.
enum PathSmoothing {
    static let sampleTime = 0.004            // aim for a point every 4 ms, like Pencil touches
    static let maxSteps = 4
    static let minDistance: CGFloat = 6      // shorter moves look fine as straight lines

    /// Points from `current` (not included) to `next` (always the last one),
    /// bending the way the movement was already turning. `previous` is the
    /// position before `current`; without it the result is just `next`.
    static func points(previous: CGPoint?, current: CGPoint, next: CGPoint, gap: Double) -> [CGPoint] {
        let step = CGPoint(x: next.x - current.x, y: next.y - current.y)
        let distance = hypot(step.x, step.y)
        let count = min(maxSteps, Int((gap / sampleTime).rounded()))
        guard let previous, count > 1, distance >= minDistance else { return [next] }

        let before = CGPoint(x: current.x - previous.x, y: current.y - previous.y)
        let beforeDistance = hypot(before.x, before.y)
        // Only smooth steady movement: not sharp corners, starts or stops.
        guard beforeDistance > distance / 3, beforeDistance < distance * 3,
              before.x * step.x + before.y * step.y > 0 else { return [next] }

        // Direction of travel at `current`, then a quadratic that ends exactly at `next`.
        let tangent = CGPoint(x: (before.x + step.x) / 2, y: (before.y + step.y) / 2)
        return (1...count).map { i in
            if i == count { return next }
            let t = CGFloat(i) / CGFloat(count)
            return CGPoint(x: current.x + tangent.x * t + (step.x - tangent.x) * t * t,
                           y: current.y + tangent.y * t + (step.y - tangent.y) * t * t)
        }
    }
}
