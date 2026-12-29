import CompanionKit
import FakeAppleTV
import XCTest

private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [RemoteEvent] = []
    func add(_ event: RemoteEvent) { lock.withLock { list.append(event) } }
    var all: [RemoteEvent] { lock.withLock { list } }
    /// The latest news about playback, among events of other kinds.
    var playback: RemoteEvent? { all.last { if case .nowPlaying = $0 { true } else { false } } }
}

final class SessionTests: XCTestCase {
    private var tv: FakeAppleTV!
    private let events = Events()
    private let info = RemoteConnection.ClientInfo(installID: "0a1b2c3d4e5f", name: "Test Mac")

    override func setUpWithError() throws { tv = try FakeAppleTV(pin: "0042") }
    override func tearDown() { tv.stop() }

    private func pair() async throws -> Credentials {
        try await PairingAttempt.begin(endpoint: tv.endpoint).finish(pin: "0042", name: "Test Mac")
    }

    private func connect(_ credentials: Credentials) async throws -> RemoteConnection {
        try await RemoteConnection.open(endpoint: tv.endpoint, airPlayPort: tv.airPlayPort, credentials: credentials, client: info) { [events] in events.add($0) }
    }

    private func eventually(_ what: String, line: UInt = #line, _ check: () -> Bool) async throws {
        for _ in 0..<200 {
            if check() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("never happened: \(what)", line: line)
    }

    private func expectError(_ expected: CompanionError, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected \(expected)", line: line)
        } catch { XCTAssertEqual(error as? CompanionError, expected, line: line) }
    }

    func testPairConnectAndControl() async throws {
        let remote = try await connect(pair())
        XCTAssertEqual(tv.snapshot.clientName, "Test Mac")

        try await remote.tap(.select)
        remote.button(.up, down: true)
        remote.button(.up, down: false)
        remote.touch(.began, x: 500, y: 500)
        remote.touch(.moved, x: 1500, y: -20)
        remote.touch(.ended, x: 1500, y: -20)
        try await remote.skip(seconds: -10)
        let volume = try await remote.volume()
        XCTAssertEqual(volume, 0.5)
        try await remote.setVolume(0.25)
        let apps = try await remote.apps()
        XCTAssertEqual(apps.map(\.name), ["Music", "Netflix", "Settings", "TV", "YouTube"])
        try await remote.launch(apps[1])
        try await remote.setPower(on: false)

        let state = tv.snapshot
        XCTAssertEqual(state.buttons, ["select", "up", "sleep"])
        XCTAssertEqual(state.touches, [.init(phase: 1, x: 500, y: 500), .init(phase: 3, x: 1000, y: 0), .init(phase: 4, x: 1000, y: 0)])
        XCTAssertEqual(state.skipped, -10)
        XCTAssertEqual(state.volume, 0.25)
        XCTAssertEqual(state.launched, "com.netflix.Netflix")
        try await eventually("events") {
            events.all.contains(.power(on: false)) && events.all.contains(.volumeControl(available: true))
        }
        remote.close()
    }

    func testSiri() async throws {
        let remote = try await connect(pair())
        try await remote.startSiri()
        // More packets than a short OPACK array holds, and sizes of every encoded length.
        let packets = (0..<40).map { Data(repeating: UInt8($0), count: 1 + $0 * 9) }
        remote.sendVoice(VoiceChunk(packets: Array(packets[..<30]), level: 0.25))
        remote.sendVoice(VoiceChunk(packets: [], level: 1))
        remote.sendVoice(VoiceChunk(packets: Array(packets[30...]), level: 0.125))
        remote.stopSiri()
        try await eventually("Siri to answer") { self.tv.snapshot.siriRequests.count == 1 }
        XCTAssertEqual(tv.snapshot.siriRequests, [packets])
        XCTAssertEqual(tv.snapshot.loudest, 0.25)

        // Again, on the same connection.
        try await remote.startSiri()
        remote.stopSiri()
        try await eventually("a second request") { self.tv.snapshot.siriRequests.count == 2 }
        XCTAssertEqual(tv.snapshot.siriRequests.last, [])

        // Leaving in the middle of a request ends it.
        try await remote.startSiri()
        remote.close()
        try await eventually("Siri to close") { self.tv.snapshot.siriRequests.count == 3 }
    }

