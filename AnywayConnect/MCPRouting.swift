import Foundation

// ── MCP routing tools: the model, the edits and the result shapes ────────────
//
// Foundation-only and independent of Config.swift, so MCPServer.swift, the MCP
// end-to-end stub host and the unit harness all use exactly this code. The app maps
// a profile's LANAccess to and from MCPRoutingSettings in MCPRoutingConfig.swift and
// saves through ConfigStore, the path Settings ▸ Profiles ▸ Routing saves through.
//
// An entry is checked exactly as Settings checks a typed one
// (ProfilesPane.controlTextDidEndEditing): spaces and tabs trimmed, then
// VPNRunner.isValidExceptionEntry, which is SplitTunnelRules.parse succeeding. The
// list cap is Settings' "+" cap, SplitTunnelRules.maxEntriesPerList.

/// One profile's split-tunnel settings, as Settings ▸ Profiles ▸ Routing shows them.
struct MCPRoutingSettings: Equatable {
    var mode: SplitMode
    /// "Exclude:", the Exclude list (direct, outside the VPN).
    var exclude: [String]
    /// "Include:", the Include list (through the VPN).
    var include: [String]
    /// "Local network: Always direct" (LANAccess.autoAddLocalSubnet). Read-only over MCP.
    var localNetwork: Bool
    var proxyEnabled: Bool
    /// Read-only over MCP.
    var proxyPort: Int
    /// The Local VPN proxy's own ordered rules (lanAccess.localProxy.rules).
    var proxyRules: [ProxyRule] = []
    /// What the proxy does with a connection no rule matches.
    var proxyDefault: ProxyAction = .direct

    func list(_ m: SplitMode) -> [String] { m == .include ? include : exclude }

    mutating func setList(_ m: SplitMode, _ l: [String]) {
        if m == .include { include = l } else { exclude = l }
    }
}

/// A change an MCP tool asks for. `mode` nil means the profile's current mode.
enum MCPRoutingEdit: Equatable {
    case add(entries: [String], mode: SplitMode?)
    case remove(entries: [String], mode: SplitMode?)
    case setMode(SplitMode)
    case setProxy(Bool)
}

struct MCPRoutingEditResult: Equatable {
    var settings: MCPRoutingSettings
    var changed: Bool
    /// The list an add or remove worked on.
    var listMode: SplitMode?
    var added: [String] = []
    var alreadyListed: [String] = []
    var removed: [String] = []
    var notFound: [String] = []
}

enum MCPRoutingEditor {
    /// Settings' trim for a typed entry.
    static func typed(_ raw: String) -> String { raw.trimmingCharacters(in: .whitespaces) }

    /// Why Settings would refuse this typed entry, in the words of SplitEntryError,
    /// or nil when it accepts it.
    static func entryProblem(_ typed: String) -> String? {
        switch SplitTunnelRules.parse(typed) {
        case .success:          return nil
        case .failure(let e):   return e.message
        }
    }

    /// What makes two entries the same routing: the parsed form, with `*.x`, `.x` and
    /// `x` alike because all three mean the domain and its subdomains. An entry that
    /// does not parse (only a hand-edited config holds one) matches its exact text.
    static func matchKey(_ entry: String) -> String {
        switch SplitTunnelRules.parse(entry) {
        case .success(.cidr(let c)):              return "cidr:" + c
        case .success(.domain(let name, _)):      return "domain:" + name
        case .failure:                            return "text:" + entry
        }
    }

    static func modeName(_ m: SplitMode) -> String { m == .include ? "Include" : "Exclude" }

