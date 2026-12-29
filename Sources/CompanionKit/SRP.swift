import CryptoKit
import Foundation

/// Arithmetic modulo the 3072-bit prime HomeKit pairing uses (RFC 5054). Limbs are little-endian.
/// Not constant-time: it only handles short-lived pairing secrets on the user's own Mac.
public struct Field3072: Equatable, Sendable {
    static let limbCount = 48
    public static let byteCount = 384

    public static let prime = Data(hex:
        "ffffffffffffffffc90fdaa22168c234c4c6628b80dc1cd129024e088a67cc74020bbea63b139b22514a08798e3404dd" +
        "ef9519b3cd3a431b302b0a6df25f14374fe1356d6d51c245e485b576625e7ec6f44c42e9a637ed6b0bff5cb6f406b7ed" +
        "ee386bfb5a899fa5ae9f24117c4b1fe649286651ece45b3dc2007cb8a163bf0598da48361c55d39a69163fa8fd24cf5f" +
        "83655d23dca3ad961c62f356208552bb9ed529077096966d670c354e4abc9804f1746c08ca18217c32905e462e36ce3b" +
        "e39e772c180e86039b2783a2ec07a28fb5c55df06f4c52c9de2bcbf6955817183995497cea956ae515d2261898fa0510" +
        "15728e5a8aaac42dad33170d04507a33a85521abdf1cba64ecfb850458dbef0a8aea71575d060c7db3970f85a6e1e4c7" +
        "abf5ae8cdb0933d71e8c94e04a25619dcee3d2261ad2ee6bf12ffa06d98a0864d87602733ec86a64521f2b18177b200c" +
        "bbe117577a615d6c770988c0bad946e208e24fa074e5ab3143db5bfce0fd108e4b82d120a93ad2caffffffffffffffff")!

    private static let n = limbs(prime)
    /// -n⁻¹ mod 2⁶⁴, by Newton iteration.
    private static let nInverse: UInt64 = {
        var inv: UInt64 = 1
        for _ in 0..<6 { inv = inv &* (2 &- n[0] &* inv) }
        return 0 &- inv
    }()
    /// R² mod n, where R = 2³⁰⁷², found by doubling 1 repeatedly.
    private static let rSquared: [UInt64] = {
        var value = [UInt64](repeating: 0, count: limbCount)
        value[0] = 1
        for _ in 0..<(2 * 64 * limbCount) { value = addMod(value, value) }
        return value
    }()

    private var limbs: [UInt64]
    private init(limbs: [UInt64]) { self.limbs = limbs }

    public init(_ small: UInt64) {
        limbs = [UInt64](repeating: 0, count: Self.limbCount)
        limbs[0] = small
    }

    /// Nil unless the big-endian value fits below the prime.
    public init?(_ data: Data) {
        guard data.count <= Self.byteCount else { return nil }
        let value = Self.limbs(data)
        guard Self.less(value, Self.n) else { return nil }
        limbs = value
    }

    public var isZero: Bool { limbs.allSatisfy { $0 == 0 } }

    /// Big-endian, padded to 384 bytes.
    public var data: Data {
        var out = Data(capacity: Self.byteCount)
        for limb in limbs.reversed() { withUnsafeBytes(of: limb.bigEndian) { out.append(contentsOf: $0) } }
        return out
    }

    public static func + (a: Self, b: Self) -> Self { Self(limbs: addMod(a.limbs, b.limbs)) }
    public static func - (a: Self, b: Self) -> Self {
        Self(limbs: less(a.limbs, b.limbs) ? sub(add(a.limbs, n).0, b.limbs) : sub(a.limbs, b.limbs))
    }
    public static func * (a: Self, b: Self) -> Self {
        Self(limbs: montgomery(montgomery(a.limbs, b.limbs), rSquared))
    }

    /// Raises to a big-endian exponent of any length.
    public func power(_ exponent: Data) -> Self {
        var one = [UInt64](repeating: 0, count: Self.limbCount)
        one[0] = 1
        let base = Self.montgomery(limbs, Self.rSquared)
        var result = Self.montgomery(one, Self.rSquared)
        for byte in exponent {
            for bit in (0..<8).reversed() {
                result = Self.montgomery(result, result)
                if byte >> UInt8(bit) & 1 == 1 { result = Self.montgomery(result, base) }
            }
        }
        return Self(limbs: Self.montgomery(result, one))
    }

    private static func limbs(_ data: Data) -> [UInt64] {
        var out = [UInt64](repeating: 0, count: limbCount)
        for (i, byte) in data.reversed().enumerated() { out[i / 8] |= UInt64(byte) << UInt64(8 * (i % 8)) }
        return out
    }

    private static func less(_ a: [UInt64], _ b: [UInt64]) -> Bool {
        for i in (0..<limbCount).reversed() where a[i] != b[i] { return a[i] < b[i] }
        return false
    }

