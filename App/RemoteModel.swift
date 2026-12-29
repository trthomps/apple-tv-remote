import AppKit
import CompanionKit
import Network
import Observation

@MainActor
@Observable
final class RemoteModel {
    enum Phase: Equatable {
        case searching
        case unpaired
        case startingPairing
        case enteringPIN(error: String?)
        case checkingPIN
        case connecting
        case connected
        case failed(String)
    }

    private(set) var devices: [TVDevice] = []
    private(set) var selected: TVDevice?
    private(set) var phase: Phase = .searching
    private(set) var networkProblem: BrowsingProblem?
    private(set) var isAwake: Bool?
    private(set) var canMute = false
    private(set) var isMuted = false
    private(set) var apps: [TVApp] = []
    private(set) var nowPlaying: NowPlaying?
    private(set) var artwork: NSImage?
    private(set) var keyboardActive = false
    /// The TV's text field is for a password.
    private(set) var keyboardSecure = false
    /// Mirrors the text field focused on the TV.
    var text = "" { didSet { if text != oldValue, !applyingRemoteText { connection?.replaceText(oldValue, with: text) } } }

    let siri = Debug.tourFolder == nil ? Siri() : Siri(source: ToneSource(), needsPermission: false)

    @ObservationIgnored private var applyingRemoteText = false
    @ObservationIgnored private var connection: RemoteConnection?
    @ObservationIgnored private var pairing: PairingAttempt?
    @ObservationIgnored private var browser: TVBrowser?
    /// Volume before muting, by TV. Outlives connections, so a TV can be unmuted after reconnecting.
    @ObservationIgnored private var volumeBeforeMute: [String: Double] = [:]
    /// The selected TV is standing in for the preferred one, which hasn't been found yet.
    @ObservationIgnored private var isStandIn = false
    @ObservationIgnored private var selectedIsMissing = false
    /// Why the last attempt or connection ended.
    @ObservationIgnored private var lastError: Error?
    /// The connection being made has already ended, before the attempt returned it.
    @ObservationIgnored private var closedEarly: CompanionError?
    /// Whether a `.failed` phase may clear up by itself when the TV shows up again.
    @ObservationIgnored private var failedToConnect = false
    /// Bumped whenever the target changes, so results of older attempts are dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var attempt: Task<Void, Never>?
    @ObservationIgnored private var idle: Task<Void, Never>?
    @ObservationIgnored private var taps: Task<Void, Never>?
    @ObservationIgnored private var retries = 0
    @ObservationIgnored private var held: Set<RemoteButton> = []
    /// Whether the remote is on screen.
    @ObservationIgnored private var visible = false

    private var macName: String { Host.current().localizedName ?? "Mac" }

    /// Searching, pairing or answering macOS, when leaving the remote for a moment shouldn't dismiss it.
    var isSettingUp: Bool {
        if siri.isAskingPermission { return true }
        return switch phase {
        case .searching, .unpaired, .startingPairing, .enteringPIN, .checkingPIN: true
        case .connecting, .connected, .failed: false
        }
    }

    init() {
        if let host = Debug.host {
            let parts = host.split(separator: ":")
            if parts.count >= 2, let port = NWEndpoint.Port(String(parts[1])) {
                var device = TVDevice(id: "debug", name: "Living Room", model: nil, endpoint: .hostPort(host: .init(String(parts[0])), port: port))
                // fake-apple-tv prints where it has AirPlay. If it was given a port, that's the next one.
                device.airPlayPort = parts.count > 2 ? NWEndpoint.Port(String(parts[2])) ?? port : NWEndpoint.Port(rawValue: port.rawValue + 1) ?? port
                found([device])
            }
            return
        }
        browser = TVBrowser(onChange: { [weak self] devices in MainActor.assumeIsolated { self?.found(devices) } },
                            onProblem: { [weak self] problem in MainActor.assumeIsolated { self?.networkProblem = problem } })
        browser?.start()
    }

    // MARK: Devices

