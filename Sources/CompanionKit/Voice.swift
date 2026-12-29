import AVFoundation

/// A bit of speech, ready to send.
public struct VoiceChunk: Equatable, Sendable {
    public var packets: [Data]
    /// How loud it is, 0…1. Moves the TV's Siri animation.
    public var level: Double
    public init(packets: [Data], level: Double) { self.packets = packets; self.level = level }
}

/// Turns recorded audio into what Siri on the Apple TV takes: 20 ms Opus packets of 16 kHz mono.
/// Good for one recording, and not for use from several threads at once.
public final class VoiceEncoder {
    public static let sampleRate = 16000.0
    public static let framesPerPacket: AVAudioFrameCount = 320

    public static var opus: AVAudioFormat {
        var description = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
                                                      mFramesPerPacket: framesPerPacket, mBytesPerFrame: 0, mChannelsPerFrame: 1,
                                                      mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &description)!
    }
    public static var speech: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)! }

    private let resampler: AVAudioConverter
    private let encoder: AVAudioConverter

    /// Nil if the system can't convert from `format`.
    public init?(from format: AVAudioFormat) {
        guard format.sampleRate > 0, format.channelCount > 0,
              let resampler = AVAudioConverter(from: format, to: Self.speech),
              let encoder = AVAudioConverter(from: Self.speech, to: Self.opus) else { return nil }
        // Microphones with several channels have the voice in the first.
        if format.channelCount > 1 { resampler.channelMap = [0] }
        encoder.bitRate = 32000
        self.resampler = resampler
        self.encoder = encoder
    }

    public func encode(_ buffer: AVAudioPCMBuffer) -> VoiceChunk? { convert(buffer) }

    /// What's left of the recording.
    public func finish() -> VoiceChunk? { convert(nil) }

    private func convert(_ buffer: AVAudioPCMBuffer?) -> VoiceChunk? {
        let ratio = Self.sampleRate / resampler.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer?.frameLength ?? 0) * ratio) + 4096
        guard let speech = AVAudioPCMBuffer(pcmFormat: Self.speech, frameCapacity: capacity) else { return nil }
        guard run(resampler, on: buffer, atEnd: buffer == nil, into: speech) else { return nil }

        let compressed = AVAudioCompressedBuffer(format: Self.opus, packetCapacity: capacity / Self.framesPerPacket + 2,
                                                 maximumPacketSize: max(encoder.maximumOutputPacketSize, 1500))
        guard run(encoder, on: speech.frameLength > 0 ? speech : nil, atEnd: buffer == nil, into: compressed),
              compressed.packetCount > 0, let descriptions = compressed.packetDescriptions else { return nil }
        let packets = (0..<Int(compressed.packetCount)).map {
            Data(bytes: compressed.data + Int(descriptions[$0].mStartOffset), count: Int(descriptions[$0].mDataByteSize))
        }
        return VoiceChunk(packets: packets, level: Self.level(speech))
    }

    private func run(_ converter: AVAudioConverter, on input: AVAudioBuffer?, atEnd: Bool, into output: AVAudioBuffer) -> Bool {
        var input = input
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
            if let next = input {
                input = nil
                status.pointee = .haveData
                return next
            }
            status.pointee = atEnd ? .endOfStream : .noDataNow
            return nil
        }
        return status != .error
    }

    private static func level(_ buffer: AVAudioPCMBuffer) -> Double {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let sum = (0..<Int(buffer.frameLength)).reduce(0.0) { $0 + Double(samples[$1]) * Double(samples[$1]) }
        return min((sum / Double(buffer.frameLength)).squareRoot(), 1)
    }
}
