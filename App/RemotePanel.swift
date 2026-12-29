import AppKit
import CompanionKit
import SwiftUI

private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// The floating remote. It takes keyboard input without activating the app, so whatever you were
/// working in stays in front.
@MainActor
final class RemotePanel: NSObject, NSWindowDelegate {
    let model: RemoteModel
    private let panel: NSPanel
    private var monitors: [Any] = []
    private var hiddenAt = Date.distantPast
    var openMenu: () -> Void = {}

    var window: NSWindow { panel }

    init(model: RemoteModel) {
        self.model = model
        panel = KeyablePanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless], backing: .buffered, defer: false)
        super.init()
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.title = "TV Remote"
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let root = RemoteView(model: model, openMenu: { [weak self] in self?.openMenu() }).clipShape(.rect(cornerRadius: 28))
        let host = NSHostingView(rootView: root)
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        panel.setContentSize(host.fittingSize)

        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            MainActor.assumeIsolated { self?.handleKey(event) ?? true } ? event : nil
        } as Any)
        // Clicks in other apps dismiss the remote, unless it's pinned.
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { if !Prefs.pinned { self?.hide() } }
        } as Any)
    }

    /// Shows under the menu bar item, or in the top-right corner (where Control Center was) without one.
    func show(under anchor: NSRect?) {
        if !panel.isVisible {
            let screen = anchor.flatMap { rect in NSScreen.screens.first { $0.frame.intersects(rect) } }
                ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            if let area = screen?.visibleFrame {
                let size = panel.frame.size
                let x = min(max((anchor?.midX ?? area.maxX) - size.width / 2, area.minX + 8), area.maxX - size.width - 8)
                panel.setFrameOrigin(NSPoint(x: x, y: area.maxY - size.height - 8))
            }
            model.remoteShown()
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        guard panel.isVisible else { return }
        hiddenAt = Date()
        panel.orderOut(nil)
        model.remoteHidden()
    }

    func toggle(under anchor: NSRect?) {
        if panel.isVisible {
            hide()
        } else if Date().timeIntervalSince(hiddenAt) > 0.3 {
            // Otherwise this same click just dismissed it through the outside-click monitor.
            show(under: anchor)
        }
    }

    func windowDidResignKey(_ notification: Notification) { model.releaseAll() }

    // MARK: Keyboard

    /// Returns true to let the event continue.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard event.window === panel else { return true }
        let command = event.modifierFlags.contains(.command)
        if command {
            guard event.type == .keyDown, event.charactersIgnoringModifiers == "w" else { return true }
            hide()
            return false
        }
        guard model.phase == .connected else {
            guard event.type == .keyDown, event.keyCode == 53 else { return true }
            hide()
            return false
        }
        if panel.firstResponder is NSText {
            // While typing, only these keys leave the text field.
            guard event.type == .keyDown, [53, 125, 126].contains(event.keyCode) else { return true }
            panel.makeFirstResponder(nil)
            if event.keyCode == 53 { return false }
        }
        guard let button = Self.button(for: event) else {
            if event.type == .keyDown, !event.isARepeat, event.charactersIgnoringModifiers?.lowercased() == "m", model.canMute {
                model.toggleMute()
                return false
            }
            return true
        }
        if event.type == .keyUp { model.release(button) } else if !event.isARepeat { model.press(button) }
        return false
    }

    private static func button(for event: NSEvent) -> RemoteButton? {
        switch event.keyCode {
        case 123: .left
        case 124: .right
        case 125: .down
        case 126: .up
        case 36, 76: .select
        case 53, 51: .menu
        case 49: .playPause
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "h": .home
            case "+", "=": .volumeUp
            case "-", "_": .volumeDown
            default: nil
            }
        }
    }
}
