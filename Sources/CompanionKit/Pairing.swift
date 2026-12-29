import CryptoKit
import Foundation
import Network

/// What pairing produces. The private key is a secret: keep it in the Keychain.
public struct Credentials: Codable, Equatable, Sendable {
    public var clientID: String
    public var clientPrivateKey: Data
    public var deviceID: Data
    public var devicePublicKey: Data
}

public enum PairingCrypto {
    public static func derive(_ secret: Data, salt: String, info: String) -> SymmetricKey {
        HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: Data(salt.utf8),
                               info: Data(info.utf8), outputByteCount: 32)
    }

    private static func nonce(_ label: String) -> ChaChaPoly.Nonce {
        try! ChaChaPoly.Nonce(data: Data(count: 4) + Data(label.utf8))
    }

    public static func seal(_ tlv: TLV8, _ key: SymmetricKey, _ label: String) throws -> Data {
        let box = try ChaChaPoly.seal(tlv.encoded(), using: key, nonce: nonce(label))
        return box.ciphertext + box.tag
    }

    public static func open(_ data: Data, _ key: SymmetricKey, _ label: String) throws -> TLV8 {
        guard data.count >= 16 else { throw CompanionError.malformed("short pairing data") }
        let box = try ChaChaPoly.SealedBox(nonce: nonce(label), ciphertext: data.dropLast(16), tag: data.suffix(16))
        return try TLV8(decoding: ChaChaPoly.open(box, using: key))
    }

    /// Keys as seen by the Mac. The Apple TV uses them the other way around.
    public static func sessionKeys(_ shared: Data) -> SessionKeys {
        SessionKeys(output: derive(shared, salt: "", info: "ClientEncrypt-main"),
                    input: derive(shared, salt: "", info: "ServerEncrypt-main"))
    }
}

extension SymmetricKey {
    public var bytes: Data { withUnsafeBytes { Data($0) } }
}

/// The Mac's side of pair-verify, whichever protocol carries the messages.
struct Verification {
    private let credentials: Credentials
    private let ephemeral = Curve25519.KeyAgreement.PrivateKey()

    init(_ credentials: Credentials) { self.credentials = credentials }

    var hello: TLV8 { TLV8([(.state, Data([1])), (.publicKey, ephemeral.publicKey.rawRepresentation)]) }

    /// Checks the TV's identity. Returns the proof of ours and the secret to derive session keys from.
    func answer(to hello: TLV8) throws -> (TLV8, shared: Data) {
        let ours = ephemeral.publicKey.rawRepresentation
        guard let theirs = hello[.publicKey], let sealed = hello[.encryptedData] else {
            throw CompanionError.malformed("incomplete verification")
        }
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: theirs)).withUnsafeBytes { Data($0) }
        let key = PairingCrypto.derive(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
        let identity = try PairingCrypto.open(sealed, key, "PV-Msg02")
        guard let id = identity[.identifier], let signature = identity[.signature], id == credentials.deviceID,
              try Curve25519.Signing.PublicKey(rawRepresentation: credentials.devicePublicKey)
                .isValidSignature(signature, for: theirs + id + ours) else { throw CompanionError.notPaired }

        let clientID = Data(credentials.clientID.utf8)
        let proof = try Curve25519.Signing.PrivateKey(rawRepresentation: credentials.clientPrivateKey)
            .signature(for: ours + clientID + theirs)
        let answer = try PairingCrypto.seal(TLV8([(.identifier, clientID), (.signature, proof)]), key, "PV-Msg03")
        return (TLV8([(.state, Data([3])), (.encryptedData, answer)]), shared)
    }
}

extension CompanionSession {
    /// Exchanges one pairing step and unwraps errors.
    func pairingStep(_ type: FrameType, _ tlv: TLV8, _ extra: [(String, OPACK)] = [],
                     activating keys: SessionKeys? = nil) async throws -> TLV8 {
        var message: OPACK = ["_pd": .data(tlv.encoded())]
        extra.forEach { message.set($0.0, $0.1) }
        let reply = try await exchange(type, message, activating: keys)
        guard let data = reply["_pd"]?.dataValue else { throw CompanionError.malformed("no pairing data") }
        let result = try TLV8(decoding: data)
        guard let code = result[.error]?.first else { return result }
        switch code {
        case 2 where type == .pairSetupNext: throw CompanionError.wrongPIN
        case 2: throw CompanionError.notPaired
        case 3, 5, 6, 7:
            throw CompanionError.pairingBusy(seconds: result[.backOff].map { $0.reversed().reduce(0) { $0 << 8 | Int($1) } })
        default: throw CompanionError.remote("pairing error \(code)")
        }
    }

