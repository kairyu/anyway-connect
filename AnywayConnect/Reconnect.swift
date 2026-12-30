import Foundation

// ── Reconnect ────────────────────────────────────────────────────────────────
//
// Reconnect is Disconnect followed at once by Connect to the same endpoint: the menu's
// "Reconnect" (⇧⌘D, under Disconnect) and the Status window's Overview button. It runs
// the same sequence as switching endpoints (AppDelegate.switchTo), so the teardown,
// the busy state, the watchdogs and the public IP handling are the switch's. The
// endpoint and profile are the session's own: the live record names the profile the
// tunnel was started with, so a profile made active meanwhile doesn't change what
// Reconnect connects to (reconnect-button-design.md).

/// The two calls a switch or a reconnect makes on the tunnel: VPNRunner in the app, a
/// stub in the window-keys harness.
protocol SessionRunner: AnyObject {
    func disconnect(completion: @escaping () -> Void)
    func connect(profile: Profile, endpointKey key: String, force: Bool,
                 completion: @escaping (VPNRunner.ConnectResult) -> Void)
}

extension VPNRunner: SessionRunner {}

enum Reconnect {
    enum Refusal: Equatable {
        /// A connect, disconnect or switch is in flight; refused silently, as a connect
        /// is (the menu item is disabled then anyway).
        case busy
        case notConnected
        /// The session's endpoint is in none of the profiles any more.
        case endpointGone
    }

    enum Plan: Equatable {
        case reconnect(key: String, profileID: String)
        case refused(Refusal)
    }

    /// The menu item's tooltip and the notification when the endpoint is gone.
    static let endpointGoneText = "The endpoint is no longer in any profile"

    /// The profile the session on `key` belongs to: the one its live record names,
    /// as long as it still holds the endpoint. A session without a record (none was
    /// readable) falls back to the active profile, then any profile, holding it.
    static func sessionProfile(key: String, recordProfileID: String?, profiles: [Profile],
                               activeProfileID: String) -> Profile? {
        let holding = { (p: Profile) in p.endpoints.contains { $0.key == key } }
        if let id = recordProfileID {
            return profiles.first { $0.id == id && holding($0) }
        }
        return profiles.first { $0.id == activeProfileID && holding($0) } ?? profiles.first(where: holding)
    }

    /// What Reconnect would do now.
    static func plan(state: VPNState, busy: Bool, recordProfileID: String?, profiles: [Profile],
                     activeProfileID: String) -> Plan {
        guard case let .connected(key, _) = state else { return .refused(.notConnected) }
        if busy { return .refused(.busy) }
        guard let p = sessionProfile(key: key, recordProfileID: recordProfileID, profiles: profiles,
                                     activeProfileID: activeProfileID) else { return .refused(.endpointGone) }
        return .reconnect(key: key, profileID: p.id)
    }

    /// The order a switch and a reconnect share: one full disconnect through `runner`,
    /// then, once it has completed and `settle` seconds have passed, `connect` (the
    /// app's startConnect, whose connect goes through the same runner). `after`
    /// schedules on the main queue in the app; the harness supplies its own.
    static func disconnectThenConnect(runner: SessionRunner, settle: TimeInterval,
                                      after: @escaping (TimeInterval, @escaping () -> Void) -> Void,
                                      connect: @escaping () -> Void) {
        runner.disconnect {
            after(settle) { connect() }
        }
    }
}