    private func found(_ list: [TVDevice]) {
        devices = list
        if let current = selected {
            if isStandIn, let preferred = list.first(where: { $0.id == Prefs.selectedDevice }) { return select(preferred, remember: false) }
            // Keep the selection while its TV is briefly missing, and pick up new addresses and names.
            guard let updated = list.first(where: { $0.id == current.id }) else { selectedIsMissing = true; return }
            // This runs for every change to any Apple device nearby, so only react to news about this TV.
            let isBack = selectedIsMissing || updated.endpoint != current.endpoint
            selectedIsMissing = false
            selected = updated
            if isBack, case .failed = phase, failedToConnect, visible { retry() }
        } else if let device = bestDevice() {
            // Give the preferred TV a moment to show up before settling for another one.
            if Prefs.selectedDevice == nil || device.id == Prefs.selectedDevice { return select(device, remember: false) }
            Task {
                try? await Task.sleep(for: .seconds(2))
                guard selected == nil, let device = bestDevice() else { return }
                select(device, remember: false)
                isStandIn = device.id != Prefs.selectedDevice
            }
        }
    }

    /// The preferred TV if it's there, else a paired one, else any.
    private func bestDevice() -> TVDevice? {
        devices.first { $0.id == Prefs.selectedDevice } ?? devices.first { CredentialStore.isPaired($0.id) } ?? devices.first
    }

    func select(_ device: TVDevice, remember: Bool = true) {
        if remember { Prefs.selectedDevice = device.id }
        isStandIn = false
        guard device.id != selected?.id else { return }
        disconnect()
        selected = device
        selectedIsMissing = false
        apps = []
        isAwake = nil
        retries = 0
        lastError = nil
        phase = CredentialStore.isPaired(device.id) ? .connecting : .unpaired
        if visible { connect() }
    }

    func forgetSelected() throws {
        guard let selected else { return }
        try CredentialStore.delete(selected.id)
        disconnect()
        phase = .unpaired
    }

    // MARK: Connection

    func remoteShown() {
        visible = true
        idle?.cancel()
        retries = 0
        connect()
    }

    /// Stays connected for a while so reopening the remote is instant.
    func remoteHidden() {
        visible = false
        releaseAll()
        switch phase {
        case .startingPairing, .enteringPIN: cancelPairing()  // also takes the code off the TV
        default: break
        }
        disconnectWhenIdle()
    }

    private func disconnectWhenIdle() {
        idle?.cancel()
        idle = Task {
            try? await Task.sleep(for: .seconds(120))
            if !Task.isCancelled, !visible, phase == .connected || phase == .connecting {
                disconnect()
                phase = .connecting
            }
        }
    }

    func connect() {
        guard connection == nil, attempt == nil, let device = selected else { return }
        switch phase {
        case .startingPairing, .enteringPIN, .checkingPIN: return
        default: break
        }
        let credentials: Credentials
        do {
            guard let stored = try CredentialStore.load(device.id) else { phase = .unpaired; return }
            credentials = stored
        } catch {
            return fail(error)
        }
        phase = .connecting
        closedEarly = nil
        let generation = generation
        attempt = Task { [self] in
            do {
                let client = RemoteConnection.ClientInfo(installID: Prefs.installID, name: macName)
                let opened = try await RemoteConnection.open(endpoint: device.endpoint, airPlayPort: device.airPlayPort, credentials: credentials, client: client) { [weak self = self] event in
                    // The main queue, unlike a Task per event, keeps events in order.
                    DispatchQueue.main.async { self?.handle(event, generation) }
                }
                guard generation == self.generation else { return opened.close() }
                attempt = nil
                if let closedEarly { return lost(closedEarly) }
                connection = opened
                phase = .connected
                retries = 0
                lastError = nil
                checkMute()
                if !visible { disconnectWhenIdle() }
                Task { if let list = try? await opened.apps(), generation == self.generation { apps = list } }
            } catch {
                guard generation == self.generation else { return }
                attempt = nil
                if error as? CompanionError == .notPaired {
                    fail(error)
                } else {
                    lost(error)
                }
            }
        }
    }

