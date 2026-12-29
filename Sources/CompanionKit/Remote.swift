import Foundation
import Network

public enum RemoteButton: UInt64, Sendable, CaseIterable {
    case up = 1, down, left, right, menu, select, home, volumeUp, volumeDown, siri
    case screensaver, sleep, wake, playPause, channelUp, channelDown, guide, pageUp, pageDown
}

public enum TouchPhase: UInt64, Sendable { case began = 1, moved = 3, ended = 4, click = 5 }

public struct TVApp: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
}

public enum RemoteEvent: Sendable, Equatable {
    case power(on: Bool)
    case volumeControl(available: Bool)
    /// A text field gained focus on the TV.
    case keyboardShown(text: String)
    case keyboardHidden
    case closed(CompanionError)
}

/// A paired, encrypted remote-control session.
public final class RemoteConnection: @unchecked Sendable {
    /// Size of the virtual touch surface. Coordinates outside it are clamped.
    public static let touchSize = 1000.0

    public struct ClientInfo: Sendable {
        /// Stable per-installation identifier, 12 hex digits.
        public var installID: String
        public var name: String
        public init(installID: String, name: String) { self.installID = installID; self.name = name }
    }

    private let session: CompanionSession
    private let started = DispatchTime.now().uptimeNanoseconds
    private let lock = NSLock()
    private var keyboardSession: Data?
    private let onEvent: @Sendable (RemoteEvent) -> Void

    private init(session: CompanionSession, onEvent: @escaping @Sendable (RemoteEvent) -> Void) {
        self.session = session
        self.onEvent = onEvent
    }

    public static func open(endpoint: NWEndpoint, credentials: Credentials, client: ClientInfo,
                            onEvent: @escaping @Sendable (RemoteEvent) -> Void) async throws -> RemoteConnection {
        let session = CompanionSession(endpoint: endpoint)
        let remote = RemoteConnection(session: session, onEvent: onEvent)
        session.setHandlers(
            event: { [weak remote] in remote?.received($0, $1) },
            close: { onEvent(.closed($0 as? CompanionError ?? .closed(nil))) })
        do {
            try await session.open()
            try await session.verify(credentials)
            try await remote.start(credentials, client)
            return remote
        } catch {
            session.close()
            throw error
        }
    }

    public func close() {
        send("_sessionStop", ["_srvT": "com.apple.tvremoteservices", "_sid": .int(sessionID)])
        session.close()
    }

    private var sessionID: UInt64 = 0

    private func start(_ credentials: Credentials, _ client: ClientInfo) async throws {
        // The Apple TV expects a phone-like description. These values are known to be accepted.
        let id = client.installID
        let mac = stride(from: 0, to: 12, by: 2).map { offset -> String in
            let start = id.index(id.startIndex, offsetBy: offset, limitedBy: id.endIndex) ?? id.endIndex
            return String(id[start...].prefix(2)).uppercased()
        }.joined(separator: ":")
        _ = try await request("_systemInfo", [
            "_bf": 0, "_cf": 512, "_clFl": 128, "_i": .string(id), "_idsID": .data(Data(credentials.clientID.utf8)),
            "_pubID": .string(mac), "_sf": 256, "_sv": "170.18", "model": "iPhone10,6", "name": .string(client.name),
        ])
        _ = try await request("_touchStart", ["_height": .double(Self.touchSize), "_tFl": 0, "_width": .double(Self.touchSize)])
        let localID = UInt64(UInt32.random(in: 0...UInt32.max))
        let reply = try await request("_sessionStart", ["_srvT": "com.apple.tvremoteservices", "_sid": .int(localID)])
        if let remoteID = reply["_sid"]?.intValue { sessionID = (remoteID & 0xFFFF_FFFF) << 32 | localID }

        // Everything below is optional: older or newer tvOS versions may refuse some of it.
        _ = try? await request("TVRCSessionStart", ["ProtocolVersionKey": "1.2"])
        if let keyboard = try? await request("_tiStart", [:]) { keyboardChanged(keyboard) }
        for event in ["_iMC", "SystemStatus", "TVSystemStatus"] {
            session.post(Self.message("_interest", type: 1, ["_regEvents": .array([.string(event)])]))
        }
        if let state = try? await request("FetchAttentionState", [:]) { powerChanged(state) }
    }

    // MARK: Commands

    private static func message(_ name: String, type: UInt64, _ content: OPACK) -> OPACK {
        ["_i": .string(name), "_t": .int(type), "_c": content]
    }

    @discardableResult
    public func request(_ name: String, _ content: OPACK) async throws -> OPACK {
        try await session.exchange(.encrypted, Self.message(name, type: 2, content))["_c"] ?? [:]
    }

    /// A request whose reply doesn't matter.
    private func send(_ name: String, _ content: OPACK) { session.post(Self.message(name, type: 2, content)) }

    /// Presses or releases a button. Calls made in order arrive in order.
    public func button(_ button: RemoteButton, down: Bool) {
        send("_hidC", Self.press(button, down))
    }

    private static func press(_ button: RemoteButton, _ down: Bool) -> OPACK {
        ["_hBtS": down ? 1 : 2, "_hidC": .int(button.rawValue)]
    }

    public func tap(_ button: RemoteButton) async throws {
        try await request("_hidC", Self.press(button, true))
        try await request("_hidC", Self.press(button, false))
    }

