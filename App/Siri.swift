import AVFAudio
import CompanionKit
import Observation

/// Talking to Siri on the TV: hold, speak, let go.
@MainActor
@Observable
final class Siri {
    enum Notice: Equatable {
        case holdToTalk, microphoneReady, microphoneDenied, nothingHeard, unavailable

        var text: String {
            switch self {
            case .holdToTalk: "Hold the button while you talk"
            case .microphoneReady: "Ready. Hold the button while you talk"
            case .microphoneDenied: "TV Remote isn't allowed to use the microphone"
            case .nothingHeard: "No sound came from the Mac's microphone"
            case .unavailable: "Siri didn't answer on this Apple TV"
            }
        }
    }

    private(set) var isListening = false
    /// How loud the voice is, 0…1.
    private(set) var level = 0.0
    private(set) var notice: Notice?
    /// macOS is asking whether the microphone may be used.
    private(set) var isAskingPermission = false

    @ObservationIgnored private let source: VoiceSource
    @ObservationIgnored private let needsPermission: Bool
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var hiding: Task<Void, Never>?
    /// The TV has been told, which is too late for a short click to do nothing.
    @ObservationIgnored private var started = false

    /// Longer than any click, and as long as nothing appears on the TV.
    private static let shortest = Duration.milliseconds(300)
    /// The longest request Apple's remotes allow.
    private static let longest = Duration.seconds(60)

    init(source: VoiceSource = Microphone(), needsPermission: Bool = true) {
        self.source = source
        self.needsPermission = needsPermission
    }

    func press(_ connection: RemoteConnection) {
        guard request == nil, !isAskingPermission else { return }
        show(nil)
        if needsPermission {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: break
            case .undetermined: return askPermission()
            default: return show(.microphoneDenied)
            }
        }
        let (voice, output) = AsyncStream<VoiceChunk>.makeStream()
        // Recording starts right away, so the first word isn't lost while the TV gets ready.
        source.start(output)
        isListening = true
        started = false
        request = Task { await talk(voice, connection) }
    }

    private func finish() {
        isListening = false
        level = 0
        request = nil
    }

    private func talk(_ voice: AsyncStream<VoiceChunk>, _ connection: RemoteConnection) async {
        do { try await Task.sleep(for: Self.shortest) } catch { return finish() }
        started = true
        let limit = Task {
            try await Task.sleep(for: Self.longest)
            source.stop()
        }
        defer { limit.cancel() }
        do {
            try await connection.startSiri()
        } catch {
            source.stop()
            connection.stopSiri()  // it may have come up all the same
            if !Task.isCancelled { show(.unavailable) }
            return finish()
        }
        var heard = false
        for await chunk in voice {
            heard = true
            level = chunk.level
            connection.sendVoice(chunk)
        }
        connection.stopSiri()
        if !heard, !Task.isCancelled { show(.nothingHeard) }
        finish()
    }

    func release() {
        guard isListening else { return }
        source.stop()
        guard !started else { return }
        request?.cancel()
        show(.holdToTalk)
    }

    /// The connection is gone.
    func cancel() {
        source.stop()
        request?.cancel()
        show(nil)
    }

    private func askPermission() {
        isAskingPermission = true
        Task {
            let granted = await AVAudioApplication.requestRecordPermission()
            isAskingPermission = false
            show(granted ? .microphoneReady : .microphoneDenied)
        }
    }

    private func show(_ notice: Notice?) {
        self.notice = notice
        hiding?.cancel()
        guard notice != nil else { return }
        hiding = Task {
            try? await Task.sleep(for: .seconds(notice == .microphoneDenied ? 10 : 4))
            if !Task.isCancelled { self.notice = nil }
        }
    }
}
