import AppKit
import CompanionKit
import SwiftUI

/// The touchpad. Drag or two-finger scroll to swipe, click to select, click an edge for an arrow,
/// press and hold to long-press select.
struct TouchSurface: NSViewRepresentable {
    let model: RemoteModel
    /// Finger position in unit coordinates, for drawing feedback.
    @Binding var finger: CGPoint?

    func makeNSView(context: Context) -> TouchSurfaceView {
        let view = TouchSurfaceView()
        view.model = model
        view.onFinger = { point in finger = point }
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        view.setAccessibilityLabel("Touchpad")
        view.setAccessibilityHelp("Drag to swipe, click to select. Arrow keys and Return also work.")
        return view
    }

    func updateNSView(_ view: TouchSurfaceView, context: Context) {}
}

/// Follows a finger on a touch screen from the moment it lands. Without one, macOS turns touches into mouse
/// events for the view, where a swipe is a scroll and holding still is a right-click.
final class FingerRecognizer: NSPressGestureRecognizer, NSGestureRecognizerDelegate {
    /// The UI tour can't make touches, so it has the right mouse button play the finger.
    static let isRightButton = ProcessInfo.processInfo.environment["TVREMOTE_DEBUG_FINGER"] != nil

    private var landedAt = -Double.infinity
    private var liftedAt = -Double.infinity
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedTouchTypes = .direct
        buttonMask = Self.isRightButton ? 2 : 0  // 0 leaves the mouse to the view's own methods
        minimumPressDuration = 0
        allowableMovement = .greatestFiniteMagnitude
        delegate = self
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var isDown: Bool { state == .began || state == .changed }

    /// Whether the view should ignore the mouse button. In case macOS sends a click for the same tap, that
    /// includes the moment after the finger lifts.
    var hasControl: Bool { isDown || now - liftedAt < 0.3 }

    /// To be called when the gesture ends.
    func lifted() { liftedAt = now }

    /// Only follows the first finger. Another one could make the position jump.
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldReceive touch: NSTouch) -> Bool {
        // Two fingers may land before the first one has changed the state.
        guard !isDown, now - landedAt > 0.05 else { return false }
        landedAt = now
        return true
    }
}

final class TouchSurfaceView: NSView {
    weak var model: RemoteModel?
    var onFinger: ((CGPoint?) -> Void)?

    private enum Gesture { case idle, pressed(at: CGPoint), dragging, holding }
    private var gesture = Gesture.idle
    private var lastPoint = CGPoint.zero
    /// How far to move before it's a drag. Fingers are less steady than pointers.
    private var slop: CGFloat = 5
    private lazy var finger = FingerRecognizer(target: self, action: #selector(fingerChanged))
    /// The touchpad's size when the mouse or finger went down. It can change during a drag, which mustn't look like movement.
    private var gestureSize: CGSize?
    private var holdTimer: Timer?
    private var swipe: Swipe?
    private var lastWheelStep = Date.distantPast
    private var lastWheelEvent = Date.distantPast
    private var wheelTravel = CGVector.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        addGestureRecognizer(finger)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func accessibilityPerformPress() -> Bool {
        model?.tap(.select)
        return true
    }

    private func location(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    private func scaled(_ point: CGPoint) -> CGPoint {
        let size = gestureSize ?? bounds.size
        return CGPoint(x: point.x / max(size.width, 1) * RemoteConnection.touchSize,
                       y: point.y / max(size.height, 1) * RemoteConnection.touchSize)
    }

    private func show(_ point: CGPoint?) {
        onFinger?(point.map {
            CGPoint(x: min(max($0.x / RemoteConnection.touchSize, 0), 1), y: min(max($0.y / RemoteConnection.touchSize, 0), 1))
        })
    }

    override func mouseDown(with event: NSEvent) {
        if !finger.hasControl { begin(at: location(event), slop: 5) }
    }

    override func mouseDragged(with event: NSEvent) {
        if !finger.hasControl { move(to: location(event)) }
    }

    override func mouseUp(with event: NSEvent) {
        if !finger.hasControl { end(at: location(event)) }
    }

    @objc private func fingerChanged() {
        let point = finger.location(in: self)
        switch finger.state {
        case .began: begin(at: point, slop: 8)
        case .changed: move(to: point)
        case .ended, .cancelled, .failed:
            finger.lifted()
            end(at: point, cancelled: finger.state != .ended)
        default: break
        }
    }

    private func begin(at point: CGPoint, slop: CGFloat) {
        window?.makeFirstResponder(nil)
        // A finger can land in the middle of something the mouse or trackpad is doing, which won't get to finish it.
        end(at: lastPoint, cancelled: true)
        swipe?.end().forEach { model?.touch($0.phase, $0.point) }
        swipe = nil
        lastPoint = point
        self.slop = slop
        gesture = .pressed(at: point)
        gestureSize = bounds.size
        show(scaled(point))
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, case .pressed = self.gesture else { return }
                self.gesture = .holding
                self.model?.press(.select)
            }
        }
    }

