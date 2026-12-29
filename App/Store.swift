import CompanionKit
import Foundation
import Security

/// Pairings live in the login Keychain, one item per Apple TV.
enum CredentialStore {
    private static let service = "io.github.trthomps.tv-remote.pairing"
    /// Debug sessions against fake-apple-tv never touch the Keychain.
    private static var memory: [String: Credentials]? = Debug.host == nil ? nil : [:]

    private static func query(_ device: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: device]
    }

    static func load(_ device: String) -> Credentials? {
        if let memory { return memory[device] }
        var query = query(device)
        query[kSecReturnData] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Credentials.self, from: data)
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
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Couldn't save the pairing to your Keychain: \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")",
            ])
        }
    }

    static func delete(_ device: String) {
        if memory != nil { memory?[device] = nil; return }
        SecItemDelete(query(device) as CFDictionary)
    }
}

enum Prefs {
    private static let defaults = UserDefaults.standard

    static var selectedDevice: String? {
        get { defaults.string(forKey: "selectedDevice") }
        set { defaults.set(newValue, forKey: "selectedDevice") }
    }

    /// Keeps the remote open when you click elsewhere.
    static var pinned: Bool {
        get { defaults.bool(forKey: "pinned") }
        set { defaults.set(newValue, forKey: "pinned") }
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
    /// "127.0.0.1:port" of a running fake-apple-tv, used instead of real devices.
    static let host = ProcessInfo.processInfo.environment["TVREMOTE_DEBUG_HOST"]
    static let tourFolder = host == nil ? nil : ProcessInfo.processInfo.environment["TVREMOTE_DEBUG_TOUR"].map { URL(fileURLWithPath: $0) }
}
