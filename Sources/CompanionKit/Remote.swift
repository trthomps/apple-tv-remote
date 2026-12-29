import Foundation
import Network

public enum RemoteButton: UInt64, Sendable, CaseIterable {
    case up = 1, down, left, right, menu, select, home, volumeUp, volumeDown, siri
    case screensaver, sleep, wake, playPause, channelUp, channelDown, guide, pageUp, pageDown
}

public enum TouchPhase: UInt64, Sendable { case began = 1, moved = 3, ended = 4, click = 5 }

public struct TVApp: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
}

public enum RemoteEvent: Sendable, Equatable {
    case power(on: Bool)
    case volumeControl(available: Bool)
    /// A text field gained focus on the TV. `secure` means it's for a password.
    case keyboardShown(text: String, secure: Bool = false)
    case keyboardHidden
    /// Playback started, changed or ended (nil).
    case nowPlaying(NowPlaying?)
    case closed(CompanionError)
}

/// A paired, encrypted remote-control session.
public final class RemoteConnection: @unchecked Sendable {
    /// Size of the virtual touch surface. Coordinates outside it are clamped.
    public static let touchSize = 1000.0

    public struct ClientInfo: Sendable {
        /// Stable per-installation identifier, 12 hex digits.
        public var installID: String
        public var name: String
        public init(installID: String, name: String) { self.installID = installID; self.name = name }

        /// Not this Mac's real address, but something of that form.
        var macAddress: String {
            stride(from: 0, to: 12, by: 2).map { String(installID.dropFirst($0).prefix(2)).uppercased() }.joined(separator: ":")
        }
    }

    private let session: CompanionSession
    private let started = DispatchTime.now().uptimeNanoseconds
    private let lock = NSLock()
    private var keyboardSession: Data?
    /// The Companion protocol's idea of what's playing, and AirPlay's more complete one.
    private var basicPlayback: NowPlaying?
    private var fullPlayback: NowPlaying?
    private var feed: NowPlayingFeed?
    private var feedTask: Task<Void, Never>?
    /// The wait before trying AirPlay again.
    private var feedPause: Task<Void, Never>?
    private var ended = false
    private var siriIsOpen = false
    private let onEvent: @Sendable (RemoteEvent) -> Void

    private init(session: CompanionSession, onEvent: @escaping @Sendable (RemoteEvent) -> Void) {
        self.session = session
        self.onEvent = onEvent
    }

    public static func open(endpoint: NWEndpoint, airPlayPort: NWEndpoint.Port = 7000, credentials: Credentials, client: ClientInfo,
                            onEvent: @escaping @Sendable (RemoteEvent) -> Void) async throws -> RemoteConnection {
        let session = CompanionSession(endpoint: endpoint)
        let remote = RemoteConnection(session: session, onEvent: onEvent)
        session.setHandlers(
            event: { [weak remote] in remote?.received($0, $1) },
            close: { [weak remote] in
                remote?.stopFeed()
                onEvent(.closed($0 as? CompanionError ?? .closed(nil)))
            })
        do {
            try await session.open()
            try await session.verify(credentials)
            try await remote.start(credentials, client)
            try await session.checkOpen()
            remote.startFeed(port: airPlayPort, credentials, client)
            return remote
        } catch {
            session.close()
            throw error
        }
    }

    deinit { stopFeed() }

    public func close() {
        stopFeed()
        if lock.withLock({ siriIsOpen }) { stopSiri() }  // or it would go on waiting for speech
        send("_sessionStop", ["_srvT": "com.apple.tvremoteservices", "_sid": .int(sessionID)])
        session.close()
    }

    private var sessionID: UInt64 = 0

