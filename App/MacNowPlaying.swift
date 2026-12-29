import AppKit
import CompanionKit
import MediaPlayer

/// Shows what the TV is playing in the Mac's own Now Playing controls, as if this app were the player.
/// macOS then sends it the media keys too, so it only takes that place while something plays, or was just paused.
@MainActor
final class MacNowPlaying {
    enum Command: Equatable { case play, pause, toggle, skip(Double) }

    /// How long something may be paused before another app gets the place back.
    static let patience: TimeInterval = 600

    private let onCommand: (Command) -> Void
    private let center = MPNowPlayingInfoCenter.default()
    private var targets: [(command: MPRemoteCommand, token: Any)] = []
    private var state = MPNowPlayingPlaybackState.unknown
    private var wasPlaying = false
    private var lastPlayed: Date?
    private var expiry: Task<Void, Never>?

    var isShowing: Bool { !targets.isEmpty }

    init(onCommand: @escaping (Command) -> Void) { self.onCommand = onCommand }

    func show(_ info: NowPlaying, artwork: NSImage?, from device: String?) {
        if info.isPlaying || wasPlaying { lastPlayed = Date() }
        wasPlaying = info.isPlaying
        expiry?.cancel()
        if !info.isPlaying {
            // Something that was already paused when we found it may have been so for days.
            let left = lastPlayed.map { Self.patience - Date().timeIntervalSince($0) } ?? 0
            guard left > 0 else { return clear() }
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(left))
                if !Task.isCancelled { self?.clear() }
            }
        }
        if targets.isEmpty { addTargets() }
        var values: [String: Any] = [MPMediaItemPropertyTitle: info.displayTitle, MPNowPlayingInfoPropertyPlaybackRate: info.isPlaying ? info.rate : 0]
        values[MPMediaItemPropertyArtist] = info.displayDetails
        values[MPMediaItemPropertyAlbumTitle] = device
        if let position = info.position(at: Date()) {
            values[MPMediaItemPropertyPlaybackDuration] = info.duration
            values[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        }
        if let artwork { values[MPMediaItemPropertyArtwork] = Self.wrap(artwork) }
        center.nowPlayingInfo = values
        // Only when it changes: saying it again could take the place back from an app that started since.
        let state: MPNowPlayingPlaybackState = info.isPlaying ? .playing : .paused
        if state != self.state { self.state = state; center.playbackState = state }
    }

    /// Gives the place back. For that, macOS also wants the commands gone.
    func clear() {
        if wasPlaying { lastPlayed = Date() }
        wasPlaying = false
        expiry?.cancel()
        guard isShowing else { return }
        for target in targets {
            target.command.removeTarget(target.token)
            target.command.isEnabled = false
        }
        targets = []
        state = .stopped
        center.playbackState = .stopped
        center.nowPlayingInfo = nil
    }

    /// For another TV, whose paused film has nothing to do with what was playing here.
    func forget() {
        clear()
        lastPlayed = nil
    }

    private func addTargets() {
        let commands = MPRemoteCommandCenter.shared()
        for command in [commands.skipForwardCommand, commands.skipBackwardCommand] { command.preferredIntervals = [10] }
        add(commands.playCommand, .play)
        add(commands.pauseCommand, .pause)
        add(commands.togglePlayPauseCommand, .toggle)
        add(commands.skipForwardCommand, .skip(10))
        add(commands.skipBackwardCommand, .skip(-10))
    }

    private func add(_ remote: MPRemoteCommand, _ command: Command) {
        remote.isEnabled = true
        let token = remote.addTarget { @Sendable [weak self] _ in
            DispatchQueue.main.async { self?.onCommand(command) }
            return .success
        }
        targets.append((remote, token))
    }

    /// macOS asks for the picture on a queue of its own.
    private nonisolated static func wrap(_ image: NSImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }
}

extension NowPlaying {
    var displayTitle: String { title ?? appName ?? (isPlaying ? "Playing" : "Paused") }

    var displayDetails: String? {
        var parts = [subtitle].compactMap { $0 }
        switch (season, episode) {
        case (let season?, let episode?): parts.append("S\(season), E\(episode)")
        case (nil, let episode?): parts.append("Episode \(episode)")
        default: break
        }
        if parts.isEmpty, displayTitle != appName, let appName { parts = [appName] }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
