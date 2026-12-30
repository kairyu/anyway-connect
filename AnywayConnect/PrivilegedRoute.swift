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

// ── What Settings ▸ General says beside and under Privileged helper ──────────
//
// Pure, so every state's text is tested (test/test-routing-status.sh) and the pane
// only lays it out. Three parts:
//
//   version  a short secondary word on the status row itself ("v4"), when the
//            installed version is known and nothing needs doing;
//   line     the small line under the row, only when an action is needed: what is
//            required, what is installed and why it doesn't do ("older build",
//            "support files changed", …), or what the button will do;
//   tooltip  the whole detail, in every state.
struct HelperDetail: Equatable {
    var version: String?
    var line: String?
    var tooltip: String
    /// The line is a fault to fix (orange) rather than a next step (grey).
    var isWarning: Bool

    /// The daemon's state, as the pane works it out from SMAppService and the XPC
    /// version probe.
    enum Daemon: Equatable {
        case notInstalled
        /// No bundled plist, or a build without a Developer ID.
        case unavailable
        case waitingForApproval
        case current(version: Int)
        /// It answers with a lower protocol version than this build requires.
        case olderVersion(installed: Int)
        /// Same protocol version, but the running daemon isn't this build's.
        case olderBuild(installed: Int)
        case notResponding
    }

    /// - Parameters:
    ///   - required: the protocol version this build requires.
    ///   - overridden: `required` is a test override, which forces the sudo fallback.
    ///   - filesStale: the installed support files differ from this build's.
    static func daemon(_ state: Daemon, required: Int, overridden: Bool, filesStale: Bool) -> HelperDetail {
        let req = "v\(required)" + (overridden ? " (test override)" : "")
        func protocolLine(_ installed: String) -> String { "Protocol: required \(req) · installed \(installed)" }
        let filesReason = " · support files changed"
        switch state {
        case .notInstalled:
            let l = protocolLine("none")
            return HelperDetail(version: nil, line: l, tooltip: l, isWarning: overridden)
        case .unavailable:
            let l = protocolLine("none (unsigned build)")
            return HelperDetail(version: nil, line: l, tooltip: l, isWarning: overridden)
        case .waitingForApproval:
            // The version is read over XPC, which macOS refuses until it is approved.
            let l = protocolLine("unknown until approved")
            return HelperDetail(version: nil, line: l, tooltip: l, isWarning: overridden)
        case .current(let v):
            let full = protocolLine("v\(v)") + (filesStale ? filesReason : "")
            // Healthy: the version on the row, no line. Files that changed are the
            // reason Update is offered, so they get the line.
            if filesStale || overridden {
                return HelperDetail(version: nil, line: full, tooltip: full, isWarning: true)
            }
            return HelperDetail(version: "v\(v)", line: nil, tooltip: full, isWarning: false)
        case .olderVersion(let v):
            let l = protocolLine("v\(v), older version") + (filesStale ? filesReason : "")
            return HelperDetail(version: nil, line: l, tooltip: l, isWarning: true)
        case .olderBuild(let v):
            let l = protocolLine("v\(v), older build") + (filesStale ? filesReason : "")
            return HelperDetail(version: nil, line: l, tooltip: l, isWarning: true)
        case .notResponding:
            let l = protocolLine("no reply from daemon")
            return HelperDetail(version: nil, line: l, tooltip: l, isWarning: true)
        }
    }

    /// The sudo root helper's state (PrivilegedInstaller.state()).
    enum RootHelper: Equatable {
        /// The build has no bundled support files.
        case unavailable
        case usable(filesStale: Bool)
        case ruleNotWorking
        case noRule
        case notInstalled
    }

    static func rootHelper(_ state: RootHelper) -> HelperDetail {
        switch state {
        case .unavailable:
            let l = "This build has no bundled support files. Rebuild with build-app.sh."
            return HelperDetail(version: nil, line: l, tooltip: l, isWarning: false)
        case .usable(filesStale: false):
            return HelperDetail(version: nil, line: nil, tooltip: "Support files match this build.", isWarning: false)
        case .usable(filesStale: true):
            let l = "Support files changed in this build. Update to apply them."
            return HelperDetail(version: nil, line: l, tooltip: l, isWarning: true)
        case .ruleNotWorking:
            let l = "The rule exists but `sudo -n` was refused. Repair reinstalls it."
            return HelperDetail(version: nil, line: l, tooltip: l, isWarning: true)
        case .noRule:
            let l = "Repair adds a rule allowing only this helper, without a password."
            return HelperDetail(version: nil, line: l, tooltip: l, isWarning: false)
        case .notInstalled:
            let l = "Installing asks for your password once, then never again."
            return HelperDetail(version: nil, line: l, tooltip: l, isWarning: false)
        }
    }
}
