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
    /// The version of an update that was found in the background and not shown yet.
    var waitingUpdate: String?
    private(set) var networkProblem: BrowsingProblem?
    private(set) var isAwake: Bool? { didSet { if isAwake != oldValue { updateMacNowPlaying() } } }
    private(set) var apps: [TVApp] = []
    private(set) var nowPlaying: NowPlaying?
    private(set) var artwork: NSImage?
    private(set) var keyboardActive = false
    /// The TV's text field is for a password.
    private(set) var keyboardSecure = false
    /// Mirrors the text field focused on the TV.
    var text = "" { didSet { if text != oldValue, !applyingRemoteText { connection?.replaceText(oldValue, with: text) } } }

    /// Whether the Mac's Now Playing controls show what's on the TV. For that it stays connected while the remote is closed.
    var showsInNowPlaying = Prefs.showsInNowPlaying {
        didSet {
            guard showsInNowPlaying != oldValue else { return }
            Prefs.showsInNowPlaying = showsInNowPlaying
            updateMacNowPlaying()
            if visible { return }
            disconnectWhenIdle()  // or not, if it's on now
            connectInBackground()
        }
    }

    let siri = Debug.tourFolder == nil ? Siri() : Siri(source: ToneSource(), needsPermission: false)

    @ObservationIgnored private var applyingRemoteText = false
    @ObservationIgnored private var connection: RemoteConnection?
    @ObservationIgnored private var pairing: PairingAttempt?
    @ObservationIgnored private var browser: TVBrowser?
    /// The selected TV is standing in for the preferred one, which hasn't been found yet.
    /// Until someone uses or chooses it, it stays out of the Mac's Now Playing controls.
    @ObservationIgnored private var isStandIn = false { didSet { if isStandIn != oldValue { updateMacNowPlaying() } } }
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
    /// The wait before the next try to connect while the remote is closed.
    @ObservationIgnored private var background: Task<Void, Never>?
    @ObservationIgnored private(set) lazy var macNowPlaying = MacNowPlaying { [weak self] in self?.perform($0) }
    @ObservationIgnored private var taps: Task<Void, Never>?
    @ObservationIgnored private var retries = 0
    @ObservationIgnored private var held: Set<RemoteButton> = []
    /// What the last Play/Pause should lead to. The TV takes a moment to say so itself.
    @ObservationIgnored private var expected: (isPlaying: Bool, until: ContinuousClock.Instant)?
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
            guard isBack else { return }
            if case .failed = phase, failedToConnect, visible { retry() } else if !visible { connectInBackground() }
        } else if let device = bestDevice() {
            // Give the preferred TV a moment to show up before settling for another one.
            if Prefs.selectedDevice == nil || device.id == Prefs.selectedDevice { return select(device, remember: false) }
            Task {
                try? await Task.sleep(for: .seconds(2))
                guard selected == nil, let device = bestDevice() else { return }
                select(device, remember: false, standIn: device.id != Prefs.selectedDevice)
            }
        }
    }

    /// The preferred TV if it's there, else a paired one, else any.
    private func bestDevice() -> TVDevice? {
        devices.first { $0.id == Prefs.selectedDevice } ?? devices.first { CredentialStore.isPaired($0.id) } ?? devices.first
    }

    func select(_ device: TVDevice, remember: Bool = true, standIn: Bool = false) {
        if remember { Prefs.selectedDevice = device.id }
        guard device.id != selected?.id else { isStandIn = standIn; return }
        disconnect()
        macNowPlaying.forget()
        isStandIn = standIn  // only now, or the TV it's switching away from would show up for a moment
        selected = device
        selectedIsMissing = false
        apps = []
        isAwake = nil
        retries = 0
        lastError = nil
        phase = CredentialStore.isPaired(device.id) ? .connecting : .unpaired
        if visible { connect() } else { connectInBackground() }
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
        background?.cancel()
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
        connectInBackground()
    }

    /// Keeps trying for as long as "Show in Now Playing" needs the connection, less and less often.
    private func connectInBackground(after delay: Double = 0) {
        background?.cancel()
        guard showsInNowPlaying else { return }
        background = Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, showsInNowPlaying, !visible, !isStandIn, let selected, CredentialStore.isPaired(selected.id) else { return }
            // Trying again can't help if the TV forgot this Mac or the Keychain can't be read.
            if case .failed = phase, !failedToConnect { return }
            connect()
        }
    }

    private func disconnectWhenIdle() {
        idle?.cancel()
        if showsInNowPlaying, !isStandIn { return }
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
        expected = nil
        setNowPlaying(nil)
        keyboardActive = false
        keyboardSecure = false
        setRemoteText("")
    }

    private func lost(_ error: Error) {
        generation += 1
        resetSession()
        lastError = error
        guard visible else {
            phase = .connecting
            retries += 1
            return connectInBackground(after: min(pow(2, Double(retries)), 300))
        }
        // Reconnecting after a drop is worth a few tries. Finding the TV unreachable to begin with isn't.
        guard retries < 3, retries > 0 || error as? CompanionError != .unreachable else { return fail(error, connecting: true) }
        retries += 1
        phase = .connecting
        let generation = generation, delay = retries
        attempt = Task {
            try? await Task.sleep(for: .milliseconds(500 * delay))
            guard generation == self.generation else { return }
            attempt = nil
            if visible { connect() } else { connectInBackground() }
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
        updateMacNowPlaying()
    }

    private func updateMacNowPlaying() {
        if showsInNowPlaying, !isStandIn, isAwake != false, let nowPlaying {
            macNowPlaying.show(nowPlaying, artwork: artwork, from: selected?.name)
        } else {
            macNowPlaying.clear()
        }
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
        if visible { connect() } else { connectInBackground() }
    }

    // MARK: Controls

    func press(_ button: RemoteButton) {
        guard let connection else { return }
        if button == .siri {
            noteUse()
            return siri.press(connection)
        }
        guard held.insert(button).inserted else { return }
        noteUse()
        if button == .playPause { expectToggle() }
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
        noteUse()
        if button == .playPause { expectToggle() }
        perform { try await $0.tap(button) }
    }

    /// Someone is using this TV, so don't switch away from it.
    private func noteUse() { isStandIn = false }

    func touch(_ phase: TouchPhase, _ point: CGPoint) {
        isStandIn = false
        connection?.touch(phase, x: point.x, y: point.y)
    }

    func skip(_ seconds: Double) { perform { try await $0.skip(seconds: seconds) } }

    /// From the Mac's Now Playing controls or its media keys. The TV only knows a button that does both.
    func perform(_ command: MacNowPlaying.Command) {
        switch command {
        case .play where isPlaying == true, .pause where isPlaying == false: break
        case .play, .pause, .toggle: tap(.playPause)
        case .skip(let seconds): skip(seconds)
        }
    }

    /// Whether something plays, or will once the TV has reacted to the last Play/Pause.
    private var isPlaying: Bool? {
        if let expected, ContinuousClock.now < expected.until { expected.isPlaying } else { nowPlaying?.isPlaying }
    }

    private func expectToggle() {
        guard connection != nil, let isPlaying else { return }
        expected = (!isPlaying, .now + .seconds(2))
    }

    func launch(_ app: TVApp) { perform { try await $0.launch(app) } }

    func togglePower() {
        // If it isn't known, waking is the harmless guess.
        let on = isAwake != true
        perform { [self] in
            try await $0.setPower(on: on)
            isAwake = on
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
                expectToggle()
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
