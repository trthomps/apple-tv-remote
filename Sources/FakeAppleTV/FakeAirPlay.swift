import CompanionKit
import CryptoKit
import Foundation
import Network

/// The TV's AirPlay service, as far as remote control goes. Everything happens on the fake TV's queue.
final class FakeAirPlay: @unchecked Sendable {
    private unowned let tv: FakeAppleTV
    private let queue: DispatchQueue
    private let listener: NWListener
    private(set) var port: UInt16 = 0
    var allowed = true
    var reachable = true
    var withheldArtwork = 0
    var titles = true
    private var clients: [AirPlayClient] = []

    init(tv: FakeAppleTV, queue: DispatchQueue, port: UInt16) throws {
        self.tv = tv
        self.queue = queue
        listener = try Self.listener(port)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.tv.state.airPlayAttempts += 1
            guard self.reachable else { return connection.cancel() }
            let client = AirPlayClient(tv: self.tv, service: self, queue: self.queue, connection: connection)
            self.clients.append(client)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let bound = listener.port else { throw CompanionError.timedOut }
        self.port = bound.rawValue
    }

    static func listener(_ port: UInt16 = 0) throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        return try NWListener(using: parameters)
    }

    func stop() {
        listener.cancel()
        queue.sync { disconnectClients() }
    }

    func disconnectClients() {
        clients.forEach { $0.close() }
        clients = []
    }

    func playbackChanged() { clients.forEach { $0.sendPlayback() } }
}

/// One end of a TCP connection, encrypted once it has keys.
private final class Pipe {
    let connection: NWConnection
    var codec: BlockCodec?
    private var buffer = Data()
    private let onData: (inout Data) throws -> Void

    init(_ connection: NWConnection, queue: DispatchQueue, keys: SessionKeys? = nil, onData: @escaping (inout Data) throws -> Void) {
        self.connection = connection
        codec = keys.map(BlockCodec.init)
        self.onData = onData
        connection.start(queue: queue)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            do {
                if let data {
                    self.buffer += self.codec == nil ? data : try self.codec!.open(data)
                    try self.onData(&self.buffer)
                }
            } catch { return self.connection.cancel() }
            if done || error != nil { return self.connection.cancel() }
            self.receive()
        }
    }

    func send(_ data: Data) {
        guard let data = codec == nil ? data : try? codec?.seal(data) else { return }
        connection.send(content: data, completion: .idempotent)
    }
}

private final class AirPlayClient {
    private unowned let tv: FakeAppleTV
    private unowned let service: FakeAirPlay
    private let queue: DispatchQueue
    private var verification: FakeVerification
    private var control: Pipe!
    private var events: Pipe?
    private var messages: Pipe?
    private var listeners: [NWListener] = []
    private var subscribed = false

    init(tv: FakeAppleTV, service: FakeAirPlay, queue: DispatchQueue, connection: NWConnection) {
        self.tv = tv
        self.service = service
        self.queue = queue
        verification = FakeVerification(tv: tv)
        control = Pipe(connection, queue: queue) { [weak self] buffer in
            while let request = try HTTPMessage.next(in: &buffer) { try self?.handle(request) }
        }
    }

    func close() {
        [control, events, messages].forEach { $0?.connection.cancel() }
        listeners.forEach { $0.cancel() }
    }

    /// Named from the TV's point of view, which is the reverse of the client's.
    private func keys(_ salt: String, output: String, input: String) -> SessionKeys {
        SessionKeys(output: PairingCrypto.derive(verification.shared, salt: salt, info: output),
                    input: PairingCrypto.derive(verification.shared, salt: salt, info: input))
    }

    private func reply(_ request: HTTPMessage, _ body: Data = Data(), status: String = "200 OK") {
        var headers = ["Server": "AirTunes/1005"]
        headers["CSeq"] = request.headers["cseq"]
        control.send(HTTPMessage(start: "\(request.start.hasSuffix("HTTP/1.1") ? "HTTP/1.1" : "RTSP/1.0") \(status)", headers: headers, body: body).encoded())
    }

    private func handle(_ request: HTTPMessage) throws {
        guard service.allowed else { return reply(request, status: "403 Forbidden") }
        switch request.start.split(separator: " ").prefix(2).joined(separator: " ") {
        case "POST /pair-verify":
            let tlv = try TLV8(decoding: request.body)
            guard tlv[.state] == Data([3]) else { return reply(request, try verification.start(tlv).encoded()) }
            let answer = try verification.finish(tlv)
            reply(request, answer.encoded())
            if answer[.error] == nil {
                control.codec = BlockCodec(keys: keys("Control-Salt", output: "Control-Read-Encryption-Key", input: "Control-Write-Encryption-Key"))
            }
        case let start where start.hasPrefix("SETUP rtsp:") && control.codec != nil: try setUp(request)
        case let start where start.hasPrefix("RECORD rtsp:") && events != nil:
            reply(request)
            // Real devices send requests here too. This one never gets an answer that matters.
            events?.send(HTTPMessage(start: "POST /command RTSP/1.0", headers: ["CSeq": "0"], body: Data("x".utf8)).encoded())
        case "POST /feedback": reply(request)
        default: throw CompanionError.malformed(request.start)
        }
    }