    static func apply(_ edit: MCPRoutingEdit,
                      to s: MCPRoutingSettings) -> Result<MCPRoutingEditResult, MCPWireError> {
        switch edit {
        case .add(let entries, let mode):
            let m = mode ?? s.mode
            var problems: [String] = []
            var accepted: [String] = []
            for raw in entries {
                let t = typed(raw)
                if let p = entryProblem(t) {
                    problems.append("'\(MCPRoutingTools.quoted(raw))': \(p)")
                } else {
                    accepted.append(t)
                }
            }
            if !problems.isEmpty {
                return .failure(MCPWireError(code: "invalid_entry",
                    message: "Nothing was changed. " + problems.joined(separator: " ")))
            }
            var list = s.list(m)
            var keys = Set(list.map(matchKey))
            var r = MCPRoutingEditResult(settings: s, changed: false, listMode: m)
            for t in accepted {
                if keys.insert(matchKey(t)).inserted {
                    list.append(t)
                    r.added.append(t)
                } else {
                    r.alreadyListed.append(t)
                }
            }
            let cap = SplitTunnelRules.maxEntriesPerList
            if list.count > cap {
                return .failure(MCPWireError(code: "list_full",
                    message: "The \(modeName(m)) list holds at most \(cap) entries. It has \(s.list(m).count), "
                        + "and this would add \(r.added.count). Nothing was changed."))
            }
            r.settings.setList(m, list)
            r.changed = !r.added.isEmpty
            return .success(r)

        case .remove(let entries, let mode):
            let m = mode ?? s.mode
            var list = s.list(m)
            var r = MCPRoutingEditResult(settings: s, changed: false, listMode: m)
            for raw in entries {
                let t = typed(raw)
                // Every form of the same routing goes, or what is left would keep it.
                // An entry that doesn't parse matches its exact text only.
                let k = matchKey(t)
                let hits = list.indices.filter { list[$0] == t || matchKey(list[$0]) == k }
                if hits.isEmpty {
                    r.notFound.append(t)
                    continue
                }
                for i in hits.reversed() { r.removed.insert(list.remove(at: i), at: 0) }
            }
            r.settings.setList(m, list)
            r.changed = !r.removed.isEmpty
            return .success(r)

        case .setMode(let m):
            var r = MCPRoutingEditResult(settings: s, changed: s.mode != m, listMode: nil)
            r.settings.mode = m
            return .success(r)

        case .setProxy(let on):
            var r = MCPRoutingEditResult(settings: s, changed: s.proxyEnabled != on, listMode: nil)
            r.settings.proxyEnabled = on
            return .success(r)
        }
    }
}

/// A change to the Local VPN proxy's rules. Patterns arrive as typed; the editor trims.
enum MCPProxyRuleEdit: Equatable {
    case add([ProxyRule])
    case remove([String])
    /// The first rule matching `pattern` moves to index `to` of the final list.
    case move(pattern: String, to: Int)
    case setDefault(ProxyAction)
}

struct MCPProxyRuleEditResult: Equatable {
    var settings: MCPRoutingSettings
    var changed: Bool
    var added: [ProxyRule] = []
    /// The rules already holding a pattern the call tried to add.
    var alreadyListed: [ProxyRule] = []
    var removed: [ProxyRule] = []
    var notFound: [String] = []
    var from: Int?
    var to: Int?
    var previousDefault: ProxyAction
}

