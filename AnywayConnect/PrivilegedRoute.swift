import Foundation

// ── Which privileged path connects take, said once ──────────────────────────
//
// The Settings pane's "Currently: …" line and the MCP get_status tool both report
// this, so it is worked out in one pure function and the two cannot disagree.
// Foundation only: the MCP end-to-end stub host compiles it without VPNRunner or
// PrivilegedClient, which gather the inputs in the real app.
//
// Only the method in use is reported. get_status used to list the daemon's state
// next to a "root helper installed: false" flag, and both a person and an assistant
// read the unused alternative as a fault. The root helper is named only when connects
// actually use it, and a missing or unready method is described with what to do.

struct PrivilegedRoute: Equatable {
    /// How connects get root right now.
    enum Method: String {
        case daemon
        case rootHelper = "root_helper"
        /// Neither is usable: connects fall back to a plain `sudo`, which prompts.
        case none
    }
    /// The method chosen in Settings ▸ General ▸ Method.
    enum Selected { case daemon, rootHelper }
    /// The daemon's state, refined beyond SMAppService's status where it is enabled.
    enum DaemonState {
        case notInstalled, waitingForApproval, outdated, notResponding, usable
        /// Not offered by this build, e.g. an ad-hoc signature.
        case unavailable
    }

    let method: Method
    var ready: Bool { method != .none }
    /// What is wrong and what to do about it; nil when ready.
    let detail: String?

    /// - Parameters:
    ///   - inUse: what VPNRunner.privilegedTransport() chose: the daemon when it is
    ///     usable, else the root helper when it is usable, else a sudo prompt.
    ///   - selected, daemon, rootHelperInstalled: used only for `detail`, to say
    ///     what the chosen method still needs.
    static func make(inUse: Method, selected: Selected, daemon: DaemonState,
                     rootHelperInstalled: Bool) -> PrivilegedRoute {
        guard inUse == .none else { return PrivilegedRoute(method: inUse, detail: nil) }
        let fallback = "so connects fall back to a sudo prompt"
        let detail: String
        switch selected {
        case .daemon:
            switch daemon {
            case .notInstalled, .usable:
                // .usable cannot pair with inUse == .none except across a cache
                // refresh; installing is still the right advice.
                detail = "The privileged daemon is not installed, \(fallback). "
                    + "Install it in Settings ▸ General."
            case .waitingForApproval:
                detail = "The privileged daemon is waiting for approval, \(fallback). "
                    + "Allow AnywayConnect in System Settings > General > Login Items & Extensions."
            case .outdated:
                detail = "The privileged daemon needs an update, \(fallback). "
                    + "Click Update in Settings ▸ General."
            case .notResponding:
                detail = "The privileged daemon is not responding, \(fallback). "
                    + "Click Reinstall in Settings ▸ General."
            case .unavailable:
                detail = "This build can't use the privileged daemon, \(fallback). "
                    + "Choose the root helper in Settings ▸ General and install it."
            }
        case .rootHelper:
            detail = rootHelperInstalled
                ? "The root helper is installed but not working, \(fallback). "
                    + "Click Repair in Settings ▸ General."
                : "The root helper is not installed, \(fallback). Install it in Settings ▸ General."
        }
        return PrivilegedRoute(method: .none, detail: detail)
    }

    /// The Settings pane's line under the Method rows.
    var currentlyLine: String {
        switch method {
        case .daemon:     return "Currently: connects use the privileged daemon."
        case .rootHelper: return "Currently: connects use the root helper."
        case .none:       return "Currently: connects will prompt for sudo."
        }
    }

    /// get_status's `privileged_helper` object; `detail` only when not ready.
    var statusObject: [String: Any] {
        var o: [String: Any] = ["method": method.rawValue, "ready": ready]
        if let detail { o["detail"] = detail }
        return o
    }
}
