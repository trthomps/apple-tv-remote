import CryptoKit
import Foundation
import Network

/// An HTTP or RTSP message.
package struct HTTPMessage {
    package var start: String
    package var headers: [String: String]
    package var body: Data

    package init(start: String, headers: [String: String] = [:], body: Data = Data()) {
        self.start = start
        self.headers = headers
        self.body = body
    }

    /// The status code, if this is a response.
    var status: Int? { start.split(separator: " ").dropFirst().first.flatMap { Int($0) } }

    package func encoded() -> Data {
        let lines = [start] + headers.map { "\($0): \($1)" } + (body.isEmpty ? [] : ["Content-Length: \(body.count)"])
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
    }

    /// Takes the first complete message off the front of `buffer`. Header names come out in lowercase.
    package static func next(in buffer: inout Data) throws -> HTTPMessage? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 65536 { throw CompanionError.malformed("endless headers") }
            return nil
        }
        let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        var message = HTTPMessage(start: lines[0])
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            message.headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = message.headers["content-length"].flatMap { Int($0) } ?? 0
        guard (0...16_000_000).contains(length) else { throw CompanionError.malformed("body size") }
        guard buffer.distance(from: end.upperBound, to: buffer.endIndex) >= length else { return nil }
        message.body = Data(buffer[end.upperBound...].prefix(length))
        buffer = Data(buffer[end.upperBound...].dropFirst(length))
        return message
    }
}
/// How MediaRemote messages are wrapped on their way through AirPlay.
package enum MessageStream {
    private static let headerSize = 32

    package static func frame(_ kind: String, _ command: String, _ number: UInt64, _ payload: Data) -> Data {
        func padded(_ text: String, _ size: Int) -> Data { Data(text.utf8) + Data(count: size - text.utf8.count) }
        func bigEndian(_ value: some FixedWidthInteger) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        return bigEndian(UInt32(headerSize + payload.count)) + padded(kind, 12) + padded(command, 4) + bigEndian(number) + Data(count: 4) + payload
    }

    package static func nextFrame(in buffer: inout Data) throws -> (kind: String, number: UInt64, payload: Data)? {
        guard buffer.count >= headerSize else { return nil }
        let header = Data(buffer.prefix(headerSize))
        let size = Int(header[..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard (headerSize...16_000_000).contains(size) else { throw CompanionError.malformed("frame size") }
        guard buffer.count >= size else { return nil }
        let payload = Data(buffer.prefix(size).dropFirst(headerSize))
        buffer = Data(buffer.dropFirst(size))
        return (String(decoding: header[4..<16].prefix { $0 != 0 }, as: UTF8.self), header[20..<28].reduce(0) { $0 << 8 | UInt64($1) }, payload)
    }

    package static func payload(_ messages: [Proto]) -> Data {
        let data = messages.reduce(Data()) { let message = $1.encoded(); return $0 + Proto.varint(UInt64(message.count)) + message }
        return try! PropertyListSerialization.data(fromPropertyList: ["params": ["data": data]], format: .binary, options: 0)
    }

    package static func messages(in payload: Data) -> [Proto] {
        guard let plist = try? PropertyListSerialization.propertyList(from: payload, format: nil) as? [String: Any],
              var rest = (plist["params"] as? [String: Any])?["data"] as? Data else { return [] }
        // Some messages come without a length. They start with field 1, which would be an impossibly short length.
        if rest.first == 0x08 { return Proto(decoding: rest).map { [$0] } ?? [] }
        var out: [Proto] = []
        while let length = Proto.takeVarint(&rest), length <= UInt64(rest.count) {
            if let message = Proto(decoding: Data(rest.prefix(Int(length)))) { out.append(message) }
            rest = rest.dropFirst(Int(length))
        }
        return out
    }
}

/// An AirPlay session that carries nothing but MediaRemote messages, as an iPhone's remote uses.
/// It doesn't show up on the TV. Everything except `open` happens on `queue`.
final class AirPlaySession: @unchecked Sendable {
    static let defaultPort: NWEndpoint.Port = 7000
    private static let plistType = "application/x-apple-binary-plist"

    let queue = DispatchQueue(label: "companion.airplay")
    private let host: NWEndpoint.Host
    private let control: SecureChannel
    private var events: SecureChannel?
    private var messages: SecureChannel?
    private var waiting: [CheckedContinuation<HTTPMessage, Error>] = []
    private var answered = 0
    private var asked = 0
    private var controlBuffer = Data(), eventBuffer = Data(), messageBuffer = Data()
    private var frameNumber = UInt64.random(in: 0x1_0000_0000...0x1_FFFF_FFFF)
    private var keepAlive: Task<Void, Never>?
    private var opened = false
    private var closed = false
    private let onMessage: (Proto) -> Void
    private let onClose: (CompanionError) -> Void
    private let dacpID = String(UInt64.random(in: 0...UInt64.max), radix: 16, uppercase: true)
    private let remoteID = UInt32.random(in: 0...UInt32.max)
    private let uri: String

    /// The callbacks run on `queue`. `onClose` isn't called for sessions that never opened.
    init(host: NWEndpoint.Host, port: NWEndpoint.Port, onMessage: @escaping (Proto) -> Void, onClose: @escaping (CompanionError) -> Void) {
        self.host = host
        self.onMessage = onMessage
        self.onClose = onClose
        control = SecureChannel(endpoint: .hostPort(host: host, port: port), queue: queue)
        uri = "rtsp://localhost/\(UInt32.random(in: 0...UInt32.max))"
    }

    func open(_ credentials: Credentials, _ client: RemoteConnection.ClientInfo) async throws {
        do {
            try await control.open(onData: { [weak self] in try self?.controlReceived($0) }, onClose: { [weak self] in self?.shutDown($0) })
            let shared = try await verify(credentials)
            func keys(_ salt: String, _ output: String, _ input: String) -> SessionKeys {
                SessionKeys(output: PairingCrypto.derive(shared, salt: salt, info: output), input: PairingCrypto.derive(shared, salt: salt, info: input))
            }
            queue.sync { control.enableEncryption(keys("Control-Salt", "Control-Write-Encryption-Key", "Control-Read-Encryption-Key")) }

            let session = try await setUp([
                "isRemoteControlOnly": true, "osName": "iPhone OS", "sourceVersion": "550.10", "timingProtocol": "None",
                "model": "iPhone10,6", "deviceID": client.macAddress, "osVersion": "14.7.1", "osBuildVersion": "18G82",
                "macAddress": client.macAddress, "sessionUUID": UUID().uuidString, "name": client.name,
            ])
            // The TV sends requests on this one, so its keys are the other way around.
            let events = SecureChannel(endpoint: try endpoint(session["eventPort"]), queue: queue,
                                       keys: keys("Events-Salt", "Events-Read-Encryption-Key", "Events-Write-Encryption-Key"))
            try adopt(events, as: \.events)
            try await events.open(onData: { [weak self] in try self?.eventsReceived($0) }, onClose: { [weak self] in self?.shutDown($0) })
            _ = try await request("RECORD")

            let seed = UInt64.random(in: 0...UInt64(Int64.max))
            let stream = try await setUp(["streams": [[
                "controlType": 2, "channelID": UUID().uuidString, "seed": seed, "clientUUID": UUID().uuidString, "type": 130,
                "wantsDedicatedSocket": true, "clientTypeUUID": "1910A70F-DBC0-4242-AF95-115DB30604E1",
            ] as [String: Any]]])
            let messages = SecureChannel(endpoint: try endpoint((stream["streams"] as? [[String: Any]])?.first?["dataPort"]), queue: queue,
                                         keys: keys("DataStream-Salt\(seed)", "DataStream-Output-Encryption-Key", "DataStream-Input-Encryption-Key"))
            try adopt(messages, as: \.messages)
            try await messages.open(onData: { [weak self] in try self?.messagesReceived($0) }, onClose: { [weak self] in self?.shutDown($0) })
            try queue.sync {
                if closed { throw CompanionError.closed(nil) }
                opened = true
            }
            startKeepAlive()
        } catch {
            close()
            throw error
        }
    }

    func close() { queue.async { self.shutDown(.closed(nil), notify: false) } }

    private func adopt(_ channel: SecureChannel, as path: ReferenceWritableKeyPath<AirPlaySession, SecureChannel?>) throws {
        try queue.sync {
            if closed { throw CompanionError.closed(nil) }
            self[keyPath: path] = channel
        }
    }

    private func endpoint(_ port: Any?) throws -> NWEndpoint {
        guard let number = port as? Int, let raw = UInt16(exactly: number), raw > 0, let port = NWEndpoint.Port(rawValue: raw) else {
            throw CompanionError.malformed("no port")
        }
        return .hostPort(host: host, port: port)
    }

    /// Proves both identities. The TV knows this Mac from pairing for the Companion protocol.
    private func verify(_ credentials: Credentials) async throws -> Data {
        func step(_ tlv: TLV8) async throws -> TLV8 {
            let reply = try await request("POST /pair-verify HTTP/1.1", ["X-Apple-HKP": "3", "Content-Type": "application/octet-stream"], tlv.encoded())
            let result = try TLV8(decoding: reply.body)
            if result[.error] != nil { throw CompanionError.notPaired }
            return result
        }
        let verification = Verification(credentials)
        let (answer, shared) = try verification.answer(to: await step(verification.hello))
        _ = try await step(answer)
        return shared
    }

    private func setUp(_ body: [String: Any]) async throws -> [String: Any] {
        let data = try PropertyListSerialization.data(fromPropertyList: body, format: .binary, options: 0)
        let reply = try await request("SETUP", ["Content-Type": Self.plistType], data)
        guard let plist = try PropertyListSerialization.propertyList(from: reply.body, format: nil) as? [String: Any] else {
            throw CompanionError.malformed("setup reply")
        }
        return plist
    }

    private func startKeepAlive() {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                // A failure closes the session.
                guard !Task.isCancelled, let self, (try? await self.request("POST /feedback RTSP/1.0")) != nil else { return }
            }
        }
        queue.async { if self.closed { task.cancel() } else { self.keepAlive = task } }
    }

    // MARK: Requests

    /// `start` is a whole request line, or just the method for a request about the session.
    private func request(_ start: String, _ headers: [String: String] = [:], _ body: Data = Data(), timeout: TimeInterval = 5) async throws -> HTTPMessage {
        let reply = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPMessage, Error>) in
            queue.async {
                guard !self.closed else { return continuation.resume(throwing: CompanionError.closed(nil)) }
                let number = self.asked
                self.asked += 1
                self.waiting.append(continuation)
                let common = ["User-Agent": "AirPlay/550.10", "CSeq": "\(number)", "DACP-ID": self.dacpID,
                              "Client-Instance": self.dacpID, "Active-Remote": "\(self.remoteID)"]
                self.control.send(HTTPMessage(start: start.contains(" ") ? start : "\(start) \(self.uri) RTSP/1.0",
                                              headers: common.merging(headers) { $1 }, body: body).encoded())
                self.queue.asyncAfter(deadline: .now() + timeout) { [weak self = self] in
                    // Replies come in order, so one that's missing makes the rest useless.
                    if let self, self.answered <= number { self.shutDown(.timedOut) }
                }
            }
        }
        guard reply.status == 200 else {
            throw [401, 403, 470].contains(reply.status) ? CompanionError.notPaired : .remote("AirPlay status \(reply.status ?? 0)")
        }
        return reply
    }

    private func controlReceived(_ data: Data) throws {
        controlBuffer += data
        while let reply = try HTTPMessage.next(in: &controlBuffer) {
            guard !waiting.isEmpty else { continue }
            answered += 1
            waiting.removeFirst().resume(returning: reply)
        }
    }

    /// The TV expects its requests to be answered, but none of them matter here.
    private func eventsReceived(_ data: Data) throws {
        eventBuffer += data
        while let request = try HTTPMessage.next(in: &eventBuffer) {
            var headers = ["Audio-Latency": "0", "Content-Length": "0"]
            headers["CSeq"] = request.headers["cseq"]
            headers["Server"] = request.headers["server"]
            events?.send(HTTPMessage(start: "\(request.start.split(separator: " ").last ?? "RTSP/1.0") 200 OK", headers: headers).encoded())
        }
    }

    // MARK: Messages

    func send(_ message: Proto) {
        guard let messages else { return }
        frameNumber += 1
        messages.send(MessageStream.frame("sync", "comm", frameNumber, MessageStream.payload([message])))
    }

    private func messagesReceived(_ data: Data) throws {
        messageBuffer += data
        while let frame = try MessageStream.nextFrame(in: &messageBuffer) {
            if frame.kind == "sync" { messages?.send(MessageStream.frame("rply", "", frame.number, Data())) }
            MessageStream.messages(in: frame.payload).forEach(onMessage)
        }
    }

    // MARK: Closing

    private func shutDown(_ error: CompanionError, notify: Bool = true) {
        guard !closed else { return }
        closed = true
        keepAlive?.cancel()
        [control, events, messages].forEach { $0?.shutDown() }
        let pending = waiting
        waiting = []
        pending.forEach { $0.resume(throwing: error) }
        if notify, opened { onClose(error) }
    }
}
