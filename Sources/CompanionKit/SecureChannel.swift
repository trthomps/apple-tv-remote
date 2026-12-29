import CryptoKit
import Foundation
import Network

/// HomeKit's block encryption: up to 1024 bytes at a time, each block with its length in front.
public struct BlockCodec: Sendable {
    private static let blockSize = 1024
    private let keys: SessionKeys
    private var buffer = Data()
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    public init(keys: SessionKeys) { self.keys = keys }

    /// The counter comes last here, but first in the Companion protocol's frames.
    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        bytes.appendLE(counter, bytes: 8)
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    public mutating func seal(_ data: Data) throws -> Data {
        var out = Data(), rest = data[...]
        while !rest.isEmpty {
            let block = Data(rest.prefix(Self.blockSize))
            rest = rest.dropFirst(block.count)
            var length = Data()
            length.appendLE(UInt64(block.count), bytes: 2)
            let box = try ChaChaPoly.seal(block, using: keys.output, nonce: Self.nonce(sent), authenticating: length)
            sent += 1
            out += length + box.ciphertext + box.tag
        }
        return out
    }

    /// Adds received bytes and returns whatever can be decrypted so far.
    public mutating func open(_ data: Data) throws -> Data {
        buffer.append(data)
        var out = Data(), rest = buffer[...]
        while rest.count >= 2 {
            let length = Data(rest.prefix(2)), size = Int(length[0]) | Int(length[1]) << 8
            guard rest.count >= 2 + size + 16 else { break }
            let sealed = rest.dropFirst(2).prefix(size + 16)
            let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(received), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
            out += try ChaChaPoly.open(box, using: keys.input, authenticating: length)
            received += 1
            rest = rest.dropFirst(2 + size + 16)
        }
        buffer = Data(rest)
        return out
    }
}

/// A TCP connection that can switch to block encryption. Everything happens on `queue`, including the callbacks.
final class SecureChannel: @unchecked Sendable {
    private let queue: DispatchQueue
    private let connection: NWConnection
    private var codec: BlockCodec?
    private var opening: CheckedContinuation<Void, Error>?
    private var closed = false
    private var onData: ((Data) throws -> Void)?
    private var onClose: ((CompanionError) -> Void)?

    init(endpoint: NWEndpoint, queue: DispatchQueue, keys: SessionKeys? = nil) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        connection = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
        self.queue = queue
        codec = keys.map(BlockCodec.init)
    }

    func open(timeout: TimeInterval = 5, onData: @escaping (Data) throws -> Void, onClose: @escaping (CompanionError) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.closed else { return continuation.resume(throwing: CompanionError.closed(nil)) }
                self.onData = onData
                self.onClose = onClose
                self.opening = continuation
                self.connection.stateUpdateHandler = { [weak self = self] state in
                    switch state {
                    case .ready:
                        self?.opening?.resume()
                        self?.opening = nil
                        self?.receive()
                    case .failed(let error), .waiting(let error): self?.shutDown(.closed(error.localizedDescription))
                    default: break
                    }
                }
                self.connection.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + timeout) { [weak self = self] in
                    if self?.opening != nil { self?.shutDown(.unreachable) }
                }
            }
        }
    }

    // MARK: On `queue`

    func enableEncryption(_ keys: SessionKeys) { codec = BlockCodec(keys: keys) }

    func send(_ data: Data) {
        guard !closed else { return }
        guard let data = codec == nil ? data : try? codec?.seal(data) else { return shutDown(.closed("encryption failed")) }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error { self?.shutDown(.closed(error.localizedDescription)) }
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, !self.closed else { return }
            if let data {
                do {
                    try self.onData?(self.codec == nil ? data : self.codec!.open(data))
                } catch { return self.shutDown(error as? CompanionError ?? .malformed("couldn't decrypt a message")) }
            }
            if let error { return self.shutDown(.closed(error.localizedDescription)) }
            if done { return self.shutDown(.closed(nil)) }
            self.receive()
        }
    }

    func shutDown(_ error: CompanionError = .closed(nil)) {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        opening?.resume(throwing: error)
        opening = nil
        let onClose = onClose
        self.onData = nil
        self.onClose = nil
        onClose?(error)
    }
}