    private func disconnect() {
        generation += 1
        attempt?.cancel()
        attempt = nil
        pairing?.cancel()
        pairing = nil
        connection?.close()
        resetSession()
    }

    private func resetSession() {
        connection = nil
        siri.cancel()
        held = []
        setNowPlaying(nil)
        keyboardActive = false
        keyboardSecure = false
        canMute = false
        isMuted = false
        setRemoteText("")
    }

    private func lost(_ error: Error) {
        generation += 1
        resetSession()
        lastError = error
        guard visible else { phase = .connecting; return }
        // Reconnecting after a drop is worth a few tries. Finding the TV unreachable to begin with isn't.
        guard retries < 3, retries > 0 || error as? CompanionError != .unreachable else { return fail(error, connecting: true) }
        retries += 1
        phase = .connecting
        let generation = generation, delay = retries
        attempt = Task {
            try? await Task.sleep(for: .milliseconds(500 * delay))
            guard generation == self.generation else { return }
            attempt = nil
            if visible { connect() }
        }
    }

    private func fail(_ error: Error, connecting: Bool = false) {
        lastError = error
        failedToConnect = connecting
        phase = .failed(error.localizedDescription)
    }

    func retry() {
        retries = 0
        connect()
    }

    private func handle(_ event: RemoteEvent, _ eventGeneration: Int) {
        guard eventGeneration == generation else { return }
        switch event {
        case .power(let on): isAwake = on
        case .volumeControl(let available):
            canMute = available
            checkMute()
        case .keyboardShown(let current, let secure):
            setRemoteText(current)
            keyboardSecure = secure
            keyboardActive = true
        case .keyboardHidden:
            keyboardActive = false
            keyboardSecure = false
            setRemoteText("")
        case .nowPlaying(let info): setNowPlaying(info)
        case .closed(let error):
            // While still connecting, the attempt deals with it.
            if connection != nil { lost(error) } else { closedEarly = error }
        }
    }

    private func setNowPlaying(_ info: NowPlaying?) {
        if info?.artwork != nowPlaying?.artwork { artwork = info?.artwork.flatMap(NSImage.init(data:)) }
        nowPlaying = info
    }

    private func setRemoteText(_ value: String) {
        applyingRemoteText = true
        text = value
        applyingRemoteText = false
    }

    // MARK: Pairing

    func startPairing() {
        guard let device = selected else { return }
        disconnect()
        isStandIn = false
        phase = .startingPairing
        let generation = generation
        Task {
            do {
                let begun = try await PairingAttempt.begin(endpoint: device.endpoint)
                guard generation == self.generation else { return begun.cancel() }
                pairing = begun
                phase = .enteringPIN(error: nil)
            } catch {
                if generation == self.generation { fail(error) }
            }
        }
    }

    func submitPIN(_ pin: String) {
        guard let device = selected, let pairing, case .enteringPIN = phase else { return }
        phase = .checkingPIN
        self.pairing = nil
        let generation = generation
        Task {
            do {
                let credentials = try await pairing.finish(pin: pin, name: macName)
                try CredentialStore.save(credentials, for: device.id)
                guard generation == self.generation else { return }
                Prefs.selectedDevice = device.id
                phase = .connecting
                connect()
            } catch CompanionError.wrongPIN {
                // Each code is good for one try, so ask the TV for a new one.
                guard generation == self.generation else { return }
                guard visible else { return cancelPairing() }  // nobody is there to type it
                do {
                    let again = try await PairingAttempt.begin(endpoint: device.endpoint)
                    guard generation == self.generation else { return again.cancel() }
                    self.pairing = again
                    if visible { phase = .enteringPIN(error: "That code wasn't right. Enter the new one.") } else { cancelPairing() }
                } catch {
                    if generation == self.generation { fail(error) }
                }
            } catch {
                if generation == self.generation { fail(error) }
            }
        }
    }

