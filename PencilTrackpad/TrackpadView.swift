import SwiftUI
import UIKit

/// SwiftUI wrapper for the full-screen input surface.
struct TrackpadRepresentable: UIViewRepresentable {
    let link: MacLink

    func makeUIView(context: Context) -> TrackpadView {
        let view = TrackpadView()
        view.link = link
        link.onReset = { [weak view] in view?.resetInput() }
        return view
    }

    func updateUIView(_ uiView: TrackpadView, context: Context) {
        uiView.setNeedsLayout()          // e.g. the Mac's screen shape arrived: redraw the drawpad area
    }
}

/// Turns Apple Pencil and finger input into mouse messages for the Mac.
///
/// Gestures (same as the web version):
/// - Pencil or one finger: slide to move, tap to click
/// - Pencil in drag mode: press harder to hold the button (drag)
/// - Pencil in hover mode: hover to move, touch to click/drag
/// - Two fingers: drag to scroll, tap to right-click
final class TrackpadView: UIView {
    weak var link: MacLink?

    private struct Contact {
        var last: CGPoint
        let t0: CFTimeInterval
        var moved: CGFloat
        let isPencil: Bool
    }

    private struct TwoFinger {
        let start: CFTimeInterval
        var moved: CGFloat = 0
        var maxFingers = 0
    }

    private let tapTime: CFTimeInterval = 0.25
    private let tapDistance: CGFloat = 10
    private let palmWindow: CFTimeInterval = 0.6      // ignore fingers this soon after Pencil use

    private var contacts: [ObjectIdentifier: Contact] = [:]
    private var twoFinger: TwoFinger?
    private var buttonDown = false
    private var dragLocked = false              // button held by a Pencil gesture until the next one
    private var hoverSeen = false
    private var hoverLast: CGPoint?
    private var hoverT: CFTimeInterval = 0
    private var lastPencil: CFTimeInterval = 0

    // Movement is batched and sent once per screen refresh.
    private var moveX = 0.0, moveY = 0.0, scrollX = 0.0, scrollY = 0.0
    private var velocity = 0.0                         // smoothed, points per ms
    private var lastMoveT: CFTimeInterval = 0
    private var displayLink: CADisplayLink?

