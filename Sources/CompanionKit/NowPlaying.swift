import Foundation

/// What the Apple TV is playing. Apps fill in as much or as little of this as they like.
public struct NowPlaying: Equatable, Sendable {
    public var title: String?
    /// The show, or the artist and album.
    public var subtitle: String?
    public var season: Int?
    public var episode: Int?
    /// Bundle ID of the app that's playing.
    public var appID: String?
    public var appName: String?
    /// An encoded image.
    public var artwork: Data?
    public var isPlaying: Bool
    /// In seconds. Nil if it isn't known, as with live streams.
    public var duration: Double?
    /// The position in seconds at `measuredAt`, moving by `rate` seconds per second since.
    public var elapsed: Double?
    public var measuredAt: Date
    public var rate: Double

    /// Drops numbers that make no sense. `measuredAt` is in seconds since 2001, and `received` stands in if it's missing.
    public init(title: String?, subtitle: String? = nil, season: Int? = nil, episode: Int? = nil, appID: String? = nil, appName: String? = nil,
                artwork: Data? = nil, isPlaying: Bool, duration: Double? = nil, elapsed: Double? = nil, measuredAt: Double? = nil,
                rate: Double? = nil, received: Date = Date()) {
        self.title = title
        self.subtitle = subtitle
        self.season = season.flatMap { (1..<100_000).contains($0) ? $0 : nil }
        self.episode = episode.flatMap { (1..<100_000).contains($0) ? $0 : nil }
        self.appID = appID
        self.appName = appName
        self.artwork = artwork
        self.isPlaying = isPlaying
        // Live streams report no length, zero, or something enormous.
        self.duration = duration.flatMap { $0 > 0 && $0 < 360_000 ? $0 : nil }
        let measured = measuredAt.flatMap { $0 > 0 && $0.isFinite ? Date(timeIntervalSinceReferenceDate: $0) : nil }
        // Some apps say when they started without spelling out that it was from the beginning.
        self.elapsed = elapsed.flatMap { $0.isFinite ? $0 : nil } ?? (measured == nil ? nil : 0)
        self.measuredAt = measured ?? received
        self.rate = rate.flatMap { $0.isFinite ? $0 : nil } ?? 1
    }

    /// Seconds from the start, or nil if the position or the length isn't known.
    public func position(at date: Date) -> Double? {
        guard let duration, let elapsed else { return nil }
        // The TV's clock may be slightly ahead of this one.
        let since = isPlaying ? max(date.timeIntervalSince(measuredAt), 0) * rate : 0
        return min(max(elapsed + since, 0), duration)
    }
}

/// MediaRemote's playback states.
enum PlaybackState: Int64 {
    case playing = 1, paused, stopped, interrupted, seeking
    var isPlaying: Bool { self == .playing || self == .seeking }
}

/// The keyed archive of a private class (TVRCNowPlayingInfo) that the Companion protocol describes playback with.
public enum NowPlayingArchive {
    /// Nil if nothing is playing. Every message is a complete description, not a change to the last one.
    public static func read(_ data: Data, received: Date = Date()) -> NowPlaying? {
        guard let plist = BPlist(decoding: data), plist.archived("root") != nil else { return nil }
        func info(_ key: String) -> BPlist? { plist.archived("root", key) }
        func metadata(_ key: String) -> BPlist? { plist.archived("root", "metadata", key) }
        func text(_ key: String) -> String? {
            // Mutable strings are archived as objects of their own.
            let value = metadata(key)?.stringValue ?? plist.archived("root", "metadata", key, "NS.string")?.stringValue
            return value?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        }
        let rate = info("playbackRate")?.doubleValue
        let known = info("playbackState")?.intValue.flatMap(PlaybackState.init)
        let state = known ?? (rate ?? 0 == 0 ? .paused : .playing)
        let title = text("title"), episode = text("episodeTitle")
        guard state != .stopped, title != nil || known != nil else { return nil }
        return NowPlaying(
            title: episode ?? title, subtitle: episode == nil || episode == title ? nil : title,
            season: metadata("seasonNumber")?.intValue.map(Int.init), episode: metadata("episodeNumber")?.intValue.map(Int.init),
            appID: text("bundleID"), artwork: (info("imageData")?.dataValue ?? plist.archived("root", "imageData", "NS.data")?.dataValue)?.nonEmpty,
            isPlaying: state.isPlaying, duration: metadata("duration")?.doubleValue, elapsed: metadata("timeOffset")?.doubleValue,
            measuredAt: metadata("timestamp")?.doubleValue, rate: rate, received: received)
    }
}

extension Collection {
    var nonEmpty: Self? { isEmpty ? nil : self }
}
