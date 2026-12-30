import Foundation

// ── MCP routing ⇄ the saved config ───────────────────────────────────────────
//
// The app side of the MCP routing tools: a profile's LANAccess read as
// MCPRoutingSettings and written back, the server-routes report in the tools'
// shape, the change count and outcome a write waits on (LiveOutcomeLog), and how
// Settings ▸ Profiles picks up a routing change saved elsewhere.
// Foundation-only so the unit harness checks it on literal JSON, never on
// ConfigStore.shared.

extension LANAccess {
    var mcpRouting: MCPRoutingSettings {
        MCPRoutingSettings(mode: splitMode, exclude: manualExceptionRoutes, include: includeRoutes,
                           localNetwork: autoAddLocalSubnet, proxyEnabled: localProxy.enabled,
                           proxyPort: localProxy.port, proxyRules: localProxy.rules,
                           proxyDefault: localProxy.defaultAction)
    }

    /// Writes what an MCP tool may change: the mode, both lists, the proxy switch and
    /// the proxy rules with their Default. "Local network: Always direct", the proxy
    /// port and rulesVersion stay as they are.
    mutating func applyMCPRouting(_ s: MCPRoutingSettings) {
        splitMode = s.mode
        manualExceptionRoutes = s.exclude
        includeRoutes = s.include
        localProxy.enabled = s.proxyEnabled
        localProxy.rules = s.proxyRules
        localProxy.defaultAction = s.proxyDefault
    }
}

extension MCPServerRoutes {
    init(_ r: ServerRoutesReport) {
        self.init(sessionMode: r.session.mode,
                  gateway: r.gateway,
                  dns: r.dns,
                  domains: r.domains,
                  entries: r.entries.map { e in
                      Entry(direction: e.kind == .inc4 || e.kind == .inc6 ? "vpn" : "direct",
                            family: e.kind == .inc4 || e.kind == .exc4 ? "ipv4" : "ipv6",
                            range: e.range, status: e.status.rawValue)
                  })
    }
}

/// AppDelegate's count of saved config changes and the last live-update evaluation's
/// outcome, which is what an MCP write waits on. An evaluation reads the count when
/// it reads the config, so its outcome covers every change up to that count, and a
/// write that produced change N is answered by the first outcome with seq ≥ N. Any
/// config change counts, not only routing: a write may then wait for a later
/// evaluation than it needs, never for an earlier one. Main thread only.
struct LiveOutcomeLog {
    private(set) var changeSeq = 0
    private(set) var latest: (seq: Int, outcome: LiveSplit.Outcome)?

    /// A saved config change.
    mutating func configChanged() { changeSeq += 1 }

    /// An evaluation finished; `seq` is the count it read at its start. One that ends
    /// after a disconnect leaves nothing.
    mutating func evaluated(seq: Int, _ outcome: LiveSplit.Outcome, connected: Bool) {
        latest = connected ? (seq, outcome) : nil
    }

    mutating func disconnected() { latest = nil }

    func status(connected: Bool, busy: Bool) -> MCPLiveStatus {
        let outcome = latest.flatMap { o -> MCPLiveStatus.Outcome? in
            guard let st = MCPLiveStatus.State(rawValue: o.outcome.state.rawValue) else { return nil }
            return .init(seq: o.seq, state: st, message: o.outcome.message,
                         willRetry: o.outcome.willRetry, profileID: o.outcome.profileID)
        }
        return MCPLiveStatus(connected: connected, busy: busy, changeSeq: changeSeq, outcome: outcome)
    }
}

/// Settings ▸ Profiles edits a working copy of the profiles and writes all of it on
/// each change. A routing change saved by something else (an MCP tool) must reach
/// that copy at once, or the pane's next save would write the old lists back.
enum RoutingSync {
    /// The working copy with each profile's routing replaced by the saved one where
    /// they differ. Blank rows only exist in the working copy (Settings never saves
    /// them), so they don't count as a difference; a profile that does differ takes
    /// the saved routing whole. Returns the ids of the profiles that changed.
    static func merge(working: [Profile], saved: [Profile]) -> (profiles: [Profile], changed: [String]) {
        var out = working
        var changed: [String] = []
        for i in out.indices {
            guard let s = saved.first(where: { $0.id == out[i].id }) else { continue }
            if withoutBlanks(out[i].lanAccess) != s.lanAccess {
                out[i].lanAccess = s.lanAccess
                changed.append(out[i].id)
            }
        }
        return (out, changed)
    }

    static func withoutBlanks(_ l: LANAccess) -> LANAccess {
        var c = l
        c.manualExceptionRoutes.removeAll { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        c.includeRoutes.removeAll { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        c.localProxy.rules.removeAll { $0.pattern.trimmingCharacters(in: .whitespaces).isEmpty }
        return c
    }
}
