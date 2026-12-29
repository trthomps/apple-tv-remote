import AppIntents

// Compiled into both the app and the Control Center extension. The system runs these in the app's
// process, so the extension only needs their declarations.

/// What the running app does when an intent fires. Stays empty in the extension.
@MainActor
enum IntentBridge {
    static var showRemote: (() -> Void)? { didSet { deliver() } }
    static var playPause: (() async throws -> Void)?
    /// An intent can arrive before the app has finished launching.
    private static var showRequested = false

    static func requestRemote() {
        showRequested = true
        deliver()
    }

    private static func deliver() {
        guard showRequested, let showRemote else { return }
        showRequested = false
        showRemote()
    }
}

struct OpenRemoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Open TV Remote"
    static let description = IntentDescription("Shows the Apple TV remote.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        IntentBridge.requestRemote()
        return .result()
    }
}

/// `AudioPlaybackIntent` makes the system run this in the app without bringing it forward.
struct PlayPauseIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play or Pause Apple TV"
    static let description = IntentDescription("Toggles playback on the Apple TV you last controlled.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try await IntentBridge.playPause?()
        return .result()
    }
}
