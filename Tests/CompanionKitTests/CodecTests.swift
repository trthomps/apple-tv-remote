import CompanionKit
import CryptoKit
import XCTest

final class CodecTests: XCTestCase {
    /// Computed by scripts/make-vectors.py, which shares no code with the Swift side.
    private func vectors() throws -> [String: Data] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "vectors", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url)).mapValues { try XCTUnwrap(Data(hex: $0)) }
    }

    func testSRPMatchesPython() throws {
        let v = try vectors()
        XCTAssertEqual(Field3072.prime, v["N"])
        // The "short" exchanges have public keys, and a shared secret, that start with a zero byte.
        for set in ["", "shortKeys.", "shortSecret."] {
            let client = try XCTUnwrap(SRP.Client(pin: "1234", salt: v["salt"]!, serverPublic: v[set + "B"]!, privateKey: v[set + "a"]!))
            XCTAssertEqual(client.publicKey, v[set + "A"], set)
            XCTAssertEqual(client.key, v[set + "K"], set)
            XCTAssertEqual(client.proof, v[set + "M1"], set)
            XCTAssertEqual(client.expectedServerProof, v[set + "M2"], set)
            XCTAssertTrue(client.accepts(serverProof: v[set + "M2"]), set)
            XCTAssertFalse(client.accepts(serverProof: v[set + "M1"]), set)
            XCTAssertFalse(client.accepts(serverProof: nil), set)
        }
        XCTAssertEqual(v["shortKeys.A"]?.first, 0)
        XCTAssertEqual(v["shortKeys.B"]?.first, 0)
    }

    func testSwipesOfAnyLength() {
        var swipe = Swipe()
        XCTAssertEqual(swipe.move(dx: 0, dy: 0), [])
        XCTAssertEqual(swipe.move(dx: 0, dy: 100), [.init(.began, Swipe.center), .init(.moved, CGPoint(x: 500, y: 600))])
        // Reaching the edge lifts the finger there, and more scrolling starts over in the middle.
        XCTAssertEqual(swipe.move(dx: 0, dy: 900), [.init(.moved, CGPoint(x: 500, y: 1000)), .init(.ended, CGPoint(x: 500, y: 1000))])
        XCTAssertEqual(swipe.end(), [])
        XCTAssertEqual(swipe.move(dx: 0, dy: -50), [.init(.began, Swipe.center), .init(.moved, CGPoint(x: 500, y: 450))])
        XCTAssertEqual(swipe.end(), [.init(.ended, CGPoint(x: 500, y: 450))])
    }

    func testSRPRejectsBadServerKeys() {
        for bad in [Data(count: 384), Field3072.prime, Data(count: 385)] {
            XCTAssertNil(SRP.Client(pin: "1234", salt: Data(count: 16), serverPublic: bad, privateKey: Data([1])))
        }
    }

    func testFieldArithmeticWrapsAroundThePrime() {
        let zero = Field3072(0), one = Field3072(1), minusOne = zero - one
        XCTAssertEqual(minusOne + one, zero)
        XCTAssertEqual(minusOne * minusOne, one)
        XCTAssertEqual(minusOne + minusOne, zero - Field3072(2))
        // Fermat: a^(n-1) = 1
        XCTAssertEqual(Field3072(7).power(minusOne.data), one)
    }

    func testReadsPythonArchive() throws {
        let state = try XCTUnwrap(KeyboardArchive.read(vectors()["archive"]!))
        XCTAssertEqual(state.session, Data("0123456789abcdef".utf8))
        XCTAssertEqual(state.text, "Café 🍿")
    }

    /// Foundation must accept what the hand-written plist encoder produces.
    func testArchivesAreValidPlists() throws {
        for text in ["hi", "Café 🍿", String(repeating: "long ", count: 100)] {
            let data = KeyboardArchive.insert(text, session: Data(repeating: 7, count: 16))
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual(plist["$archiver"] as? String, "RTIKeyedArchiver")
            XCTAssertEqual((plist["$objects"] as? [Any])?[3] as? String, text)
            XCTAssertEqual(BPlist(decoding: data)?.archived("textOperations", "keyboardOutput", "insertionText")?.stringValue, text)
        }
    }

    func testOPACKKnownBytes() {
        let cases: [(OPACK, String)] = [
            (.null, "04"), (true, "01"), (false, "02"), (0, "08"), (39, "2f"), (40, "3028"), (0x1FF, "31ff01"),
            (0x1FFFFFF, "32ffffff01"), (.int(.max), "33ffffffffffffffff"), (1.0, "36000000000000f03f"),
            ("a", "4161"), (.data(Data([0xAC])), "71ac"), (["a": 1], "e1416109"), ([1, "a"], "d2094161"),
            (.string(String(repeating: "a", count: 33)), "6121" + String(repeating: "61", count: 33)),
            (.data(Data(repeating: 0x61, count: 33)), "9121" + String(repeating: "61", count: 33)),
        ]
        for (value, hex) in cases {
            XCTAssertEqual(value.encoded().hex, hex)
            XCTAssertEqual(try OPACK(decoding: Data(hex: hex)!), value)
        }
    }

    func testOPACKLongContainersAndReferences() throws {
        let long = OPACK.array((0..<20).map { .int($0) })
        XCTAssertEqual(try OPACK(decoding: long.encoded()), long)
        let dict = OPACK.dict((0..<20).map { .init(.string("k\($0)"), .int($0 * 100)) })
        XCTAssertEqual(try OPACK(decoding: dict.encoded()), dict)
        // {"a": "b", "c": <ref 1>} and a list that repeats its first string
        XCTAssertEqual(try OPACK(decoding: Data(hex: "e2416141624163a1")!), ["a": "b", "c": "b"])
        XCTAssertEqual(try OPACK(decoding: Data(hex: "d2426162a0")!), ["ab", "ab"])
    }

    func testDecodersSurviveGarbage() {
        var rng = SystemRandomNumberGenerator()
        let archive = KeyboardArchive.insert("hello", session: Data(count: 16))
        for _ in 0..<20_000 {
            let noise = Data((0..<Int.random(in: 0...40, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) })
            _ = try? OPACK(decoding: noise)
            _ = try? TLV8(decoding: noise)
            var broken = archive
            for _ in 0..<3 { broken[Int.random(in: 0..<broken.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng) }
            _ = KeyboardArchive.read(broken)
        }
    }

    func testTLVSplitsLongValues() throws {
        let long = Data((0..<600).map { UInt8($0 & 0xFF) })
        let tlv = TLV8([(.state, Data([3])), (.publicKey, long)])
        XCTAssertEqual(tlv.encoded().count, 3 + 600 + 3 * 2)
        let decoded = try TLV8(decoding: tlv.encoded())
        XCTAssertEqual(decoded[.publicKey], long)
        XCTAssertEqual(decoded[.state], Data([3]))
        XCTAssertThrowsError(try TLV8(decoding: Data([1, 5, 0])))
    }

    func testFramesSurviveArbitraryChunking() throws {
        let one = SymmetricKey(size: .bits256), two = SymmetricKey(size: .bits256)
        var sender = FrameCodec(), receiver = FrameCodec()
        sender.enableEncryption(SessionKeys(output: one, input: two))
        receiver.enableEncryption(SessionKeys(output: two, input: one))
        let messages = (0..<300).map { Data("message \($0)".utf8) }
        let stream = try messages.reduce(Data()) { $0 + (try sender.encode(.encrypted, $1)) }
        var got: [Data] = [], rest = stream[...]
        while !rest.isEmpty {
            let size = min(Int.random(in: 1...50), rest.count)
            receiver.append(Data(rest.prefix(size)))
            rest = rest.dropFirst(size)
            while let frame = try receiver.next() { got.append(frame.payload) }
        }
        XCTAssertEqual(got, messages)
    }
}
