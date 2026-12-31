import AppKit
import Foundation

// ── After an update: stale root-owned files and an outdated daemon ───────────
//
// An app update replaces the bundle, but the root-owned copies of route-wrapper.sh and
// vpnc-script in /usr/local/libexec/anyway-connect, and the daemon launchd is already
// running, stay as they were. That is how 1.0.3 kept running an old script. So the first
// launch of a new build checks once and, if something is stale, asks to refresh it
// through the same install path Settings uses.
enum SupportFileRefresh {

    struct Snapshot: Equatable {
        /// Both support files present and root-owned.
        var filesInstalled: Bool
        /// Installed support files match the bundled ones (PrivilegedInstaller.supportFilesMatchBundle).
        var filesMatch: Bool
        /// The daemon is registered and approved.
        var daemonEnabled: Bool
        /// The daemon answers with a protocol version below what this build needs.
        var daemonOutdated: Bool
        var rootHelperPresent: Bool
        var tunnelUp: Bool
    }

    enum Action: Equatable {
        case none
        case refreshDaemon(supportFiles: Bool, reregister: Bool)
        case refreshRootHelper
        case refreshSupportFiles
        case deferUntilDisconnected
    }

    /// Pure: the whole policy, tested by the harness.
    static func decide(_ s: Snapshot, build: String, lastHandledBuild: String?,
                       updatesEnabled: Bool) -> Action {
        // Dev, PR and rc builds behave exactly as before.
        guard updatesEnabled else { return .none }
        // Once per installed version.
        guard lastHandledBuild != build else { return .none }
        // supportFilesMatchBundle() is also false when the files were never installed,
        // which would nag someone who never set up a privileged method. Only files that
        // exist and differ are stale.
        let filesStale = s.filesInstalled && !s.filesMatch
        guard filesStale || s.daemonOutdated else { return .none }
        // Re-registering tears the daemon's job down. Whether launchd takes the tunnel
        // with it cannot be tested here, so wait for the tunnel to be down. Support
        // files alone are refreshed with the tunnel up, as Settings already allows.
        if s.daemonOutdated && s.tunnelUp { return .deferUntilDisconnected }
        // Daemon before root helper: the order VPNRunner.privilegedTransport() uses to
        // pick what actually runs the tunnel.
        if s.daemonEnabled { return .refreshDaemon(supportFiles: filesStale, reregister: s.daemonOutdated) }
        if s.rootHelperPresent { return .refreshRootHelper }
        return .refreshSupportFiles
    }

    /// What fixes a connect refused for stale privileged files, asked for there and then:
    /// the same policy as `decide` without its once-per-build and dev-build guards, since
    /// the user is trying to connect now. nil when there is nothing installed to update
    /// (a privileged method was never set up; Settings is where to choose one).
    static func repair(_ s: Snapshot) -> Action? {
        guard s.filesInstalled || s.daemonEnabled || s.rootHelperPresent else { return nil }
        let filesStale = !s.filesInstalled || !s.filesMatch
        if s.daemonOutdated && s.tunnelUp { return .deferUntilDisconnected }
        if s.daemonEnabled { return .refreshDaemon(supportFiles: filesStale, reregister: s.daemonOutdated) }
        if s.rootHelperPresent { return .refreshRootHelper }
        return .refreshSupportFiles
    }
    /// Reads the system through the calls Settings and the menu already make; no new
    /// probe. Blocks (an XPC call with a short timeout and `sudo -n … version`), so it
    /// runs off the main thread.
    static func snapshot() -> Snapshot {
        let st = PrivilegedInstaller.state()
        // Registration, not isUsable(): an enabled daemon that speaks an old protocol is
        // exactly the case to catch, and isUsable() reports it as unusable.
        let enabled = PrivilegedClient.shared.status == .enabled
        var outdated = false
        if enabled, case .outdated = PrivilegedClient.shared.daemonCompatibility() { outdated = true }
        return Snapshot(filesInstalled: st.supportFilesReady,
                        filesMatch: PrivilegedInstaller.supportFilesMatchBundle(),
                        daemonEnabled: enabled,
                        daemonOutdated: outdated,
                        // Present, not helperUsable: a helper too old to answer is the
                        // one that needs replacing.
                        rootHelperPresent: st.helperPresent,
                        // The same pgrep currentState() uses for the menu's status row.
                        tunnelUp: VPNRunner.shared.isRunning())
    }

    /// Runs an action through the existing installer. Blocks; call off the main thread.
    static func perform(_ a: Action) throws {
        // What Settings' runPrivileged does after its work, on the main thread as there.
        defer {
            DispatchQueue.main.async {
                PrivilegedClient.shared.invalidateVersionCache()
                VPNRunner.shared.invalidateTransportCache()
            }
        }
        switch a {
        case .refreshDaemon(let supportFiles, let reregister):
            try PrivilegedInstaller.refreshDaemonBackend(needsSupportFiles: supportFiles,
                                                         daemonAlreadyCurrent: !reregister)
        case .refreshRootHelper:
            try PrivilegedInstaller.install(.rootHelper)
        case .refreshSupportFiles:
            try PrivilegedInstaller.install(.daemon)
        case .none, .deferUntilDisconnected:
            break
        }
    }

    static func makeAlert(for a: Action) -> NSAlert {
        var stale: [String] = []
        switch a {
        case .refreshDaemon(let supportFiles, let reregister):
            if supportFiles { stale.append(scriptsDescription) }
            if reregister { stale.append("the privileged daemon") }
        case .refreshRootHelper, .refreshSupportFiles:
            stale.append(scriptsDescription)
        case .none, .deferUntilDisconnected:
            break
        }
        let what = stale.joined(separator: " and ")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Update AnywayConnect's privileged files?"
        alert.informativeText = """
            This version of AnywayConnect changed \(what), but this Mac is still using \
            the copies installed by an earlier version. An app update can't replace \
            root-owned files by itself.

            Updating asks for an administrator password once. Your VPN connection is \
            not interrupted.
            """
        alert.addButton(withTitle: "Update…")
        alert.addButton(withTitle: "Not Now")
        return alert
    }