    private var defaults: UserDefaults { .standard }
    private var mode: String { defaults.string(forKey: "mode") ?? "auto" }
    private var hoverMode: Bool { mode == "hover" || (mode == "auto" && hoverSeen) }
    /// Drawpad: each spot on the iPad maps to a fixed spot on the Mac's main display.
    private var absolute: Bool { defaults.string(forKey: "positioning") == "absolute" }
    private var pendingAbs: CGPoint?            // 0…1 position waiting to be sent
    private let areaLayer = CAShapeLayer()      // outline of the drawpad area
    private var fingerCount: Int { contacts.values.filter { !$0.isPencil }.count }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        // Pencil hover (iPads that support it). Note: a connected trackpad or
        // mouse pointer also produces hover events.
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        hover.cancelsTouchesInView = false
        addGestureRecognizer(hover)
        // Apple Pencil squeeze (Pencil Pro) and double-tap (Pencil Pro / 2nd gen).
        if #available(iOS 17.5, *) {
            addInteraction(UIPencilInteraction(delegate: self))
        }
        areaLayer.fillColor = UIColor.clear.cgColor
        areaLayer.strokeColor = UIColor.white.withAlphaComponent(0.22).cgColor
        areaLayer.lineWidth = 1.5
        areaLayer.lineDashPattern = [8, 6]
        layer.addSublayer(areaLayer)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged),
                                               name: UserDefaults.didChangeNotification, object: nil)
    }

    @objc private func settingsChanged() {
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        areaLayer.frame = bounds
        areaLayer.path = absolute ? UIBezierPath(roundedRect: activeArea, cornerRadius: 12).cgPath : nil
        CATransaction.commit()
    }

    /// The part of the iPad that maps to the Mac's screen. With "keep proportions"
    /// it has the screen's shape; "area size" shrinks it (centred) so a smaller
    /// patch covers the whole screen. Touches outside it pin to its edge.
    private var activeArea: CGRect {
        let b = bounds
        guard b.width > 0, b.height > 0 else { return b }
        var r = b
        if defaults.bool(forKey: "keepAspect"), let a = link?.displayAspect, a > 0 {
            if b.width / b.height > a {
                let w = b.height * a
                r = CGRect(x: b.midX - w / 2, y: b.minY, width: w, height: b.height)
            } else {
                let h = b.width / a
                r = CGRect(x: b.minX, y: b.midY - h / 2, width: b.width, height: h)
            }
        }
        let size = CGFloat(min(max(defaults.double(forKey: "areaSize"), 0.3), 1))
        let w = r.width * size, h = r.height * size
        return CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
    }

    private func queueAbs(_ p: CGPoint) {
        let r = activeArea
        guard r.width > 0, r.height > 0 else { return }
        pendingAbs = CGPoint(x: min(max((p.x - r.minX) / r.width, 0), 1),
                             y: min(max((p.y - r.minY) / r.height, 0), 1))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        displayLink?.invalidate()
        displayLink = nil
        if window != nil {
            let dl = CADisplayLink(target: self, selector: #selector(flush))
            dl.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            dl.add(to: .main, forMode: .common)
            displayLink = dl
        }
    }

    func resetInput() {
        contacts.removeAll()
        twoFinger = nil
        buttonDown = false
        dragLocked = false
        link?.dragLocked = false
        hoverLast = nil
        moveX = 0; moveY = 0; scrollX = 0; scrollY = 0
        pendingAbs = nil
        resetVelocity()
    }

    // MARK: Hover

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        let now = CACurrentMediaTime()
        let p = recognizer.location(in: self)
        switch recognizer.state {
        case .began, .changed:
            if !hoverSeen {
                hoverSeen = true
                link?.hoverDetected = true
            }
            lastPencil = now
            if now - hoverT > 0.12 {                   // came back into range: don't jump
                hoverLast = nil
                resetVelocity()
            }
            hoverT = now
            if absolute {
                if hoverMode, contacts.isEmpty, link?.isReady == true { queueAbs(p) }
            } else if let last = hoverLast, hoverMode, contacts.isEmpty, link?.isReady == true {
                queueMove(p.x - last.x, p.y - last.y, at: now)
            }
            hoverLast = p
        default:
            hoverLast = nil
        }
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let link else { return }
        guard link.isReady else {
            link.userTapped()
            return
        }
        let now = CACurrentMediaTime()
        for touch in touches {
            let isPencil = touch.type == .pencil
            if !isPencil && now - lastPencil < palmWindow { continue }   // palm rejection
            contacts[ObjectIdentifier(touch)] = Contact(last: touch.location(in: self), t0: now,
                                                        moved: 0, isPencil: isPencil)
            resetVelocity()
            if absolute && twoFinger == nil && (isPencil || fingerCount == 1) {
                queueAbs(touch.location(in: self))       // drawpad: jump to where you touched
            }
            if isPencil {
                lastPencil = now
                hoverLast = nil
                if hoverMode { setButton(true) }          // hover mode: touching = button down
            } else if fingerCount >= 2 {
                if twoFinger == nil {
                    twoFinger = TwoFinger(start: now)
                    moveX = 0; moveY = 0
                    if !dragLocked { setButton(false) }
                }
                if var g = twoFinger {
                    g.maxFingers = max(g.maxFingers, fingerCount)
                    twoFinger = g
                }
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = CACurrentMediaTime()
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard var c = contacts[id] else { continue }
            let p = touch.location(in: self)
            let dx = p.x - c.last.x, dy = p.y - c.last.y
            c.last = p
            c.moved += hypot(dx, dy)
            contacts[id] = c
            if c.isPencil { lastPencil = now }

            if twoFinger != nil {
                if !c.isPencil {
                    let n = CGFloat(max(1, fingerCount))
                    queueScroll(dx / n, dy / n)
                    twoFinger?.moved += hypot(dx, dy)
                }
                continue
            }

            if absolute {
                queueAbs(p)
            } else {
                queueMove(dx, dy, at: now)
            }
            if c.isPencil && !hoverMode {                // drag mode: press harder to hold
                let pressure = touch.maximumPossibleForce > 0
                    ? Double(touch.force / touch.maximumPossibleForce) : 0
                let threshold = defaults.double(forKey: "pressure")
                if !buttonDown && pressure >= threshold {
                    setButton(true)
                } else if buttonDown && !dragLocked && pressure < threshold * 0.6 {
                    setButton(false)
                }
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        end(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        end(touches, cancelled: true)
    }

    private func end(_ touches: Set<UITouch>, cancelled: Bool) {
        let now = CACurrentMediaTime()
        for touch in touches {
            guard let c = contacts.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            if c.isPencil {
                lastPencil = now
                hoverLast = nil
            }
            if let g = twoFinger {
                if contacts.isEmpty {
                    if !cancelled && g.maxFingers == 2 && now - g.start < 0.3 && g.moved < 20 {
                        flush()
                        link?.sendInput(["t": "rclick"])
                    }
                    twoFinger = nil
                    flush()
                }
                continue
            }
            if dragLocked { continue }                 // stays held until the next Pencil gesture
            if buttonDown {
                setButton(false)
                continue
            }
            if !cancelled && now - c.t0 < tapTime && c.moved < tapDistance {
                flush()
                link?.sendInput(["t": "click"])
            }
        }
    }

    // MARK: Apple Pencil gestures

    /// Actions for squeeze / double-tap, chosen in Settings.
    func performPencilAction(_ action: String) {
        guard let link, link.isReady else { return }
        switch action {
        case "rightClick":
            if dragLocked { toggleDragLock() }
            flush()
            link.sendInput(["t": "rclick"])
        case "click":
            if dragLocked { toggleDragLock(); return }
            flush()
            link.sendInput(["t": "click"])
        case "dragLock":
            toggleDragLock()
        case "toggleMode":
            defaults.set(hoverMode ? "drag" : "hover", forKey: "mode")
        case "pause":
            if !link.localPaused {
                if dragLocked { toggleDragLock() }
                setButton(false)
            }
            link.setLocalPaused(!link.localPaused)
        default:
            break
        }
    }

    private func toggleDragLock() {
        if dragLocked {
            dragLocked = false
            setButton(false)
        } else {
            setButton(true)
            dragLocked = true
        }
        link?.dragLocked = dragLocked
    }

    // MARK: Output

    private func resetVelocity() {
        velocity = 0
        lastMoveT = 0
    }

    /// Acceleration uses smoothed speed rather than each event's step size,
    /// so a skipped frame (double-size step) doesn't make the cursor jump.
    private func queueMove(_ dx: CGFloat, _ dy: CGFloat, at t: CFTimeInterval) {
        let gapMs = lastMoveT > 0 ? (t - lastMoveT) * 1000 : 0
        lastMoveT = t
        let dt = gapMs > 0 ? min(max(gapMs, 4), 50) : 8
        let v = Double(hypot(dx, dy)) / dt
        velocity = (gapMs == 0 || gapMs > 50) ? v : velocity * 0.75 + v * 0.25
        let factor = defaults.double(forKey: "speed")
            * (1 + defaults.double(forKey: "accel") * min(velocity / 1.5, 2))
        moveX += Double(dx) * factor
        moveY += Double(dy) * factor
    }

    private func queueScroll(_ dx: CGFloat, _ dy: CGFloat) {
        let k = defaults.double(forKey: "scroll") * (defaults.bool(forKey: "invertScroll") ? -1 : 1)
        scrollX += Double(dx) * k
        scrollY += Double(dy) * k
    }

    private func setButton(_ down: Bool) {
        guard buttonDown != down else { return }
        flush()
        buttonDown = down
        link?.sendInput(["t": down ? "down" : "up"])
    }

    @objc private func flush() {
        guard let link else { return }
        if let a = pendingAbs {
            link.sendInput(["t": "abs", "x": round5(a.x), "y": round5(a.y)])
            pendingAbs = nil
        }
        if moveX != 0 || moveY != 0 {
            link.sendInput(["t": "move", "dx": round2(moveX), "dy": round2(moveY)])
            moveX = 0; moveY = 0
        }
        if scrollX != 0 || scrollY != 0 {
            link.sendInput(["t": "scroll", "dx": round2(scrollX), "dy": round2(scrollY)])
            scrollX = 0; scrollY = 0
        }
    }

    private func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
    private func round5(_ v: CGFloat) -> Double { (Double(v) * 100_000).rounded() / 100_000 }
}

extension TrackpadView: UIPencilInteractionDelegate {
    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction,
                           didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended else { return }      // act once, when you let go
        performPencilAction(UserDefaults.standard.string(forKey: "squeezeAction") ?? "rightClick")
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction,
                           didReceiveTap tap: UIPencilInteraction.Tap) {
        performPencilAction(UserDefaults.standard.string(forKey: "tapAction") ?? "dragLock")
    }
}
