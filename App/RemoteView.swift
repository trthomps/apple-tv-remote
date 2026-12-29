import CompanionKit
import SwiftUI

struct RemoteView: View {
    @Bindable var model: RemoteModel
    var openMenu: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            header
            switch model.phase {
            case .connected: ControlsView(model: model)
            case .connecting: status("Connecting…", spinning: true)
            case .searching: SearchingView(problem: model.networkProblem)
            case .unpaired: PairPrompt(model: model)
            case .startingPairing: status("Asking the Apple TV for a code…", spinning: true)
            case .checkingPIN: status("Pairing…", spinning: true)
            case .enteringPIN(let error): PINEntry(model: model, error: error)
            case .failed(let message): FailedView(model: model, message: message)
            }
        }
        .padding(16)
        .frame(width: 264, height: 540, alignment: .top)
        .background(LinearGradient(colors: [Color(white: 0.17), Color(white: 0.10)], startPoint: .top, endPoint: .bottom))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private var header: some View {
        HStack(spacing: 0) {
            Menu {
                ForEach(model.devices) { device in
                    Toggle(device.name, isOn: Binding(get: { device.id == model.selected?.id }, set: { _ in model.select(device) }))
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "appletv.fill")
                    Text(model.selected?.name ?? "No Apple TV").lineLimit(1)
                }
                .font(.system(size: 13, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(model.devices.isEmpty)

            Spacer(minLength: 8)
            // As far apart as they can be while names like "Bedroom Apple TV" fit.
            HStack(spacing: 12) {
                if model.phase == .connected {
                    Menu {
                        ForEach(model.apps) { app in Button(app.name) { model.launch(app) } }
                    } label: { Image(systemName: "square.grid.2x2.fill").fingerSizedLabel(width: 6) }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .fingerSizedButton(width: 6)
                        .disabled(model.apps.isEmpty)
                        .help("Open an app")
                        .accessibilityLabel("Apps")
                    Button(action: model.togglePower) {
                        Image(systemName: "power").foregroundStyle(model.isAwake == true ? .green : Color.secondary).fingerSizedLabel(width: 6)
                    }
                    .buttonStyle(.plain)
                    .fingerSizedButton(width: 6)
                    .help(model.isAwake == true ? "Sleep" : "Wake")
                    .accessibilityLabel(model.isAwake == true ? "Put Apple TV to sleep" : "Wake Apple TV")
                }
                Button(action: openMenu) {
                    Image(systemName: "ellipsis")
                        .overlay(alignment: .topTrailing) {
                            if model.waitingUpdate != nil { Circle().fill(.orange).frame(width: 6, height: 6).offset(x: 4, y: -5) }
                        }
                        .fingerSizedLabel(width: 6)
                }
                    .buttonStyle(.plain)
                    .fingerSizedButton(width: 6)
                    .help(model.waitingUpdate.map { "Options (update to \($0) available)" } ?? "Options")
                    .accessibilityLabel(model.waitingUpdate == nil ? "Options" : "Options, update available")
            }
        }
        .frame(height: 22)
    }

    private func status(_ text: String, spinning: Bool) -> some View {
        VStack(spacing: 12) {
            if spinning { ProgressView().controlSize(.small) }
            Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxHeight: .infinity)
    }
}

private extension View {
    /// Makes a button with a small symbol easy to hit with a finger. For its label; the button itself
    /// needs `fingerSizedButton`, or it would take up more room. `width` is how much to add on each side.
    func fingerSizedLabel(width: CGFloat = 11) -> some View {
        frame(minWidth: 14, minHeight: 14).padding(.vertical, 11).padding(.horizontal, width).contentShape(.rect)
    }

    func fingerSizedButton(width: CGFloat = 11) -> some View { padding(.vertical, -11).padding(.horizontal, -width) }
}

// MARK: - Remote

private struct ControlsView: View {
    @Bindable var model: RemoteModel
    @State private var finger: CGPoint?
    @FocusState private var typing: Bool
    @State private var autoFocused = false

    var body: some View {
        VStack(spacing: 14) {
            touchpad
            // Typing needs the room more.
            if let info = model.nowPlaying, !model.keyboardActive, model.isAwake != false {
                NowPlayingCard(info: info, artwork: model.artwork)
            }
            if model.keyboardActive {
                Group {
                    if model.keyboardSecure {
                        SecureField("Password for the TV", text: $model.text)
                    } else {
                        TextField("Type on the TV", text: $model.text)
                    }
                }
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12).frame(height: 32)
                    .background(.white.opacity(0.12), in: .capsule)
                    .focused($typing)
                    .onSubmit { typing = false }
                    .onAppear { autoFocused = true; typing = true }
                    .onChange(of: typing) { _, focused in
                        // Focusing selects everything, so typing would wipe text that's already on the TV.
                        guard focused, autoFocused else { return }
                        autoFocused = false
                        DispatchQueue.main.async { (NSApp.keyWindow?.firstResponder as? NSTextView)?.moveToEndOfDocument(nil) }
                    }
            }
            HStack(spacing: 18) {
                VStack(spacing: 12) {
                    hold(.menu, "chevron.backward", "Back")
                    // One button that changes its looks. Swapping buttons would lose the release of one that's down.
                    hold(.playPause, playPause.symbol, playPause.label)
                    hold(.mute, "speaker.slash.fill", "Mute")
                }
                VStack(spacing: 12) {
                    hold(.home, "tv", "TV")
                    VStack(spacing: 0) {
                        hold(.volumeUp, "plus", "Volume up", shape: UnevenRoundedRectangle(topLeadingRadius: 30, topTrailingRadius: 30), height: 66)
                        hold(.volumeDown, "minus", "Volume down", shape: UnevenRoundedRectangle(bottomLeadingRadius: 30, bottomTrailingRadius: 30), height: 66)
                    }
                }
            }
            HStack(spacing: 26) {
                skip(-10, "gobackward.10", "Back 10 seconds")
                SiriButton(model: model)
                skip(10, "goforward.10", "Forward 10 seconds")
            }
        }
    }

    private var playPause: (symbol: String, label: String) {
        switch model.nowPlaying?.isPlaying {
        case true?: ("pause.fill", "Pause")
        case false?: ("play.fill", "Play")
        case nil: ("playpause.fill", "Play or pause")
        }
    }

    private var touchpad: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24).fill(.white.opacity(finger == nil ? 0.07 : 0.10))
            RoundedRectangle(cornerRadius: 24).strokeBorder(.white.opacity(0.10))
            Group {
                Image(systemName: "chevron.up").frame(maxHeight: .infinity, alignment: .top)
                Image(systemName: "chevron.down").frame(maxHeight: .infinity, alignment: .bottom)
                Image(systemName: "chevron.left").frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.system(size: 12, weight: .bold)).foregroundStyle(.white.opacity(0.3)).padding(12)
            if let finger {
                GeometryReader { geometry in
                    Circle().fill(.white.opacity(0.25)).frame(width: 44, height: 44)
                        .position(x: finger.x * geometry.size.width, y: finger.y * geometry.size.height)
                }
            }
            TouchSurface(model: model, finger: $finger)
            SiriOverlay(siri: model.siri)
        }
        .clipShape(.rect(cornerRadius: 24))
        .frame(maxHeight: .infinity)
    }

    private func hold(_ button: RemoteButton, _ symbol: String, _ label: String,
                      shape: some Shape = Circle(), height: CGFloat = 60) -> some View {
        Button {} label: { Image(systemName: symbol) }
            .buttonStyle(RoundButton(shape: shape, height: height) { $0 ? model.press(button) : model.release(button) })
            .help(label)
            .accessibilityLabel(label)
            .accessibilityAction { model.tap(button) }
    }

    private func skip(_ seconds: Double, _ symbol: String, _ label: String) -> some View {
        Button { model.skip(seconds) } label: { Image(systemName: symbol).font(.system(size: 17)).fingerSizedLabel() }
            .buttonStyle(.plain)
            .fingerSizedButton()
            .foregroundStyle(.white.opacity(0.75))
            .help(label)
            .accessibilityLabel(label)
    }
}