/// The proxy rule edits, under the checks Settings ▸ Profiles ▸ Proxy applies to a
/// typed rule: trimmed, then SplitTunnelRules.parse; the same routing (`x`, `*.x`, `.x`)
/// is listed once (MCPRoutingEditor.matchKey); at most ProxyRules.maxRules rules.
enum MCPProxyRuleEditor {
    static func apply(_ edit: MCPProxyRuleEdit,
                      to s: MCPRoutingSettings) -> Result<MCPProxyRuleEditResult, MCPWireError> {
        var r = MCPProxyRuleEditResult(settings: s, changed: false, previousDefault: s.proxyDefault)
        var rules = s.proxyRules
        switch edit {
        case .add(let new):
            var problems: [String] = []
            var accepted: [ProxyRule] = []
            for rule in new {
                let t = MCPRoutingEditor.typed(rule.pattern)
                if let p = MCPRoutingEditor.entryProblem(t) {
                    problems.append("'\(MCPRoutingTools.quoted(rule.pattern))': \(p)")
                } else {
                    accepted.append(ProxyRule(pattern: t, action: rule.action))
                }
            }
            if !problems.isEmpty {
                return .failure(MCPWireError(code: "invalid_entry",
                    message: "Nothing was changed. " + problems.joined(separator: " ")))
            }
            for rule in accepted {
                let k = MCPRoutingEditor.matchKey(rule.pattern)
                if let held = rules.first(where: { MCPRoutingEditor.matchKey($0.pattern) == k }) {
                    r.alreadyListed.append(held)
                } else {
                    rules.append(rule)
                    r.added.append(rule)
                }
            }
            let cap = ProxyRules.maxRules
            if rules.count > cap {
                return .failure(MCPWireError(code: "list_full",
                    message: "The proxy rule list holds at most \(cap) rules. It has \(s.proxyRules.count), "
                        + "and this would add \(r.added.count). Nothing was changed."))
            }
            r.changed = !r.added.isEmpty

        case .remove(let patterns):
            for raw in patterns {
                let t = MCPRoutingEditor.typed(raw)
                let k = MCPRoutingEditor.matchKey(t)
                let hits = rules.indices.filter { rules[$0].pattern == t || MCPRoutingEditor.matchKey(rules[$0].pattern) == k }
                if hits.isEmpty {
                    r.notFound.append(t)
                    continue
                }
                for i in hits.reversed() { r.removed.insert(rules.remove(at: i), at: 0) }
            }
            r.changed = !r.removed.isEmpty

        case .move(let pattern, let to):
            let t = MCPRoutingEditor.typed(pattern)
            let k = MCPRoutingEditor.matchKey(t)
            guard let from = rules.firstIndex(where: { $0.pattern == t || MCPRoutingEditor.matchKey($0.pattern) == k }) else {
                return .failure(MCPWireError(code: "not_found", message: "No proxy rule '\(MCPRoutingTools.quoted(pattern))'."))
            }
            guard to < rules.count else {
                let n = rules.count
                return .failure(MCPWireError(code: "invalid",
                    message: "to must be from 0 to \(n - 1): there \(n == 1 ? "is 1 rule" : "are \(n) rules")."))
            }
            rules.insert(rules.remove(at: from), at: to)
            r.from = from
            r.to = to
            r.changed = from != to

        case .setDefault(let a):
            r.settings.proxyDefault = a
            r.changed = s.proxyDefault != a
        }
        r.settings.proxyRules = rules
        return .success(r)
    }
}

/// What the server pushed for the running session, from the route wrapper's
/// server-routes file.
struct MCPServerRoutes: Equatable {
    struct Entry: Equatable {
        /// "vpn" (split include) or "direct" (split exclude).
        var direction: String
        /// "ipv4" or "ipv6".
        var family: String
        /// The range, or "invalid" for a line the wrapper could not read.
        var range: String
        /// "applied", "dropped-include-mode" or "overridden-by-list".
        var status: String
    }
    var sessionMode: SplitMode
    var gateway: String?
    var dns: [String]
    var domains: [String]
    var entries: [Entry]
}

/// One row of Status ▸ Routes, as get_routing's session_routes lists it.
struct MCPSessionRoute: Equatable {
    var destination: String
    /// "vpn" or "direct".
    var path: String
    var owner: String
    /// "in_place", "missing", or "unknown" when the routing table couldn't be read.
    var state: String
    /// When the route was added; nil when that wasn't recorded.
    var added: Date?
    /// first_answer, installed, adopted, session_start or unrecorded.
    var addedSource: String
    /// A listed domain's route only: the last DNS answer that confirmed it.
    var lastAnswer: Date?
}

/// Whether the connected VPN has what is saved, as far as the app knows.
struct MCPLiveStatus: Equatable {
    enum State: String {
        case notConnected = "not_connected"
        case pending
        case applied
        case upToDate = "up_to_date"
        case needsReconnect = "needs_reconnect"
        case refused
        case otherProfile = "other_profile"
    }
    /// What the app's last live-update evaluation found.
    struct Outcome: Equatable {
        /// The saved-change count the evaluation read the config at.
        var seq: Int
        var state: State
        var message: String
        var willRetry: Bool
        /// The connected session's profile, when the app could tell.
        var profileID: String?
    }
    /// The tunnel is up.
    var connected: Bool
    /// A connect or disconnect is running.
    var busy: Bool
    /// Bumped on every saved config change; an outcome covers changes up to its seq.
    var changeSeq: Int
    var outcome: Outcome?
}

