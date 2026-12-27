import AppKit
import ApplicationServices
import CoreGraphics

/// Posts mouse events (move, click, drag, scroll) to macOS.
/// Needs Accessibility permission for this app.
@MainActor
final class Mouse {
    private var buttonDown = false
    private var clicks = 1
    private var lastUpTime: TimeInterval = 0
    private var lastUpPosition: CGPoint?
    private var scrollRemainder = CGPoint.zero
    private var deltaRemainder = CGPoint.zero
    private var trackedPosition: CGPoint?
    private var trackedTime: TimeInterval = 0
    private var displayRects: [CGRect] = []
    private var displayRectsTime: TimeInterval = 0

    // Rest of a path being played back (see play).
    private var pending: [CGPoint] = []
    private var pendingAbsolute = false
    private var playback: Task<Void, Never>?
    static let maxPath = 32                      // must match TrackpadView.maxPath on the iPad

    private let doubleClickTime: TimeInterval = 0.5
    private let doubleClickDistance: CGFloat = 8
    private let resyncTime: TimeInterval = 0.3   // after this long idle, re-read the real cursor

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func move(dx: Double, dy: Double) {
        finishPath()
        step(dx: dx, dy: dy)
    }

    /// Drawpad: jump to a spot on the main display (nx, ny from 0 to 1).
    func moveTo(nx: Double, ny: Double) {
        finishPath()
        jump(nx: nx, ny: ny)
    }

    /// Several samples from one iPad screen refresh, played back `interval`
    /// seconds apart. Posted all at once, macOS would merge them and fast curves
    /// would turn into polygons. Anything that arrives meanwhile finishes the
    /// path first, so clicks still land where the Pencil was.
    func play(_ points: [CGPoint], absolute: Bool, interval: Double) {
        finishPath()
        guard let first = points.first else { return }
        pending = Array(points.dropFirst())
        pendingAbsolute = absolute
        perform(first, absolute: absolute)
        guard !pending.isEmpty else { return }
        let wait = Duration.seconds(min(max(interval, 0.0005), 0.008))
        playback = Task { [weak self] in
            let clock = ContinuousClock()
            var next = clock.now
            while true {
                next += wait
                try? await clock.sleep(until: next, tolerance: .zero)
                guard !Task.isCancelled, let self, !self.pending.isEmpty else { return }
                self.perform(self.pending.removeFirst(), absolute: absolute)
            }
        }
    }

    private func finishPath() {
        playback?.cancel()
        playback = nil
        let rest = pending
        pending = []
        for point in rest { perform(point, absolute: pendingAbsolute) }
    }

    private func perform(_ point: CGPoint, absolute: Bool) {
        if absolute { jump(nx: point.x, ny: point.y) } else { step(dx: point.x, dy: point.y) }
    }

    private func step(dx: Double, dy: Double) {
        let p = position()
        let target = clamp(CGPoint(x: p.x + dx, y: p.y + dy))
        // Games read how far the mouse moved (delta), not where the cursor is,
        // and keep reading it while the cursor is hidden/locked or at a screen edge.
        deltaRemainder.x += dx
        deltaRemainder.y += dy
        let ddx = deltaRemainder.x.rounded(.towardZero)
        let ddy = deltaRemainder.y.rounded(.towardZero)
        deltaRemainder.x -= ddx
        deltaRemainder.y -= ddy
        post(buttonDown ? .leftMouseDragged : .mouseMoved, at: target, button: .left,
             delta: (Int64(ddx), Int64(ddy)))
    }

    private func jump(nx: Double, ny: Double) {
        let r = CGDisplayBounds(CGMainDisplayID())
        let target = CGPoint(x: r.minX + CGFloat(nx) * (r.width - 1),
                             y: r.minY + CGFloat(ny) * (r.height - 1))
        let p = position()
        post(buttonDown ? .leftMouseDragged : .mouseMoved, at: target, button: .left,
             delta: (Int64((target.x - p.x).rounded()), Int64((target.y - p.y).rounded())))
    }

