import CompanionKit
import CryptoKit
import Foundation
import Network

/// The Apple TV's side of the Companion protocol, on loopback only. For tests and UI work.
public final class FakeAppleTV: @unchecked Sendable {
    public struct Touch: Equatable, Sendable {
        public var phase, x, y: UInt64
        public init(phase: UInt64, x: UInt64, y: UInt64) { self.phase = phase; self.x = x; self.y = y }
    }

    public let pin: String
    public private(set) var port: UInt16 = 0
    public var airPlayPort: NWEndpoint.Port { NWEndpoint.Port(rawValue: airPlay.port)! }
    private let queue = DispatchQueue(label: "fake-tv")
    private let listener: NWListener
    let identity = Curve25519.Signing.PrivateKey()
    let deviceID = Data(UUID().uuidString.utf8)
    var pairedClients: [Data: Data] = [:]
    /// Commands that get no answer at all.
    fileprivate var ignored: Set<String> = []
    public func ignore(_ commands: Set<String>) { queue.sync { ignored = commands } }
    private var clients: [Client] = []
    private var airPlay: FakeAirPlay!
    private let log: (@Sendable (String) -> Void)?

    // Touched on `queue` only; read through `snapshot`.
    var state = State()
    public struct State: Sendable {
        public var buttons: [String] = []
        public var touches: [Touch] = []
        public var volume = 0.5
        public var text: String?
        public var secure = false
        public var launched: String?
        public var skipped = 0.0
        public var awake = true
        public var clientName: String?
        public var nowPlaying: NowPlaying?
        /// Finished Siri requests, as the Opus packets that arrived for each.
        public var siriRequests: [[Data]] = []
        public var loudest = 0.0
        /// AirPlay sessions that got as far as asking for updates.
        public var airPlaySessions = 0
        public var artworkRequests = 0
        public var airPlayAttempts = 0
    }
    public var snapshot: State { queue.sync { state } }