    /// Proves both identities and turns on encryption.
    public func verify(_ credentials: Credentials) async throws {
        let verification = Verification(credentials)
        let hello = try await pairingStep(.pairVerifyStart, verification.hello, [("_auTy", 4)])
        let (answer, shared) = try verification.answer(to: hello)
        _ = try await pairingStep(.pairVerifyNext, answer, activating: PairingCrypto.sessionKeys(shared))
    }

    /// Runs the first half of verification with a throwaway key. Nothing appears on the TV, and a
    /// result means framing, OPACK, key agreement and decryption all work against that device.
    public func probe() async throws -> String {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let hello = try await pairingStep(.pairVerifyStart, TLV8([(.state, Data([1])), (.publicKey, ephemeral.publicKey.rawRepresentation)]), [("_auTy", 4)])
        guard let theirs = hello[.publicKey], let sealed = hello[.encryptedData] else {
            throw CompanionError.malformed("incomplete verification")
        }
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: theirs)).withUnsafeBytes { Data($0) }
        let key = PairingCrypto.derive(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
        guard let id = try PairingCrypto.open(sealed, key, "PV-Msg02")[.identifier] else {
            throw CompanionError.malformed("no identifier")
        }
        return String(decoding: id, as: UTF8.self)
    }
}

/// Pairing with a new Apple TV: `begin` puts a code on the TV, `finish` takes that code.
public final class PairingAttempt: Sendable {
    private let session: CompanionSession
    private let salt: Data
    private let serverPublic: Data

    private init(session: CompanionSession, salt: Data, serverPublic: Data) {
        self.session = session
        self.salt = salt
        self.serverPublic = serverPublic
    }

    public static func begin(endpoint: NWEndpoint) async throws -> PairingAttempt {
        let session = CompanionSession(endpoint: endpoint)
        do {
            try await session.open()
            let reply = try await session.pairingStep(.pairSetupStart, TLV8([(.method, Data([0])), (.state, Data([1]))]), [("_pwTy", 1)])
            guard let salt = reply[.salt], let key = reply[.publicKey] else { throw CompanionError.malformed("incomplete pairing reply") }
            return PairingAttempt(session: session, salt: salt, serverPublic: key)
        } catch {
            session.close()
            throw error
        }
    }

    /// The attempt is spent afterwards whether or not it succeeded.
    public func finish(pin: String, name: String) async throws -> Credentials {
        defer { session.close() }
        let secret = SymmetricKey(size: .bits256).bytes
        guard let srp = SRP.Client(pin: pin, salt: salt, serverPublic: serverPublic, privateKey: secret) else {
            throw CompanionError.malformed("bad public key")
        }
        let proofReply = try await session.pairingStep(.pairSetupNext, TLV8([
            (.state, Data([3])), (.publicKey, srp.publicKey), (.proof, srp.proof),
        ]), [("_pwTy", 1)])
        guard srp.accepts(serverProof: proofReply[.proof]) else { throw CompanionError.malformed("bad proof") }

        let identity = Curve25519.Signing.PrivateKey()
        let publicKey = identity.publicKey.rawRepresentation
        let clientID = UUID().uuidString.lowercased()
        let signKey = PairingCrypto.derive(srp.key, salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info").bytes
        let signature = try identity.signature(for: signKey + Data(clientID.utf8) + publicKey)
        let key = PairingCrypto.derive(srp.key, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
        let sealed = try PairingCrypto.seal(TLV8([
            (.identifier, Data(clientID.utf8)), (.publicKey, publicKey), (.signature, signature),
            (.name, (["name": .string(name)] as OPACK).encoded()),
        ]), key, "PS-Msg05")
        let reply = try await session.pairingStep(.pairSetupNext, TLV8([(.state, Data([5])), (.encryptedData, sealed)]), [("_pwTy", 1)])
        guard let answer = reply[.encryptedData] else { throw CompanionError.malformed("no identity in pairing reply") }
        // This box is sealed with a key derived from the PIN, which is what authenticates the identity.
        let device = try PairingCrypto.open(answer, key, "PS-Msg06")
        guard let deviceID = device[.identifier], let deviceKey = device[.publicKey] else {
            throw CompanionError.malformed("incomplete identity")
        }
        return Credentials(clientID: clientID, clientPrivateKey: identity.rawRepresentation, deviceID: deviceID, devicePublicKey: deviceKey)
    }

    public func cancel() { session.close() }
}