    /// Width / height of the main display, sent to the iPad for the drawpad area.
    var mainDisplayAspect: Double {
        let r = CGDisplayBounds(CGMainDisplayID())
        return r.height > 0 ? Double(r.width / r.height) : 1.6
    }

    func down() {
        finishPath()
        guard !buttonDown else { return }
        let p = position()
        if let last = lastUpPosition, now - lastUpTime < doubleClickTime,
           hypot(p.x - last.x, p.y - last.y) <= doubleClickDistance {
            clicks = min(clicks + 1, 3)
        } else {
            clicks = 1
        }
        post(.leftMouseDown, at: p, button: .left, clicks: clicks)
        buttonDown = true
    }

    func up() {
        finishPath()
        guard buttonDown else { return }
        let p = position()
        post(.leftMouseUp, at: p, button: .left, clicks: clicks)
        buttonDown = false
        lastUpTime = now
        lastUpPosition = p
    }

    func click() {
        down()
        up()
    }

    func rightClick() {
        up()
        let p = position()
        post(.rightMouseDown, at: p, button: .right, clicks: 1)
        post(.rightMouseUp, at: p, button: .right, clicks: 1)
    }

    func scroll(dx: Double, dy: Double) {
        finishPath()
        scrollRemainder.x += dx
        scrollRemainder.y += dy
        let ix = Int32(scrollRemainder.x.rounded(.towardZero))
        let iy = Int32(scrollRemainder.y.rounded(.towardZero))
        scrollRemainder.x -= CGFloat(ix)
        scrollRemainder.y -= CGFloat(iy)
        guard ix != 0 || iy != 0 else { return }
        CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                wheel1: iy, wheel2: ix, wheel3: 0)?.post(tap: .cghidEventTap)
    }

    /// Lets go of the button (on disconnect, pause or quit).
    func release() {
        up()
    }

    // MARK: Helpers

    private func position() -> CGPoint {
        // During a stroke, use the position we last posted: asking macOS
        // between rapid events can return a stale location and cause jumps.
        if let p = trackedPosition, now - trackedTime < resyncTime { return p }
        return CGEvent(source: nil)?.location ?? .zero
    }

    private func post(_ type: CGEventType, at p: CGPoint, button: CGMouseButton, clicks: Int? = nil,
                      delta: (x: Int64, y: Int64)? = nil) {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: p, mouseButton: button) else { return }
        if let clicks {
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        }
        if let delta {
            event.setIntegerValueField(.mouseEventDeltaX, value: delta.x)
            event.setIntegerValueField(.mouseEventDeltaY, value: delta.y)
        }
        event.post(tap: .cghidEventTap)
        trackedPosition = p
        trackedTime = now
    }

    /// Keeps the cursor on a screen (nearest point if it would leave all of them).
    private func clamp(_ p: CGPoint) -> CGPoint {
        if now - displayRectsTime > 2 || displayRects.isEmpty {
            var count: UInt32 = 0
            var ids = [CGDirectDisplayID](repeating: 0, count: 16)
            if CGGetActiveDisplayList(16, &ids, &count) == .success {
                displayRects = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
            }
            displayRectsTime = now
        }
        var best = p
        var bestDistance = CGFloat.infinity
        for r in displayRects {
            let c = CGPoint(x: min(max(p.x, r.minX), r.maxX - 1), y: min(max(p.y, r.minY), r.maxY - 1))
            let d = hypot(c.x - p.x, c.y - p.y)
            if d == 0 { return p }
            if d < bestDistance { best = c; bestDistance = d }
        }
        return best
    }
}

@MainActor
enum Accessibility {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows macOS's "allow this app to control your computer" prompt.
    static func prompt() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// Asks macOS to forget this app's Accessibility permission. Best effort:
    /// macOS may still list the app until you remove it in System Settings.
    static func reset(bundleID: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        task.arguments = ["reset", "Accessibility", bundleID]
        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            print("Couldn't reset Accessibility permission:", error)
        }
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
