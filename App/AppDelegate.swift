import AppKit
import CompanionKit
import ServiceManagement

@main
enum Main {
    @MainActor
    static func main() {
        if CLI.run(Array(CommandLine.arguments.dropFirst())) { return }
        if Debug.tourFolder != nil { IntentBridge.requestRemote() }  // as when Control Center starts the app
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate
        withExtendedLifetime(delegate) { NSApplication.shared.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = RemoteModel()
    private lazy var panel = RemotePanel(model: model)
    private lazy var updater = Updater { [weak self] in self?.model.waitingUpdate = $0 }
    private var statusItem: NSStatusItem!
    private var suppressLaunchPanel = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Opening from Finder or Spotlight shows the remote; starting at login doesn't.
        // The launch event isn't available any earlier than this.
        let event = NSAppleEventManager.shared().currentAppleEvent
        suppressLaunchPanel = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem

        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = Self.mainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.autosaveName = "TVRemoteStatusItem"
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "appletvremote.gen4.fill", accessibilityDescription: "TV Remote")
            button.toolTip = "TV Remote"
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        panel.openMenu = { [weak self] in self?.popUpMenu() }

        panel.opened = { [weak self] in self?.updater?.start() }
        if Debug.updateFolder != nil { suppressLaunchPanel = true }  // as when the Play/Pause control starts the app

        IntentBridge.playPause = { [weak self] in
            self?.suppressLaunchPanel = true
            try await self?.model.playPauseInBackground()
        }
        IntentBridge.showRemote = { [weak self] in self?.panel.showInCorner() }

        // Wait a moment: a launch caused by the Play/Pause control shouldn't open anything.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            if self.suppressLaunchPanel { self.updater?.startQuietly() } else { self.showPanel() }
            if let folder = Debug.tourFolder {
                Task { await DebugTour(model: self.model, window: self.panel.window, folder: folder).run() }
            }
            if let folder = Debug.updateFolder, let updater = self.updater {
                Task { await UpdateTour(model: self.model, updater: updater, remote: self.panel.window, open: { self.showPanel() }, menu: { self.optionsMenu() }, folder: folder).run() }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showPanel()
        return false
    }

    private var anchor: NSRect? { statusItem.isVisible ? statusItem.button?.window?.frame : nil }

    private func showPanel() { panel.show(under: anchor) }

    @objc private func statusClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseDown || event?.modifierFlags.contains(.control) == true {
            statusItem.menu = optionsMenu()
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            panel.toggle(under: anchor)
        }
    }

    // MARK: Menus

    private func popUpMenu() { optionsMenu().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }

    private func optionsMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, on: Bool = false, enabled: Bool = true, key: String = "") {
            let item = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: key)
            item.target = self
            item.state = on ? .on : .off
            menu.addItem(item)
        }
        add("Keep Open When Clicking Elsewhere", #selector(togglePinned), on: Prefs.pinned)
        add("Show in Now Playing", #selector(toggleNowPlaying), on: model.showsInNowPlaying)
        add("Open at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())
        let paired = model.selected.map { CredentialStore.isPaired($0.id) } ?? false
        add("Forget \(model.selected?.name ?? "Apple TV")…", #selector(forget), enabled: paired)
        menu.addItem(.separator())
        if let updater {
            let title = model.waitingUpdate.map { "Update to \($0)…" } ?? "Check for Updates…"
            add(title, #selector(checkForUpdates), enabled: updater.canCheck)
            add("Check for Updates Automatically", #selector(toggleUpdateChecks), on: updater.checksAutomatically)
            menu.addItem(.separator())
        }
        add("Quit TV Remote", #selector(NSApplication.terminate(_:)), key: "q")
        menu.items.last?.target = NSApp
        return menu
    }

    @objc private func togglePinned() { Prefs.pinned.toggle() }

    @objc private func toggleNowPlaying() { model.showsInNowPlaying.toggle() }

    @objc private func checkForUpdates() {
        if !Prefs.pinned { panel.hide() }  // it floats above the update window
        updater?.check()
    }

    @objc private func toggleUpdateChecks() { updater?.checksAutomatically.toggle() }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            NSApp.activate()
            NSAlert(error: error).runModal()
        }
    }

    @objc private func forget() {
        let alert = NSAlert()
        alert.messageText = "Forget \(model.selected?.name ?? "this Apple TV")?"
        alert.informativeText = "You'll need to enter a new code from the TV to use it again."
        alert.addButton(withTitle: "Forget")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try model.forgetSelected() } catch { NSAlert(error: error).runModal() }
    }

    /// Never visible in an accessory app, but it's what makes ⌘Q and the editing shortcuts work.
    private static func mainMenu() -> NSMenu {
        let main = NSMenu()
        let app = NSMenu(), edit = NSMenu(title: "Edit")
        app.addItem(withTitle: "Quit TV Remote", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        for submenu in [app, edit] {
            let item = NSMenuItem()
            item.submenu = submenu
            main.addItem(item)
        }
        return main
    }
}
