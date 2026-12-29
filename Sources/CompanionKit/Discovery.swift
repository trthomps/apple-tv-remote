import dnssd
import Foundation
import Network

public struct TVDevice: Identifiable, Hashable, Sendable {
    /// Identifier that survives renames where the device advertises one, else its name.
    public let id: String
    public let name: String
    public let model: String?
    public let endpoint: NWEndpoint
    /// Always the same on real devices.
    public var airPlayPort: NWEndpoint.Port = 7000

    public init(id: String, name: String, model: String?, endpoint: NWEndpoint) {
        self.id = id
        self.name = name
        self.model = model
        self.endpoint = endpoint
    }
}

public enum BrowsingProblem: Equatable, Sendable {
    /// The user hasn't allowed local network access.
    case accessDenied
    case other(String)

    init(_ error: NWError) {
        if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) { self = .accessDenied }
        else { self = .other(error.localizedDescription) }
    }

    public var message: String {
        switch self {
        case .accessDenied: "Local network access is turned off for TV Remote."
        case .other(let message): message
        }
    }
}

/// Watches the local network for Apple TVs. Callbacks arrive on the main queue.
public final class TVBrowser {
    private var browser: NWBrowser?
    private let onChange: ([TVDevice]) -> Void
    private let onProblem: (BrowsingProblem?) -> Void

    public init(onChange: @escaping ([TVDevice]) -> Void, onProblem: @escaping (BrowsingProblem?) -> Void) {
        self.onChange = onChange
        self.onProblem = onProblem
    }

    public func start() {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_companion-link._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var seen = Set<String>()
            self?.onChange(results.compactMap(Self.device).sorted { $0.name < $1.name }.filter { seen.insert($0.id).inserted })
        }
        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .waiting(let error): self?.onProblem(BrowsingProblem(error))
            case .failed(let error):
                // A failed browser never recovers, so replace it.
                self?.onProblem(BrowsingProblem(error))
                self?.browser?.cancel()
                self?.browser = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if self?.browser == nil { self?.start() } }
            case .ready: self?.onProblem(nil)
            default: break
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    private static func device(_ result: NWBrowser.Result) -> TVDevice? {
        guard case .service(let name, _, _, _) = result.endpoint, case .bonjour(let txt) = result.metadata else { return nil }
        let model = txt["rpMd"]
        // Macs, iPads and HomePods advertise the same service. Bit 0x4000 means "pairs with a PIN".
        let flags = txt["rpFl"].flatMap { UInt64($0.replacingOccurrences(of: "0x", with: ""), radix: 16) } ?? 0
        guard model?.hasPrefix("AppleTV") == true || flags & 0x4000 != 0 else { return nil }
        return TVDevice(id: txt["rpMRtID"] ?? name, name: name, model: model, endpoint: result.endpoint)
    }
}