enum MCPRoutingTools {
    /// How long a write waits for the live-update outcome before answering `pending`.
    /// The app evaluates 1 s after the last change and an update takes a few seconds
    /// at most; MCPServer.actionTimeout (10 s) bounds the whole call.
    static let liveWait: TimeInterval = 7
    static let livePoll: TimeInterval = 0.2

    /// An argument value echoed in a message: one line, at most 80 characters.
    static func quoted(_ s: String) -> String {
        var out = String(s.unicodeScalars.map { $0.value < 0x20 || $0.value == 0x7F ? " " : Character($0) })
        if out.count > 80 { out = String(out.prefix(79)) + "…" }
        return out
    }

    /// A profile by id or exact name, as switch_profile resolves one; nil means the
    /// active profile.
    static func resolveProfile(_ selector: String?, ids: [String], names: [String],
                               active: Int?) -> Result<Int, MCPWireError> {
        guard !ids.isEmpty else {
            return .failure(MCPWireError(code: "no_profile", message: "No profiles. Set one up in AnywayConnect's Settings"))
        }
        guard let selector else {
            guard let a = active, ids.indices.contains(a) else {
                return .failure(MCPWireError(code: "no_profile", message: "No active profile. Name one with 'profile'"))
            }
            return .success(a)
        }
        if let i = ids.firstIndex(of: selector) { return .success(i) }
        let byName = names.indices.filter { names[$0] == selector }
        if byName.count > 1 {
            return .failure(MCPWireError(code: "ambiguous", message: "Several profiles are named '\(quoted(selector))'; "
                + "use an id: " + byName.map { ids[$0] }.joined(separator: ", ")))
        }
        if let i = byName.first { return .success(i) }
        let known = ids.indices.prefix(50).map { "\(ids[$0]) (\(names[$0]))" }.joined(separator: ", ")
        return .failure(MCPWireError(code: "not_found", message: "No profile '\(quoted(selector))'. Profiles: \(known)"))
    }

    /// The live-update view for one profile. `after` is the change count a write
    /// produced: an outcome older than it is still pending.
    static func liveView(_ live: MCPLiveStatus, profileID: String, after: Int? = nil,
                         profileName: (String) -> String?) -> MCPLiveStatus.Outcome {
        func view(_ st: MCPLiveStatus.State, _ m: String) -> MCPLiveStatus.Outcome {
            .init(seq: live.changeSeq, state: st, message: m, willRetry: false, profileID: live.outcome?.profileID)
        }
        if live.busy {
            return view(.pending, "AnywayConnect is connecting or disconnecting. The saved settings are "
                + "checked against the VPN when that finishes; call get_routing to see the outcome.")
        }
        guard live.connected else {
            return view(.notConnected, "Not connected. The saved settings take effect on the next connect.")
        }
        let need = after ?? live.changeSeq
        guard let o = live.outcome, o.seq >= need else {
            return view(.pending, "The change is still being applied to the connected VPN: it is evaluated "
                + "about 1 s after the last change, and after any update already running. Call get_routing "
                + "again in a few seconds to see the outcome.")
        }
        if let session = o.profileID, session != profileID {
            let name = profileName(session).map { "‘\($0)’" } ?? "another profile"
            var v = view(.otherProfile, "The connected VPN uses \(name). This profile's settings take effect "
                + "when you connect with it.")
            v.seq = o.seq
            return v
        }
        return o
    }

