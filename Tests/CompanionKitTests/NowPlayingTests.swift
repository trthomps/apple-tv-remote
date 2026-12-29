import CompanionKit
import CryptoKit
import XCTest

final class NowPlayingTests: XCTestCase {
    /// The fixtures were archived by Apple's own TVRCNowPlayingInfo (TVRemoteCore, macOS 27) with invented content.
    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "plist", subdirectory: "Fixtures")))
    }

    func testReadsApplesArchive() throws {
        XCTAssertEqual(NowPlayingArchive.read(try fixture("now-playing")), NowPlaying(
            title: "The Café", subtitle: "Harbor Lights", season: 2, episode: 5, appID: "com.example.video",
            artwork: Data("not really a picture".utf8), isPlaying: true, duration: 2700.5, elapsed: 600.25, measuredAt: 800_000_000.5, rate: 1))
        XCTAssertNil(NowPlayingArchive.read(try fixture("now-playing-stopped")))
        XCTAssertNil(NowPlayingArchive.read(Data("junk".utf8)))
    }

    func testSurvivesDamagedArchives() throws {
        let archive = try fixture("now-playing")
        for _ in 0..<5_000 {
            var broken = archive
            for _ in 0..<3 { broken[Int.random(in: 0..<broken.count)] = UInt8.random(in: 0...255) }
            _ = NowPlayingArchive.read(broken)?.position(at: Date())
        }
    }

    private func archive(info: [String: BPlist] = ["playbackState": .int(1)], metadata: [String: BPlist] = ["title": .string("T")]) -> Data {
        BPlist.dict(["$top": .dict(["root": .uid(1)]),
                     "$objects": .array([.string("$null"), .dict(info.merging(["metadata": .uid(2)]) { $1 }), .dict(metadata)])]).encoded()
    }

    func testOddValues() throws {
        for length: BPlist in [.int(0), .double(.nan), .double(.infinity), .double(-5), .double(1e18)] {
            let info = try XCTUnwrap(NowPlayingArchive.read(archive(metadata: ["title": .string("T"), "duration": length, "timeOffset": .int(5)])))
            XCTAssertNil(info.duration)
            XCTAssertNil(info.position(at: Date()))
        }
        // No time of measurement: count from when the message came.
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let info = NowPlayingArchive.read(archive(metadata: ["title": .string("T"), "duration": .int(100), "timeOffset": .int(5), "timestamp": .int(0)]), received: now)
        XCTAssertEqual(info?.position(at: now.addingTimeInterval(10)), 15)
        // Without a state, the rate tells whether it's playing.
        XCTAssertEqual(NowPlayingArchive.read(archive(info: ["playbackRate": .double(1)]))?.isPlaying, true)
        XCTAssertEqual(NowPlayingArchive.read(archive(info: ["playbackRate": .int(0)]))?.isPlaying, false)
        XCTAssertNil(NowPlayingArchive.read(archive(info: [:], metadata: ["title": .string(" ")])))
        // Something is playing, even if the app won't say what.
        XCTAssertEqual(NowPlayingArchive.read(archive(metadata: ["title": .string("")]))?.isPlaying, true)
    }

    func testPosition() {
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        var info = NowPlaying(title: "T", isPlaying: true, duration: 100, elapsed: 10, measuredAt: 1000, rate: 2)
        XCTAssertEqual(info.position(at: start.addingTimeInterval(5)), 20)
        XCTAssertEqual(info.position(at: start.addingTimeInterval(-5)), 10)
        XCTAssertEqual(info.position(at: start.addingTimeInterval(500)), 100)
        info.isPlaying = false
        XCTAssertEqual(info.position(at: start.addingTimeInterval(5)), 10)
        info.elapsed = nil
        XCTAssertNil(info.position(at: start))
        // Without an elapsed time, playback was at the start when it was measured.
        XCTAssertEqual(NowPlaying(title: "T", isPlaying: true, duration: 100, measuredAt: 1000).position(at: start.addingTimeInterval(5)), 5)
        XCTAssertNil(NowPlaying(title: "T", isPlaying: true, duration: 100).position(at: start))
    }

    func testProtoCoding() throws {
        // From the format's documentation: field 1 = 150, and field 2 = "testing".
        XCTAssertEqual(([1: .varint(150), 2: .string("testing")] as Proto).encoded(), Data([0x08, 0x96, 0x01, 0x12, 0x07]) + Data("testing".utf8))
        let message: Proto = [1: .int(-1), 2: .double(1.5), 3: .float(0.25), 90: .message([1: .bool(true)]), 4: .message([:]), 4: .message([5: .int(6)])]
        let decoded = try XCTUnwrap(Proto(decoding: message.encoded()))
        XCTAssertEqual(decoded, message)
        XCTAssertEqual(decoded.int(1), -1)
        XCTAssertEqual(decoded.number(2), 1.5)
        XCTAssertEqual(decoded.number(3), 0.25)
        XCTAssertEqual(decoded.message(90)?.bool(1), true)
        XCTAssertEqual(decoded.messages(4), [[:], [5: .int(6)]])
        XCTAssertNil(decoded.string(1))
        // Field numbers end at 2^29 - 1.
        XCTAssertNotNil(Proto(decoding: Proto.varint((1 << 29 - 1) << 3) + [1]))
        for number: UInt64 in [1 << 29, 1 << 60, 1 << 61 - 1] { XCTAssertNil(Proto(decoding: Proto.varint(number << 3) + [1])) }
        for bad: [UInt8] in [[0x08], [0x12, 0x05, 0x01], [0x00], [0x0B], [0x09, 1, 2], [UInt8](repeating: 0xFF, count: 12)] {
            XCTAssertNil(Proto(decoding: Data(bad)))
        }
    }

    func testBlocksSurviveArbitraryChunking() throws {
        let one = SymmetricKey(size: .bits256), two = SymmetricKey(size: .bits256)
        var sender = BlockCodec(keys: SessionKeys(output: one, input: two)), receiver = BlockCodec(keys: SessionKeys(output: two, input: one))
        let message = Data((0..<5000).map { UInt8(truncatingIfNeeded: $0) })
        var rest = try sender.seal(message) + sender.seal(message), got = Data()
        while !rest.isEmpty {
            let size = Int.random(in: 1...700)
            got += try receiver.open(Data(rest.prefix(size)))
            rest = Data(rest.dropFirst(size))
        }
        XCTAssertEqual(got, message + message)
    }

    // MARK: Player states

    private static let tv: Proto = [2: .string("com.example.tv"), 7: .string("Example TV")]
    private static let music: Proto = [2: .string("com.example.music")]

    private func item(_ id: String, _ metadata: Proto) -> Proto { [1: .string(id), 2: .message(metadata)] }

    private func state(_ client: Proto, _ state: Int, _ items: [Proto]? = nil, location: Int = 0, player: String = "MediaRemote-DefaultPlayer") -> Proto {
        var contents: Proto = [6: .int(state), 9: .message([2: .message(client), 3: .message([1: .string(player)])])]
        if let items {
            let encoded = items.reduce(into: ([1: .int(location)] as Proto).encoded()) { $0 += ([2: .message($1)] as Proto).encoded() }
            contents.set(3, .bytes(encoded))
        }
        return MediaRemote.envelope(.setState, contents)
    }

    func testFollowsTheActiveApp() {
        var states = PlayerStates()
        states.apply(state(Self.tv, 1, [item("a", [1: .string("Pilot"), 63: .string("Harbor Lights"), 14: .double(100)])]))
        states.apply(state(Self.music, 2, [item("x", [1: .string("Song"), 7: .string("Band"), 6: .string("Album")])]))
        XCTAssertNil(states.current())  // no app is active yet
        states.apply(MediaRemote.envelope(.setNowPlayingClient, [1: .message(Self.tv)]))
        XCTAssertEqual(states.current()?.title, "Pilot")
        XCTAssertEqual(states.current()?.subtitle, "Harbor Lights")
        XCTAssertEqual(states.current()?.appName, "Example TV")
        XCTAssertEqual(states.current()?.isPlaying, true)
        states.apply(MediaRemote.envelope(.setNowPlayingClient, [1: .message(Self.music)]))
        XCTAssertEqual(states.current()?.subtitle, "Band — Album")
        XCTAssertEqual(states.current()?.isPlaying, false)
        // An app can have several players.
        states.apply(state(Self.music, 1, [item("y", [1: .string("Preview")])], player: "second"))
        XCTAssertEqual(states.current()?.title, "Song")
        let path: Proto = [2: .message(Self.music), 3: .message([1: .string("second")])]
        states.apply(MediaRemote.envelope(.setNowPlayingPlayer, [1: .message(path)]))
        XCTAssertEqual(states.current()?.title, "Preview")
        states.apply(MediaRemote.envelope(.removePlayer, [1: .message(path)]))
        XCTAssertEqual(states.current()?.title, "Song")
        states.apply(MediaRemote.envelope(.removeClient, [1: .message(Self.music)]))
        XCTAssertNil(states.current())
    }

    func testUpdatesItems() {
        var states = PlayerStates()
        states.apply(MediaRemote.envelope(.setNowPlayingClient, [1: .message(Self.tv)]))
        states.apply(state(Self.tv, 1, [item("a", [1: .string("A")]), item("b", [1: .string("B"), 14: .double(100), 35: .double(1), 74: .double(1000)])], location: 1))
        let update = item("b", [35: .double(50), 74: .double(2000), 19: .bool(true), 80: .string("art")])
        states.apply(MediaRemote.envelope(.updateContentItem, [1: .message(update), 2: .message([2: .message(Self.tv)])]))
        let info = states.current()
        XCTAssertEqual(info?.title, "B")
        XCTAssertEqual(info?.position(at: Date(timeIntervalSinceReferenceDate: 2010)), 60)
        XCTAssertEqual(states.artworkID, "com.example.tv art")
        states.apply(state(Self.tv, 3))
        XCTAssertNil(states.current())
        // Out of range, and nonsense.
        states.apply(state(Self.tv, 1, [], location: -4))
        XCTAssertNil(states.current()?.title)
        states.apply([:])
        states.apply([1: .int(4), 9: .int(3)])
    }

    private func at(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }

    func testPausingWithoutAPosition() {
        var states = PlayerStates()
        states.apply(MediaRemote.envelope(.setNowPlayingClient, [1: .message(Self.tv)]))
        let queue = [item("a", [1: .string("A"), 14: .double(5000), 35: .double(0), 39: .float(1), 74: .double(1000)])]
        states.apply(state(Self.tv, 1, queue), received: at(1001))
        states.apply(state(Self.tv, 2), received: at(1600))
        XCTAssertEqual(states.current()?.position(at: at(1900)), 600)
        // The TV may repeat what the app said long ago.
        states.apply(state(Self.tv, 2, queue), received: at(1950))
        XCTAssertEqual(states.current()?.position(at: at(1960)), 600)
        states.apply(state(Self.tv, 1), received: at(2000))
        XCTAssertEqual(states.current()?.position(at: at(2010)), 610)
        // Only the speed changes.
        func update(_ metadata: Proto) -> Proto {
            MediaRemote.envelope(.updateContentItem, [1: .message(item("a", metadata)), 2: .message([2: .message(Self.tv)])])
        }
        states.apply(update([39: .float(0)]), received: at(2020))
        XCTAssertEqual(states.current()?.position(at: at(2500)), 620)
        // The app's own word counts again as soon as there is one.
        states.apply(update([35: .double(700), 39: .float(1), 74: .double(2500)]), received: at(2501))
        XCTAssertEqual(states.current()?.position(at: at(2510)), 710)
        // A position without a time was measured just now, whatever else comes later.
        states.apply(update([35: .double(1200)]), received: at(3000))
        states.apply(update([1: .string("New title")]), received: at(3060))
        states.apply(state(Self.tv, 1), received: at(3070))
        XCTAssertEqual(states.current()?.position(at: at(3100)), 1300)
    }

    func testAppRestarts() {
        func process(_ id: Int) -> Proto { [1: .int(id), 2: .string("com.example.tv"), 7: .string("Example TV")] }
        var states = PlayerStates()
        states.apply(MediaRemote.envelope(.setNowPlayingClient, [1: .message(process(10))]))
        states.apply(state(process(10), 1, [item("a", [1: .string("Old")])]))
        states.apply(MediaRemote.envelope(.setNowPlayingClient, [1: .message(process(11))]))
        XCTAssertNil(states.current())
        states.apply(state(process(11), 1, [item("a", [1: .string("New")])]))
        states.apply(state(process(10), 3))
        states.apply(MediaRemote.envelope(.removeClient, [1: .message(process(10))]))
        XCTAssertEqual(states.current()?.title, "New")
        XCTAssertEqual(states.current()?.appID, "com.example.tv")
        states.apply(MediaRemote.envelope(.removeClient, [1: .message(process(11))]))
        XCTAssertNil(states.current())
    }
}