    private func move(to point: CGPoint) {
        lastPoint = point
        if case .pressed(let start) = gesture, hypot(point.x - start.x, point.y - start.y) > slop {
            holdTimer?.invalidate()
            gesture = .dragging
            model?.touch(.began, scaled(start))
        }
        if case .dragging = gesture {
            model?.touch(.moved, scaled(point))
            show(scaled(point))
        }
    }

    /// macOS cancels a touch when it turns out to belong to something else, such as a system gesture.
    private func end(at point: CGPoint, cancelled: Bool = false) {
        holdTimer?.invalidate()
        switch gesture {
        case .pressed: if !cancelled { model?.tap(button(at: point)) }
        case .dragging: model?.touch(.ended, scaled(point))
        case .holding: model?.release(.select)
        case .idle: break
        }
        gesture = .idle
        gestureSize = nil
        show(nil)
    }

    private func button(at point: CGPoint) -> RemoteButton {
        let edge: CGFloat = 0.2
        let size = gestureSize ?? bounds.size
        let x = point.x / max(size.width, 1), y = point.y / max(size.height, 1)
        // The closest edge wins in the corners.
        let nearest = [(x, RemoteButton.left), (1 - x, .right), (y, .up), (1 - y, .down)].min { $0.0 < $1.0 }!
        return nearest.0 < edge ? nearest.1 : .select
    }

    // MARK: Two-finger swipes and mouse wheels

    override func scrollWheel(with event: NSEvent) {
        guard !finger.isDown else { return }
        // Only trackpads and touch mice report phases. Wheels never do, however finely they scroll.
        guard !event.phase.isEmpty || !event.momentumPhase.isEmpty else { return wheel(event) }
        guard event.momentumPhase.isEmpty else { return }  // tvOS adds its own momentum
        if event.phase.contains(.began) { swipe = Swipe() }
        guard var swipe else { return }
        // The fingers' direction, whatever the "natural scrolling" setting says.
        let scale: CGFloat = event.isDirectionInvertedFromDevice ? 2.5 : -2.5
        var steps = swipe.move(dx: scale * event.scrollingDeltaX, dy: scale * event.scrollingDeltaY)
        let done = event.phase.contains(.ended) || event.phase.contains(.cancelled)
        if done { steps += swipe.end() }
        steps.forEach { model?.touch($0.phase, $0.point) }
        self.swipe = done ? nil : swipe
        show(done ? nil : swipe.point)
    }

    /// Wheels have no gesture to forward, so each notch is an arrow press. Smooth wheels send many
    /// small distances instead of notches, which add up to one.
    private func wheel(_ event: NSEvent) {
        let now = Date()
        if now.timeIntervalSince(lastWheelEvent) > 0.3 { wheelTravel = .zero }
        lastWheelEvent = now
        wheelTravel.dx += event.scrollingDeltaX
        wheelTravel.dy += event.scrollingDeltaY
        let vertical = abs(wheelTravel.dy) >= abs(wheelTravel.dx)
        let distance = vertical ? wheelTravel.dy : wheelTravel.dx
        guard distance != 0, !event.hasPreciseScrollingDeltas || abs(distance) >= 20 else { return }
        wheelTravel = .zero
        guard now.timeIntervalSince(lastWheelStep) > 0.08 else { return }
        lastWheelStep = now
        model?.tap(vertical ? (distance > 0 ? .up : .down) : (distance > 0 ? .left : .right))
    }
}

/// Reports when the mouse button or a finger goes down on it and when it comes up again, wherever it is by then.
struct HoldSurface: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> HoldSurfaceView { HoldSurfaceView() }
    func updateNSView(_ view: HoldSurfaceView, context: Context) { view.onChange = onChange }
}

final class HoldSurfaceView: NSView {
    var onChange: ((Bool) -> Void)?
    private lazy var finger = FingerRecognizer(target: self, action: #selector(fingerChanged))

    override init(frame: NSRect) {
        super.init(frame: frame)
        addGestureRecognizer(finger)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func fingerChanged() {
        switch finger.state {
        case .began: onChange?(true)
        case .ended, .cancelled, .failed:
            finger.lifted()
            onChange?(false)
        default: break
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { if !finger.hasControl { onChange?(true) } }
    override func mouseUp(with event: NSEvent) { if !finger.hasControl { onChange?(false) } }
    override func viewWillMove(toWindow window: NSWindow?) { if window == nil { onChange?(false) } }
}