    private func start(_ credentials: Credentials, _ client: ClientInfo) async throws {
        // The Apple TV expects a phone-like description. These values are known to be accepted.
        _ = try await request("_systemInfo", [
            "_bf": 0, "_cf": 512, "_clFl": 128, "_i": .string(client.installID), "_idsID": .data(Data(credentials.clientID.utf8)),
            "_pubID": .string(client.macAddress), "_sf": 256, "_sv": "170.18", "model": "iPhone10,6", "name": .string(client.name),
        ])
        _ = try await request("_touchStart", ["_height": .double(Self.touchSize), "_tFl": 0, "_width": .double(Self.touchSize)])
        let localID = UInt64(UInt32.random(in: 0...UInt32.max))
        let reply = try await request("_sessionStart", ["_srvT": "com.apple.tvremoteservices", "_sid": .int(localID)])
        if let remoteID = reply["_sid"]?.intValue { sessionID = (remoteID & 0xFFFF_FFFF) << 32 | localID }

        // Everything below is optional: older or newer tvOS versions may refuse or ignore some of it,
        // so nothing waits for the answers.
        send("TVRCSessionStart", ["ProtocolVersionKey": "1.2"])
        for event in ["_iMC", "SystemStatus", "TVSystemStatus", "NowPlayingInfo"] {
            session.post(Self.message("_interest", type: 1, ["_regEvents": .array([.string(event)])]))
        }
        send("FetchCurrentNowPlayingInfoEvent", [:])  // answered with a NowPlayingInfo event
        Task { [weak self] in if let keyboard = try? await self?.request("_tiStart", [:]) { self?.keyboardChanged(keyboard) } }
        Task { [weak self] in if let state = try? await self?.request("FetchAttentionState", [:]) { self?.powerChanged(state) } }
    }

    // MARK: Commands

    private static func message(_ name: String, type: UInt64, _ content: OPACK) -> OPACK {
        ["_i": .string(name), "_t": .int(type), "_c": content]
    }

    @discardableResult
    public func request(_ name: String, _ content: OPACK, timeout: TimeInterval = 6) async throws -> OPACK {
        try await session.exchange(.encrypted, Self.message(name, type: 2, content), timeout: timeout)["_c"] ?? [:]
    }

    /// A request whose reply doesn't matter.
    private func send(_ name: String, _ content: OPACK) { session.post(Self.message(name, type: 2, content)) }

    /// Presses or releases a button. Calls made in order arrive in order.
    public func button(_ button: RemoteButton, down: Bool) {
        send("_hidC", Self.press(button, down))
    }

    private static func press(_ button: RemoteButton, _ down: Bool) -> OPACK {
        ["_hBtS": down ? 1 : 2, "_hidC": .int(button.rawValue)]
    }

    /// The release always follows, soon enough that a slow reply can't turn the tap into a long press.
    public func tap(_ button: RemoteButton) async throws {
        _ = try? await request("_hidC", Self.press(button, true), timeout: 0.3)
        try await request("_hidC", Self.press(button, false))
    }

    /// Sleep and wake act on release alone.
    public func setPower(on: Bool) async throws {
        try await request("_hidC", Self.press(on ? .wake : .sleep, false))
    }

    public func touch(_ phase: TouchPhase, x: Double, y: Double) {
        func clamp(_ v: Double) -> OPACK { .int(UInt64(min(max(v, 0), Self.touchSize))) }
        session.post(Self.message("_hidT", type: 1, [
            "_ns": .int(DispatchTime.now().uptimeNanoseconds - started), "_tFg": 1,
            "_cx": clamp(x), "_tPh": .int(phase.rawValue), "_cy": clamp(y),
        ]))
    }

    public func skip(seconds: Double) async throws { try await request("_mcc", ["_mcc": 7, "_skpS": .double(seconds)]) }
    /// 0…1, or nil if the TV's volume can't be read.
    public func volume() async throws -> Double? { try await request("_mcc", ["_mcc": 5])["_vol"]?.doubleValue }
    public func setVolume(_ level: Double) async throws { try await request("_mcc", ["_mcc": 6, "_vol": .double(min(max(level, 0), 1))]) }

