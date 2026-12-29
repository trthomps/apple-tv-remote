import AppKit
import AVFoundation
import CompanionKit
import MediaPlayer

/// Walks the real panel through every state against fake-apple-tv, sending it key and mouse events
/// and saving pictures. With TVREMOTE_DEBUG_FINGER, the right mouse button plays a finger on a touch screen.
/// Runs only when TVREMOTE_DEBUG_TOUR names a folder (see scripts/ui-tour.sh).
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
        await wait("connection") { model.phase == .connected && !model.apps.isEmpty }
        snapshot("4-connected")

        for code: UInt16 in [126, 125, 123, 124, 36, 53, 49] { key(code) }
        // Command pressed while an arrow is down must not keep the arrow held.
        key(125, .keyDown)
        key(125, .keyUp, .command)
        await pause(0.3)
        // The touchpad sits below the 16-point padding and the header.
        let pad = NSRect(x: 16, y: window.frame.height - 190, width: 232, height: 130)
        let center = NSPoint(x: pad.midX, y: pad.midY)
        tap(center)
        tap(NSPoint(x: pad.maxX - 8, y: pad.midY))
        await pause(0.3)
        touch(.leftMouseDown, NSPoint(x: pad.minX + 60, y: pad.midY))
        for step in 1...5 { touch(.leftMouseDragged, NSPoint(x: pad.minX + 60 + CGFloat(step) * 20, y: pad.midY)) }
        await pause(0.1)
        snapshot("5-swiping")
        touch(.leftMouseUp, NSPoint(x: pad.minX + 160, y: pad.midY))
        await pause(0.2)
        touch(.leftMouseDown, NSPoint(x: pad.midX, y: pad.midY))
        await pause(0.7)
        touch(.leftMouseUp, NSPoint(x: pad.midX, y: pad.midY))
        await pause(0.2)
        if FingerRecognizer.isRightButton { await fingerAndMouse(on: pad) }
        key(46, .keyDown, characters: "m")
        key(46, .keyUp, characters: "m")
        await pause(0.2)
        tellTV("!drop")
        await wait("lost connection") { model.phase == .connecting }
        await wait("a new connection") { model.phase == .connected }
        click(NSPoint(x: 93, y: 100))
        await pause(0.2)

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
        // Next to the small symbols, where a finger may well land.
        click(NSPoint(x: window.frame.width / 2 + 56 + 16, y: 36 + 14))
        await pause(0.2)
        // Too short to say anything, so the TV shouldn't notice.
        let siriButton = NSPoint(x: window.frame.width / 2, y: 36)
        tap(siriButton)
        await wait("a hint about holding") { model.siri.notice == .holdToTalk && !model.siri.isListening }
        snapshot("12-siri-hint")
        // Straight after a click, which mustn't cut this one short.
        key(1, .keyDown, characters: "s")
        await pause(0.9)
        guard model.siri.isListening, model.siri.level > 0.1 else { return fail("Siri to hear something") }
        snapshot("13-siri")
        key(1, .keyUp, characters: "s")
        await wait("the request to end") { !model.siri.isListening }
        // Slipping off the button doesn't end the request, or move the window.
        let frame = window.frame
        touch(.leftMouseDown, siriButton)
        await pause(0.5)
        for step in 1...10 { touch(.leftMouseDragged, NSPoint(x: siriButton.x + CGFloat(step * 8), y: siriButton.y + CGFloat(step * 8))) }
        await pause(0.4)
        guard model.siri.isListening, window.frame == frame else { return fail("Siri to keep listening") }
        // Pressed again while the last request is still ending.
        touch(.leftMouseUp, NSPoint(x: siriButton.x + 80, y: siriButton.y + 80))
        touch(.leftMouseDown, siriButton)
        await pause(0.8)
        guard model.siri.isListening else { return fail("Siri to listen again") }
        touch(.leftMouseUp, siriButton)
        await wait("the third request to end") { !model.siri.isActive && model.siri.notice == nil }
        // Without a microphone the TV isn't bothered, and the next try isn't mistaken for letting go.
        ToneSource.isSilent = true
        model.tap(.siri)
        await wait("the missing microphone to be noticed") { model.siri.notice == .nothingHeard && !model.siri.isActive }
        ToneSource.isSilent = false
        // Losing the TV in the middle of a request, which can then be made again.
        touch(.leftMouseDown, siriButton)
        await pause(0.6)
        tellTV("!drop")
        await wait("the lost request to end") { !model.siri.isListening }
        touch(.leftMouseUp, siriButton)
        await wait("the TV to come back") { model.phase == .connected && model.artwork != nil }
        model.tap(.siri)
        await pause(0.6)
        guard model.siri.isListening else { return fail("Siri to listen after reconnecting") }
        model.tap(.siri)
        await wait("the last request to end") { !model.siri.isActive && model.siri.notice == nil }
        await pause(0.3)
        key(49)
        await wait("pause") { model.nowPlaying?.isPlaying == false }
        snapshot("10-paused")
        // A button that's down when playback changes must still be let go.
        let playButton = NSPoint(x: 93, y: window.frame.height - 366)
        mouse(.leftMouseDown, playButton)
        await pause(0.2)
        tellTV("!song")
        await wait("song") { model.nowPlaying?.subtitle == "The Band — The Album" && model.artwork != nil }
        mouse(.leftMouseUp, playButton)
        await wait("the button to be let go") { model.nowPlaying?.isPlaying == false }
        tellTV("!song")
        await wait("song again") { model.nowPlaying?.isPlaying == true && model.artwork != nil }
        snapshot("11-song")
        await macNowPlaying()
        // The touchpad gets taller when this ends, which mustn't move a finger that's on it.
        touch(.leftMouseDown, NSPoint(x: pad.midX, y: pad.midY))
        touch(.leftMouseDragged, NSPoint(x: pad.midX, y: pad.midY - 10))
        await pause(0.1)
        tellTV("!stop")
        await wait("stop") { model.nowPlaying == nil && model.artwork == nil }
        touch(.leftMouseDragged, NSPoint(x: pad.midX, y: pad.midY - 10))
        touch(.leftMouseUp, NSPoint(x: pad.midX, y: pad.midY - 10))
        await pause(0.1)
        click(NSPoint(x: window.frame.width - 16 - 14 - 12 - 7 - 10, y: window.frame.height - 27 - 14))
        await wait("sleep") { model.isAwake == false }
        snapshot("7-asleep")
        print("TOUR: done")
        NSApp.terminate(nil)
    }

    /// The Mac's own controls, which must keep up while the remote is closed.
    private func macNowPlaying() async {
        let center = MPNowPlayingInfoCenter.default()
        func shows(_ state: MPNowPlayingPlaybackState) -> Bool {
            center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == model.nowPlaying?.title && model.nowPlaying != nil && center.playbackState == state
        }
        guard center.nowPlayingInfo == nil else { return fail("nothing in the Mac's controls unless it's turned on") }
        model.showsInNowPlaying = true
        guard shows(.playing), center.nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil else { return fail("the song in the Mac's controls") }
        // A TV that's only standing in for the preferred one mustn't get the media keys.
        guard let tv = model.selected else { return fail("a TV") }
        model.select(tv, remember: false, standIn: true)
        guard !model.macNowPlaying.isShowing else { return fail("a stand-in to stay out of the Mac's controls") }
        model.select(tv)
        guard shows(.playing) else { return fail("the song from a TV that was chosen") }
        // Closed while the open remote was about to try again.
        tellTV("!drop")
        await wait("another lost connection") { model.phase == .connecting }
        model.remoteHidden()
        await wait("a connection after closing the remote") { model.phase == .connected && shows(.playing) }
        tellTV("!drop")
        await wait("the Mac's controls to be given back") { model.phase == .connecting && !model.macNowPlaying.isShowing }
        await wait("a connection without the remote") { model.phase == .connected && shows(.playing) }
        model.perform(.play)  // it's playing already
        model.perform(.pause)
        model.perform(.pause)  // pressed again before the TV answered
        await pause(0.7)
        await wait("a pause from the Mac's controls") { shows(.paused) }
        model.perform(.skip(10))
        await pause(0.2)
        model.perform(.play)
        await wait("playing from the Mac's controls") { shows(.playing) }
        model.perform(.pause)
        model.perform(.play)  // changed their mind before the TV answered
        await pause(0.7)
        guard shows(.playing) else { return fail("playing after a quick pause and play") }
        model.remoteShown()
        model.showsInNowPlaying = false
        guard center.nowPlayingInfo == nil, !model.macNowPlaying.isShowing else { return fail("the Mac's controls to be let go") }
        print("TOUR: the Mac's Now Playing controls followed the TV")
    }

    /// A finger landing while the mouse or trackpad is in the middle of something.
    private func fingerAndMouse(on pad: NSRect) async {
        func find(_ view: NSView?) -> TouchSurfaceView? {
            view as? TouchSurfaceView ?? view?.subviews.lazy.compactMap { find($0) }.first
        }
        guard let surface = find(window.contentView) else { return fail("the touchpad") }
        for phase in [CGScrollPhase.began, .changed] {
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 20, wheel3: 0) else { return }
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            NSEvent(cgEvent: event).map(surface.scrollWheel)
        }
        tap(NSPoint(x: pad.midX, y: pad.maxY - 8))
        // As if macOS sent a click for the same tap.
        click(NSPoint(x: pad.minX + 8, y: pad.midY))
        await pause(0.5)
        mouse(.leftMouseDown, NSPoint(x: pad.midX, y: pad.midY))
        await pause(0.6)
        tap(NSPoint(x: pad.maxX - 8, y: pad.midY))
        mouse(.leftMouseUp, NSPoint(x: pad.midX, y: pad.midY))
        await pause(0.5)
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

    private func key(_ code: UInt16, _ type: NSEvent.EventType, _ modifiers: NSEvent.ModifierFlags = [], characters: String = " ") {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: code).map { NSApp.postEvent($0, atStart: false) }
    }

    private func click(_ point: NSPoint) { mouse(.leftMouseDown, point); mouse(.leftMouseUp, point) }

    private func tap(_ point: NSPoint) { touch(.leftMouseDown, point); touch(.leftMouseUp, point) }

    /// For the touchpad and the Siri button, which have code of their own for fingers.
    private func touch(_ type: NSEvent.EventType, _ point: NSPoint) {
        let finger: [NSEvent.EventType: NSEvent.EventType] =
            [.leftMouseDown: .rightMouseDown, .leftMouseDragged: .rightMouseDragged, .leftMouseUp: .rightMouseUp]
        mouse(FingerRecognizer.isRightButton ? finger[type] ?? type : type, point)
    }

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

/// Stands in for the microphone: a tone that lasts as long as the button is held.
final class ToneSource: VoiceSource, @unchecked Sendable {
    /// Like a Mac without a microphone.
    @MainActor static var isSilent = false
    private let queue = DispatchQueue(label: "tone")
    private var timer: DispatchSourceTimer?
    private var output: AsyncStream<VoiceChunk>.Continuation?

    func start(_ output: AsyncStream<VoiceChunk>.Continuation) {
        if MainActor.assumeIsolated({ Self.isSilent }) { return output.finish() }
        queue.sync {
            self.output = output
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
            guard let encoder = VoiceEncoder(from: format), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800) else { return }
            buffer.frameLength = 4800
            for frame in 0..<4800 { buffer.floatChannelData![0][frame] = 0.2 * Float(sin(2 * .pi * 440 * Double(frame) / 48000)) }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
            timer.setEventHandler { encoder.encode(buffer).map { _ = output.yield($0) } }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            output?.finish()
            output = nil
        }
    }
}
