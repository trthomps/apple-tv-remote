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
    private var shownAt = Date.distantPast
    /// Which TV button each key that's down is holding.
    private var pressedKeys: [UInt16: RemoteButton] = [:]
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
        // Clicks in other apps dismiss the remote, unless it's pinned. During setup they may be
        // answers to macOS permission prompts, or a look at something else while a code is on the TV.
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { if let self, !Prefs.pinned, !self.model.isSettingUp { self.hide() } }
        } as Any)
    }

    /// Shows under the menu bar item.
    func show(under anchor: NSRect?) {
        if !panel.isVisible { place(under: anchor) }
        reveal()
    }

    /// Shows in the top-right corner, where Control Center was.
    func showInCorner() {
        // macOS may also ask the app to reopen just before, which shows the remote under the menu bar item.
        if !panel.isVisible || Date().timeIntervalSince(shownAt) < 1 { place(under: nil) }
        reveal()
    }

    private func reveal() {
        if !panel.isVisible {
            shownAt = Date()
            model.remoteShown()
        }
        panel.makeKeyAndOrderFront(nil)
    }

    private func place(under anchor: NSRect?) {
        // Just after launch, or if macOS isn't showing the item at all, its position is a flat
        // rectangle in the bottom-left corner or one that's on no screen.
        let anchored = anchor.flatMap { rect in
            NSScreen.screens.first { rect.height > 0 && $0.frame.contains(NSPoint(x: rect.midX, y: rect.midY)) }
        }
        guard let area = (anchored ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame else { return }
        let size = panel.frame.size
        let middle = anchored == nil ? area.maxX : anchor?.midX ?? area.maxX
        let x = min(max(middle - size.width / 2, area.minX + 8), area.maxX - size.width - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: area.maxY - size.height - 8))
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

    func windowDidResignKey(_ notification: Notification) {
        pressedKeys = [:]
        model.releaseAll()
    }

    // MARK: Keyboard

    /// Returns true to let the event continue.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard event.window === panel else { return true }
        if event.type == .keyUp {
            // Comes first: whatever changed since the key went down, its button must be let go.
            guard let button = pressedKeys.removeValue(forKey: event.keyCode) else { return true }
            model.release(button)
            return false
        }
        if event.modifierFlags.contains(.command) {
            guard event.charactersIgnoringModifiers?.lowercased() == "w" else { return true }
            hide()
            return false
        }
        guard model.phase == .connected else {
            guard event.keyCode == 53 else { return true }
            hide()
            return false
        }
        if panel.firstResponder is NSText {
            // Input methods use the arrows and Esc to pick from their suggestions.
            if (panel.firstResponder as? NSTextView)?.hasMarkedText() == true { return true }
            // While typing, only these keys leave the text field.
            guard [53, 125, 126].contains(event.keyCode) else { return true }
            panel.makeFirstResponder(nil)
            if event.keyCode == 53 { return false }
        }
        guard let button = Self.button(for: event) else {
            if !event.isARepeat, event.charactersIgnoringModifiers?.lowercased() == "m", model.canMute {
                model.toggleMute()
                return false
            }
            return true
        }
        if !event.isARepeat {
            pressedKeys[event.keyCode] = button
            model.press(button)
        }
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
            case "s": .siri
            case "+", "=": .volumeUp
            case "-", "_": .volumeDown
            default: nil
            }
        }
    }
}