/// Not a `Button`, which would let go as soon as the pointer slips off it in the middle of a sentence.
private struct SiriButton: View {
    let model: RemoteModel

    var body: some View {
        Image(systemName: "mic.fill")
            .font(.system(size: 14, weight: .medium))
            .frame(width: 40, height: 40)
            .background(.white.opacity(model.siri.isActive ? 0.30 : 0.13), in: .circle)
            .overlay(HoldSurface { $0 ? model.press(.siri) : model.release(.siri) })
            .help("Hold to talk to Siri")
            .accessibilityElement()
            .accessibilityLabel("Hold to talk to Siri")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.tap(.siri) }
    }
}

/// Over the touchpad while talking to Siri, or when that didn't work out.
private struct SiriOverlay: View {
    let siri: Siri

    var body: some View {
        ZStack {
            if siri.isActive {
                VStack(spacing: 10) {
                    Image(systemName: "waveform", variableValue: siri.isListening ? min(0.25 + siri.level * 6, 1) : 0)
                        .font(.system(size: 34, weight: .medium))
                        .animation(.easeOut(duration: 0.12), value: siri.level)
                    Text(siri.isListening ? "Listening…" : "Getting ready…").font(.system(size: 12, weight: .semibold))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.55))
                .accessibilityElement(children: .combine)
                .allowsHitTesting(false)
            } else if let notice = siri.notice {
                VStack(spacing: 8) {
                    Text(notice.text).font(.callout).multilineTextAlignment(.center)
                    if notice == .microphoneDenied {
                        Button("Open System Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone")!)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.55))
                .allowsHitTesting(notice == .microphoneDenied)
            }
        }
    }
}

/// What's playing, how far along it is, and where it's from.
private struct NowPlayingCard: View {
    let info: NowPlaying
    let artwork: NSImage?

    private var title: String { info.title ?? info.appName ?? (info.isPlaying ? "Playing" : "Paused") }

