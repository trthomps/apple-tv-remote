import AppKit
import Sparkle

/// Finds new releases on GitHub and installs them with Sparkle, which shows the usual update windows.
/// The feed is a file attached to the latest release; scripts/release.sh makes it.
@MainActor
final class Updater: NSObject, @preconcurrency SPUStandardUserDriverDelegate {
    private var controller: SPUStandardUpdaterController?
    /// Called with the version of an update that was found in the background, and with nil once the user has seen it.
    private let updateWaiting: (String?) -> Void
    private var started = false
    /// Whether macOS started the app, at login or for the Play/Pause control, so that no window may open by itself.
    private var quiet = false

    /// Nil in development builds, which have no feed.
    init?(updateWaiting: @escaping (String?) -> Void) {
        func setting(_ key: String) -> String { Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "" }
        guard Debug.host == nil, !setting("SUFeedURL").isEmpty, !setting("SUPublicEDKey").isEmpty else { return nil }
        self.updateWaiting = updateWaiting
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: self)
    }

    /// For when the user opens the remote. Sparkle may then ask for permission, or show an update right away.
    func start() {
        guard !started else { return }
        started = true
        controller?.startUpdater()
    }

    /// For when the app started without the user opening it. If they haven't allowed checks yet, asking has to wait.
    func startQuietly() {
        guard !started, checksAutomatically else { return }
        quiet = true
        start()
    }

    var canCheck: Bool { !started || controller?.updater.canCheckForUpdates == true }

    var checksAutomatically: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set {
            controller?.updater.automaticallyChecksForUpdates = newValue
            startQuietly()
        }
    }

    /// Also brings back an update that's waiting.
    func check() {
        start()  // checking right after this keeps Sparkle from asking for permission first
        controller?.checkForUpdates(nil)
    }

    /// As the daily check does. For UpdateTour.
    func checkInBackground() { controller?.updater.checkForUpdatesInBackground() }

    // MARK: SPUStandardUserDriverDelegate

    // Without a Dock icon, a window that opens in the background would sit unseen behind other apps.
    // So unless the user only just opened the app, the remote and its menu say that there's an update.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus && !quiet
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !handleShowingUpdate { updateWaiting(update.displayVersionString) }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) { updateWaiting(nil) }

    func standardUserDriverWillFinishUpdateSession() { updateWaiting(nil) }
}