    func cancelPairing() {
        disconnect()
        phase = selected.map { CredentialStore.isPaired($0.id) } == true ? .connecting : .unpaired
        if visible { connect() }
    }

    // MARK: Controls

    func press(_ button: RemoteButton) {
        guard let connection else { return }
        if button == .siri {
            noteUse(of: button)
            return siri.press(connection)
        }
        guard held.insert(button).inserted else { return }
        noteUse(of: button)
        connection.button(button, down: true)
    }

    func release(_ button: RemoteButton) {
        if button == .siri { return siri.release() }
        guard held.remove(button) != nil else { return }
        connection?.button(button, down: false)
    }

    func releaseAll() {
        held.forEach(release)
        siri.release()
    }

    func tap(_ button: RemoteButton) {
        // Without a way to hold it, one activation starts talking and the next ends it.
        if button == .siri { return siri.isActive ? release(.siri) : press(.siri) }
        noteUse(of: button)
        perform { try await $0.tap(button) }
    }

    private func noteUse(of button: RemoteButton) {
        isStandIn = false  // someone is using this TV, so don't switch away from it
        if button == .volumeUp { isMuted = false }
    }

    func touch(_ phase: TouchPhase, _ point: CGPoint) {
        isStandIn = false
        connection?.touch(phase, x: point.x, y: point.y)
    }

    func skip(_ seconds: Double) { perform { try await $0.skip(seconds: seconds) } }

    func launch(_ app: TVApp) { perform { try await $0.launch(app) } }

    func togglePower() {
        // If it isn't known, waking is the harmless guess.
        let on = isAwake != true
        perform { [self] in
            try await $0.setPower(on: on)
            isAwake = on
        }
    }

    /// If the TV was muted before this connection, finds out whether it still is.
    private func checkMute() {
        guard canMute, !isMuted, let id = selected?.id, volumeBeforeMute[id] != nil else { return }
        perform { [self] in isMuted = try await $0.volume().map(Self.isSilent) ?? false }
    }

    private static func isSilent(_ level: Double) -> Bool { level < 0.005 }

    /// There's no mute button in the protocol, so this drops the volume to zero and puts it back.
    func toggleMute() {
        guard let id = selected?.id else { return }
        perform { [self] in
            // Goes by the actual volume, which other remotes can change too.
            guard let level = try await $0.volume() else { return }
            if Self.isSilent(level) {
                try await $0.setVolume(volumeBeforeMute[id] ?? 0.3)
                volumeBeforeMute[id] = nil
                isMuted = false
            } else {
                volumeBeforeMute[id] = level
                try await $0.setVolume(0)
                isMuted = true
            }
        }
    }

    /// Runs commands one after another so quick taps can't interleave.
    private func perform(_ action: @escaping (RemoteConnection) async throws -> Void) {
        guard let connection else { return }
        let previous = taps
        taps = Task {
            await previous?.value
            try? await action(connection)
        }
    }

    /// For the Control Center button, which may fire before anything is connected.
    func playPauseInBackground() async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        lastError = nil
        while true {
            // Never acts on a TV that's only standing in for the one last used.
            if let connection, !isStandIn {
                try await connection.tap(.playPause)
                if !visible { disconnectWhenIdle() }
                return
            }
            if let error = lastError, attempt == nil {
                // Trying again can't help if the TV forgot this Mac or the Keychain can't be read.
                guard let reason = error as? CompanionError, reason != .notPaired else { throw error }
                guard ContinuousClock.now + .seconds(1) < deadline else { throw error }
                try await Task.sleep(for: .seconds(1))
                lastError = nil
            }
            guard ContinuousClock.now < deadline else {
                throw selected == nil || isStandIn ? CompanionError.notFound : CompanionError.timedOut
            }
            if selected != nil, !isStandIn {
                connect()
                if phase == .unpaired { throw CompanionError.notPaired }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