    private var details: String? {
        var parts = [info.subtitle].compactMap { $0 }
        switch (info.season, info.episode) {
        case (let season?, let episode?): parts.append("S\(season), E\(episode)")
        case (nil, let episode?): parts.append("Episode \(episode)")
        default: break
        }
        if parts.isEmpty, title != info.appName, let app = info.appName { parts = [app] }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 10) {
            picture
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .semibold))
                if let details { Text(details).font(.system(size: 11)).foregroundStyle(.secondary) }
                if info.duration != nil, info.elapsed != nil {
                    // Nothing to redraw while it's paused.
                    TimelineView(.animation(minimumInterval: 1, paused: !info.isPlaying)) { context in progress(at: context.date) }
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .help([title, details, info.appName].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Now playing")
        .accessibilityValue([title, details].compactMap { $0 }.joined(separator: ", "))
    }

    private var picture: some View {
        ZStack {
            Rectangle().fill(.white.opacity(0.10))
            if let artwork {
                Image(nsImage: artwork).resizable().scaledToFill()
            } else {
                Image(systemName: "play.tv").font(.system(size: 18)).foregroundStyle(.white.opacity(0.4))
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(.rect(cornerRadius: 8))
    }

    @ViewBuilder
    private func progress(at date: Date) -> some View {
        if let position = info.position(at: date), let duration = info.duration {
            HStack(spacing: 6) {
                Text(Self.time(Int(position)))
                Capsule().fill(.white.opacity(0.2)).frame(height: 3).overlay(alignment: .leading) {
                    GeometryReader { Capsule().frame(width: $0.size.width * position / duration) }
                }
                Text("−" + Self.time(max(Int(duration) - Int(position), 0)))
            }
            .font(.system(size: 10).monospacedDigit())
            .foregroundStyle(.white.opacity(0.6))
        }
    }

    private static func time(_ total: Int) -> String {
        let hours = total / 3600
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, total / 60 % 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Reports press and release separately, so holding a button on screen holds it on the TV.
private struct RoundButton<S: Shape>: ButtonStyle {
    var shape: S
    var height: CGFloat = 60
    var onPress: ((Bool) -> Void)?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 20, weight: .medium))
            .frame(width: 60, height: height)
            .background(.white.opacity(configuration.isPressed ? 0.30 : 0.13), in: shape)
            .contentShape(shape)
            .onChange(of: configuration.isPressed) { _, pressed in onPress?(pressed) }
    }
}

extension RoundButton where S == Circle {
    init() { self.init(shape: Circle()) }
}

// MARK: - Setup

private struct SearchingView: View {
    let problem: BrowsingProblem?
    var body: some View {
        VStack(spacing: 12) {
            if problem == .accessDenied {
                Image(systemName: "network.slash").font(.system(size: 28)).foregroundStyle(.orange)
                Text("TV Remote isn't allowed to look for Apple TVs").font(.callout).multilineTextAlignment(.center)
                note("Turn it on under System Settings › Privacy & Security › Local Network.")
                Button("Open System Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_LocalNetwork")!)
                }
                .buttonStyle(.borderedProminent)
            } else {
                ProgressView().controlSize(.small)
                Text("Looking for Apple TVs…").font(.callout)
                note("If nothing shows up, check that TV Remote is allowed under System Settings › Privacy & Security › Local Network.")
                if let problem { note(problem.message) }
            }
        }
        .frame(maxHeight: .infinity)
    }
}

private func note(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
}

private struct PairPrompt: View {
    let model: RemoteModel
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "appletvremote.gen4.fill").font(.system(size: 44)).foregroundStyle(.secondary)
            Text("Pair with \(model.selected?.name ?? "Apple TV")").font(.headline)
            Text("The Apple TV will show a four-digit code to type here.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Pair", action: model.startPairing).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        .frame(maxHeight: .infinity)
    }
}

private struct PINEntry: View {
    let model: RemoteModel
    let error: String?
    @State private var pin = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 14) {
            Text("Enter the code on your TV").font(.headline)
            TextField("0000", text: $pin)
                .textFieldStyle(.plain)
                .font(.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit())
                .multilineTextAlignment(.center)
                .frame(width: 150, height: 54)
                .background(.white.opacity(0.12), in: .rect(cornerRadius: 12))
                .focused($focused)
                .accessibilityLabel("Pairing code")
                .onChange(of: pin) { _, value in
                    let digits = String(value.filter { ("0"..."9").contains($0) }.prefix(4))
                    if digits != value { pin = digits }
                    if digits.count == 4 { model.submitPIN(digits) }
                }
            if let error { Text(error).font(.callout).foregroundStyle(.orange).multilineTextAlignment(.center) }
            Button("Cancel", action: model.cancelPairing)
        }
        .frame(maxHeight: .infinity)
        .onAppear { focused = true }
    }
}

private struct FailedView: View {
    let model: RemoteModel
    let message: String
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 28)).foregroundStyle(.orange)
            Text(message).font(.callout).multilineTextAlignment(.center)
            Button("Try Again", action: model.retry).buttonStyle(.borderedProminent)
            Button("Pair Again", action: model.startPairing)
        }
        .frame(maxHeight: .infinity)
    }
}
