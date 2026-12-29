import Foundation
import Network

/// The parts of Apple's MediaRemote messages used here. Numbers are Protocol Buffers fields.
public enum MediaRemote {
    public enum Kind: Int, Sendable {
        case setState = 4, deviceInfo = 15, clientUpdatesConfig = 16, playbackQueueRequest = 32, setConnectionState = 38
        case setNowPlayingClient = 46, setNowPlayingPlayer = 47, removeClient = 53, removePlayer = 54
        case updateClient = 55, updateContentItem = 56

        /// Which field of the envelope holds the contents.
        public var field: Int {
            switch self {
            case .setState: 9
            case .deviceInfo: 20
            case .clientUpdatesConfig: 21
            case .playbackQueueRequest: 37
            case .setConnectionState: 42
            case .setNowPlayingClient: 50
            case .setNowPlayingPlayer: 51
            case .removeClient: 57
            case .removePlayer: 58
            case .updateClient: 59
            case .updateContentItem: 60
            }
        }
    }

    public static func envelope(_ kind: Kind, _ contents: Proto, identifier: String? = nil) -> Proto {
        var message: Proto = [1: .int(kind.rawValue)]
        if let identifier { message.set(2, .string(identifier)) }
        message.set(85, .string(UUID().uuidString))
        message.set(kind.field, .message(contents))
        return message
    }

    static func deviceInfo(id: String, name: String) -> Proto {
        [1: .string(id), 2: .string(name), 3: .string("iPhone"), 4: .string("18G82"), 5: .string("com.apple.TVRemote"),
         6: .string("344.28"), 7: .int(1), 8: .int(108), 9: .bool(true), 10: .bool(true), 12: .string("com.apple.TVMusic"),
         13: .bool(true), 14: .bool(true), 15: .bool(true), 17: .int(2), 21: .int(1), 22: .int(1)]
    }
}

/// Follows what every app on the TV says it's playing, and works out which one counts.
public struct PlayerStates {
    private struct Player {
        struct Position: Equatable {
            var elapsed: Double
            var measured: Date
        }

        var state: Int?
        var items: [Proto] = []
        var location = 0
        /// When the position was last heard, in case it doesn't say when it was measured.
        var received = Date()
        /// Where playback was when its speed changed without news of the position, and what the app had said before that.
        var settled: (position: Position, after: Position)?

        var current: Proto? { items.indices.contains(location) ? items[location] : nil }
        var playback: PlaybackState? { state.flatMap { PlaybackState(rawValue: Int64($0)) } }
        var speed: Double { playback?.isPlaying == true ? current?.message(2)?.number(39) ?? 1 : 0 }

        /// What the app last said about the position.
        var reported: Position? {
            guard let metadata = current?.message(2) else { return nil }
            let time = metadata.number(74).flatMap { $0 > 0 ? Date(timeIntervalSinceReferenceDate: $0) : nil }
            guard let elapsed = metadata.number(35) ?? (time == nil ? nil : 0) else { return nil }
            return Position(elapsed: elapsed, measured: time ?? received)
        }

        var position: Position? {
            if let settled, settled.after == reported { settled.position } else { reported }
        }

        /// Call after a change. Pausing or resuming doesn't always come with a new position, and the old one
        /// can't be used with the new speed.
        mutating func settle(from old: Player, at now: Date) {
            guard speed != old.speed, let reported, reported == old.reported, let position = old.position else { return }
            let moved = max(now.timeIntervalSince(position.measured), 0) * old.speed
            settled = (Position(elapsed: position.elapsed + moved, measured: now), reported)
        }
    }

    /// An app that restarts is briefly there twice.
    private struct AppID: Hashable {
        var bundle: String
        var process: Int?
    }

    private struct App {
        var name: String?
        var active: String?
        var players: [String: Player] = [:]
    }

    private static let defaultPlayer = "MediaRemote-DefaultPlayer"
    private var apps: [AppID: App] = [:]
    private var activeApp: AppID?

    public init() {}

    private var active: Player? {
        activeApp.flatMap { apps[$0] }.flatMap { $0.players[$0.active ?? Self.defaultPlayer] }
    }