    public var endpoint: NWEndpoint { .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!) }

    /// AirPlay gets the port after `port`, if there is one.
    public init(pin: String = "1234", port: UInt16 = 0, log: (@Sendable (String) -> Void)? = nil) throws {
        self.pin = pin
        self.log = log
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let client = Client(tv: self, connection: connection)
            self.clients.append(client)
            client.start(self.queue)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let bound = listener.port else { throw CompanionError.timedOut }
        self.port = bound.rawValue
        airPlay = try FakeAirPlay(tv: self, queue: queue, port: port == 0 ? 0 : port + 1)
    }

    public func stop() {
        listener.cancel()
        queue.sync { clients.forEach { $0.connection.cancel() } }
        airPlay.stop()
    }

    /// Drops every connection, as a network problem would.
    public func disconnectClients() {
        queue.sync { clients.forEach { $0.connection.cancel() }; clients = [] }
        disconnectAirPlay()
    }

    public func disconnectAirPlay() { queue.sync { airPlay.disconnectClients() } }

    /// Makes AirPlay turn everyone away, as when access is restricted in the TV's settings.
    public func setAirPlayAllowed(_ allowed: Bool) { queue.sync { airPlay.allowed = allowed } }

    /// Makes AirPlay hang up on everyone, as when it's still starting.
    public func setAirPlayReachable(_ reachable: Bool) { queue.sync { airPlay.reachable = reachable } }

    /// Whether AirPlay says what things are called.
    public func setAirPlayTitles(_ shown: Bool) { queue.sync { airPlay.titles = shown } }

    /// Leaves the picture out of this many answers, as apps do that are still loading it.
    public func withholdArtwork(times: Int) { queue.sync { airPlay.withheldArtwork = times } }

    public func forgetClients() { queue.sync { pairedClients = [:] } }

    /// Focuses a text field containing `text`, or dismisses the keyboard.
    public func setKeyboard(_ text: String?, secure: Bool = false) {
        queue.sync {
            state.text = text
            state.secure = secure
            clients.forEach { $0.event(text == nil ? "_tiStopped" : "_tiStarted", keyboardContent) }
        }
    }

    /// Starts, changes or (with nil) stops playback.
    public func setNowPlaying(_ info: NowPlaying?) { queue.sync { changeNowPlaying(info) } }

    fileprivate func changeNowPlaying(_ info: NowPlaying?) {
        state.nowPlaying = info
        clients.forEach { $0.event("NowPlayingInfo", nowPlayingContent) }
        airPlay.playbackChanged()
    }

    /// Laid out like a real archive, which has every key and points the unknown ones at "$null".
    fileprivate var nowPlayingContent: OPACK {
        let info = state.nowPlaying
        var objects: [BPlist] = [.string("$null"), .other, .other]
        func add(_ value: BPlist?) -> BPlist {
            guard let value else { return .uid(0) }
            objects.append(value)
            return .uid(objects.count - 1)
        }
        objects[1] = .dict([
            "identifier": add(.string("item")), "metadata": .uid(2), "imageData": add(info?.artwork.map(BPlist.data)),
            "playbackRate": add(.double(info?.isPlaying == true ? info?.rate ?? 1 : 0)),
            "playbackState": add(.int(info.map { $0.isPlaying ? 1 : 2 } ?? 3)),
        ])
        objects[2] = .dict([
            // For episodes, the title is the show's.
            "title": add(.string(info?.subtitle ?? info?.title ?? "")),
            "episodeTitle": add(info?.subtitle == nil ? nil : info?.title.map(BPlist.string)),
            "seasonNumber": add(info?.season.map { .int(Int64($0)) }), "episodeNumber": add(info?.episode.map { .int(Int64($0)) }),
            "bundleID": add(info?.appID.map(BPlist.string)), "duration": add(.double(info?.duration ?? 0)),
            "timeOffset": add(info?.elapsed.map(BPlist.double)),
            "timestamp": add((info?.measuredAt.timeIntervalSinceReferenceDate).map(BPlist.double)), "isAppleOriginal": .bool(false),
        ])
        let archive = BPlist.dict(["$version": .int(100_000), "$archiver": .string("NSKeyedArchiver"),
                                   "$top": .dict(["root": .uid(1)]), "$objects": .array(objects)])
        return ["NowPlayingInfoKey": .data(archive.encoded())]
    }

    fileprivate func playPause() {
        guard var info = state.nowPlaying else { return }
        info.elapsed = info.position(at: Date()) ?? info.elapsed
        info.measuredAt = Date()
        info.isPlaying.toggle()
        changeNowPlaying(info)
    }

    public func setAwake(_ awake: Bool) { queue.sync { changeAwake(awake) } }

    fileprivate func changeAwake(_ awake: Bool) {
        state.awake = awake
        clients.forEach { $0.event("TVSystemStatus", ["state": awake ? 3 : 1]) }
    }

    fileprivate static let keyboardSession = Data("0123456789abcdef".utf8)
    fileprivate var keyboardContent: OPACK {
        guard let text = state.text else { return [:] }
        let archive = BPlist.dict([
            "$version": .int(100_000), "$archiver": .string("RTIKeyedArchiver"),
            "$top": .dict(["sessionUUID": .uid(1), "documentState": .uid(2), "documentTraits": .uid(5)]),
            "$objects": .array([.string("$null"), .data(Self.keyboardSession), .dict(["docSt": .uid(3)]),
                                // Like a real archive, an empty field's text is a reference to "$null".
                                .dict(["contextBeforeInput": .uid(text.isEmpty ? 0 : 4)]), .string(text),
                                .dict(["tiTraits": .uid(6)]), .dict(["flags": .int(state.secure ? KeyboardArchive.secureFlag : 0)])]),
        ])
        return ["_tiD": .data(archive.encoded())]
    }

    fileprivate func note(_ line: String) { log?(line) }
}

/// The TV's side of pair-verify.
struct FakeVerification {
    let tv: FakeAppleTV
    private let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    private var clientEphemeral = Data()
    private(set) var shared = Data()

    init(tv: FakeAppleTV) { self.tv = tv }

