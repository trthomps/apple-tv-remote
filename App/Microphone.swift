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
    private var encoder: VoiceEncoder?
    private var output: AsyncStream<VoiceChunk>.Continuation?

    func start(_ output: AsyncStream<VoiceChunk>.Continuation) {
        queue.async { [self] in
            end()
            recordings += 1
            self.output = output
            let engine = AVAudioEngine()
            let format = engine.inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { return end() }
            // No format, meaning whatever the device has: asking for another one can crash.
            engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self, weak engine] buffer, _ in
                self?.queue.async { if let self, let engine, self.engine === engine { self.record(buffer) } }
            }
            self.engine = engine
            do { try engine.start() } catch { end() }
        }
    }

    func stop() {
        queue.async { [self] in
            let recording = recordings
            // Sound arrives in pieces of about 0.1 s, so wait for the one with the last word.
            queue.asyncAfter(deadline: .now() + 0.15) { [self] in if recording == recordings { end() } }
        }
    }

    private func record(_ buffer: AVAudioPCMBuffer) {
        if encoder == nil { encoder = VoiceEncoder(from: buffer.format) }
        if let chunk = encoder?.encode(buffer) { output?.yield(chunk) }
    }

    private func end() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        if let rest = encoder?.finish() { output?.yield(rest) }
        encoder = nil
        output?.finish()
        output = nil
    }
}