    private static func add(_ a: [UInt64], _ b: [UInt64]) -> ([UInt64], Bool) {
        var out = a, carry = false
        for i in 0..<limbCount {
            let (s1, o1) = a[i].addingReportingOverflow(b[i])
            let (s2, o2) = s1.addingReportingOverflow(carry ? 1 : 0)
            out[i] = s2
            carry = o1 || o2
        }
        return (out, carry)
    }

    /// Wraps modulo 2³⁰⁷², which is what callers want when an addition overflowed.
    private static func sub(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var out = a, borrow = false
        for i in 0..<limbCount {
            let (s1, o1) = a[i].subtractingReportingOverflow(b[i])
            let (s2, o2) = s1.subtractingReportingOverflow(borrow ? 1 : 0)
            out[i] = s2
            borrow = o1 || o2
        }
        return out
    }

    private static func addMod(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        let (sum, carry) = add(a, b)
        return carry || !less(sum, n) ? sub(sum, n) : sum
    }

    /// Montgomery product a·b·R⁻¹ mod n.
    private static func montgomery(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        let count = limbCount
        var out = [UInt64](repeating: 0, count: count)
        var overflow = false
        a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in n.withUnsafeBufferPointer { n in
            withUnsafeTemporaryAllocation(of: UInt64.self, capacity: count + 2) { t in
                t.initialize(repeating: 0)
                for i in 0..<count {
                    var carry: UInt64 = 0
                    for j in 0..<count { t[j] = mulAdd(a[j], b[i], t[j], &carry) }
                    let (s, o) = t[count].addingReportingOverflow(carry)
                    t[count] = s
                    t[count + 1] = o ? 1 : 0

                    let m = t[0] &* nInverse
                    carry = 0
                    _ = mulAdd(m, n[0], t[0], &carry)
                    for j in 1..<count { t[j - 1] = mulAdd(m, n[j], t[j], &carry) }
                    let (s2, o2) = t[count].addingReportingOverflow(carry)
                    t[count - 1] = s2
                    t[count] = t[count + 1] &+ (o2 ? 1 : 0)
                }
                for i in 0..<count { out[i] = t[i] }
                overflow = t[count] != 0
            }
        }}}
        return overflow || !less(out, n) ? sub(out, n) : out
    }

    /// x·y + z + carry, returning the low word and leaving the high word in `carry`.
    @inline(__always)
    private static func mulAdd(_ x: UInt64, _ y: UInt64, _ z: UInt64, _ carry: inout UInt64) -> UInt64 {
        let (high, low) = x.multipliedFullWidth(by: y)
        let (s1, o1) = low.addingReportingOverflow(z)
        let (s2, o2) = s1.addingReportingOverflow(carry)
        carry = high &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
        return s2
    }
}

/// SRP-6a with SHA-512 and the 3072-bit group, as used by HomeKit pair-setup.
public enum SRP {
    public static let generator = Field3072(5)
    public static let username = "Pair-Setup"

    public static func hash(_ parts: Data...) -> Data {
        var hasher = SHA512()
        parts.forEach { hasher.update(data: $0) }
        return Data(hasher.finalize())
    }

    public static var multiplier: Field3072 { Field3072(hash(Field3072.prime, generator.data))! }

    public static func passwordHash(salt: Data, pin: String) -> Data {
        hash(salt, hash(Data("\(username):\(pin)".utf8)))
    }

    /// Apple drops leading zero bytes in the session key and the client proof, but nowhere else.
    static func trimmed(_ value: Data) -> Data { Data(value.drop { $0 == 0 }) }

    public static func sessionKey(_ premaster: Field3072) -> Data { hash(trimmed(premaster.data)) }

    public static func clientProof(salt: Data, clientPublic: Data, serverPublic: Data, key: Data) -> Data {
        let mixed = Data(zip(hash(Field3072.prime), hash(Data([5]))).map { $0 ^ $1 })
        return hash(mixed, hash(Data(username.utf8)), salt, trimmed(clientPublic), trimmed(serverPublic), key)
    }

    public struct Client: Sendable {
        public let publicKey: Data
        public let proof: Data
        public let key: Data
        public let expectedServerProof: Data

        /// Nil if the server's public key is invalid.
        public init?(pin: String, salt: Data, serverPublic: Data, privateKey a: Data) {
            guard let B = Field3072(serverPublic), !B.isZero else { return nil }
            let A = SRP.generator.power(a).data
            let u = SRP.hash(A, B.data)
            let x = SRP.passwordHash(salt: salt, pin: pin)
            // S = (B - k·gˣ)^(a + u·x), split up so no big exponent product is needed.
            let base = B - SRP.multiplier * SRP.generator.power(x)
            let S = base.power(a) * base.power(u).power(x)
            publicKey = A
            key = SRP.sessionKey(S)
            proof = SRP.clientProof(salt: salt, clientPublic: A, serverPublic: B.data, key: key)
            expectedServerProof = SRP.hash(A, proof, key)
        }

        /// Implementations disagree on whether the server's proof covers the padded public key, so both count.
        public func accepts(serverProof: Data?) -> Bool {
            serverProof == expectedServerProof || serverProof == SRP.hash(SRP.trimmed(publicKey), proof, key)
        }
    }
}
