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

final class TouchSurfaceView: NSView {
    weak var model: RemoteModel?
    var onFinger: ((CGPoint?) -> Void)?

    private enum Gesture { case idle, pressed(at: CGPoint), dragging, holding }
    private var gesture = Gesture.idle
    private var holdTimer: Timer?
    private var scrollPoint: CGPoint?
    private var lastWheelStep = Date.distantPast

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func accessibilityPerformPress() -> Bool {
        model?.tap(.select)
        return true
    }

    private func location(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    private func scaled(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x / max(bounds.width, 1) * RemoteConnection.touchSize,
                y: point.y / max(bounds.height, 1) * RemoteConnection.touchSize)
    }

    private func show(_ point: CGPoint?) {
        onFinger?(point.map {
            CGPoint(x: min(max($0.x / RemoteConnection.touchSize, 0), 1), y: min(max($0.y / RemoteConnection.touchSize, 0), 1))
        })
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(nil)
        gesture = .pressed(at: location(event))
        show(scaled(location(event)))
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, case .pressed = self.gesture else { return }
                self.gesture = .holding
                self.model?.press(.select)
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = location(event)
        if case .pressed(let start) = gesture, hypot(point.x - start.x, point.y - start.y) > 5 {
            holdTimer?.invalidate()
            gesture = .dragging
            model?.touch(.began, scaled(start))
        }
        if case .dragging = gesture {
            model?.touch(.moved, scaled(point))
            show(scaled(point))
        }
    }

    override func mouseUp(with event: NSEvent) {
        holdTimer?.invalidate()
        let point = location(event)
        switch gesture {
        case .pressed: model?.tap(button(at: point))
        case .dragging: model?.touch(.ended, scaled(point))
        case .holding: model?.release(.select)
        case .idle: break
        }
        gesture = .idle
        show(nil)
    }

    private func button(at point: CGPoint) -> RemoteButton {
        let edge: CGFloat = 0.2
        let x = point.x / max(bounds.width, 1), y = point.y / max(bounds.height, 1)
        // The closest edge wins in the corners.
        let nearest = [(x, RemoteButton.left), (1 - x, .right), (y, .up), (1 - y, .down)].min { $0.0 < $1.0 }!
        return nearest.0 < edge ? nearest.1 : .select
    }

    // MARK: Two-finger swipes and mouse wheels

    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas else { return wheel(event) }
        guard event.momentumPhase.isEmpty else { return }  // tvOS adds its own momentum
        if event.phase.contains(.began) {
            scrollPoint = CGPoint(x: 500, y: 500)
            model?.touch(.began, scrollPoint!)
        }
        guard var point = scrollPoint else { return }
        // The fingers' direction, whatever the "natural scrolling" setting says.
        let sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
        point.x += sign * event.scrollingDeltaX * 2.5
        point.y += sign * event.scrollingDeltaY * 2.5
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            model?.touch(.ended, point)
            scrollPoint = nil
            show(nil)
        } else {
            if event.phase.contains(.changed) { model?.touch(.moved, point) }
            scrollPoint = point
            show(point)
        }
    }

    /// Notched wheels have no gesture to forward, so each notch is an arrow press.
    private func wheel(_ event: NSEvent) {
        guard Date().timeIntervalSince(lastWheelStep) > 0.08 else { return }
        lastWheelStep = Date()
        if abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) {
            if event.scrollingDeltaY != 0 { model?.tap(event.scrollingDeltaY > 0 ? .up : .down) }
        } else {
            model?.tap(event.scrollingDeltaX > 0 ? .left : .right)
        }
    }
}
