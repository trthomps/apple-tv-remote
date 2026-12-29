import AVFoundation
import CompanionKit

/// Records speech, encoded for the TV.
protocol VoiceSource: AnyObject {
    /// Speech goes into `output` until `stop`. Starting takes a moment, so it happens in the background.
    func start(_ output: AsyncStream<VoiceChunk>.Continuation)
    /// Ends the recording, and `output` once everything that was said is in it.
    func stop()
}

/// The Mac's current input device.
final class Microphone: VoiceSource, @unchecked Sendable {
    private let queue = DispatchQueue(label: "microphone", qos: .userInitiated)
    // Touched on `queue` only.
    private var recordings = 0
    private var engine: AVAudioEngine?
    private var changes: NSObjectProtocol?
    private var encoder: VoiceEncoder?
    private var output: AsyncStream<VoiceChunk>.Continuation?
    /// When `stop` was called, in seconds of host time.
    private var stoppedAt: TimeInterval?

    /// How much to record after `stop`. Sound from wireless microphones is late, often without the system knowing.
    private static let tail = 0.25
    /// When to end even if that much hasn't arrived.
    private static let longestTail = 0.6

    func start(_ output: AsyncStream<VoiceChunk>.Continuation) {
        queue.async { [self] in
            end()
            recordings += 1
            self.output = output
            listen(retries: 5)
        }
    }

    func stop() {
        let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        queue.async { [self] in
            guard output != nil, stoppedAt == nil else { return }
            stoppedAt = now
            let recording = recordings
            queue.asyncAfter(deadline: .now() + Self.longestTail) { [self] in if recording == recordings { end() } }
        }
    }

    private func listen(retries: Int) {
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return listenLater(retries) }
        // No format, meaning whatever the device has: asking for another one can crash.
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self, weak engine] buffer, time in
            self?.queue.async { if let self, let engine, self.engine === engine { self.record(buffer, time) } }
        }
        // The engine stops when the device or its format changes. AirPods do that just by being listened to.
        changes = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self, weak engine] _ in
            self?.queue.async {
                guard let self, let engine, self.engine === engine, !engine.isRunning else { return }
                self.disconnect()
                self.listen(retries: 5)
            }
        }
        self.engine = engine
        do { try engine.start() } catch {
            disconnect()
            listenLater(retries)
        }
    }

    /// A device that's just changing may not work for a moment.
    private func listenLater(_ retries: Int) {
        guard retries > 0, stoppedAt == nil else { return end() }
        let recording = recordings
        queue.asyncAfter(deadline: .now() + 0.1) { [self] in
            if recording == recordings, output != nil { listen(retries: retries - 1) }
        }
    }

    private func record(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        if encoder == nil { encoder = VoiceEncoder(from: buffer.format) }
        if let chunk = encoder?.encode(buffer) { output?.yield(chunk) }
        guard let stoppedAt, let engine, time.isHostTimeValid else { return }
        let recordedUntil = AVAudioTime.seconds(forHostTime: time.hostTime) + Double(buffer.frameLength) / buffer.format.sampleRate
        if recordedUntil - engine.inputNode.presentationLatency >= stoppedAt + Self.tail { end() }
    }

    private func disconnect() {
        if let changes { NotificationCenter.default.removeObserver(changes) }
        changes = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        // What comes next may be in another format, which takes a new encoder.
        if let rest = encoder?.finish() { output?.yield(rest) }
        encoder = nil
    }

    private func end() {
        disconnect()
        stoppedAt = nil
        output?.finish()
        output = nil
    }
}
