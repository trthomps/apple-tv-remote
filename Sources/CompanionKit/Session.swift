import CryptoKit
import Foundation
import Network

public enum CompanionError: LocalizedError, Equatable {
    case notConnected
    case notFound
    case unreachable
    case timedOut
    case closed(String?)
    case malformed(String)
    case remote(String)
    case wrongPIN
    case pairingBusy(seconds: Int?)
    case notPaired

    public var errorDescription: String? {
        switch self {
        case .notConnected: "Not connected."
        case .notFound: "Couldn't find the Apple TV on your network."
        case .unreachable: "Couldn't reach the Apple TV. Check that it's plugged in and on the same network."
        case .timedOut: "The Apple TV didn't respond."
        case .closed(let why): why.map { "Connection closed: \($0)" } ?? "The Apple TV closed the connection."
        case .malformed(let what): "Unexpected reply from the Apple TV: \(what)."
        case .remote(let message): "The Apple TV refused: \(message)"
        case .wrongPIN: "That code wasn't right."
        case .pairingBusy(let seconds?): "Too many attempts. Try again in \(seconds) seconds."
        case .pairingBusy: "The Apple TV isn't accepting pairing right now. Try again in a moment."
        case .notPaired: "The Apple TV no longer recognizes this Mac. Pair again."
        }
    }
}

public enum FrameType: UInt8, Sendable {
    case pairSetupStart = 3, pairSetupNext = 4, pairVerifyStart = 5, pairVerifyNext = 6, encrypted = 8
    var isAuth: Bool { self != .encrypted }
}

public struct SessionKeys: Sendable {
    public let output: SymmetricKey
    public let input: SymmetricKey
    public init(output: SymmetricKey, input: SymmetricKey) { self.output = output; self.input = input }
}

/// Length-prefixed framing and ChaCha20-Poly1305, shared by both ends of a connection.
public struct FrameCodec: Sendable {
    private var buffer = Data()
    private var keys: SessionKeys?
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    public init() {}

    public mutating func enableEncryption(_ keys: SessionKeys) { self.keys = keys }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data()
        bytes.appendLE(counter, bytes: 8)
        return try! ChaChaPoly.Nonce(data: bytes + Data(count: 4))
    }

    public mutating func encode(_ type: FrameType, _ payload: Data) throws -> Data {
        let length = payload.count + (keys == nil ? 0 : 16)
        let header = Data([type.rawValue, UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
        guard let keys else { return header + payload }
        let box = try ChaChaPoly.seal(payload, using: keys.output, nonce: Self.nonce(sent), authenticating: header)
        sent += 1
        return header + box.ciphertext + box.tag
    }

    public mutating func append(_ data: Data) { buffer.append(data) }

    /// The next complete frame, or nil if more bytes are needed.
    public mutating func next() throws -> (type: UInt8, payload: Data)? {
        guard buffer.count >= 4 else { return nil }
        let header = Data(buffer.prefix(4))
        let length = Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
        guard buffer.count >= 4 + length else { return nil }
        var payload = Data(buffer.dropFirst(4).prefix(length))
        buffer = Data(buffer.dropFirst(4 + length))
        if let keys, length > 0 {
            guard length >= 16 else { throw CompanionError.malformed("short frame") }
            let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(received), ciphertext: payload.dropLast(16), tag: payload.suffix(16))
            payload = try ChaChaPoly.open(box, using: keys.input, authenticating: header)
            received += 1
        }
        return (header[0], payload)
    }
}

/// One TCP connection to an Apple TV. All state is confined to `queue`, so frames are handled
/// (and nonces consumed) strictly in order.
public final class CompanionSession: @unchecked Sendable {
    private enum Reply: Hashable { case auth(UInt8), request(UInt64) }

    private let queue = DispatchQueue(label: "companion.session")
    private let connection: NWConnection
    private var codec = FrameCodec()
    private var nextID = UInt64.random(in: 0..<0x10000)
    private var waiting: [Reply: (keys: SessionKeys?, continuation: CheckedContinuation<OPACK, Error>)] = [:]
    private var opening: CheckedContinuation<Void, Error>?
    private var closed = false

    /// Called on a private queue.
    private var eventHandler: (@Sendable (String, OPACK) -> Void)?
    private var closeHandler: (@Sendable (Error) -> Void)?