    func testSiriThatDoesNotAnswer() async throws {
        let remote = try await connect(pair())
        tv.ignore(["_siriStart"])
        await expectError(.timedOut) { try await remote.startSiri(timeout: 0.2) }
        remote.stopSiri()  // refused, which nobody waits for
        try await remote.tap(.select)
        XCTAssertEqual(tv.snapshot.buttons, ["select"])
        remote.close()
    }

    func testTyping() async throws {
        let remote = try await connect(pair())
        remote.replaceText("", with: "ignored: nothing is focused")
        tv.setKeyboard("st")
        try await eventually("keyboard") { events.all.contains(.keyboardShown(text: "st")) }
        remote.replaceText("st", with: "star")
        remote.replaceText("star", with: "stár")
        remote.replaceText("stár", with: "stár 🍿")
        try await eventually("text") { tv.snapshot.text == "stár 🍿" }
        // "e" + a combining accent is one grapheme, so this isn't a plain append.
        remote.replaceText("stár 🍿", with: "e")
        remote.replaceText("e", with: "e\u{301}")
        try await eventually("combining text") { tv.snapshot.text == "e\u{301}" }
        remote.replaceText("e\u{301}", with: "")
        try await eventually("cleared") { tv.snapshot.text == "" }
        tv.setKeyboard(nil)
        try await eventually("keyboard hidden") { events.all.last == .keyboardHidden }
        remote.close()
    }

    func testEmptyAndPasswordFields() async throws {
        let remote = try await connect(pair())
        tv.setKeyboard("")
        try await eventually("empty field") { events.all.contains(.keyboardShown(text: "")) }
        tv.setKeyboard("hunter2", secure: true)
        try await eventually("password field") { events.all.last == .keyboardShown(text: "hunter2", secure: true) }
        remote.close()
    }

    private let playing = NowPlaying(title: "The Café", subtitle: "Harbor Lights", season: 1, episode: 4, appID: "com.example.tv", appName: "Example TV",
                                     artwork: Data(repeating: 7, count: 300_000), isPlaying: true, duration: 1800, elapsed: 60, measuredAt: 800_000_000)

    func testNowPlaying() async throws {
        // It's there from the start if it was playing before this Mac connected.
        tv.setNowPlaying(playing)
        let remote = try await connect(pair())
        try await eventually("what's playing") { events.playback == .nowPlaying(playing) }
        try await remote.tap(.playPause)
        try await eventually("pause") { if case .nowPlaying(let info?) = events.playback { !info.isPlaying && info.artwork == playing.artwork } else { false } }
        XCTAssertEqual(tv.snapshot.artworkRequests, 1)
        var other = playing
        other.title = "The Pier"
        other.artwork = Data("other".utf8)
        tv.setNowPlaying(other)
        try await eventually("next episode") { events.playback == .nowPlaying(other) }
        // The new title must never have come with the old picture.
        XCTAssertFalse(events.all.contains { if case .nowPlaying(let info?) = $0 { info.title == other.title && info.artwork == playing.artwork } else { false } })
        tv.setNowPlaying(nil)
        try await eventually("stop") { events.playback == .nowPlaying(nil) }
        remote.close()
    }

    func testNowPlayingWithoutAirPlay() async throws {
        tv.setAirPlayAllowed(false)
        tv.setNowPlaying(playing)
        let remote = try await connect(pair())
        var basic = playing
        basic.appName = nil  // the Companion protocol doesn't have it
        try await eventually("basics") { events.playback == .nowPlaying(basic) }
        try await remote.tap(.select)
        XCTAssertEqual(tv.snapshot.airPlaySessions, 0)
        remote.close()
    }

    func testAirPlayReconnects() async throws {
        tv.setNowPlaying(playing)
        let remote = try await connect(pair())
        try await eventually("details") { events.playback == .nowPlaying(playing) }
        tv.disconnectAirPlay()
        try await eventually("basics") { if case .nowPlaying(let info?) = events.playback { info.appName == nil } else { false } }
        try await Task.sleep(for: .seconds(1.5))
        try await eventually("details again") { events.playback == .nowPlaying(playing) }
        XCTAssertEqual(tv.snapshot.airPlaySessions, 2)
        XCTAssertFalse(events.all.contains { if case .closed = $0 { true } else { false } })
        remote.close()
        try await Task.sleep(for: .seconds(2.5))
        XCTAssertEqual(tv.snapshot.airPlaySessions, 2)  // closing means staying closed
    }

