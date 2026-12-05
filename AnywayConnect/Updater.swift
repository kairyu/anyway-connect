import AppKit
import Foundation
import Sparkle

// ── In-app updates ───────────────────────────────────────────────────────────
//
// Sparkle 2 checks the appcast published with each final GitHub release and, when a
// newer release exists, asks before downloading or installing anything. Only release
// builds signed with the real update key take part: development, PR and rc builds never
// create an updater, so they make no update requests at all.
//
// This file imports nothing from the rest of the app, so the local end-to-end host
// (test/sparkle-e2e) compiles it alone and exercises the same configuration code.

/// Which builds update. Pure, so the decision table can be tested without Sparkle.
enum UpdaterPolicy {
    enum Decision: Equatable {
        case enabled
        /// The reason why, for logs and the e2e host.
        case disabled(String)
    }

    /// Plain dotted integers (`1.0.5`), not all zeros.
    ///
    /// `0.0.0` is what a source build without tags produces, so it is a development
    /// build too. Anything with a suffix (`-dev`, `-rc.40`, `-pr12.34`, `-dirty`) is not
    /// a release.
    static func isReleaseVersion(_ v: String) -> Bool {
        let parts = v.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return false }
        for p in parts {
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        }
        return parts.contains { $0.contains { $0 != "0" } }
    }

    /// A base64 Ed25519 public key: exactly 32 bytes once decoded. The placeholder in
    /// config/sparkle-public-ed-key.txt is not base64, so it fails here.
    static func isRealPublicKey(_ k: String?) -> Bool {
        guard let k, let d = Data(base64Encoded: k) else { return false }
        return d.count == 32
    }

    static func decide(_ info: [String: Any]) -> Decision {
        let version = info["CFBundleVersion"] as? String ?? ""
        guard isReleaseVersion(version) else {
            return .disabled("This build (\(version.isEmpty ? "no version" : version)) is not "
                + "a final release, so it does not check for updates.")
        }
        guard isRealPublicKey(info["SUPublicEDKey"] as? String) else {
            return .disabled("This build has no update signing key, so it cannot verify updates.")
        }
        guard let feed = (info["SUFeedURL"] as? String).flatMap(URL.init(string:)),
              feed.scheme != nil, feed.host != nil else {
            return .disabled("This build has no update feed.")
        }
        return .enabled
    }
}

/// What the menu and Settings need from the updater. `AppUpdater` is the real one;
/// harnesses pass a stand-in, so no SPUUpdater is ever started outside the e2e host.
protocol UpdaterControlling: AnyObject {
    /// `.disabled(reason)` also when Sparkle failed to start.
    var decision: UpdaterPolicy.Decision { get }
    var canCheckForUpdates: Bool { get }
    /// Set while Sparkle is showing a scheduled update the user has not dealt with.
    var pendingUpdateVersion: String? { get }
    /// Sparkle's own setting, stored in its defaults; not part of the app config.
    var automaticallyChecksForUpdates: Bool { get set }
    func checkForUpdates()
}

extension Notification.Name {
    /// Posted on the main thread when `canCheckForUpdates` may have changed, so
    /// Settings can enable or disable Check Now.
    static let updaterStateDidChange = Notification.Name("AnywayConnectUpdaterStateDidChange")
}

enum UpdateMenuState: Equatable {
    case hidden
    case check(enabled: Bool)
    case pending(version: String)
}

/// The menu row, decided without touching Sparkle.
enum UpdateMenu {
    /// Build type first: a build that does not update (decision `.disabled`) has no row,
    /// whatever the updater says. Then no updater, or one that failed to start, has none
    /// either. Absent rather than greyed out, like the other rows this menu hides when
    /// they cannot do anything.
    static func state(_ buildDecision: UpdaterPolicy.Decision,
                      _ updater: UpdaterControlling?) -> UpdateMenuState {
        guard buildDecision == .enabled, let u = updater, u.decision == .enabled else { return .hidden }
        if let v = u.pendingUpdateVersion { return .pending(version: v) }
        return .check(enabled: u.canCheckForUpdates)
    }

    static func makeItem(_ state: UpdateMenuState, target: AnyObject, action: Selector) -> NSMenuItem? {
        let title: String
        let enabled: Bool
        switch state {
        case .hidden:
            return nil
        case .check(let e):
            title = "Check for Updates…"; enabled = e
        case .pending(let v):
            // Clicking brings Sparkle's alert for this update back to the front.
            title = "Update Available: \(v)…"; enabled = true
        }
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = target
        item.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath",
                             accessibilityDescription: nil)
        item.isEnabled = enabled
        return item
    }
}