    private var key: SymmetricKey {
        PairingCrypto.derive(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
    }

    mutating func start(_ tlv: TLV8) throws -> TLV8 {
        clientEphemeral = tlv[.publicKey] ?? Data()
        shared = try ephemeral.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: clientEphemeral)).withUnsafeBytes { Data($0) }
        let ours = ephemeral.publicKey.rawRepresentation
        let answer = TLV8([(.identifier, tv.deviceID),
                           (.signature, try tv.identity.signature(for: ours + tv.deviceID + clientEphemeral))])
        return TLV8([(.state, Data([2])), (.publicKey, ours), (.encryptedData, try PairingCrypto.seal(answer, key, "PV-Msg02"))])
    }

    func finish(_ tlv: TLV8) throws -> TLV8 {
        let info = try PairingCrypto.open(tlv[.encryptedData] ?? Data(), key, "PV-Msg03")
        guard let id = info[.identifier], let signature = info[.signature], let known = tv.pairedClients[id],
              try Curve25519.Signing.PublicKey(rawRepresentation: known)
                .isValidSignature(signature, for: clientEphemeral + id + ephemeral.publicKey.rawRepresentation) else {
            return TLV8([(.state, Data([4])), (.error, Data([2]))])
        }
        return TLV8([(.state, Data([4]))])
    }
}

private final class Client {
    unowned let tv: FakeAppleTV
    let connection: NWConnection
    var codec = FrameCodec()
    var encrypted = false
    var held: Set<UInt64> = []
    /// What Siri has heard so far, while it's listening.
    var voice: [Data]?

    // Pairing state
    let salt = SymmetricKey(size: .bits128).bytes
    let secret = SymmetricKey(size: .bits256).bytes
    var srpPublic = Data(), srpKey = Data()
    lazy var verification = FakeVerification(tv: tv)

    init(tv: FakeAppleTV, connection: NWConnection) { self.tv = tv; self.connection = connection }