    /// Applies a message from the TV. Ignores those about other things.
    public mutating func apply(_ message: Proto, received: Date = Date()) {
        guard let kind = message.int(1).flatMap(MediaRemote.Kind.init), let contents = message.message(kind.field) else { return }
        switch kind {
        case .setNowPlayingClient:
            activeApp = contents.message(1).flatMap { note($0) }
        case .updateClient:
            _ = contents.message(1).flatMap { note($0) }
        case .setNowPlayingPlayer:
            guard let path = contents.message(1), let app = path.message(2).flatMap({ note($0) }) else { return }
            apps[app]?.active = path.message(3)?.string(1)?.nonEmpty
        case .removeClient:
            guard let app = contents.message(1).flatMap(find) else { return }
            apps[app] = nil
            if activeApp == app { activeApp = nil }
        case .removePlayer:
            guard let path = contents.message(1), let app = path.message(2).flatMap(find), let player = path.message(3)?.string(1) else { return }
            apps[app]?.players[player] = nil
            if apps[app]?.active == player { apps[app]?.active = nil }
        case .setState:
            change(contents.message(9), received) { player in
                if let state = contents.int(6) { player.state = state }
                if let queue = contents.message(3) {
                    player.items = queue.messages(2)
                    player.location = queue.int(1) ?? 0
                    if player.current?.message(2)?.has(35) == true { player.received = received }
                }
            }
        case .updateContentItem:
            change(contents.message(2), received) { player in
                for update in contents.messages(1) {
                    guard let index = player.items.firstIndex(where: { $0.string(1) == update.string(1) }) else { continue }
                    var metadata = player.items[index].message(2) ?? [:]
                    let changes = update.message(2) ?? [:]
                    if changes.has(35) {
                        metadata.remove(74)  // that was for the old position
                        if index == player.location { player.received = received }
                    }
                    metadata.update(with: changes)
                    player.items[index].update(with: update)
                    player.items[index].set(2, .message(metadata))
                }
            }
        case .deviceInfo, .clientUpdatesConfig, .playbackQueueRequest, .setConnectionState: break
        }
    }

    private func find(_ client: Proto) -> AppID? {
        guard let bundle = client.string(2)?.nonEmpty else { return nil }
        return AppID(bundle: bundle, process: client.int(1) ?? apps.keys.first { $0.bundle == bundle }?.process)
    }

    /// Remembers an app.
    private mutating func note(_ client: Proto) -> AppID? {
        guard let id = find(client) else { return nil }
        apps[id, default: App()].name = client.string(7)?.nonEmpty ?? apps[id]?.name
        return id
    }

    private mutating func change(_ path: Proto?, _ received: Date, _ body: (inout Player) -> Void) {
        guard let app = path?.message(2).flatMap({ note($0) }) else { return }
        let id = path?.message(3)?.string(1)?.nonEmpty ?? Self.defaultPlayer
        let old = apps[app]?.players[id] ?? Player()
        var new = old
        body(&new)
        new.settle(from: old, at: received)
        apps[app]?.players[id] = new
    }

    /// Identifies the current artwork, if there is any.
    public var artworkID: String? {
        guard let item = active?.current, let metadata = item.message(2), metadata.bool(19) == true else { return nil }
        return [activeApp?.bundle, metadata.string(80) ?? metadata.string(44) ?? item.string(1)].compactMap { $0 }.joined(separator: " ")
    }

    /// Where the current item is in its queue.
    var location: Int { active?.location ?? 0 }

    /// Nil if nothing is playing.
    public func current(artwork: Data? = nil) -> NowPlaying? {
        guard let id = activeApp, let app = apps[id], let player = active,
              let state = player.playback, state != .stopped else { return nil }
        let metadata = player.current?.message(2)
        if metadata == nil, !state.isPlaying { return nil }
        func text(_ field: Int) -> String? { metadata?.string(field)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty }
        let title = text(1), album = text(6)
        // A show for episodes, else whoever made it and where it's from.
        let source = text(63) ?? [text(7) ?? text(8), album == title ? nil : album].compactMap { $0 }.joined(separator: " — ").nonEmpty
        return NowPlaying(
            title: title, subtitle: source ?? text(2), season: metadata?.int(10), episode: metadata?.int(11),
            appID: id.bundle, appName: app.name, artwork: artwork, isPlaying: state.isPlaying, duration: metadata?.number(14),
            elapsed: player.position?.elapsed, measuredAt: player.position?.measured.timeIntervalSinceReferenceDate,
            rate: metadata?.number(39), received: player.received)
    }
}