    static let unchangedText = "This call changed nothing, so it sent nothing to the connected VPN."
    /// The live-update view for a write that changed nothing in the config (already
    /// listed, not found, the mode or proxy already set). The latest outcome belongs
    /// to an earlier change, so it is not this call's: an `applied` is reported as
    /// `up_to_date`, a `pending` as an earlier change's, and every message starts by
    /// saying that this call changed nothing.
    static func unchangedView(_ live: MCPLiveStatus, profileID: String,
                              profileName: (String) -> String?) -> MCPLiveStatus.Outcome {
        var v = liveView(live, profileID: profileID, profileName: profileName)
        switch v.state {
        case .applied, .upToDate:
            v.state = .upToDate
            v.willRetry = false
            v.message = unchangedText + " The connected VPN already has the saved settings."
        case .pending where !live.busy:
            v.message = unchangedText + " An earlier change is still being applied; call get_routing "
                + "in a few seconds to see its outcome."
        default:
            v.message = unchangedText + " " + v.message
        }
        return v
    }
    static func liveObject(_ o: MCPLiveStatus.Outcome) -> [String: Any] {
        ["state": o.state.rawValue, "message": o.message,
         "reconnect_required": o.state == .needsReconnect,
         "will_retry": o.willRetry,
         "session_profile_id": o.profileID.map { $0 as Any } ?? NSNull()]
    }

    static func profileObject(id: String, name: String, active: Bool) -> [String: Any] {
        ["id": id, "name": name, "active": active]
    }

    static func serverRoutesObject(_ r: MCPServerRoutes?, full: Bool) -> [String: Any] {
        guard let r else { return ["available": false] }
        func count(_ f: (MCPServerRoutes.Entry) -> Bool) -> Int { r.entries.filter(f).count }
        var o: [String: Any] = [
            "available": true,
            "session_mode": r.sessionMode.rawValue,
            "dns": r.dns,
            "domains": r.domains,
            "counts": [
                "ipv4_vpn": count { $0.family == "ipv4" && $0.direction == "vpn" },
                "ipv4_direct": count { $0.family == "ipv4" && $0.direction == "direct" },
                "ipv6_vpn": count { $0.family == "ipv6" && $0.direction == "vpn" },
                "ipv6_direct": count { $0.family == "ipv6" && $0.direction == "direct" },
                "applied": count { $0.status == "applied" },
                "dropped_include_mode": count { $0.status == "dropped-include-mode" },
                "overridden_by_list": count { $0.status == "overridden-by-list" },
                "invalid": count { $0.range == "invalid" },
            ],
        ]
        if let g = r.gateway { o["gateway"] = g }
        if full {
            o["entries"] = r.entries.map {
                ["direction": $0.direction, "family": $0.family, "range": $0.range, "status": $0.status]
            }
        }
        return o
    }

