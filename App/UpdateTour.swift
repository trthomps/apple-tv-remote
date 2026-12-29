import AppKit

/// Clicks through a whole update and saves pictures of its windows.
/// Runs only when scripts/try-update.sh asks for it, in a build whose feed is on this Mac.
@MainActor
struct UpdateTour {
    let model: RemoteModel
    let updater: Updater
    let remote: NSWindow
    let open: () -> Void
    let menu: () -> NSMenu
    let folder: URL

    /// The app starts as if the Play/Pause control had started it, so nothing may open by itself.
    /// Without permission to check, this ends with Sparkle quitting the app to replace it.
    func run() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        if updater.checksAutomatically {
            await wait("the quiet notice after a quiet start") { model.waitingUpdate == "99" }
            await pause(1)
            guard sparkleWindows.isEmpty, !remote.isVisible, !NSApp.isActive else { return fail("a quiet start with an update") }
            print("UPDATE: a quiet start showed no window")
            exit(0)
        }
        await pause(2)
        guard sparkleWindows.isEmpty, !remote.isVisible, !NSApp.isActive else { return fail("a quiet start without permission") }
        guard menu().item(withTitle: "Check for Updates…")?.action != nil else { return fail("the menu item to work before the remote is opened") }
        open()
        await click("Check Automatically", picture: "1-permission")
        await click("Remind Me Later", picture: "2-first-notice")
        // Sparkle doesn't hold back an update shortly after another window of its own.
        await pause(4)
        updater.checkInBackground()
        await wait("the quiet notice") { model.waitingUpdate == "99" }
        await pause(0.3)
        guard sparkleWindows.isEmpty else { return fail("no window to open by itself") }
        snapshot(remote, "3-remote")
        let menu = menu()
        print("UPDATE: menu: \(menu.items.map(\.title).joined(separator: " | "))")
        let item = menu.indexOfItem(withTitle: "Update to 99…")
        guard item >= 0 else { return fail("the menu item") }
        menu.performActionForItem(at: item)
        await wait("the update window") { button("Install Update") != nil }
        guard !remote.isVisible else { return fail("the remote to get out of the way") }
        guard let automatic = button("Automatically download and install updates in the future") else { return fail("the checkbox") }
        automatic.performClick(nil)
        guard model.waitingUpdate == nil else { return fail("the notice to go away") }
        await click("Install Update", picture: "4-update")
        await click("Install and Relaunch", picture: "5-ready")
        await pause(20)
        fail("the app to be replaced")
    }

    private var sparkleWindows: [NSWindow] { NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) } }

    private func buttons(in view: NSView?) -> [NSButton] {
        guard let view else { return [] }
        return (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { buttons(in: $0) }
    }

    private func button(_ title: String) -> NSButton? {
        sparkleWindows.flatMap { buttons(in: $0.contentView) }.first { $0.title == title && $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor }
    }

    private func click(_ title: String, picture: String) async {
        await wait("“\(title)”") { button(title) != nil }
        guard let button = button(title), let window = button.window else { return fail(title) }
        await pause(0.5)
        snapshot(window, picture)
        print("UPDATE: \(title)")
        button.performClick(nil)
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func wait(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<150 {
            if condition() { return }
            await pause(0.1)
        }
        fail(what)
    }

    private func fail(_ what: String) {
        for window in sparkleWindows { print("UPDATE: open: \(window.title) \(buttons(in: window.contentView).map(\.title))"); snapshot(window, "failed") }
        print("UPDATE FAILED waiting for \(what)")
        exit(1)
    }

    private func snapshot(_ window: NSWindow, _ name: String) {
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        // The window's background isn't part of the view.
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            window.backgroundColor.setFill()
            view.bounds.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
    }
}
