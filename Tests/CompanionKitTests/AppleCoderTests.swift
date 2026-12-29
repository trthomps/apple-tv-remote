import CompanionKit
import XCTest

/// Compares with the OPACK coder that's part of macOS. Round trips through our own can't tell when both halves are wrong.
final class AppleCoderTests: XCTestCase {
    private typealias Decode = @convention(c) (CFData, UInt32, UnsafeMutablePointer<Int32>?) -> Unmanaged<CFTypeRef>?
    private typealias Encode = @convention(c) (CFTypeRef, UInt32, UnsafeMutablePointer<Int32>?) -> Unmanaged<CFData>?
    private var decode: Decode!
    private var encode: Encode!

    override func setUpWithError() throws {
        let library = dlopen("/System/Library/PrivateFrameworks/CoreUtils.framework/CoreUtils", RTLD_NOW)
        guard let library, let decoder = dlsym(library, "OPACKDecodeData"), let encoder = dlsym(library, "OPACKEncoderCreateData") else {
            throw XCTSkip("this macOS has no OPACK coder where it used to be")
        }
        decode = unsafeBitCast(decoder, to: Decode.self)
        encode = unsafeBitCast(encoder, to: Encode.self)
    }

    private func native(_ value: OPACK) -> NSObject {
        switch value {
        case .null: NSNull()
        case .bool(let v): NSNumber(value: v)
        case .int(let v): NSNumber(value: Int64(bitPattern: v))
        case .double(let v): NSNumber(value: v)
        case .string(let v): v as NSString
        case .data(let v): v as NSData
        case .uuid(let v): v as NSUUID
        case .array(let v): v.map(native) as NSArray
        case .dict(let v): Dictionary(uniqueKeysWithValues: v.map { (native($0.key), native($0.value)) }) as NSDictionary
        }
    }

    private func check(_ value: OPACK, _ what: String, line: UInt = #line) {
        let ours = decode(value.encoded() as CFData, 0, nil)?.takeRetainedValue() as? NSObject
        XCTAssertTrue(ours == native(value), "macOS misreads \(what)", line: line)
        guard let apple = encode(native(value), 0, nil)?.takeRetainedValue() as Data? else { return XCTFail("macOS can't write \(what)", line: line) }
        // Compared this way because macOS sorts dictionaries.
        XCTAssertTrue((try? OPACK(decoding: apple)).map(native) == native(value), "misread \(what) from macOS", line: line)
    }

    func testNumbers() {
        for bits in 0..<63 {
            for nearby: Int64 in [-1, 0, 1] {
                let value = Int64(1) << bits &+ nearby
                check(.int(UInt64(value)), "\(value)")
            }
        }
        // Fractions that need all their digits, and ones that macOS shortens.
        for value in [0.1, 0.25, 1e300, -3.5] { check(.double(value), "\(value)") }
        for value: Int64 in [-1, -2, -128, -129, -40000, -3_000_000_000, .min] {
            let apple = encode(NSNumber(value: value), 0, nil)!.takeRetainedValue() as Data
            XCTAssertEqual(try OPACK(decoding: apple), .int(UInt64(bitPattern: value)))
        }
    }

    func testLengths() {
        for count in [0, 1, 0x20, 0x21, 0x7F, 0x80, 0xFF, 0x100, 0x7FFF, 0x8000, 0xFFFF, 0x10000, 0x20001] {
            check(.data(Data(repeating: 0xAB, count: count)), "\(count) bytes")
            check(.string(String(repeating: "a", count: count)), "\(count) characters")
        }
        for count in [0, 1, 14, 15, 16, 300] {
            check(.array((0..<count).map { .int(UInt64($0)) }), "\(count) items")
            check(.dict((0..<count).map { .init(.int(UInt64($0)), "x") }), "\(count) entries")
        }
    }

    func testVoice() {
        let packets = [80, 81, 79, 90, 200, 128, 60].map { Data(repeating: 0xAB, count: $0) }
        check(RemoteConnection.voiceEvent(VoiceChunk(packets: packets, level: 0.123)), "a voice event")
    }
}
