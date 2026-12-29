import AppKit
import CompanionKit

/// Walks the real panel through every state against fake-apple-tv, sending it key and mouse events
/// and saving pictures. Runs only when TVREMOTE_DEBUG_TOUR names a folder (see scripts/ui-tour.sh).
@MainActor
struct DebugTour {
    let model: RemoteModel
    let window: NSWindow
    let folder: URL

    func run() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        await wait("unpaired") { model.phase == .unpaired }
        snapshot("1-unpaired")
        guard let area = window.screen?.visibleFrame, abs(window.frame.maxX - (area.maxX - 8)) < 1 else {
            return fail("the remote in the right-hand corner; it's at \(window.frame)")
        }
        // Leaving while the TV is being asked for a code must call the pairing off.
        model.startPairing()
        model.remoteHidden()
        await pause(0.5)
        guard model.phase == .unpaired else { return fail("pairing to be called off") }
        model.remoteShown()
        model.startPairing()
        await wait("code prompt") { model.phase == .enteringPIN(error: nil) }
        snapshot("2-code")
        model.submitPIN("0000")
        await wait("second prompt") { if case .enteringPIN(error: .some) = model.phase { true } else { false } }
        snapshot("3-wrong-code")
        model.submitPIN("1234")
        await wait("connection") { model.phase == .connected && !model.apps.isEmpty && model.canMute }
        snapshot("4-connected")

        for code: UInt16 in [126, 125, 123, 124, 36, 53, 49] { key(code) }
        // Command pressed while an arrow is down must not keep the arrow held.
        key(125, .keyDown)
        key(125, .keyUp, .command)
        await pause(0.3)
        // The touchpad sits below the 16-point padding and the header.
        let pad = NSRect(x: 16, y: window.frame.height - 190, width: 232, height: 130)
        let center = NSPoint(x: pad.midX, y: pad.midY)
        click(center)
        click(NSPoint(x: pad.maxX - 8, y: pad.midY))
        await pause(0.3)
        mouse(.leftMouseDown, NSPoint(x: pad.minX + 60, y: pad.midY))
        for step in 1...5 { mouse(.leftMouseDragged, NSPoint(x: pad.minX + 60 + CGFloat(step) * 20, y: pad.midY)) }
        await pause(0.1)
        snapshot("5-swiping")
        mouse(.leftMouseUp, NSPoint(x: pad.minX + 160, y: pad.midY))
        await pause(0.2)
        mouse(.leftMouseDown, NSPoint(x: pad.midX, y: pad.midY))
        await pause(0.7)
        mouse(.leftMouseUp, NSPoint(x: pad.midX, y: pad.midY))
        model.toggleMute()
        await wait("mute") { model.isMuted }
        // Unmuting has to work on a new connection too.
        tellTV("!drop")
        await wait("lost connection") { model.phase == .connecting }
        await wait("still muted after reconnecting") { model.phase == .connected && model.isMuted }
        model.toggleMute()
        await wait("unmute") { !model.isMuted }

        tellTV("star ")
        await wait("keyboard") { model.keyboardActive }
        await pause(0.4)
        print("TOUR: text field focused on the Mac: \(window.firstResponder is NSText)")
        (window.firstResponder as? NSTextView)?.insertText("wars", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pause(0.3)
        snapshot("6-typing")
        tellTV("")
        await wait("keyboard to close") { !model.keyboardActive }
        tellTV("*pass")
        await wait("password field") { model.keyboardActive && model.keyboardSecure }
        await pause(0.4)
        (window.firstResponder as? NSTextView)?.insertText("word", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pause(0.3)
        snapshot("8-password")
        tellTV("")
        await wait("password field to close") { !model.keyboardActive }
        tellTV("!show")
        await wait("show") { model.nowPlaying?.title == "The Lighthouse" && model.nowPlaying?.appName != nil && model.artwork != nil }
        snapshot("9-show")
        key(49)
        await wait("pause") { model.nowPlaying?.isPlaying == false }
        snapshot("10-paused")
        // A button that's down when playback changes must still be let go.
        let playButton = NSPoint(x: 93, y: window.frame.height - 386)
        mouse(.leftMouseDown, playButton)
        await pause(0.2)
        tellTV("!song")
        await wait("song") { model.nowPlaying?.subtitle == "The Band — The Album" && model.artwork != nil }
        mouse(.leftMouseUp, playButton)
        await wait("the button to be let go") { model.nowPlaying?.isPlaying == false }
        tellTV("!song")
        await wait("song again") { model.nowPlaying?.isPlaying == true && model.artwork != nil }
        snapshot("11-song")
        // The touchpad gets taller when this ends, which mustn't move a finger that's on it.
        mouse(.leftMouseDown, NSPoint(x: pad.midX, y: pad.midY))
        mouse(.leftMouseDragged, NSPoint(x: pad.midX, y: pad.midY - 10))
        await pause(0.1)
        tellTV("!stop")
        await wait("stop") { model.nowPlaying == nil && model.artwork == nil }
        mouse(.leftMouseDragged, NSPoint(x: pad.midX, y: pad.midY - 10))
        mouse(.leftMouseUp, NSPoint(x: pad.midX, y: pad.midY - 10))
        await pause(0.1)
        model.togglePower()
        await wait("sleep") { model.isAwake == false }
        snapshot("7-asleep")
        print("TOUR: done")
        NSApp.terminate(nil)
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func wait(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<500 {
            if condition() { return await pause(0.15) }
            await pause(0.02)
        }
        fail(what)
    }

    private func fail(_ what: String) {
        print("TOUR FAILED waiting for \(what); phase is \(model.phase)")
        exit(1)
    }

    /// Types a line into fake-apple-tv, which reads from a pipe in the tour's folder.
    private func tellTV(_ line: String) {
        guard let pipe = try? FileHandle(forWritingTo: folder.appendingPathComponent("stdin")) else { return fail("the pretend TV's input") }
        try? pipe.write(contentsOf: Data((line + "\n").utf8))
    }

    private func key(_ code: UInt16) {
        key(code, .keyDown)
        key(code, .keyUp)
    }

    private func key(_ code: UInt16, _ type: NSEvent.EventType, _ modifiers: NSEvent.ModifierFlags = []) {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                         isARepeat: false, keyCode: code).map { NSApp.postEvent($0, atStart: false) }
    }

    private func click(_ point: NSPoint) { mouse(.leftMouseDown, point); mouse(.leftMouseUp, point) }

    private func mouse(_ type: NSEvent.EventType, _ point: NSPoint) {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            .map { NSApp.postEvent($0, atStart: false) }
    }

    private func snapshot(_ name: String) {
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
    }
}
