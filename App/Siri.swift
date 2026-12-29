import AVFAudio
import CompanionKit
import Observation

/// Talking to Siri on the TV: hold, speak, let go.
@MainActor
@Observable
final class Siri {
    enum Notice: Equatable {
        case holdToTalk, notReadyYet, microphoneReady, microphoneDenied, nothingHeard, unavailable

        var text: String {
            switch self {
            case .holdToTalk: "Hold the button while you talk"
            case .notReadyYet: "Hold the button, and talk once it says “Listening…”"
            case .microphoneReady: "Ready. Hold the button while you talk"
            case .microphoneDenied: "TV Remote isn't allowed to use the microphone"
            case .nothingHeard: "No sound came from the Mac's microphone"
            case .unavailable: "Siri didn't answer on this Apple TV"
            }
        }
    }

    private enum State { case idle, preparing, listening }
    private var state = State.idle
    /// Someone is holding the button, or as good as.
    var isActive: Bool { state != .idle }
    /// Sound is arriving, so it's time to talk.
    var isListening: Bool { state == .listening }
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
    @ObservationIgnored private var pressedAt = ContinuousClock.now
    /// Where the next request goes, if the button was pressed again before the last one ended.
    @ObservationIgnored private var next: RemoteConnection?

    /// Longer than any click, and as long as nothing appears on the TV.
    private static let shortest = Duration.milliseconds(300)
    /// Wireless microphones can take a second or two to turn on.
    private static let patience = Duration.seconds(4)
    /// The longest request Apple's remotes allow.
    private static let longest = Duration.seconds(60)

    init(source: VoiceSource = Microphone(), needsPermission: Bool = true) {
        self.source = source
        self.needsPermission = needsPermission
    }

    func press(_ connection: RemoteConnection) {
        guard !isActive, !isAskingPermission else { return }
        show(nil)
        if needsPermission {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: break
            case .undetermined: return askPermission()
            default: return show(.microphoneDenied)
            }
        }
        state = .preparing
        pressedAt = .now
        if request == nil { begin(connection) } else { next = connection }
    }

    private func begin(_ connection: RemoteConnection) {
        show(nil)
        let (voice, output) = AsyncStream<VoiceChunk>.makeStream()
        // Recording starts right away, so the first word isn't lost while the TV gets ready.
        source.start(output)
        started = false
        request = Task {
            await talk(voice, connection)
            request = nil
            level = 0
            if let next {
                self.next = nil
                begin(next)
            } else {
                state = .idle
            }
        }
    }

    private func talk(_ voice: AsyncStream<VoiceChunk>, _ connection: RemoteConnection) async {
        let limit = Task {
            try await Task.sleep(for: Self.patience)
            if !isListening { source.stop() }
            try await Task.sleep(for: Self.longest - Self.patience)
            source.stop()
        }
        defer { limit.cancel() }
        // Without a sound there's no reason to interrupt what's on the TV.
        var chunks = voice.makeAsyncIterator()
        let first = await chunks.next()
        guard !Task.isCancelled else { return }
        guard let first else { return show(.nothingHeard) }
        state = .listening
        level = first.level
        try? await Task.sleep(until: pressedAt + Self.shortest, clock: .continuous)
        // The button may have been let go just as the wait ended.
        guard !Task.isCancelled else { return }
        started = true
        do {
            try await connection.startSiri()
        } catch {
            source.stop()
            connection.stopSiri()  // it may have come up all the same
            if !Task.isCancelled { show(.unavailable) }
            return
        }
        connection.sendVoice(first)
        while let chunk = await chunks.next() {
            if isListening { level = chunk.level }
            connection.sendVoice(chunk)
        }
        connection.stopSiri()
    }

    func release() {
        guard isActive else { return }
        let wasListening = isListening
        state = .idle
        level = 0
        if next != nil {
            next = nil
        } else {
            source.stop()
            guard !started else { return }
            request?.cancel()
        }
        show(!wasListening && ContinuousClock.now - pressedAt > Self.shortest ? .notReadyYet : .holdToTalk)
    }

    /// The connection is gone.
    func cancel() {
        next = nil
        state = .idle
        level = 0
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