    private static let scriptsDescription =
        "the route and DNS scripts and the DNS forwarder in /usr/local/libexec/anyway-connect"

    /// The glue, owned by AppDelegate. Everything it touches is injected, so the harness
    /// drives it with a stub snapshot, a counter and a throwaway defaults suite.
    ///
    /// Main thread only, apart from the injected `snapshot`, `tunnelUp` and `perform`,
    /// which it calls on its own background queue.
    final class Coordinator {
        static let checkedBuildKey = "SupportFilesCheckedBuild"

        private let build: String
        private let updatesEnabled: Bool
        private let delay: TimeInterval
        private let snapshot: () -> Snapshot
        private let tunnelUp: () -> Bool
        private let perform: (Action) throws -> Void
        private let defaults: UserDefaults
        private let present: (Action, @escaping (Bool) -> Void) -> Void
        private let queue = DispatchQueue(label: "AnywayConnect.SupportFileRefresh",
                                          qos: .utility)
        private var isBusy: () -> Bool = { false }

        /// Waiting for the first poll that sees the tunnel down and nothing in flight.
        /// In memory only: a relaunch before then checks again from scratch.
        private(set) var deferred = false
        /// A snapshot is being taken, or the prompt is up, or an action is running.
        private var inFlight = false

        init(build: String, updatesEnabled: Bool,
             delay: TimeInterval = 3,
             snapshot: @escaping () -> Snapshot = SupportFileRefresh.snapshot,
             tunnelUp: @escaping () -> Bool = { VPNRunner.shared.isRunning() },
             perform: @escaping (Action) throws -> Void = SupportFileRefresh.perform,
             defaults: UserDefaults = .standard,
             present: @escaping (Action, @escaping (Bool) -> Void) -> Void) {
            self.build = build
            self.updatesEnabled = updatesEnabled
            self.delay = delay
            self.snapshot = snapshot
            self.tunnelUp = tunnelUp
            self.perform = perform
            self.defaults = defaults
            self.present = present
        }

        private var lastHandledBuild: String? { defaults.string(forKey: Self.checkedBuildKey) }

        func checkAfterLaunch(isBusy: @escaping () -> Bool) {
            self.isBusy = isBusy
            // decide() answers .none for both without looking at the system, so skip the
            // snapshot: builds that don't update, and builds already checked, cost nothing.
            guard updatesEnabled, lastHandledBuild != build else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.evaluate()
            }
        }

        /// Called from AppDelegate.refresh(), the existing status poll. Does nothing, and
        /// takes no snapshot, unless a check is waiting for the tunnel to go down.
        func poll(disconnected: Bool, busy: Bool) {
            guard deferred, !inFlight, disconnected, !busy else { return }
            deferred = false
            evaluate()
        }

        private func evaluate() {
            guard !inFlight else { return }
            inFlight = true
            queue.async { [weak self] in
                guard let self else { return }
                let s = self.snapshot()
                DispatchQueue.main.async { self.handle(s) }
            }
        }

        private func handle(_ s: Snapshot) {
            let a = SupportFileRefresh.decide(s, build: build, lastHandledBuild: lastHandledBuild,
                                              updatesEnabled: updatesEnabled)
            switch a {
            case .none:
                inFlight = false
                record()
            case .deferUntilDisconnected:
                inFlight = false
                deferred = true
            default:
                // Something is connecting or disconnecting: wait for it to finish, then
                // look again, since the system may have changed meanwhile.
                if isBusy() {
                    inFlight = false
                    deferred = true
                    return
                }
                present(a) { [weak self] yes in self?.answered(a, yes) }
            }
        }

        private func answered(_ a: Action, _ yes: Bool) {
            guard yes else {
                inFlight = false
                record()
                return
            }
            guard case .refreshDaemon(_, true) = a else {
                record()
                run(a)
                return
            }
            // Re-registering takes the daemon down. The prompt may have been up for a
            // while, so check again right before doing it.
            if isBusy() {
                inFlight = false
                deferred = true
                return
            }
            queue.async { [weak self] in
                guard let self else { return }
                let up = self.tunnelUp()
                DispatchQueue.main.async {
                    if up {
                        self.inFlight = false
                        self.deferred = true
                        return
                    }
                    self.record()
                    self.run(a)
                }
            }
        }

        private func run(_ a: Action) {
            queue.async { [weak self] in
                guard let self else { return }
                var failure: Error?
                do {
                    try self.perform(a)
                } catch PrivilegedInstaller.Failure.cancelled {
                    // A normal choice, not an error. Settings' Update button is the way back.
                } catch {
                    failure = error
                }
                DispatchQueue.main.async {
                    self.inFlight = false
                    if let failure { Self.showFailure(a, failure) }
                }
            }
        }

        private func record() {
            defaults.set(build, forKey: Self.checkedBuildKey)
        }

        /// The same title and text Settings shows when its install fails.
        private static func showFailure(_ a: Action, _ error: Error) {
            let title = a == .refreshRootHelper ? "Couldn't install the root helper"
                                                : "Couldn't install the privileged daemon"
            NSLog("AnywayConnect: \(title): \(error.localizedDescription)")
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = error.localizedDescription
            NSApp.activate()
            alert.runModal()
        }
    }
}