    func testRetriesArtwork() async throws {
        tv.withholdArtwork(times: 1)
        tv.setNowPlaying(playing)
        let remote = try await connect(pair())
        // The Companion protocol has the picture too, so look at what AirPlay was asked.
        try await eventually("second request") { tv.snapshot.artworkRequests == 2 }
        try await eventually("picture") { events.playback == .nowPlaying(playing) }
        remote.close()
    }

    func testRetriesAirPlayWhenTheTVWakes() async throws {
        tv.setAirPlayReachable(false)
        tv.setNowPlaying(playing)
        tv.setAwake(false)
        let remote = try await connect(pair())
        try await eventually("first attempt") { tv.snapshot.airPlayAttempts == 1 }
        try await Task.sleep(for: .seconds(1.5))
        try await eventually("second attempt") { tv.snapshot.airPlayAttempts == 2 }
        // The next one would be 4 seconds later.
        try await Task.sleep(for: .milliseconds(200))
        tv.setAirPlayReachable(true)
        tv.setAwake(true)
        try await eventually("details") { events.playback == .nowPlaying(playing) }
        XCTAssertEqual(tv.snapshot.airPlayAttempts, 3)
        remote.close()
    }

    func testKeepsTheTitleIfAirPlayHasNone() async throws {
        tv.setNowPlaying(playing)
        let remote = try await connect(pair())
        try await eventually("details") { events.playback == .nowPlaying(playing) }
        tv.setAirPlayTitles(false)
        var other = playing
        other.title = "The Pier"
        tv.setNowPlaying(other)
        try await eventually("title") { events.playback == .nowPlaying(other) }
        remote.close()
    }

    /// Optional setup steps that get no answer must not hold up the connection.
    func testConnectsWhenOptionalStepsAreIgnored() async throws {
        let credentials = try await pair()
        tv.ignore(["TVRCSessionStart", "_tiStart", "FetchAttentionState", "FetchCurrentNowPlayingInfoEvent"])
        let start = ContinuousClock.now
        let remote = try await connect(credentials)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        try await remote.tap(.up)
        remote.close()
    }

    func testTapReleasesWithoutAnAnswerToThePress() async throws {
        let remote = try await connect(pair())
        tv.ignore(["_hidC"])
        let tap = Task { try await remote.tap(.select) }
        try await eventually("release") { tv.snapshot.buttons == ["select"] }
        remote.close()
        _ = await tap.result
    }

    func testRefusedConnectionFailsSoon() async throws {
        let endpoint = tv.endpoint
        tv.stop()
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        await expectError(.unreachable) { try await CompanionSession(endpoint: endpoint).open() }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(4))
    }

    func testWrongPINThenRight() async throws {
        await expectError(.wrongPIN) { _ = try await PairingAttempt.begin(endpoint: tv.endpoint).finish(pin: "9999", name: "x") }
        try await connect(pair()).close()
    }

    func testForgottenByTV() async throws {
        let credentials = try await pair()
        tv.forgetClients()
        await expectError(.notPaired) { _ = try await connect(credentials) }
    }

    func testWrongDeviceIsRejected() async throws {
        let credentials = try await pair()
        let other = try FakeAppleTV()
        defer { other.stop() }
        await expectError(.notPaired) {
            _ = try await RemoteConnection.open(endpoint: other.endpoint, airPlayPort: other.airPlayPort, credentials: credentials, client: info) { _ in }
        }
    }

    func testReportsLostConnection() async throws {
        let remote = try await connect(pair())
        tv.stop()
        try await eventually("closed event") { events.all.contains { if case .closed = $0 { true } else { false } } }
        do { try await remote.tap(.up); XCTFail("tap should fail") } catch {}
    }

    func testProbe() async throws {
        let session = CompanionSession(endpoint: tv.endpoint)
        try await session.open()
        let id = try await session.probe()
        XCTAssertNotNil(UUID(uuidString: id))
        session.close()
    }
}