/// The real updater, over Sparkle's standard controller and UI.
///
/// Not `final`, and neither are its delegate methods, so the e2e host can subclass it to
/// record what Sparkle reports.
class AppUpdater: NSObject, UpdaterControlling, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private(set) var decision: UpdaterPolicy.Decision
    private(set) var pendingUpdateVersion: String?
    private var controller: SPUStandardUpdaterController?
    private let currentVersion: String
    private let isBusy: () -> Bool
    private var relaunchWait: Timer?
    private var canCheckObservation: NSKeyValueObservation?

    /// `isBusy` is AppDelegate's connect/disconnect flag; a relaunch waits for it.
    init(info: [String: Any] = Bundle.main.infoDictionary ?? [:], isBusy: @escaping () -> Bool) {
        decision = UpdaterPolicy.decide(info)
        currentVersion = info["CFBundleVersion"] as? String ?? ""
        self.isBusy = isBusy
        super.init()
        // No controller at all when this build does not update, so Sparkle makes no
        // request and schedules nothing.
        guard decision == .enabled else { return }
        let c = SPUStandardUpdaterController(startingUpdater: false,
                                             updaterDelegate: self,
                                             userDriverDelegate: self)
        // Started here rather than by the controller: its own start path shows a
        // "contact the developer" alert on failure, which is no help to a user.
        do {
            try c.updater.start()
            controller = c
            // Sparkle documents this property as KVO compliant.
            canCheckObservation = c.updater.observe(\.canCheckForUpdates) { _, _ in
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .updaterStateDidChange, object: nil)
                }
            }
        } catch {
            NSLog("AnywayConnect: updater failed to start: \(error.localizedDescription)")
            decision = .disabled("Updates couldn't start: \(error.localizedDescription)")
        }
    }

    var canCheckForUpdates: Bool { controller?.updater.canCheckForUpdates ?? false }

    var automaticallyChecksForUpdates: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    // MARK: - SPUUpdaterDelegate

    /// Never offer a pre-release, and never anything not newer than this build.
    ///
    /// The release pipeline already refuses to put an rc into the appcast; this is the
    /// second line in case one gets there anyway. `allowedChannels` would not catch it,
    /// because it filters on a `<sparkle:channel>` tag and the mistake this guards
    /// against is an rc published without one.
    func bestValidUpdate(in appcast: SUAppcast, for updater: SPUUpdater) -> SUAppcastItem? {
        let items = appcast.items
        // Nothing to filter: let Sparkle choose, which never offers anything older.
        if items.allSatisfy({ UpdaterPolicy.isReleaseVersion($0.versionString) }) { return nil }
        let cmp = SUStandardVersionComparator.default
        let releases = items.filter { UpdaterPolicy.isReleaseVersion($0.versionString) }
        guard let best = releases.max(by: {
            cmp.compareVersion($0.versionString, toVersion: $1.versionString) == .orderedAscending
        }) else { return SUAppcastItem.empty() }
        // Sparkle's header for this method: do not pick an item worse than the running
        // version. Equal counts as "no update" too.
        guard cmp.compareVersion(best.versionString, toVersion: currentVersion) == .orderedDescending
        else { return SUAppcastItem.empty() }
        return best
    }

    /// Don't quit in the middle of a connect or disconnect.
    ///
    /// Quitting never stops the tunnel, but a half-finished connect or teardown would be
    /// abandoned. `busy` has its own watchdog, so this cannot wait forever.
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard isBusy() else { return false }
        NSLog("AnywayConnect: postponing the update's relaunch until the current "
            + "connect or disconnect finishes")
        relaunchWait?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] t in
            guard let self, self.isBusy() else {
                t.invalidate()
                self?.relaunchWait = nil
                installHandler()
                return
            }
        }
        // Common modes, so an open menu does not hold the relaunch back.
        RunLoop.main.add(t, forMode: .common)
        relaunchWait = t
        return true
    }

    // MARK: - SPUStandardUserDriverDelegate

    /// Required for an app without a Dock icon: otherwise Sparkle logs a warning and its
    /// scheduled alerts can open behind other windows.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Sparkle still shows its own alert; the menu row is the extra reminder.
    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                              andInImmediateFocus immediateFocus: Bool) -> Bool {
        true
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool,
                                                   forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        pendingUpdateVersion = update.displayVersionString
    }

    func standardUserDriverWillFinishUpdateSession() {
        pendingUpdateVersion = nil
    }
}
