import AppKit
import Sparkle

/// Finds new releases on GitHub and installs them with Sparkle, which shows the usual update windows.
/// The feed is a file attached to the latest release; scripts/release.sh makes it.
@MainActor
final class Updater: NSObject, @preconcurrency SPUStandardUserDriverDelegate {
    private var controller: SPUStandardUpdaterController?
    /// Called with the version of an update that was found in the background, and with nil once the user has seen it.
    private let updateWaiting: (String?) -> Void

    /// Nil in development builds, which have no feed.
    init?(updateWaiting: @escaping (String?) -> Void) {
        func setting(_ key: String) -> String { Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "" }
        guard Debug.host == nil, !setting("SUFeedURL").isEmpty, !setting("SUPublicEDKey").isEmpty else { return nil }
        self.updateWaiting = updateWaiting
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: self)
    }

    var canCheck: Bool { controller?.updater.canCheckForUpdates ?? false }

    var checksAutomatically: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }

    /// Also brings back an update that's waiting.
    func check() { controller?.checkForUpdates(nil) }

    /// As the daily check does. For UpdateTour.
    func checkInBackground() { controller?.updater.checkForUpdatesInBackground() }

    // MARK: SPUStandardUserDriverDelegate

    // Without a Dock icon, a window that opens in the background would sit unseen behind other apps.
    // So unless the app was only just opened, the remote and its menu say that there's an update.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !handleShowingUpdate { updateWaiting(update.displayVersionString) }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) { updateWaiting(nil) }

    func standardUserDriverWillFinishUpdateSession() { updateWaiting(nil) }
}
