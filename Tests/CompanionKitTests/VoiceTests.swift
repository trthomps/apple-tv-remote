import AVFoundation
import CompanionKit
import XCTest

final class VoiceTests: XCTestCase {
    /// A tone, handed to the encoder in pieces the way a microphone would.
    private func encodeTone(_ format: AVAudioFormat, frequency: Double = 440, seconds: Double = 1, piece: AVAudioFrameCount) throws -> [VoiceChunk] {
        let encoder = try XCTUnwrap(VoiceEncoder(from: format))
        var chunks: [VoiceChunk] = []
        var time = 0
        let total = Int(format.sampleRate * seconds)
        while time < total {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: piece))
            buffer.frameLength = min(piece, AVAudioFrameCount(total - time))
            for frame in 0..<Int(buffer.frameLength) {
                // Only the first channel has the voice.
                buffer.floatChannelData![0][frame] = Float(0.5 * sin(2 * .pi * frequency * Double(time + frame) / format.sampleRate))
                for channel in 1..<max(Int(format.channelCount), 1) { buffer.floatChannelData![channel][frame] = 0 }
            }
            time += Int(buffer.frameLength)
            encoder.encode(buffer).map { chunks.append($0) }
        }
        encoder.finish().map { chunks.append($0) }
        return chunks
    }

    /// Frames, loudness and the number of times the signal goes from negative to positive.
    private func decode(_ packets: [Data]) throws -> (frames: Int, level: Double, cycles: Int) {
        let decoder = try XCTUnwrap(AVAudioConverter(from: VoiceEncoder.opus, to: VoiceEncoder.speech))
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: VoiceEncoder.speech, frameCapacity: AVAudioFrameCount(packets.count + 2) * VoiceEncoder.framesPerPacket))
        var rest = packets[...]
        var error: NSError?
        decoder.convert(to: output, error: &error) { _, status in
            guard let packet = rest.popFirst() else { status.pointee = .endOfStream; return nil }
            let buffer = AVAudioCompressedBuffer(format: VoiceEncoder.opus, packetCapacity: 1, maximumPacketSize: packet.count)
            packet.withUnsafeBytes { buffer.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
            buffer.byteLength = UInt32(packet.count)
            buffer.packetCount = 1
            buffer.packetDescriptions![0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
            status.pointee = .haveData
            return buffer
        }
        XCTAssertNil(error)
        let samples = UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))
        let level = (samples.reduce(0) { $0 + Double($1 * $1) } / Double(max(samples.count, 1))).squareRoot()
        return (samples.count, level, zip(samples, samples.dropFirst()).count { $0 < 0 && $1 >= 0 })
    }

    func testSpeechSurvivesEncoding() throws {
        for (rate, channels, piece) in [(48000.0, 1, 4800), (44100, 2, 1024), (16000, 1, 160), (24000, 1, 2400), (96000, 1, 9600)] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)))
            let chunks = try encodeTone(format, piece: AVAudioFrameCount(piece))
            let packets = chunks.flatMap(\.packets)
            let (_, level, cycles) = try decode(packets)
            XCTAssertEqual(Double(packets.count), 50, accuracy: 3, "\(rate)")
            XCTAssertEqual(level, 0.354, accuracy: 0.05, "\(rate)")
            XCTAssertEqual(Double(cycles), 440, accuracy: 12, "\(rate)")
            // The first piece may be short of a few frames, and the last is only what was left.
            XCTAssertEqual(chunks[chunks.count / 2].level, 0.354, accuracy: 0.03, "\(rate)")
        }
    }
}