    /// ISO 8601 in UTC, as session_routes spells its times.
    static func isoTime(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    /// The routes the connected session put in place for this profile (Status ▸
    /// Routes): a count, and with `full` every row. Unavailable without a session, or
    /// for a profile that isn't the session's.
    static func sessionRoutesObject(_ rows: [MCPSessionRoute]?, full: Bool) -> [String: Any] {
        guard let rows else { return ["available": false] }
        var o: [String: Any] = ["available": true, "count": rows.count]
        if full {
            o["entries"] = rows.map { r -> [String: Any] in
                ["destination": r.destination, "path": r.path, "owner": r.owner, "state": r.state,
                 "added": r.added.map { isoTime($0) as Any } ?? NSNull(),
                 "added_source": r.addedSource,
                 "last_answer": r.lastAnswer.map { isoTime($0) as Any } ?? NSNull()]
            }
        }
        return o
    }

    /// get_routing's result.
    static func routingResult(id: String, name: String, active: Bool, settings s: MCPRoutingSettings,
                              live: MCPLiveStatus.Outcome, serverRoutes: MCPServerRoutes?,
                              full: Bool, sessionRoutes: [MCPSessionRoute]? = nil,
                              fullSessionRoutes: Bool = false) -> [String: Any] {
        [
            "profile": profileObject(id: id, name: name, active: active),
            "mode": s.mode.rawValue,
            "exclude": s.exclude,
            "include": s.include,
            "local_network": s.localNetwork,
            "local_proxy": ["enabled": s.proxyEnabled, "port": s.proxyPort],
            "max_entries_per_list": SplitTunnelRules.maxEntriesPerList,
            "live_update": liveObject(live),
            "server_routes": serverRoutesObject(serverRoutes, full: full),
            "session_routes": sessionRoutesObject(sessionRoutes, full: fullSessionRoutes),
        ]
    }

    /// A proxy rule as MCP shows it; `problem` only when the pattern is invalid (only a
    /// hand-edited config holds one).
    static func proxyRuleObject(_ rule: ProxyRule) -> [String: Any] {
        var o: [String: Any] = ["pattern": rule.pattern, "action": rule.action.rawValue]
        if let e = ProxyRules.problem(rule.pattern) {
            o["valid"] = false
            o["problem"] = e.message
        } else {
            o["valid"] = true
        }
        return o
    }


    /// get_proxy_rules' result.
    static func proxyRulesResult(id: String, name: String, active: Bool,
                                 settings s: MCPRoutingSettings) -> [String: Any] {
        [
            "profile": profileObject(id: id, name: name, active: active),
            "local_proxy": ["enabled": s.proxyEnabled, "port": s.proxyPort],
            "rules": s.proxyRules.map(proxyRuleObject),
            "default_action": s.proxyDefault.rawValue,
            "max_rules": ProxyRules.maxRules,
        ]
    }

    /// A proxy rule write's result, before `message` is added. No live_update: these
    /// writes never touch the tunnel.
    static func proxyWriteResult(_ edit: MCPProxyRuleEdit, _ r: MCPProxyRuleEditResult,
                                 id: String, name: String, active: Bool) -> [String: Any] {
        var o: [String: Any] = [
            "changed": r.changed,
            "profile": profileObject(id: id, name: name, active: active),
            "rules": r.settings.proxyRules.map(proxyRuleObject),
            "default_action": r.settings.proxyDefault.rawValue,
        ]
        switch edit {
        case .add:
            o["added"] = r.added.map(proxyRuleObject)
            o["already_listed"] = r.alreadyListed.map(proxyRuleObject)
        case .remove:
            o["removed"] = r.removed.map(proxyRuleObject)
            o["not_found"] = r.notFound
        case .move:
            o["from"] = r.from ?? 0
            o["to"] = r.to ?? 0
        case .setDefault:
            o["previous_default_action"] = r.previousDefault.rawValue
        }
        return o
    }

    /// A proxy rule write's message: what was saved, then when it takes effect.
    static func proxySummary(_ edit: MCPProxyRuleEdit, _ r: MCPProxyRuleEditResult, profileName: String,
                             proxyEnabled: Bool, isActive: Bool) -> String {
        let p = "‘\(profileName)’"
        let list = "the proxy rules of \(p)"
        func names(_ xs: [String]) -> String {
            xs.prefix(5).joined(separator: ", ") + (xs.count > 5 ? " and \(xs.count - 5) more" : "")
        }
        func rules(_ xs: [ProxyRule]) -> String { names(xs.map { "\($0.pattern) (\($0.action.rawValue))" }) }
        var parts: [String] = []
        switch edit {
        case .add:
            if !r.added.isEmpty { parts.append("Added \(rules(r.added)) to \(list).") }
            if !r.alreadyListed.isEmpty { parts.append("Already in \(list): \(rules(r.alreadyListed)).") }
        case .remove:
            if !r.removed.isEmpty { parts.append("Removed \(names(r.removed.map(\.pattern))) from \(list).") }
            if !r.notFound.isEmpty { parts.append("Not in \(list): \(names(r.notFound)).") }
        case .move:
            let from = r.from ?? 0, to = r.to ?? 0
            let pattern = r.settings.proxyRules.indices.contains(to) ? r.settings.proxyRules[to].pattern : ""
            parts.append(r.changed ? "Moved \(pattern) from \(from) to \(to) in \(list)."
                                   : "\(p) already has \(pattern) at \(to).")
        case .setDefault(let a):
            parts.append(r.changed ? "Default for \(p) is now \(a.rawValue)."
                                   : "Default for \(p) is already \(a.rawValue).")
        }
        if !proxyEnabled {
            parts.append("The Local VPN proxy is off for \(p); the rules take effect when it is turned on.")
        } else if !isActive {
            parts.append("\(p) isn't the active profile; its rules are served when it is.")
        } else {
            parts.append("New connections through the proxy follow the new rules now.")
        }
        return parts.joined(separator: " ")
    }

    /// A write's result before the live-update view is added.
    static func writeResult(_ edit: MCPRoutingEdit, _ r: MCPRoutingEditResult, before: MCPRoutingSettings,
                            id: String, name: String, active: Bool) -> [String: Any] {
        var o: [String: Any] = ["changed": r.changed, "profile": profileObject(id: id, name: name, active: active)]
        let s = r.settings
        switch edit {
        case .add:
            let m = r.listMode ?? s.mode
            o["mode"] = m.rawValue
            o["added"] = r.added
            o["already_listed"] = r.alreadyListed
            o["list"] = s.list(m)
            o["list_active"] = m == s.mode
        case .remove:
            let m = r.listMode ?? s.mode
            o["mode"] = m.rawValue
            o["removed"] = r.removed
            o["not_found"] = r.notFound
            o["list"] = s.list(m)
            o["list_active"] = m == s.mode
        case .setMode:
            o["mode"] = s.mode.rawValue
            o["previous_mode"] = before.mode.rawValue
        case .setProxy:
            o["local_proxy"] = ["enabled": s.proxyEnabled, "port": s.proxyPort]
        }
        return o
    }

    /// The first sentence of a write's message: what was saved.
    static func summary(_ edit: MCPRoutingEdit, _ r: MCPRoutingEditResult, profileName: String) -> String {
        let p = "‘\(profileName)’"
        func names(_ xs: [String]) -> String { xs.prefix(5).joined(separator: ", ") + (xs.count > 5 ? " and \(xs.count - 5) more" : "") }
        switch edit {
        case .add:
            let list = "the \(modeName(r.listMode)) list of \(p)"
            var parts: [String] = []
            if !r.added.isEmpty { parts.append("Added \(names(r.added)) to \(list).") }
            if !r.alreadyListed.isEmpty { parts.append("Already in \(list): \(names(r.alreadyListed)).") }
            if let h = inactiveListHint(r, profile: p) { parts.append(h) }
            return parts.joined(separator: " ")
        case .remove:
            let list = "the \(modeName(r.listMode)) list of \(p)"
            var parts: [String] = []
            if !r.removed.isEmpty { parts.append("Removed \(names(r.removed)) from \(list).") }
            if !r.notFound.isEmpty { parts.append("Not in \(list): \(names(r.notFound)).") }
            if let h = inactiveListHint(r, profile: p) { parts.append(h) }
            return parts.joined(separator: " ")
        case .setMode(let m):
            return r.changed ? "\(p) now uses \(modeName(m)) mode." : "\(p) already uses \(modeName(m)) mode."
        case .setProxy(let on):
            let what = on ? "on" : "off"
            return r.changed ? "Turned the Local VPN proxy \(what) for \(p)."
                             : "The Local VPN proxy is already \(what) for \(p)."
        }
    }

    /// An add or remove on the list of the mode the profile isn't using is saved, but
    /// routes nothing until the mode is switched; say so, or the reply reads as if the
    /// change took effect.
    static func inactiveListHint(_ r: MCPRoutingEditResult, profile p: String) -> String? {
        guard let m = r.listMode, m != r.settings.mode else { return nil }
        return "\(p) uses \(modeName(r.settings.mode)) mode, so its \(modeName(m)) list has no effect "
            + "until the profile is switched to \(modeName(m)) mode (set_routing_mode)."
    }

    private static func modeName(_ m: SplitMode?) -> String {
        MCPRoutingEditor.modeName(m ?? .exclude)
    }
}