/// Reports what's playing in full, over AirPlay. The Companion protocol only has a title and a position.
final class NowPlayingFeed: @unchecked Sendable {
    /// In pixels. Shown at 48 points, so this leaves room for the sharpest displays.
    private static let artworkSize = 192.0
    /// Seconds between attempts. Apps may announce a picture before they have it.
    private static let artworkDelays = [1.0, 3, 10, 30]

    private var session: AirPlaySession!
    private let onChange: @Sendable (NowPlaying?) -> Void

    // On the session's queue.
    private var states = PlayerStates()
    private var artwork: (id: String, data: Data?)?
    private var artworkTask: Task<Void, Never>?
    private var reported: NowPlaying?
    private var waiting: [String: CheckedContinuation<Proto, Error>] = [:]
    private var closed = false

    /// The callbacks run on a private queue.
    init(host: NWEndpoint.Host, port: NWEndpoint.Port, onChange: @escaping @Sendable (NowPlaying?) -> Void,
         onClose: @escaping @Sendable (CompanionError) -> Void) {
        self.onChange = onChange
        session = AirPlaySession(host: host, port: port, onMessage: { [weak self] in self?.received($0) }, onClose: { [weak self] in
            self?.finish($0)
            onClose($0)
        })
    }

    func open(_ credentials: Credentials, _ client: RemoteConnection.ClientInfo) async throws {
        do {
            try await session.open(credentials, client)
            // The TV says nothing until it knows who's asking.
            _ = try await request(.deviceInfo, MediaRemote.deviceInfo(id: credentials.clientID, name: client.name))
            session.queue.sync { session.send(MediaRemote.envelope(.setConnectionState, [1: .int(2)])) }
            _ = try await request(.clientUpdatesConfig, [1: .bool(true), 2: .bool(true), 3: .bool(false), 4: .bool(false), 5: .bool(false)])
        } catch {
            close()
            throw error
        }
    }

    func close() {
        session.close()
        session.queue.async { self.finish(.closed(nil)) }
    }

    private func finish(_ error: CompanionError) {
        closed = true
        artworkTask?.cancel()
        let pending = waiting.values
        waiting = [:]
        pending.forEach { $0.resume(throwing: error) }
    }

    private func request(_ kind: MediaRemote.Kind, _ contents: Proto, timeout: TimeInterval = 5) async throws -> Proto {
        let id = UUID().uuidString
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Proto, Error>) in
            session.queue.async {
                guard !self.closed else { return continuation.resume(throwing: CompanionError.closed(nil)) }
                self.waiting[id] = continuation
                self.session.send(MediaRemote.envelope(kind, contents, identifier: id))
                self.session.queue.asyncAfter(deadline: .now() + timeout) { [weak self = self] in
                    self?.waiting.removeValue(forKey: id)?.resume(throwing: CompanionError.timedOut)
                }
            }
        }
    }

    private func received(_ message: Proto) {
        if let id = message.string(2), let continuation = waiting.removeValue(forKey: id) { return continuation.resume(returning: message) }
        states.apply(message)
        fetchArtwork()
        report()
    }

    private func report() {
        guard !closed else { return }  // someone else reports from here on
        let now = states.current(artwork: artwork?.id == states.artworkID ? artwork?.data : nil)
        guard now != reported else { return }
        reported = now
        onChange(now)
    }

    private func fetchArtwork() {
        guard states.artworkID != artwork?.id else { return }
        artworkTask?.cancel()
        artwork = states.artworkID.map { ($0, nil) }
        guard let id = states.artworkID, !closed else { return }
        artworkTask = Task { [weak self] in
            for delay in Self.artworkDelays + [0] {
                guard await self?.loadArtwork(id) == false else { return }
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    /// Returns false if it's worth asking again.
    private func loadArtwork(_ id: String) async -> Bool {
        func isCurrent() -> Bool { !closed && artwork?.id == id && !Task.isCancelled }
        guard let location = session.queue.sync(execute: { isCurrent() ? states.location : nil }) else { return true }
        // Any width that goes with the height.
        let reply = try? await request(.playbackQueueRequest, [
            1: .int(location), 2: .int(1), 4: .double(-1), 5: .double(Self.artworkSize), 13: .bool(true),
        ])
        let data = reply?.message(MediaRemote.Kind.setState.field)?.message(3)?.messages(2).first?.data(3)?.nonEmpty
        return session.queue.sync {
            guard isCurrent() else { return true }
            guard let data else { return false }
            artwork = (id, data)
            report()
            return true
        }
    }
}
