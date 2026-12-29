import CompanionKit
import Foundation
import Security

/// Pairings live in the login Keychain, one item per Apple TV.
enum CredentialStore {
    /// Follows the bundle ID, so development builds keep their own pairings.
    private static let service = (Bundle.main.bundleIdentifier ?? "io.github.trthomps.tv-remote") + ".pairing"
    /// Debug sessions against fake-apple-tv never touch the Keychain.
    private static var memory: [String: Credentials]? = Debug.host == nil ? nil : [:]

    private static func query(_ device: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: device]
    }

    private static func failure(_ status: OSStatus, _ what: String) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
            NSLocalizedDescriptionKey: "\(what): \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")",
        ])
    }

    /// Whether a pairing is stored. Doesn't read the secret, so it never makes macOS ask for permission.
    static func isPaired(_ device: String) -> Bool {
        if let memory { return memory[device] != nil }
        return SecItemCopyMatching(query(device) as CFDictionary, nil) != errSecItemNotFound
    }

    /// Nil if there's no pairing. Throws if there is one but it can't be read.
    static func load(_ device: String) throws -> Credentials? {
        if let memory { return memory[device] }
        var query = query(device)
        query[kSecReturnData] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw failure(status, "Couldn't read the pairing from your Keychain") }
        return try JSONDecoder().decode(Credentials.self, from: data)
    }

    static func save(_ credentials: Credentials, for device: String) throws {
        if memory != nil { memory?[device] = credentials; return }
        let data = try JSONEncoder().encode(credentials)
        var status = SecItemUpdate(query(device) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(device)
            item[kSecValueData] = data
            item[kSecAttrLabel] = "TV Remote pairing"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw failure(status, "Couldn't save the pairing to your Keychain") }
    }

    static func delete(_ device: String) throws {
        if memory != nil { memory?[device] = nil; return }
        let status = SecItemDelete(query(device) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw failure(status, "Couldn't remove the pairing from your Keychain")
        }
    }
}

enum Prefs {
    /// Debug sessions start from empty settings and leave the real ones alone.
    private static let defaults: UserDefaults = {
        let suite = "io.github.trthomps.tv-remote.debug-session"
        guard Debug.host != nil, let defaults = UserDefaults(suiteName: suite) else { return .standard }
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }()

    static var selectedDevice: String? {
        get { defaults.string(forKey: "selectedDevice") }
        set { defaults.set(newValue, forKey: "selectedDevice") }
    }

    /// Keeps the remote open when you click elsewhere.
    static var pinned: Bool {
        get { defaults.bool(forKey: "pinned") }
        set { defaults.set(newValue, forKey: "pinned") }
    }

    /// Shows what the TV is playing in the Mac's Now Playing controls.
    static var showsInNowPlaying: Bool {
        get { defaults.bool(forKey: "showsInNowPlaying") }
        set { defaults.set(newValue, forKey: "showsInNowPlaying") }
    }

    /// Identifies this Mac to the Apple TV.
    static var installID: String {
        if let id = defaults.string(forKey: "installID") { return id }
        let id = (0..<6).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        defaults.set(id, forKey: "installID")
        return id
    }
}

enum Debug {
    /// "127.0.0.1:port[:airplay-port]" of a running fake-apple-tv, used instead of real devices.
    static let host = ProcessInfo.processInfo.environment["TVREMOTE_DEBUG_HOST"]
    static let tourFolder = host == nil ? nil : ProcessInfo.processInfo.environment["TVREMOTE_DEBUG_TOUR"].map { URL(fileURLWithPath: $0) }
    /// Only for builds whose updates come from this Mac.
    static let updateFolder = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)?.hasPrefix("http://localhost:") != true
        ? nil : ProcessInfo.processInfo.environment["TVREMOTE_DEBUG_UPDATE"].map { URL(fileURLWithPath: $0) }
}