    /// Sleep and wake act on release alone.
    public func setPower(on: Bool) async throws {
        try await request("_hidC", Self.press(on ? .wake : .sleep, false))
    }

    public func touch(_ phase: TouchPhase, x: Double, y: Double) {
        func clamp(_ v: Double) -> OPACK { .int(UInt64(min(max(v, 0), Self.touchSize))) }
        session.post(Self.message("_hidT", type: 1, [
            "_ns": .int(DispatchTime.now().uptimeNanoseconds - started), "_tFg": 1,
            "_cx": clamp(x), "_tPh": .int(phase.rawValue), "_cy": clamp(y),
        ]))
    }

    public func skip(seconds: Double) async throws { try await request("_mcc", ["_mcc": 7, "_skpS": .double(seconds)]) }
    /// 0…1, or nil if the TV's volume can't be read.
    public func volume() async throws -> Double? { try await request("_mcc", ["_mcc": 5])["_vol"]?.doubleValue }
    public func setVolume(_ level: Double) async throws { try await request("_mcc", ["_mcc": 6, "_vol": .double(min(max(level, 0), 1))]) }

    public func apps() async throws -> [TVApp] {
        (try await request("FetchLaunchableApplicationsEvent", [:]).entries ?? []).compactMap {
            guard let id = $0.key.stringValue, let name = $0.value.stringValue else { return nil }
            return TVApp(id: id, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func launch(_ app: TVApp) async throws { try await request("_launchApp", ["_bundleID": .string(app.id)]) }

    // MARK: Keyboard

    /// Updates the focused text field from `old` to `new`. Does nothing if no field is focused.
    public func replaceText(_ old: String, with new: String) {
        guard old != new, let id = lock.withLock({ keyboardSession }) else { return }
        // Strings compare by grapheme, so check that appending really reproduces the new text.
        if new.hasPrefix(old), old + new.dropFirst(old.count) == new {
            sendText(KeyboardArchive.insert(String(new.dropFirst(old.count)), session: id))
        } else {
            sendText(KeyboardArchive.clear(session: id))
            if !new.isEmpty { sendText(KeyboardArchive.insert(new, session: id)) }
        }
    }

    private func sendText(_ archive: Data) {
        session.post(Self.message("_tiC", type: 1, ["_tiV": 1, "_tiD": .data(archive)]))
    }

    private func keyboardChanged(_ content: OPACK) {
        let state = content["_tiD"]?.dataValue.flatMap(KeyboardArchive.read)
        lock.withLock { keyboardSession = state?.session }
        onEvent(state.map { .keyboardShown(text: $0.text) } ?? .keyboardHidden)
    }

    // MARK: Events

    private func received(_ name: String, _ content: OPACK) {
        switch name {
        case "_iMC":
            if let flags = content["_mcF"]?.intValue { onEvent(.volumeControl(available: flags & 0x100 != 0)) }
        case "SystemStatus", "TVSystemStatus": powerChanged(content)
        case "_tiStarted": keyboardChanged(content)
        case "_tiStopped": keyboardChanged([:])
        default: break
        }
    }

    private func powerChanged(_ content: OPACK) {
        guard let state = content["state"]?.intValue, (1...4).contains(state) else { return }
        onEvent(.power(on: state != 1))
    }
}

/// The keyed archives tvOS exchanges for its on-screen keyboard.
public enum KeyboardArchive {
    public static func read(_ data: Data) -> (session: Data, text: String)? {
        guard let plist = BPlist(decoding: data), let session = plist.archived("sessionUUID"),
              let id = session.dataValue ?? plist.archived("sessionUUID", "NS.uuidbytes")?.dataValue else { return nil }
        return (id, plist.archived("documentState", "docSt", "contextBeforeInput")?.stringValue ?? "")
    }

    private static func classInfo(_ name: String) -> BPlist {
        .dict(["$classname": .string(name), "$classes": .array([.string(name), .string("NSObject")])])
    }

    private static func archive(_ objects: [BPlist]) -> Data {
        BPlist.dict([
            "$version": .int(100_000), "$archiver": .string("RTIKeyedArchiver"),
            "$top": .dict(["textOperations": .uid(1)]), "$objects": .array([.string("$null")] + objects),
        ]).encoded()
    }

    public static func insert(_ text: String, session: Data) -> Data {
        archive([
            .dict(["keyboardOutput": .uid(2), "$class": .uid(7), "targetSessionUUID": .uid(5)]),
            .dict(["insertionText": .uid(3), "$class": .uid(4)]),
            .string(text),
            classInfo("TIKeyboardOutput"),
            .dict(["NS.uuidbytes": .data(session), "$class": .uid(6)]),
            classInfo("NSUUID"),
            classInfo("RTITextOperations"),
        ])
    }

    public static func clear(session: Data) -> Data {
        archive([
            .dict(["$class": .uid(7), "targetSessionUUID": .uid(5), "keyboardOutput": .uid(2), "textToAssert": .uid(4)]),
            .dict(["$class": .uid(3)]),
            classInfo("TIKeyboardOutput"),
            .string(""),
            .dict(["NS.uuidbytes": .data(session), "$class": .uid(6)]),
            classInfo("NSUUID"),
            classInfo("RTITextOperations"),
        ])
    }
}