    func start(_ queue: DispatchQueue) {
        connection.start(queue: queue)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data {
                self.codec.append(data)
                do {
                    while let (type, payload) = try self.codec.next() { try self.handle(type, OPACK(decoding: payload)) }
                } catch {
                    self.tv.note("dropping client: \(error)")
                    return self.connection.cancel()
                }
            }
            if done || error != nil { return self.connection.cancel() }
            self.receive()
        }
    }

    private func send(_ type: FrameType, _ message: OPACK) {
        guard let data = try? codec.encode(type, message.encoded()) else { return }
        connection.send(content: data, completion: .idempotent)
    }

    func event(_ name: String, _ content: OPACK) {
        guard encrypted else { return }
        send(.encrypted, ["_i": .string(name), "_x": 1234, "_t": 1, "_c": content])
    }

    private func handle(_ type: UInt8, _ message: OPACK) throws {
        guard let type = FrameType(rawValue: type) else { return }
        if type == .encrypted {
            guard encrypted else { throw CompanionError.notPaired }
            return command(message)
        }
        let tlv = try TLV8(decoding: message["_pd"]?.dataValue ?? Data())
        let step = tlv[.state]?.first ?? 0
        let reply: TLV8
        switch (type, step) {
        case (.pairSetupStart, 1): reply = setup1()
        case (.pairSetupNext, 3): reply = setup3(tlv)
        case (.pairSetupNext, 5): reply = try setup5(tlv)
        case (.pairVerifyStart, 1): reply = try verification.start(tlv)
        case (.pairVerifyNext, 3): return try verify3(tlv)
        default: throw CompanionError.malformed("step \(step)")
        }
        send(type == .pairVerifyStart ? .pairVerifyNext : .pairSetupNext, ["_pd": .data(reply.encoded())])
    }

    // MARK: Pair-setup

    private var verifier: Field3072 { SRP.generator.power(SRP.passwordHash(salt: salt, pin: tv.pin)) }

    private func setup1() -> TLV8 {
        tv.note("PAIRING CODE: \(tv.pin)")
        srpPublic = (SRP.multiplier * verifier + SRP.generator.power(secret)).data
        return TLV8([(.state, Data([2])), (.salt, salt), (.publicKey, srpPublic)])
    }

    private func setup3(_ tlv: TLV8) -> TLV8 {
        let clientPublic = tlv[.publicKey] ?? Data()
        guard let A = Field3072(clientPublic), !A.isZero else { return TLV8([(.state, Data([4])), (.error, Data([2]))]) }
        let u = SRP.hash(clientPublic, srpPublic)
        srpKey = SRP.sessionKey((A * verifier.power(u)).power(secret))
        let expected = SRP.clientProof(salt: salt, clientPublic: clientPublic, serverPublic: srpPublic, key: srpKey)
        guard tlv[.proof] == expected else { return TLV8([(.state, Data([4])), (.error, Data([2]))]) }
        return TLV8([(.state, Data([4])), (.proof, SRP.hash(clientPublic, expected, srpKey))])
    }

    private func setup5(_ tlv: TLV8) throws -> TLV8 {
        let key = PairingCrypto.derive(srpKey, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
        let info = try PairingCrypto.open(tlv[.encryptedData] ?? Data(), key, "PS-Msg05")
        guard let id = info[.identifier], let publicKey = info[.publicKey], let signature = info[.signature] else {
            throw CompanionError.malformed("M5")
        }
        let signed = PairingCrypto.derive(srpKey, salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info").bytes
        guard try Curve25519.Signing.PublicKey(rawRepresentation: publicKey).isValidSignature(signature, for: signed + id + publicKey) else {
            return TLV8([(.state, Data([6])), (.error, Data([2]))])
        }
        tv.pairedClients[id] = publicKey
        let ours = tv.identity.publicKey.rawRepresentation
        let accessory = PairingCrypto.derive(srpKey, salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info").bytes
        let answer = TLV8([(.identifier, tv.deviceID), (.publicKey, ours),
                           (.signature, try tv.identity.signature(for: accessory + tv.deviceID + ours))])
        return TLV8([(.state, Data([6])), (.encryptedData, try PairingCrypto.seal(answer, key, "PS-Msg06"))])
    }

    // MARK: Pair-verify

    private func verify3(_ tlv: TLV8) throws {
        let answer = try verification.finish(tlv)
        send(.pairVerifyNext, ["_pd": .data(answer.encoded())])
        guard answer[.error] == nil else { return }
        let theirs = PairingCrypto.sessionKeys(verification.shared)
        codec.enableEncryption(SessionKeys(output: theirs.input, input: theirs.output))
        encrypted = true
        tv.note("client connected")
        // Real devices can push events immediately; make sure the client copes.
        event("SystemStatus", ["state": .int(tv.state.awake ? 3 : 1)])
    }

    // MARK: Commands

    private func command(_ message: OPACK) {
        let name = message["_i"]?.stringValue ?? "", content = message["_c"] ?? [:]
        let isRequest = message["_t"]?.intValue == 2
        func reply(_ body: OPACK) {
            guard isRequest else { return }
            send(.encrypted, ["_i": .string(name), "_x": message["_x"] ?? 0, "_t": 3, "_c": body])
        }
        func refuse(_ why: String) {
            send(.encrypted, ["_i": .string(name), "_x": message["_x"] ?? 0, "_t": 3, "_em": .string(why)])
        }
        if tv.ignored.contains(name) {
            if name == "_hidC", content["_hBtS"]?.intValue == 1, let code = content["_hidC"]?.intValue { held.insert(code) }
            else if name == "_hidC" { button(content, reply: {}, refuse: { _ in }) }
            return
        }
        switch name {
        case "_systemInfo":
            tv.state.clientName = content["name"]?.stringValue
            reply([:])
        case "_touchStart", "_touchStop", "_tiStop", "_sessionStop", "TVRCSessionStart": reply([:])
        case "_sessionStart": reply(["_sid": 0xFFFF_FFF0])  // large on purpose: must not overflow
        case "_tiStart": reply(tv.keyboardContent)
        case "_interest":
            if content["_regEvents"] == .array(["_iMC"]) { event("_iMC", ["_mcF": 0x103]) }
        case "FetchCurrentNowPlayingInfoEvent":
            event("NowPlayingInfo", tv.nowPlayingContent)
            reply([:])
        case "FetchAttentionState": reply(["state": .int(tv.state.awake ? 3 : 1)])
        case "_hidC": button(content, reply: { reply([:]) }, refuse: refuse)
        case "_hidT":
            let touch = FakeAppleTV.Touch(phase: content["_tPh"]?.intValue ?? 0, x: content["_cx"]?.intValue ?? 0, y: content["_cy"]?.intValue ?? 0)
            tv.state.touches.append(touch)
            tv.note("touch \(touch.phase) \(touch.x),\(touch.y)")
        case "_mcc":
            switch content["_mcc"]?.intValue {
            case 5: return reply(["_vol": .double(tv.state.volume)])
            case 6: tv.state.volume = content["_vol"]?.doubleValue ?? 0; tv.note("volume \(tv.state.volume)")
            case 7: tv.state.skipped += content["_skpS"]?.doubleValue ?? 0; tv.note("skipped to \(tv.state.skipped)")
            default: break
            }
            reply([:])
        case "FetchLaunchableApplicationsEvent":
            reply(["com.apple.TVWatchList": "TV", "com.apple.TVMusic": "Music", "com.apple.TVSettings": "Settings",
                   "com.netflix.Netflix": "Netflix", "com.google.ios.youtube": "YouTube"])
        case "_siriStart":
            guard message["_pttEligible"] == .bool(true) else { return refuse("not push to talk") }
            voice = []
            tv.note("siri listens")
            reply([:])
        case "_siA": hear(content)
        case "_siriStop":
            guard let heard = voice else { return refuse("Siri isn't listening") }
            voice = nil
            tv.state.siriRequests.append(heard)
            tv.note("siri answers after \(heard.count) packets")
            reply([:])
        case "_launchApp":
            tv.state.launched = content["_bundleID"]?.stringValue
            tv.note("launch \(tv.state.launched ?? "?")")
            reply([:])
        case "_tiC":
            guard let archive = content["_tiD"]?.dataValue.flatMap(BPlist.init(decoding:)),
                  archive.archived("textOperations", "targetSessionUUID", "NS.uuidbytes")?.dataValue == FakeAppleTV.keyboardSession else { return }
            if archive.archived("textOperations", "textToAssert")?.stringValue == "" { tv.state.text = "" }
            if let text = archive.archived("textOperations", "keyboardOutput", "insertionText")?.stringValue { tv.state.text? += text }
            tv.note("text: \(tv.state.text ?? "-")")
        default: refuse("No request handler")
        }
    }

    /// Takes voice packets apart by the sizes and offsets listed with them.
    private func hear(_ content: OPACK) {
        func value(_ dict: OPACK, _ key: UInt64) -> OPACK? { dict.entries?.first { $0.key == .int(key) }?.value }
        guard voice != nil, let data = value(content, 3)?.dataValue, let level = value(content, 4)?.doubleValue,
              case .array(let layout)? = value(content, 5) else { return tv.note("unexpected voice") }
        for entry in layout {
            guard let size = value(entry, 1)?.intValue, let offset = value(entry, 2)?.intValue, offset + size <= data.count else { return tv.note("bad voice packet") }
            voice?.append(Data(data.dropFirst(Int(offset)).prefix(Int(size))))
        }
        tv.state.loudest = max(tv.state.loudest, level)
    }

    private func button(_ content: OPACK, reply: () -> Void, refuse: (String) -> Void) {
        guard let code = content["_hidC"]?.intValue, let button = RemoteButton(rawValue: code) else { return refuse("bad button") }
        if button == .sleep || button == .wake {
            tv.state.buttons.append("\(button)")
            tv.note("\(button)")
            reply()
            return tv.changeAwake(button == .wake)
        }
        if content["_hBtS"]?.intValue == 1 {
            held.insert(code)
        } else {
            guard held.remove(code) != nil else { return refuse("Missing button DOWN") }
            tv.state.buttons.append("\(button)")
            tv.note("\(button)")
            if button == .playPause { tv.playPause() }
        }
        reply()
    }
}
