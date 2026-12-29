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
        HStack(spacing: 8) {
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

            Spacer(minLength: 0)
            if model.phase == .connected {
                Menu {
                    ForEach(model.apps) { app in Button(app.name) { model.launch(app) } }
                } label: { Image(systemName: "square.grid.2x2.fill") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .disabled(model.apps.isEmpty)
                    .help("Open an app")
                    .accessibilityLabel("Apps")
                Button(action: model.togglePower) {
                    Image(systemName: "power").foregroundStyle(model.isAwake == true ? .green : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(model.isAwake == true ? "Sleep" : "Wake")
                .accessibilityLabel(model.isAwake == true ? "Put Apple TV to sleep" : "Wake Apple TV")
            }
            Button(action: openMenu) { Image(systemName: "ellipsis") }
                .buttonStyle(.plain)
                .help("Options")
                .accessibilityLabel("Options")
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

// MARK: - Remote

private struct ControlsView: View {
    @Bindable var model: RemoteModel
    @State private var finger: CGPoint?
    @FocusState private var typing: Bool
    @State private var autoFocused = false

    var body: some View {
        VStack(spacing: 14) {
            touchpad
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
                    hold(.playPause, "playpause.fill", "Play or pause")
                    Button(action: model.toggleMute) {
                        Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.fill")
                    }
                    .buttonStyle(RoundButton())
                    .disabled(!model.canMute)
                    .opacity(model.canMute ? 1 : 0.4)
                    .help(model.canMute ? "Mute" : "This TV's volume can only be stepped up and down")
                    .accessibilityLabel(model.isMuted ? "Unmute" : "Mute")
                }
                VStack(spacing: 12) {
                    hold(.home, "tv", "TV")
                    VStack(spacing: 0) {
                        hold(.volumeUp, "plus", "Volume up", shape: UnevenRoundedRectangle(topLeadingRadius: 30, topTrailingRadius: 30), height: 66)
                        hold(.volumeDown, "minus", "Volume down", shape: UnevenRoundedRectangle(bottomLeadingRadius: 30, bottomTrailingRadius: 30), height: 66)
                    }
                }
            }
            HStack(spacing: 34) {
                skip(-10, "gobackward.10", "Back 10 seconds")
                skip(10, "goforward.10", "Forward 10 seconds")
            }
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
        Button { model.skip(seconds) } label: { Image(systemName: symbol).font(.system(size: 17)) }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.75))
            .help(label)
            .accessibilityLabel(label)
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