    private func setUp(_ request: HTTPMessage) throws {
        let plist = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] ?? [:]
        guard let stream = (plist["streams"] as? [[String: Any]])?.first else {
            guard plist["isRemoteControlOnly"] as? Bool == true else { throw CompanionError.malformed("setup") }
            let keys = keys("Events-Salt", output: "Events-Write-Encryption-Key", input: "Events-Read-Encryption-Key")
            return try listen(request, { ["eventPort": $0] }) { [weak self] connection in
                guard let self else { return }
                self.events = Pipe(connection, queue: self.queue, keys: keys) { while try HTTPMessage.next(in: &$0) != nil {} }
            }
        }
        guard let seed = stream["seed"] as? UInt64 else { throw CompanionError.malformed("seed") }
        let keys = keys("DataStream-Salt\(seed)", output: "DataStream-Input-Encryption-Key", input: "DataStream-Output-Encryption-Key")
        try listen(request, { ["streams": [["dataPort": $0, "type": 130]]] }) { [weak self] connection in
            guard let self else { return }
            self.messages = Pipe(connection, queue: self.queue, keys: keys) { [weak self] buffer in
                while let frame = try MessageStream.nextFrame(in: &buffer) {
                    MessageStream.messages(in: frame.payload).forEach { self?.handle($0) }
                }
            }
        }
    }

    /// Answers with the port of a new listener, which takes one connection.
    private func listen(_ request: HTTPMessage, _ body: @escaping (Int) -> [String: Any], _ accept: @escaping (NWConnection) -> Void) throws {
        let listener = try FakeAirPlay.listener()
        listener.newConnectionHandler = accept
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard case .ready = state, let port = listener?.port else { return }
            self?.reply(request, try! PropertyListSerialization.data(fromPropertyList: body(Int(port.rawValue)), format: .binary, options: 0))
        }
        listener.start(queue: queue)
        listeners.append(listener)
    }

    // MARK: MediaRemote

    private func send(_ messages: Proto...) {
        self.messages?.send(MessageStream.frame("sync", "comm", 1, MessageStream.payload(messages)))
    }

    private func handle(_ message: Proto) {
        switch message.int(1).flatMap(MediaRemote.Kind.init) {
        case .deviceInfo: send(MediaRemote.envelope(.deviceInfo, [2: .string("Living Room")], identifier: message.string(2)))
        case .clientUpdatesConfig:
            send([1: .int(0), 2: .string(message.string(2) ?? "")])
            subscribed = true
            tv.state.airPlaySessions += 1
            sendPlayback()
        case .playbackQueueRequest:
            tv.state.artworkRequests += 1
            var item: Proto = [1: .string("item")]
            if service.withheldArtwork > 0 {
                service.withheldArtwork -= 1
            } else if let artwork = tv.state.nowPlaying?.artwork { item.set(3, .bytes(artwork)) }
            send(MediaRemote.envelope(.setState, [3: .message([1: .int(0), 2: .message(item)])], identifier: message.string(2)))
        default: break
        }
    }

    func sendPlayback() {
        guard subscribed else { return }
        guard let info = tv.state.nowPlaying else { return send(MediaRemote.envelope(.setNowPlayingClient, [:])) }
        var client: Proto = [2: .string(info.appID ?? "com.example.app")]
        if let name = info.appName { client.set(7, .string(name)) }
        var metadata: Proto = [39: .float(info.isPlaying ? info.rate : 0), 74: .double(info.measuredAt.timeIntervalSinceReferenceDate)]
        if service.titles, let title = info.title { metadata.set(1, .string(title)) }
        if service.titles, let show = info.subtitle { metadata.set(63, .string(show)) }
        if let season = info.season { metadata.set(10, .int(season)) }
        if let episode = info.episode { metadata.set(11, .int(episode)) }
        if let duration = info.duration { metadata.set(14, .double(duration)) }
        if let elapsed = info.elapsed { metadata.set(35, .double(elapsed)) }
        if let artwork = info.artwork {
            metadata.set(19, .bool(true))
            metadata.set(80, .string(SHA256.hash(data: artwork).description))
        }
        let queue: Proto = [1: .int(0), 2: .message([1: .string("item"), 2: .message(metadata)])]
        send(MediaRemote.envelope(.setNowPlayingClient, [1: .message(client)]),
             MediaRemote.envelope(.setState, [3: .message(queue), 6: .int(info.isPlaying ? 1 : 2),
                                              9: .message([2: .message(client), 3: .message([1: .string("MediaRemote-DefaultPlayer")])])]))
    }
}