    public init(endpoint: NWEndpoint) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        connection = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
    }

    public func setHandlers(event: @escaping @Sendable (String, OPACK) -> Void, close: @escaping @Sendable (Error) -> Void) {
        queue.async {
            self.eventHandler = event
            self.closeHandler = close
        }
    }

    /// `waitingLimit` is how long the system may keep looking for a route after it first finds none
    /// or is refused. It reports both right away but would otherwise wait forever.
    public func open(timeout: TimeInterval = 8, waitingLimit: TimeInterval = 1.5) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.closed else { return continuation.resume(throwing: CompanionError.closed(nil)) }
                self.opening = continuation
                self.connection.stateUpdateHandler = { [weak self = self] in self?.stateChanged($0, waitingLimit) }
                self.connection.start(queue: self.queue)
                self.giveUpOpening(after: timeout)
            }
        }
    }

    private func giveUpOpening(after delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.opening != nil else { return }
            self.shutDown(.unreachable)
        }
    }

    /// Throws if the connection has ended.
    func checkOpen() async throws {
        let closed = await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: self.closed) } }
        if closed { throw CompanionError.closed(nil) }
    }

    /// Where the TV is, once connected.
    var remoteHost: NWEndpoint.Host? {
        if case .hostPort(let host, _)? = connection.currentPath?.remoteEndpoint { host } else { nil }
    }

    /// Whatever was sent before this still arrives.
    public func close() { queue.async { self.shutDown(.closed(nil), notify: false) } }

    /// Sends a message and waits for its reply. `activating` keys apply right after the reply is read.
    public func exchange(_ type: FrameType, _ message: OPACK, activating keys: SessionKeys? = nil,
                         timeout: TimeInterval = 6) async throws -> OPACK {
        let reply = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<OPACK, Error>) in
            queue.async {
                guard !self.closed else { return continuation.resume(throwing: CompanionError.notConnected) }
                let id = self.takeID()
                let key: Reply = switch type {
                case .pairSetupStart, .pairSetupNext: .auth(FrameType.pairSetupNext.rawValue)
                case .pairVerifyStart, .pairVerifyNext: .auth(FrameType.pairVerifyNext.rawValue)
                case .encrypted: .request(id)
                }
                self.waiting.removeValue(forKey: key)?.continuation.resume(throwing: CancellationError())
                self.waiting[key] = (keys, continuation)
                self.write(type, message, id: id)
                if type.isAuth { self.authID = id }
                self.queue.asyncAfter(deadline: .now() + timeout) { [weak self = self] in self?.expire(key, id) }
            }
        }
        if let message = reply["_em"]?.stringValue { throw CompanionError.remote(message) }
        return reply
    }

    /// The pairing step being waited for. Steps share one reply key, so a timeout must check it's still current.
    private var authID: UInt64 = 0

    private func expire(_ key: Reply, _ id: UInt64) {
        if case .auth = key, authID != id { return }
        waiting.removeValue(forKey: key)?.continuation.resume(throwing: CompanionError.timedOut)
    }

    /// Sends without waiting. Calls made in order are sent in order.
    public func post(_ message: OPACK) {
        queue.async {
            guard !self.closed else { return }
            self.write(.encrypted, message, id: self.takeID())
        }
    }

    // MARK: On `queue`

    private func takeID() -> UInt64 {
        defer { nextID += 1 }
        return nextID
    }

    private func write(_ type: FrameType, _ message: OPACK, id: UInt64) {
        var message = message
        message.set("_x", .int(id))
        do {
            connection.send(content: try codec.encode(type, message.encoded()), completion: .contentProcessed { [weak self] error in
                if let error { self?.shutDown(.closed(error.localizedDescription)) }
            })
        } catch {
            shutDown(.closed("encryption failed"))
        }
    }

    private func stateChanged(_ state: NWConnection.State, _ waitingLimit: TimeInterval) {
        switch state {
        case .ready:
            opening?.resume()
            opening = nil
            receive()
        case .waiting: giveUpOpening(after: waitingLimit)
        case .failed(let error): shutDown(.closed(error.localizedDescription))
        default: break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, !self.closed else { return }
            if let data {
                self.codec.append(data)
                do {
                    while let frame = try self.codec.next() { self.handle(frame.type, frame.payload) }
                } catch {
                    return self.shutDown(.malformed("couldn't decrypt a message"))
                }
            }
            if let error { return self.shutDown(.closed(error.localizedDescription)) }
            if done { return self.shutDown(.closed(nil)) }
            self.receive()
        }
    }

    private func handle(_ type: UInt8, _ payload: Data) {
        guard let type = FrameType(rawValue: type), !payload.isEmpty, let message = try? OPACK(decoding: payload) else { return }
        if type.isAuth {
            deliver(.auth(type.rawValue), message)
        } else if message["_t"]?.intValue == 1 {
            if let name = message["_i"]?.stringValue { eventHandler?(name, message["_c"] ?? [:]) }
        } else if message["_t"]?.intValue == 3, let id = message["_x"]?.intValue {
            deliver(.request(id), message)
        }
    }

    private func deliver(_ key: Reply, _ message: OPACK) {
        guard let entry = waiting.removeValue(forKey: key) else { return }
        if let keys = entry.keys { codec.enableEncryption(keys) }
        entry.continuation.resume(returning: message)
    }

    private func shutDown(_ error: CompanionError, notify: Bool = true) {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        if notify || connection.state != .ready {
            connection.cancel()
        } else {
            // Cancelling right away would drop messages that are still on their way out.
            let connection = connection
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            queue.asyncAfter(deadline: .now() + 1) { connection.cancel() }
        }
        opening?.resume(throwing: error)
        opening = nil
        let pending = waiting.values
        waiting = [:]
        pending.forEach { $0.continuation.resume(throwing: error) }
        if notify { closeHandler?(error) }
        eventHandler = nil
        closeHandler = nil
    }
}
