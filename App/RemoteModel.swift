import CompanionKit
import Foundation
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
    private(set) var networkProblem: String?
    private(set) var isAwake: Bool?
    private(set) var canMute = false
    private(set) var isMuted = false
    private(set) var apps: [TVApp] = []
    private(set) var keyboardActive = false
    /// Mirrors the text field focused on the TV.
    var text = "" { didSet { if text != oldValue, !applyingRemoteText { connection?.replaceText(oldValue, with: text) } } }

    @ObservationIgnored private var applyingRemoteText = false
    @ObservationIgnored private var connection: RemoteConnection?
    @ObservationIgnored private var pairing: PairingAttempt?
    @ObservationIgnored private var browser: TVBrowser?
    @ObservationIgnored private var volumeBeforeMute = 0.3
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

    init() {
        if let host = Debug.host {
            let parts = host.split(separator: ":")
            if parts.count == 2, let port = NWEndpoint.Port(String(parts[1])) {
                found([TVDevice(id: "debug", name: "Living Room", model: nil, endpoint: .hostPort(host: .init(String(parts[0])), port: port))])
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
            // Keep the selection while its TV is briefly missing, and pick up new addresses and names.
            guard let updated = list.first(where: { $0.id == current.id }) else { return }
            selected = updated
            if case .failed = phase, visible { connect() }
        } else if let device = list.first(where: { $0.id == Prefs.selectedDevice })
                    ?? list.first(where: { CredentialStore.load($0.id) != nil }) ?? list.first {
            // Give the preferred TV a moment to show up before settling for another one.
            if Prefs.selectedDevice == nil || device.id == Prefs.selectedDevice { return select(device, remember: false) }
            Task {
                try? await Task.sleep(for: .seconds(2))
                if selected == nil, let fallback = devices.first(where: { $0.id == Prefs.selectedDevice }) ?? devices.first {
                    select(fallback, remember: false)
                }
            }
        }
    }

    func select(_ device: TVDevice, remember: Bool = true) {
        if remember { Prefs.selectedDevice = device.id }
        guard device.id != selected?.id else { return }
        disconnect()
        selected = device
        apps = []
        isAwake = nil
        retries = 0
        phase = CredentialStore.load(device.id) == nil ? .unpaired : .connecting
        if visible { connect() }
    }

    func forgetSelected() {
        guard let selected else { return }
        CredentialStore.delete(selected.id)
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
        if case .enteringPIN = phase { cancelPairing() }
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
        guard let credentials = CredentialStore.load(device.id) else { phase = .unpaired; return }
        phase = .connecting
        let generation = generation
        attempt = Task { [self] in
            do {
                let client = RemoteConnection.ClientInfo(installID: Prefs.installID, name: macName)
                let opened = try await RemoteConnection.open(endpoint: device.endpoint, credentials: credentials, client: client) { [weak self = self] event in
                    // The main queue, unlike a Task per event, keeps events in order.
                    DispatchQueue.main.async { self?.handle(event, generation) }
                }
                guard generation == self.generation else { return opened.close() }
                attempt = nil
                connection = opened
                phase = .connected
                retries = 0
                if !visible { disconnectWhenIdle() }
                if let list = try? await opened.apps(), generation == self.generation { apps = list }
            } catch {
                guard generation == self.generation else { return }
                attempt = nil
                if error as? CompanionError == .notPaired {
                    phase = .failed(CompanionError.notPaired.localizedDescription)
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
        held = []
        keyboardActive = false
        canMute = false
        isMuted = false
        setRemoteText("")
    }

    private func lost(_ error: Error) {
        generation += 1
        resetSession()
        guard visible, retries < 3 else {
            phase = visible ? .failed(error.localizedDescription) : .connecting
            return
        }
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

    func retry() {
        retries = 0
        connect()
    }

    private func handle(_ event: RemoteEvent, _ eventGeneration: Int) {
        guard eventGeneration == generation else { return }
        switch event {
        case .power(let on): isAwake = on
        case .volumeControl(let available): canMute = available
        case .keyboardShown(let current):
            setRemoteText(current)
            keyboardActive = true
        case .keyboardHidden:
            keyboardActive = false
            setRemoteText("")
        case .closed(let error):
            // While still connecting, the attempt itself reports the failure.
            if connection != nil { lost(error) }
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
        phase = .startingPairing
        let generation = generation
        Task {
            do {
                let begun = try await PairingAttempt.begin(endpoint: device.endpoint)
                guard generation == self.generation else { return begun.cancel() }
                pairing = begun
                phase = .enteringPIN(error: nil)
            } catch {
                if generation == self.generation { phase = .failed(error.localizedDescription) }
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
                do {
                    let again = try await PairingAttempt.begin(endpoint: device.endpoint)
                    guard generation == self.generation else { return again.cancel() }
                    self.pairing = again
                    phase = .enteringPIN(error: "That code wasn't right. Enter the new one.")
                } catch {
                    if generation == self.generation { phase = .failed(error.localizedDescription) }
                }
            } catch {
                if generation == self.generation { phase = .failed(error.localizedDescription) }
            }
        }
    }

    func cancelPairing() {
        disconnect()
        phase = selected.map { CredentialStore.load($0.id) == nil } == false ? .connecting : .unpaired
        if visible { connect() }
    }

    // MARK: Controls

    func press(_ button: RemoteButton) {
        guard let connection, held.insert(button).inserted else { return }
        connection.button(button, down: true)
    }

    func release(_ button: RemoteButton) {
        guard held.remove(button) != nil else { return }
        connection?.button(button, down: false)
    }

    func releaseAll() { held.forEach(release) }

    func tap(_ button: RemoteButton) { perform { try await $0.tap(button) } }

    func touch(_ phase: TouchPhase, _ point: CGPoint) { connection?.touch(phase, x: point.x, y: point.y) }

    func skip(_ seconds: Double) { perform { try await $0.skip(seconds: seconds) } }

    func launch(_ app: TVApp) { perform { try await $0.launch(app) } }

    func togglePower() {
        let on = isAwake == false
        perform { try await $0.setPower(on: on) }
    }

    /// There's no mute button in the protocol, so this drops the volume to zero and puts it back.
    func toggleMute() {
        perform { [self] in
            if isMuted {
                try await $0.setVolume(volumeBeforeMute)
                isMuted = false
            } else if let level = try await $0.volume(), level > 0 {
                volumeBeforeMute = level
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
        while connection == nil {
            connect()
            if phase == .unpaired { throw CompanionError.notPaired }
            guard ContinuousClock.now < deadline else { throw CompanionError.timedOut }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await connection?.tap(.playPause)
        if !visible { disconnectWhenIdle() }
    }
}