    public func apps() async throws -> [TVApp] {
        (try await request("FetchLaunchableApplicationsEvent", [:]).entries ?? []).compactMap {
            guard let id = $0.key.stringValue, let name = $0.value.stringValue else { return nil }
            return TVApp(id: id, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func launch(_ app: TVApp) async throws { try await request("_launchApp", ["_bundleID": .string(app.id)]) }

    // MARK: Siri

    /// Brings up Siri on the TV, listening. Returns once it's ready for `sendVoice`.
    public func startSiri(timeout: TimeInterval = 4) async throws {
        lock.withLock { siriIsOpen = true }
        _ = try await session.exchange(.encrypted, Self.siri("_siriStart"), timeout: timeout)
    }

    public func sendVoice(_ chunk: VoiceChunk) {
        if !chunk.packets.isEmpty { session.post(Self.voiceEvent(chunk)) }
    }

    package static func voiceEvent(_ chunk: VoiceChunk) -> OPACK {
        var offset = 0
        let layout = chunk.packets.map { packet -> OPACK in
            defer { offset += packet.count }
            return .dict([.init(1, .int(UInt64(packet.count))), .init(2, .int(UInt64(offset)))])
        }
        return message("_siA", type: 1, .dict([
            .init(3, .data(chunk.packets.reduce(Data(), +))), .init(4, .double(chunk.level)), .init(5, .array(layout)),
        ]))
    }

    /// The request is complete, so Siri answers it.
    public func stopSiri() {
        lock.withLock { siriIsOpen = false }
        session.post(Self.siri("_siriStop"))
    }

    private static func siri(_ name: String) -> OPACK {
        var message = message(name, type: 2, [:])
        // Push to talk, rather than "Hey Siri".
        message.set("_pttEligible", true)
        message.set("_isVT", false)
        return message
    }

    // MARK: Keyboard

    /// Updates the focused text field from `old` to `new`. Does nothing if no field is focused.
    public func replaceText(_ old: String, with new: String) {
        guard old != new, let id = lock.withLock({ keyboardSession }) else { return }
        // Strings compare by grapheme, so check that appending really reproduces the new text.
        if new.hasPrefix(old), old + new.dropFirst(old.count) == new {
            sendText(KeyboardArchive.insert(String(new.dropFirst(old.count)), session: id))
        } else {
            sendText(KeyboardArchive.clear(session: id))
            if !new.isEmpty { sendText(KeyboardArchive.insert(new, session: id)) }
        }
    }

    private func sendText(_ archive: Data) {
        session.post(Self.message("_tiC", type: 1, ["_tiV": 1, "_tiD": .data(archive)]))
    }

    private func keyboardChanged(_ content: OPACK) {
        let state = content["_tiD"]?.dataValue.flatMap(KeyboardArchive.read)
        lock.withLock { keyboardSession = state?.session }
        onEvent(state.map { .keyboardShown(text: $0.text, secure: $0.secure) } ?? .keyboardHidden)
    }

    // MARK: What's playing

    private var playback: NowPlaying? {
        guard var info = fullPlayback else { return basicPlayback }
        // Apps can start playing before they say what.
        if info.title == nil, let basic = basicPlayback, basic.appID == nil || basic.appID == info.appID {
            info.title = basic.title
            info.subtitle = info.subtitle ?? basic.subtitle
        }
        return info
    }

    private func playbackChanged(_ change: (RemoteConnection) -> Void) {
        // Reported under the lock, so that updates from the two sources can't overtake each other.
        lock.withLock {
            let before = playback
            change(self)
            let after = playback
            if before != after, !ended { onEvent(.nowPlaying(after)) }
        }
    }

    /// Keeps an AirPlay session open for as long as this connection lasts. Everything else works without it.
    private func startFeed(port: NWEndpoint.Port, _ credentials: Credentials, _ client: ClientInfo) {
        guard let host = session.remoteHost else { return }
        let task = Task { [weak self] in
            var delay = 2.0
            while !Task.isCancelled {
                let (closing, closed) = AsyncStream<Never>.makeStream()
                let feed = NowPlayingFeed(host: host, port: port, onChange: { [weak self] info in self?.playbackChanged { $0.fullPlayback = info } },
                                          onClose: { _ in closed.finish() })
                guard self?.adopt(feed) == true else { return }
                do {
                    try await feed.open(credentials, client)
                    let opened = ContinuousClock.now
                    for await _ in closing {}
                    if ContinuousClock.now - opened > .seconds(30) { delay = 2 }
                } catch CompanionError.notPaired {
                    return
                } catch {}
                self?.playbackChanged { $0.fullPlayback = nil }
                let pause = Task { [delay] in _ = try? await Task.sleep(for: .seconds(delay)) }
                guard self?.adopt(pause) == true else { return pause.cancel() }
                await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
                delay = pause.isCancelled ? 2 : min(delay * 2, 15)
            }
        }
        lock.withLock { if ended { task.cancel() } else { feedTask = task } }
    }

    private func adopt(_ feed: NowPlayingFeed) -> Bool {
        lock.withLock {
            if !ended { self.feed = feed }
            return !ended
        }
    }

    private func adopt(_ pause: Task<Void, Never>) -> Bool {
        lock.withLock {
            if !ended { feedPause = pause }
            return !ended
        }
    }

    private func stopFeed() {
        let (feed, task) = lock.withLock {
            ended = true
            return (self.feed, feedTask)
        }
        task?.cancel()
        feed?.close()
    }

    // MARK: Events

    private func received(_ name: String, _ content: OPACK) {
        switch name {
        case "_iMC":
            if let flags = content["_mcF"]?.intValue { onEvent(.volumeControl(available: flags & 0x100 != 0)) }
        case "SystemStatus", "TVSystemStatus": powerChanged(content)
        case "NowPlayingInfo":
            guard let archive = content["NowPlayingInfoKey"]?.dataValue else { return }
            let info = NowPlayingArchive.read(archive)
            playbackChanged { $0.basicPlayback = info }
        case "_tiStarted": keyboardChanged(content)
        case "_tiStopped": keyboardChanged([:])
        default: break
        }
    }

    private func powerChanged(_ content: OPACK) {
        guard let state = content["state"]?.intValue, (1...4).contains(state) else { return }
        // AirPlay may have been out of reach while the TV was asleep.
        if state != 1 { lock.withLock { feedPause }?.cancel() }
        onEvent(.power(on: state != 1))
    }
}

/// The keyed archives tvOS exchanges for its on-screen keyboard.
public enum KeyboardArchive {
    /// Where TITextInputTraits keeps `secureTextEntry` in its archived flags.
    public static let secureFlag: Int64 = 0x0100_0000

    public static func read(_ data: Data) -> (session: Data, text: String, secure: Bool)? {
        guard let plist = BPlist(decoding: data), let session = plist.archived("sessionUUID"),
              let id = session.dataValue ?? plist.archived("sessionUUID", "NS.uuidbytes")?.dataValue else { return nil }
        let flags = plist.archived("documentTraits", "tiTraits", "flags")?.intValue ?? 0
        return (id, plist.archived("documentState", "docSt", "contextBeforeInput")?.stringValue ?? "", flags & secureFlag != 0)
    }

    private static func classInfo(_ name: String) -> BPlist {
        .dict(["$classname": .string(name), "$classes": .array([.string(name), .string("NSObject")])])
    }

    private static func archive(_ objects: [BPlist]) -> Data {
        BPlist.dict([
            "$version": .int(100_000), "$archiver": .string("RTIKeyedArchiver"),
            "$top": .dict(["textOperations": .uid(1)]), "$objects": .array([.string("$null")] + objects),
        ]).encoded()
    }

    public static func insert(_ text: String, session: Data) -> Data {
        archive([
            .dict(["keyboardOutput": .uid(2), "$class": .uid(7), "targetSessionUUID": .uid(5)]),
            .dict(["insertionText": .uid(3), "$class": .uid(4)]),
            .string(text),
            classInfo("TIKeyboardOutput"),
            .dict(["NS.uuidbytes": .data(session), "$class": .uid(6)]),
            classInfo("NSUUID"),
            classInfo("RTITextOperations"),
        ])
    }

    public static func clear(session: Data) -> Data {
        archive([
            .dict(["$class": .uid(7), "targetSessionUUID": .uid(5), "keyboardOutput": .uid(2), "textToAssert": .uid(4)]),
            .dict(["$class": .uid(3)]),
            classInfo("TIKeyboardOutput"),
            .string(""),
            .dict(["NS.uuidbytes": .data(session), "$class": .uid(6)]),
            classInfo("NSUUID"),
            classInfo("RTITextOperations"),
        ])
    }
}
