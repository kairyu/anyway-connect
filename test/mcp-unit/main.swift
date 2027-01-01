import Foundation
// Entry point of the MCP unit harness; test/test-mcp-unit.sh compiles it with the
// Foundation-only sources into /tmp/anyway-scratch/a. Never touches ConfigStore.shared
// or the live config: every config here is decoded from literal JSON. The approvals
// and permissions files live under /tmp/anyway-scratch/mcp-unit.

var passed = 0
var failed = 0
func check(_ cond: Bool, _ name: String) {
    if cond { print("  PASS: \(name)"); passed += 1 } else { print("  FAIL: \(name)"); failed += 1 }
}
func eq<T: Equatable>(_ got: T, _ want: T, _ name: String) {
    check(got == want, got == want ? name : "\(name) (got \(got), want \(want))")
}

// ── A small JSON Schema check: type, enum, required, properties,
//    additionalProperties false, items, minItems/maxItems, minLength/maxLength.
func schemaProblem(_ v: Any, _ s: [String: Any], _ path: String = "$") -> String? {
    func isType(_ v: Any, _ t: String) -> Bool {
        switch t {
        case "object":  return v is [String: Any]
        case "array":   return v is [Any]
        case "string":  return v is String
        case "boolean": return (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        case "integer": return (v as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() && !CFNumberIsFloatType($0) } ?? false
        case "null":    return v is NSNull
        default:        return false
        }
    }
    let types = (s["type"] as? [String]) ?? (s["type"] as? String).map { [$0] } ?? []
    if !types.isEmpty, !types.contains(where: { isType(v, $0) }) { return "\(path): \(v) is not \(types)" }
    if let e = s["enum"] as? [String], let str = v as? String, !e.contains(str) { return "\(path): \(str) not in \(e)" }
    if let o = v as? [String: Any], let props = s["properties"] as? [String: Any] {
        for k in (s["required"] as? [String]) ?? [] where o[k] == nil { return "\(path): missing \(k)" }
        for (k, x) in o {
            guard let ps = props[k] as? [String: Any] else {
                if s["additionalProperties"] as? Bool == false { return "\(path): unexpected \(k)" }
                continue
            }
            if let p = schemaProblem(x, ps, path + "." + k) { return p }
        }
    }
    if let a = v as? [Any], let items = s["items"] as? [String: Any] {
        for (i, x) in a.enumerated() { if let p = schemaProblem(x, items, "\(path)[\(i)]") { return p } }
    }
    return nil
}
let toolsByName = Dictionary(uniqueKeysWithValues: MCPCore.tools.map { ($0["name"] as! String, $0) })
func outputSchema(_ tool: String) -> [String: Any] { (toolsByName[tool]?["outputSchema"] as? [String: Any]) ?? [:] }
func inputProps(_ tool: String) -> [String: Any] {
    ((toolsByName[tool]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
}
func matchesOutput(_ tool: String, _ v: [String: Any], _ what: String) {
    let p = schemaProblem(v, outputSchema(tool))
    check(p == nil, "\(what) matches \(tool)'s outputSchema" + (p.map { ": " + $0 } ?? ""))
}

// ── Tools and schemas ───────────────────────────────────────────────────────
print("== Tools and schemas ==")
let routingTools = ["get_routing", "add_routing_entries", "remove_routing_entries", "set_routing_mode",
                    "set_local_vpn_proxy"]
let proxyRuleTools = ["get_proxy_rules", "add_proxy_rules", "remove_proxy_rules", "move_proxy_rule",
                      "set_proxy_default_action"]
eq(MCPCore.tools.map { $0["name"] as! String }, MCPOp.allCases.map { $0.rawValue },
   "tools/list names every wire op, in the same order")
eq(Array(MCPCore.tools.map { $0["name"] as! String }.suffix(11)), routingTools + proxyRuleTools + ["check_route"],
   "the five routing tools, the five proxy rule tools, then check_route come last")
for name in routingTools + proxyRuleTools {
    let t = toolsByName[name] ?? [:]
    let ins = t["inputSchema"] as? [String: Any] ?? [:]
    eq(ins["additionalProperties"] as? Bool, false, "\(name): inputSchema has additionalProperties false")
    let prof = inputProps(name)["profile"] as? [String: Any] ?? [:]
    eq(prof["maxLength"] as? Int, MCPArgs.endpointMaxCharacters, "\(name): profile maxLength is MCPArgs' \(MCPArgs.endpointMaxCharacters)")
    let a = t["annotations"] as? [String: Any] ?? [:]
    let ro = name == "get_routing" || name == "get_proxy_rules"
    eq(a["readOnlyHint"] as? Bool, ro, "\(name): readOnlyHint \(ro)")
    eq(a["openWorldHint"] as? Bool, false, "\(name): openWorldHint false")
}
for name in ["add_routing_entries", "remove_routing_entries"] {
    let e = inputProps(name)["entries"] as? [String: Any] ?? [:]
    let items = e["items"] as? [String: Any] ?? [:]
    eq([e["minItems"] as? Int, e["maxItems"] as? Int, items["maxLength"] as? Int],
       [MCPArgs.entriesRange.lowerBound, MCPArgs.entriesRange.upperBound, MCPArgs.entryMaxCharacters],
       "\(name): entries bounds match MCPArgs (1...20 items, 255 characters)")
    eq((toolsByName[name]?["inputSchema"] as? [String: Any])?["required"] as? [String], ["entries"],
       "\(name): only entries is required")
}
eq((inputProps("set_routing_mode")["mode"] as? [String: Any])?["enum"] as? [String], ["exclude", "include"],
   "set_routing_mode: mode enum exclude|include")
eq((inputProps("set_local_vpn_proxy")["enabled"] as? [String: Any])?["type"] as? String, "boolean",
   "set_local_vpn_proxy: enabled is a boolean")
eq(((toolsByName["remove_routing_entries"]?["annotations"] as? [String: Any])?["destructiveHint"] as? Bool), true,
   "remove_routing_entries is destructive")
eq(((toolsByName["set_routing_mode"]?["annotations"] as? [String: Any])?["destructiveHint"] as? Bool), true,
   "set_routing_mode is destructive")
check(MCPCore.instructions.contains("get_routing") && MCPCore.instructions.contains("live_update"),
      "the server instructions mention get_routing and live_update")
// The largest valid request still fits the app's request limit.
let worst = MCPCall.addRoutingEntries(profile: String(repeating: "\"", count: 200), mode: "include",
                                      entries: Array(repeating: String(repeating: "\"", count: 255), count: 20))
check((MCPWire.encodeRequest(worst)?.count ?? .max) <= kMCPMaxRequestBytes,
      "20 entries of 255 escaped characters plus a 200-character profile fit kMCPMaxRequestBytes (\(MCPWire.encodeRequest(worst)?.count ?? -1) bytes)")

// ── Arguments ───────────────────────────────────────────────────────────────
print("== Arguments ==")
func argErr(_ op: MCPOp, _ args: [String: Any]) -> MCPArgError? {
    if case .failure(let e) = MCPArgs.validate(op: op, args: args) { return e }
    return nil
}
func argOK(_ op: MCPOp, _ args: [String: Any]) -> MCPCall? { try? MCPArgs.validate(op: op, args: args).get() }
let T = NSNumber(value: true), F = NSNumber(value: false)
eq(argOK(.getRouting, [:]), .getRouting(profile: nil, serverRoutes: false), "get_routing {} -> active profile, counts only")
eq(argOK(.getRouting, ["profile": "Work", "include_server_routes": T]), .getRouting(profile: "Work", serverRoutes: true),
   "get_routing with profile and include_server_routes")
eq(argErr(.getRouting, ["include_server_routes": 1])?.field, "include_server_routes", "include_server_routes 1 -> refused (not a boolean)")
eq(argErr(.getRouting, ["include_server_routes": "true"])?.field, "include_server_routes", "include_server_routes \"true\" -> refused")
eq(argErr(.getRouting, ["profile": ""])?.field, "profile", "profile \"\" -> refused")
eq(argErr(.getRouting, ["profile": String(repeating: "x", count: 201)])?.field, "profile", "a 201-character profile -> refused")
eq(argErr(.getRouting, ["profile": 5])?.field, "profile", "profile 5 -> refused")
eq(argErr(.getRouting, ["mode": "include"])?.field, "mode", "get_routing takes no mode")
eq(argOK(.getRouting, ["include_session_routes": T]), .getRouting(profile: nil, serverRoutes: false, sessionRoutes: true),
   "get_routing with include_session_routes")
eq(argErr(.getRouting, ["include_session_routes": "yes"])?.field, "include_session_routes",
   "include_session_routes \"yes\" -> refused")
eq(argOK(.addRoutingEntries, ["entries": ["github.com"]]), .addRoutingEntries(profile: nil, mode: nil, entries: ["github.com"]),
   "add_routing_entries with entries only")
eq(argOK(.removeRoutingEntries, ["entries": ["a.example"], "mode": "exclude", "profile": "p1"]),
   .removeRoutingEntries(profile: "p1", mode: "exclude", entries: ["a.example"]), "remove_routing_entries with every argument")
eq(argErr(.addRoutingEntries, [:])?.message, "entries is required", "entries missing -> 'entries is required'")
eq(argErr(.addRoutingEntries, ["entries": "github.com"])?.field, "entries", "entries as a string -> refused")
eq(argErr(.addRoutingEntries, ["entries": [String]()])?.message, "entries must hold 1 to 20 items", "no entries -> refused")
eq(argErr(.addRoutingEntries, ["entries": Array(repeating: "a.example", count: 21)])?.message,
   "entries must hold 1 to 20 items", "21 entries -> refused")
check(argOK(.addRoutingEntries, ["entries": Array(repeating: "a.example", count: 20)]) != nil, "20 entries accepted")
eq(argErr(.addRoutingEntries, ["entries": ["ok.example", 5]])?.message, "entries must be an array of strings", "a number in entries -> refused")
eq(argErr(.addRoutingEntries, ["entries": [""]])?.message, "an entry must not be empty", "an empty entry -> refused")
eq(argErr(.addRoutingEntries, ["entries": [String(repeating: "a", count: 256)]])?.message,
   "an entry must be at most 255 characters", "a 256-character entry -> refused")
check(argOK(.addRoutingEntries, ["entries": [String(repeating: "a", count: 255)]]) != nil,
      "a 255-character entry passes the wire check (Settings' rules then refuse it)")
eq(argErr(.addRoutingEntries, ["entries": [String(repeating: "é", count: 151)]])?.message,
   "an entry must be at most 300 bytes", "151 two-byte characters -> refused on bytes")
eq(argErr(.addRoutingEntries, ["entries": ["a.example\n"]])?.message,
   "an entry must not contain control characters", "a newline in an entry -> refused")
eq(argErr(.addRoutingEntries, ["entries": ["a.example"], "mode": "proxy"])?.field, "mode", "mode 'proxy' -> refused")
eq(argErr(.addRoutingEntries, ["entries": ["a.example"], "mode": "Include"])?.field, "mode", "mode 'Include' (case) -> refused")
eq(argErr(.addRoutingEntries, ["entries": ["a.example"], "enabled": T])?.field, "enabled", "add takes no 'enabled'")
eq(argErr(.setRoutingMode, [:])?.message, "mode is required", "set_routing_mode without mode -> refused")
eq(argOK(.setRoutingMode, ["mode": "include"]), .setRoutingMode(profile: nil, mode: "include"), "set_routing_mode include")
eq(argErr(.setLocalVPNProxy, [:])?.message, "enabled is required", "set_local_vpn_proxy without enabled -> refused")
eq(argErr(.setLocalVPNProxy, ["enabled": 1])?.field, "enabled", "enabled 1 -> refused")
eq(argErr(.setLocalVPNProxy, ["enabled": NSNull()])?.field, "enabled", "enabled null -> refused")
eq(argOK(.setLocalVPNProxy, ["enabled": F]), .setLocalVPNProxy(profile: nil, enabled: false), "enabled false accepted")
// The wire round trip: what the helper encodes, the app parses back to the same call.
for c in [MCPCall.getRouting(profile: nil, serverRoutes: true), .getRouting(profile: "Work", serverRoutes: false),
          .getRouting(profile: nil, serverRoutes: false, sessionRoutes: true),
          .addRoutingEntries(profile: "p", mode: "include", entries: ["github.com", "10.0.0.0/8"]),
          .removeRoutingEntries(profile: nil, mode: nil, entries: ["x.example"]),
          .setRoutingMode(profile: nil, mode: "exclude"), .setLocalVPNProxy(profile: "p", enabled: true)] {
    let back = MCPWire.encodeRequest(c).flatMap { d -> MCPCall? in
        var line = d; line.removeLast()
        return try? MCPWire.parseRequest(line).get()
    }
    eq(back, c, "wire round trip: \(c.op.rawValue)")
}

// ── Settings' entry check ──────────────────────────────────────────────────
print("== Entry check (Settings' rules) ==")
// Settings: trim spaces and tabs, then VPNRunner.isValidExceptionEntry, which is
// `SplitTunnelRules.parse` succeeding.
func settingsAccepts(_ raw: String) -> Bool {
    let typed = raw.trimmingCharacters(in: .whitespaces)
    if case .success = SplitTunnelRules.parse(typed) { return true }
    return false
}
let corpus = ["github.com", "GitHub.com", " github.com ", "\tgithub.com", "*.github.com", ".github.com", "github.com.",
              "10.0.0.0/8", "10.1.2.3/8", "1.2.3.4", "0.0.0.0/0", "::1", "fd00::/8", "10.0.0.0/33", "256.1.1.1",
              "a.*.example", "*", "localhost", "bücher.example", "xn--bcher-kva.example", "-bad.example",
              String(repeating: "a", count: 64) + ".example", "under_score.example", "a..b", "1.2.3.4/", "x/24"]
for raw in corpus {
    let t = MCPRoutingEditor.typed(raw)
    eq(MCPRoutingEditor.entryProblem(t) == nil, settingsAccepts(raw), "'\(raw)': MCP accepts exactly when Settings does")
    if case .failure(let e) = SplitTunnelRules.parse(t) {
        eq(MCPRoutingEditor.entryProblem(t), e.message, "'\(raw)': the reason is SplitEntryError's message")
    }
}

// ── Edits ───────────────────────────────────────────────────────────────────
print("== Edits ==")
let base = MCPRoutingSettings(mode: .include, exclude: ["192.168.1.0/24"], include: ["corp.example", "10.0.0.0/8"],
                              localNetwork: true, proxyEnabled: false, proxyPort: 11080)
func edit(_ e: MCPRoutingEdit, _ s: MCPRoutingSettings = base) -> MCPRoutingEditResult? { try? MCPRoutingEditor.apply(e, to: s).get() }
func editErr(_ e: MCPRoutingEdit, _ s: MCPRoutingSettings = base) -> MCPWireError? {
    if case .failure(let x) = MCPRoutingEditor.apply(e, to: s) { return x }
    return nil
}
var r = edit(.add(entries: [" github.com "], mode: nil))
eq(r?.settings.include, ["corp.example", "10.0.0.0/8", "github.com"], "add: to the current mode's list (Include), trimmed")
eq(r?.settings.exclude, base.exclude, "add: the other list untouched")
eq(r?.changed, true, "add: changed")
eq(r?.added, ["github.com"], "add: reports what it added")
r = edit(.add(entries: ["github.com"], mode: .exclude))
eq(r?.settings.exclude, ["192.168.1.0/24", "github.com"], "add with mode exclude: the Exclude list, mode unchanged")
eq(r?.settings.mode, .include, "add with an explicit mode never switches the mode")
r = edit(.add(entries: ["*.corp.example", "CORP.example", "10.1.2.3/8"], mode: nil))
eq(r?.changed, false, "add: the same domain or network written another way is already listed")
eq(r?.alreadyListed, ["*.corp.example", "CORP.example", "10.1.2.3/8"], "add: reported as already_listed")
r = edit(.add(entries: ["a.example", "a.example"], mode: nil))
eq(r?.added, ["a.example"], "add: a duplicate inside one call is added once")
eq(r?.alreadyListed, ["a.example"], "add: and the second is already_listed")
let bad = editErr(.add(entries: ["ok.example", "fd00::/8", "a.*.b"], mode: nil))
eq(bad?.code, "invalid_entry", "add: an invalid entry refuses the call")
check(bad?.message.hasPrefix("Nothing was changed.") == true && bad?.message.contains(SplitEntryError.ipv6.message) == true
      && bad?.message.contains(SplitEntryError.badWildcard.message) == true,
      "add: the message names every bad entry with Settings' reason: \(bad?.message ?? "")")
var full = base
full.include = (0..<511).map { "10.\($0 / 256).\($0 % 256).0/24" }
eq(edit(.add(entries: ["a.example"], mode: nil), full)?.settings.include.count, 512, "add: up to 512 entries, Settings' cap")
let fullErr = editErr(.add(entries: ["a.example", "b.example"], mode: nil), full)
eq(fullErr?.code, "list_full", "add: past 512 -> list_full")
check(fullErr?.message.contains("Nothing was changed") == true, "list_full changes nothing")
eq(edit(.add(entries: ["10.0.0.0/24"], mode: nil), full)?.changed, false, "a full list still reports an already listed entry")
r = edit(.remove(entries: ["CORP.EXAMPLE", "nope.example"], mode: nil))
eq(r?.settings.include, ["10.0.0.0/8"], "remove: by the same domain written another way")
eq(r?.removed, ["corp.example"], "remove: reports the stored text it removed")
eq(r?.notFound, ["nope.example"], "remove: reports what was not listed")
var odd = base
odd.include = ["corp.example", "*.corp.example", "not a domain", "10.0.0.0/8"]
r = edit(.remove(entries: ["not a domain"], mode: nil), odd)
eq(r?.settings.include, ["corp.example", "*.corp.example", "10.0.0.0/8"], "remove: an entry Settings would refuse goes by its exact text")
r = edit(.remove(entries: ["corp.example"], mode: nil), odd)
eq(r?.removed, ["corp.example", "*.corp.example"], "remove: every form of the domain goes")
r = edit(.remove(entries: ["192.168.1.0/24"], mode: .exclude))
eq(r?.settings.exclude, [], "remove with mode exclude: from the Exclude list")
eq(r?.settings.include, base.include, "remove with mode exclude: the Include list untouched")
eq(edit(.remove(entries: ["nope.example"], mode: nil))?.changed, false, "remove of nothing listed: not changed")
eq(edit(.setMode(.exclude))?.settings.mode, .exclude, "set mode exclude")
eq(edit(.setMode(.exclude))?.settings.include, base.include, "set mode keeps both lists")
eq(edit(.setMode(.include))?.changed, false, "set mode to the current one: not changed")
eq(edit(.setProxy(true))?.settings.proxyEnabled, true, "proxy on")
eq(edit(.setProxy(false))?.changed, false, "proxy off when off: not changed")
eq(edit(.setProxy(true))?.settings.proxyPort, 11080, "proxy: the port is left alone")

// ── Round trip through the saved config ────────────────────────────────────
print("== Round trip with the config model ==")
let configJSON = """
{"version":2,"activeProfileID":"p1","general":{"mcpEnabled":true},
 "profiles":[
  {"id":"p1","name":"Work","endpoints":[{"key":"a","host":"vpn.example.com"}],
   "lanAccess":{"autoAddLocalSubnet":true,"manualExceptionRoutes":["192.168.1.0/24"],
                "splitMode":"include","includeRoutes":["corp.example"],
                "localProxy":{"enabled":false,"port":12345}}},
  {"id":"p2","name":"Home","lanAccess":{"manualExceptionRoutes":["8.8.8.8"]}}]}
"""
let cfg0 = try! JSONDecoder().decode(AppConfig.self, from: Data(configJSON.utf8))
let s0 = cfg0.profiles[0].lanAccess.mcpRouting
eq(s0, MCPRoutingSettings(mode: .include, exclude: ["192.168.1.0/24"], include: ["corp.example"],
                          localNetwork: true, proxyEnabled: false, proxyPort: 12345,
                          proxyRules: [ProxyRule(pattern: "corp.example", action: .proxy)], proxyDefault: .direct),
   "read: mode, both lists, Local network: Always direct and the proxy from LANAccess")
eq(cfg0.profiles[1].lanAccess.mcpRouting.mode, .exclude, "read: a profile without splitMode is in Exclude mode")
var cfg1 = cfg0
let added = edit(.add(entries: ["github.com"], mode: nil), s0)!
let modeSwitched = edit(.setMode(.exclude), added.settings)!
let proxied = edit(.setProxy(true), modeSwitched.settings)!
var tampered = proxied.settings
tampered.localNetwork = false
tampered.proxyPort = 1
cfg1.profiles[0].lanAccess.applyMCPRouting(tampered)
let data1 = try! JSONEncoder().encode(cfg1)
let cfg2 = try! JSONDecoder().decode(AppConfig.self, from: data1)
let la2 = cfg2.profiles[0].lanAccess
eq(la2.includeRoutes, ["corp.example", "github.com"], "write: the Include list Settings edits (includeRoutes)")
eq(la2.manualExceptionRoutes, ["192.168.1.0/24"], "write: the Exclude list Settings edits (manualExceptionRoutes)")
eq(la2.splitMode, .exclude, "write: the mode Settings' radio shows")
eq(la2.localProxy.enabled, true, "write: the proxy switch")
eq(la2.autoAddLocalSubnet, true, "write: Local network: Always direct is never changed by MCP")
eq(la2.localProxy.port, 12345, "write: the proxy port is never changed by MCP")
eq(cfg2.profiles[1].lanAccess, cfg0.profiles[1].lanAccess, "write: the other profile is untouched")
eq(cfg2.profiles[0].endpoints, cfg0.profiles[0].endpoints, "write: the endpoints are untouched")
eq(la2.mcpRouting, MCPRoutingSettings(mode: .exclude, exclude: ["192.168.1.0/24"], include: ["corp.example", "github.com"],
                                      localNetwork: true, proxyEnabled: true, proxyPort: 12345,
                                      proxyRules: [ProxyRule(pattern: "corp.example", action: .proxy)], proxyDefault: .direct),
   "read back: what get_routing shows after the writes")
// Settings' table shows the list of the selected mode (ProfilesPane.activeList).
func settingsActiveList(_ la: LANAccess) -> [String] { la.splitMode == .include ? la.includeRoutes : la.manualExceptionRoutes }
eq(settingsActiveList(la2), la2.mcpRouting.list(la2.mcpRouting.mode), "Settings' list for the mode is MCP's list for the mode")

// ── Settings picks up a routing change saved elsewhere ─────────────────────
print("== Settings merge (RoutingSync) ==")
var working = cfg0.profiles
working[0].lanAccess.includeRoutes.append("")          // a row being added in Settings
working[0].lanAccess.manualExceptionRoutes.append("  ")
var m = RoutingSync.merge(working: working, saved: cfg0.profiles)
eq(m.changed, [], "Settings' own save: blank rows aside, nothing differs, nothing merged")
eq(m.profiles[0].lanAccess.includeRoutes, ["corp.example", ""], "the blank row being typed is kept")
m = RoutingSync.merge(working: working, saved: cfg2.profiles)
eq(m.changed, ["p1"], "an MCP save: the changed profile is reported")
eq(m.profiles[0].lanAccess, cfg2.profiles[0].lanAccess, "and takes the saved routing whole")
eq(m.profiles[0].name, "Work", "its other fields stay the working copy's")
eq(m.profiles[1].lanAccess, cfg0.profiles[1].lanAccess, "the unchanged profile keeps its working routing")
var renamed = working
renamed[0].name = "Renamed in Settings"
eq(RoutingSync.merge(working: renamed, saved: cfg2.profiles).profiles[0].name, "Renamed in Settings",
   "a name typed in Settings is not overwritten by a routing merge")
var extra = working
var p3 = Profile(); p3.id = "p3"
extra.append(p3)
eq(RoutingSync.merge(working: extra, saved: cfg2.profiles).profiles.count, 3, "a profile only in Settings stays")

// ── Live-update outcome ────────────────────────────────────────────────────
print("== Live-update outcome ==")
var lprof = cfg0.profiles[0]
lprof.lanAccess.splitMode = .include
let rec = LiveSplit.Record(profileID: "p1", mode: .include, hostRoutes: [:], routes: [], domains: ["corp.example"],
                           localProxy: false)
func outcomeFor(_ p: Profile?, session: SplitMode? = .include, record: LiveSplit.Record? = rec,
                result: (ok: Bool, message: String)? = nil,
                support: Bool = true, transport: Bool = true) -> LiveSplit.Outcome {
    let d = LiveSplit.decide(record: record, sessionMode: session, profile: p, supportCurrent: support, transportLive: transport)
    var addedDomain = false
    var retry = false
    if case .apply(let payload) = d {
        addedDomain = LiveSplit.addsDomain(payload, record: record)
        retry = !(result?.ok ?? false) && LiveSplit.worthRetrying(result?.message ?? "")
    }
    return LiveSplit.outcome(d, result: result, addedDomain: addedDomain, retry: retry,
                             profileID: record?.profileID ?? p?.id, hasSession: session != nil, hasProfile: p != nil)
}
// A list change and a Local network change saved together: applied, and live_update's
// message still carries the reconnect notice for Local network, through the log MCP
// writes wait on.
do {
    var lanRec = rec
    lanRec.localNetwork = false
    var both = lprof
    both.lanAccess.includeRoutes.append("10.9.0.0/16")
    both.lanAccess.autoAddLocalSubnet = true
    let d = LiveSplit.decide(record: lanRec, sessionMode: .include, profile: both, supportCurrent: true, transportLive: true)
    let o = LiveSplit.outcome(d, result: (true, ""), addedDomain: false, retry: false, profileID: "p1",
                              hasSession: true, hasProfile: true,
                              localNetwork: LiveSplit.localNetworkNotice(record: lanRec, profile: both))
    var log = LiveOutcomeLog()
    log.configChanged()
    log.evaluated(seq: log.changeSeq, o, connected: true)
    let view = MCPRoutingTools.liveView(log.status(connected: true, busy: false), profileID: "p1", after: log.changeSeq,
                                        profileName: { _ in nil })
    let live = MCPRoutingTools.liveObject(view)
    eq(live["state"] as? String, "applied", "list + Local network saved together: live_update applied")
    check((live["message"] as? String)?.contains(LiveSplit.localNetworkText(on: true)) == true,
          "list + Local network saved together: live_update's message names the Local network reconnect")
}
var o = outcomeFor(lprof)
eq(o.state, .upToDate, "unchanged list -> up_to_date")
eq(o.message, LiveSplit.upToDateText, "up_to_date message")
var withGitHub = lprof
withGitHub.lanAccess.includeRoutes.append("github.com")
o = outcomeFor(withGitHub, result: (true, ""))
eq(o.state, .applied, "a domain added and applied -> applied")
check(o.message.hasPrefix("Applied to the connected VPN.") && o.message.contains("Connections already open"),
      "applied after adding a domain carries Settings' open-connections hint, without the ✓: \(o.message)")
// What decide sees after that update: the record holds github.com.
var recGitHub = rec
recGitHub.domains = ["corp.example", "github.com"]
eq(outcomeFor(withGitHub, record: recGitHub).state, .upToDate,
   "nothing sent right after an applied update -> up_to_date, never the earlier applied")
var inactiveEdit = withGitHub
inactiveEdit.lanAccess.manualExceptionRoutes.append("10.2.0.0/16")
eq(LiveSplit.decide(record: recGitHub, sessionMode: .include, profile: inactiveEdit, supportCurrent: true,
                    transportLive: true), .none, "an edit to the Exclude list in Include mode sends nothing")
eq(outcomeFor(inactiveEdit, record: recGitHub).state, .upToDate, "so it reports up_to_date")
eq(outcomeFor(inactiveEdit, record: recGitHub).message, LiveSplit.upToDateText, "with the up_to_date text")
var removed = lprof
removed.lanAccess.includeRoutes = []
o = outcomeFor(removed, result: (true, ""))
eq(o.message, "Applied to the connected VPN.", "a removal applied: no hint")
let refusal = LiveSplitExit.text(status: 12)
o = outcomeFor(withGitHub, result: (false, refusal))
eq(o.state, .refused, "the privileged side refused -> refused")
check(o.message.contains(refusal) && !o.message.hasPrefix("⚠"), "refused carries the reason, without the ⚠: \(o.message)")
eq(o.willRetry, true, "refused with exit 12 (lock held) -> will_retry")
eq(outcomeFor(withGitHub, result: (false, "bad route '1'")).willRetry, false, "refused for another reason -> no retry")
var toExclude = lprof
toExclude.lanAccess.splitMode = .exclude
o = outcomeFor(toExclude)
eq(o.state, .needsReconnect, "mode switched while connected -> needs_reconnect")
eq(o.message, LiveSplit.modeSwitchText(session: .include, selected: .exclude), "with Settings' mode-switch text")
var proxyOn = lprof
proxyOn.lanAccess.localProxy.enabled = true
eq(outcomeFor(proxyOn, result: (true, "")).state, .applied, "the proxy switched on in the session's mode -> applied live")
eq(outcomeFor(proxyOn, support: false).state, .needsReconnect, "outdated privileged files -> needs_reconnect")
eq(outcomeFor(proxyOn, support: false).message, LiveSplit.needsUpdateText, "with Settings' update text")
eq(outcomeFor(proxyOn, transport: false).message, LiveSplit.noTransportText, "no privileged path -> its text")
eq(outcomeFor(lprof, record: nil).message, LiveSplit.noRecordText, "a session from before live updates -> its text")
eq(outcomeFor(lprof, session: nil).message, LiveSplit.noSessionText, "no session file -> needs_reconnect, no-session text")
eq(outcomeFor(nil).message, LiveSplit.noProfileText, "the session's profile deleted -> its text")
eq(LiveSplit.Outcome.State.allCases.map { $0.rawValue }, ["applied", "up_to_date", "needs_reconnect", "refused"], "outcome states")
for st in LiveSplit.Outcome.State.allCases.map({ $0.rawValue }) {
    check(MCPLiveStatus.State(rawValue: st) != nil, "outcome state \(st) is an MCP live_update state")
}

// ── live_update view ───────────────────────────────────────────────────────
print("== live_update view ==")
func names(_ id: String) -> String? { ["p1": "Work", "p2": "Home"][id] }
let applied = MCPLiveStatus.Outcome(seq: 5, state: .applied, message: "Applied to the connected VPN.", willRetry: false, profileID: "p1")
var live = MCPLiveStatus(connected: false, busy: false, changeSeq: 5, outcome: nil)
eq(MCPRoutingTools.liveView(live, profileID: "p1", profileName: names).state, .notConnected, "disconnected -> not_connected")
live.busy = true
eq(MCPRoutingTools.liveView(live, profileID: "p1", profileName: names).state, .pending, "connecting -> pending")
live = MCPLiveStatus(connected: true, busy: false, changeSeq: 6, outcome: applied)
eq(MCPRoutingTools.liveView(live, profileID: "p1", profileName: names).state, .pending,
   "an outcome older than the last saved change -> pending")
eq(MCPRoutingTools.liveView(live, profileID: "p1", after: 5, profileName: names).state, .applied,
   "an outcome at the write's change count -> that outcome")
live.changeSeq = 5
eq(MCPRoutingTools.liveView(live, profileID: "p1", profileName: names), applied, "connected, evaluated -> the outcome")
let other = MCPRoutingTools.liveView(live, profileID: "p2", profileName: names)
eq(other.state, .otherProfile, "another profile than the session's -> other_profile")
check(other.message.contains("‘Work’"), "other_profile names the session's profile: \(other.message)")
// A write that changed nothing: the latest outcome is an earlier change's, never this call's.
print("== live_update view of a write that changed nothing ==")
func unchanged(_ l: MCPLiveStatus, _ id: String = "p1") -> MCPLiveStatus.Outcome {
    MCPRoutingTools.unchangedView(l, profileID: id, profileName: names)
}
let nu = MCPRoutingTools.unchangedText
var u = unchanged(live)
eq(u.state, .upToDate, "right after an applied write, a no-op write -> up_to_date, not applied")
eq(u.message, nu + " The connected VPN already has the saved settings.", "and says that this call changed nothing")
check(!u.message.contains("Applied"), "and never echoes the earlier Applied")
eq(u.seq, live.changeSeq, "at the current change count")
u = unchanged(MCPLiveStatus(connected: true, busy: false, changeSeq: 5,
                            outcome: .init(seq: 5, state: .upToDate, message: LiveSplit.upToDateText, willRetry: false, profileID: "p1")))
eq(u.state, .upToDate, "after an up_to_date evaluation -> up_to_date")
check(u.message.hasPrefix(nu), "with the no-change text")
u = unchanged(MCPLiveStatus(connected: true, busy: false, changeSeq: 6, outcome: applied))
eq(u.state, .pending, "an earlier change still being evaluated -> pending")
eq(u.message, nu + " An earlier change is still being applied; call get_routing in a few seconds to see its outcome.",
   "and the pending is the earlier change's, not this call's")
check(!u.message.contains("The change is still"), "no 'The change is still being applied'")
u = unchanged(MCPLiveStatus(connected: true, busy: true, changeSeq: 5, outcome: applied))
eq(u.state, .pending, "connecting -> pending")
check(u.message.hasPrefix(nu + " AnywayConnect is connecting"), "with the no-change text first: \(u.message)")
u = unchanged(MCPLiveStatus(connected: false, busy: false, changeSeq: 5, outcome: nil))
eq(u.state, .notConnected, "disconnected -> not_connected")
eq(u.message, nu + " Not connected. The saved settings take effect on the next connect.", "not_connected text")
let refusedO = MCPLiveStatus.Outcome(seq: 5, state: .refused, message: "Couldn't apply: x", willRetry: true, profileID: "p1")
u = unchanged(MCPLiveStatus(connected: true, busy: false, changeSeq: 5, outcome: refusedO))
eq(u.state, .refused, "a standing refusal stays refused (the live state)")
eq(u.willRetry, true, "with its retry")
eq(u.message, nu + " Couldn't apply: x", "behind the no-change text")
let needsO = MCPLiveStatus.Outcome(seq: 5, state: .needsReconnect, message: "Reconnect.", willRetry: false, profileID: "p1")
u = unchanged(MCPLiveStatus(connected: true, busy: false, changeSeq: 5, outcome: needsO))
eq(u.state, .needsReconnect, "needs_reconnect stays needs_reconnect")
eq(u.message, nu + " Reconnect.", "behind the no-change text")
u = unchanged(live, "p2")
eq(u.state, .otherProfile, "another profile than the session's -> other_profile")
check(u.message.hasPrefix(nu) && u.message.contains("‘Work’"), "with the no-change text and the session's name")
var lo = MCPRoutingTools.liveObject(.init(seq: 1, state: .needsReconnect, message: "m", willRetry: false, profileID: nil))
eq(lo["reconnect_required"] as? Bool, true, "needs_reconnect -> reconnect_required true")
check(lo["session_profile_id"] is NSNull, "no session profile -> null")
lo = MCPRoutingTools.liveObject(applied)
eq(lo["reconnect_required"] as? Bool, false, "applied -> reconnect_required false")

// ── Live-update timing ─────────────────────────────────────────────────────
// The app's own pieces on a fake clock: LiveSplitScheduler decides when, the evaluation
// reads LiveOutcomeLog's count with the config at its start as AppDelegate does,
// LiveSplit.decide and .outcome say what, and liveView is what an MCP write's wait
// sees. Only the privileged update is simulated: it succeeds after `applyTime`.
print("== Live-update timing ==")
final class FakeClock {
    var now: TimeInterval = 0
    private var timers: [(at: TimeInterval, id: Int, block: () -> Void)] = []
    private var nextID = 0
    func schedule(_ d: TimeInterval, _ b: @escaping () -> Void) -> () -> Void {
        nextID += 1
        let id = nextID
        timers.append((now + d, id, b))
        return { [weak self] in self?.timers.removeAll { $0.id == id } }
    }
    func advance(to t: TimeInterval) {
        while let next = timers.filter({ $0.at <= t }).min(by: { ($0.at, $0.id) < ($1.at, $1.id) }) {
            timers.removeAll { $0.id == next.id }
            now = next.at
            next.block()
        }
        now = t
    }
}
final class LiveSim {
    let clock = FakeClock()
    var log = LiveOutcomeLog()
    var profile: Profile
    var record: LiveSplit.Record
    var applyTime: TimeInterval = 0.5
    var starts: [(at: TimeInterval, seq: Int)] = []
    var connected = true
    lazy var scheduler = LiveSplitScheduler(
        schedule: { [unowned self] d, b in self.clock.schedule(d, b) },
        evaluate: { [unowned self] force, done in self.evaluate(force: force, done: done) })
    init(_ p: Profile, _ r: LiveSplit.Record) { profile = p; record = r }
    func evaluate(force: Bool, done: @escaping (Bool) -> Void) {
        let seq = log.changeSeq
        starts.append((clock.now, seq))
        let d = LiveSplit.decide(record: record, sessionMode: record.mode, profile: profile,
                                 supportCurrent: true, transportLive: true, force: force)
        var result: (ok: Bool, message: String)?
        var addedDomain = false
        var took: TimeInterval = 0
        var payload: SplitPayload?
        if case .apply(let p) = d {
            addedDomain = LiveSplit.addsDomain(p, record: record)
            result = (true, "")
            took = applyTime
            payload = p
        }
        let o = LiveSplit.outcome(d, result: result, addedDomain: addedDomain, retry: false,
                                  profileID: record.profileID, hasSession: true, hasProfile: true)
        _ = clock.schedule(took) { [unowned self] in
            if let p = payload { self.record.routes = p.routes; self.record.domains = p.domains; self.record.localProxy = p.localProxy }
            self.log.evaluated(seq: seq, o, connected: self.connected)
            done(false)
        }
    }
    /// ConfigStore.update, then AppDelegate.configDidChange. Returns the write's count.
    func save(_ change: (inout LANAccess) -> Void) -> Int {
        change(&profile.lanAccess)
        log.configChanged()
        scheduler.listChanged()
        return log.changeSeq
    }
    func state(after: Int?) -> MCPLiveStatus.State {
        MCPRoutingTools.liveView(log.status(connected: connected, busy: false), profileID: profile.id, after: after,
                                 profileName: { _ in nil }).state
    }
}
let sim = LiveSim(lprof, rec)
sim.scheduler.refreshed(ready: true, disconnected: false, ownerLost: false)
sim.clock.advance(to: 2)
eq(sim.starts.map { $0.seq }, [0], "the connect-complete evaluation runs once, 1 s after ready")
eq(sim.state(after: nil), .upToDate, "and finds the session up to date")
let w1 = sim.save { $0.includeRoutes.append("github.com") }
sim.clock.advance(to: 2.9)
eq(sim.state(after: w1), .pending, "a write, before the 1 s debounce: pending")
sim.clock.advance(to: 3.2)
eq(sim.starts.last?.seq, w1, "the evaluation starts 1 s after the save, at the write's count")
eq(sim.state(after: w1), .pending, "while the update runs: pending")
sim.clock.advance(to: 3.5)
eq(sim.state(after: w1), .applied, "once it is done: applied, 1.5 s after the write")
eq(sim.record.domains, ["corp.example", "github.com"], "and the record holds the new list")
let w2 = sim.save { $0.manualExceptionRoutes.append("10.2.0.0/16") }
sim.clock.advance(to: 4.6)
eq(sim.state(after: w2), .upToDate, "an edit to the inactive Exclude list right after: up_to_date, not the applied before it")
// Two saves within one debounce: one evaluation answers both.
let w3 = sim.save { $0.includeRoutes.append("a.example") }
sim.clock.advance(to: 5.0)
let w4 = sim.save { $0.includeRoutes.append("b.example") }
let n = sim.starts.count
sim.clock.advance(to: 6.6)
eq(sim.starts.count, n + 1, "two saves 0.4 s apart: one evaluation")
eq([sim.state(after: w3), sim.state(after: w4)], [.applied, .applied], "and it answers both writes")
// A write during a running update waits for it, then another full debounce.
sim.applyTime = 4
let w5 = sim.save { $0.includeRoutes.append("c.example") }      // t = 6.6
sim.clock.advance(to: 7.7)                                       // the update for w5 runs 7.6 – 11.6
let w6 = sim.save { $0.includeRoutes.append("d.example") }      // t = 7.7, waits until 14.7
sim.clock.advance(to: 11.6)
eq(sim.state(after: w5), .applied, "the earlier write: applied when its update ends")
eq(sim.state(after: w6), .pending, "the write that landed during it: still pending (its change came after the count)")
sim.clock.advance(to: 12.5)
eq(sim.starts.last.map { [$0.at, Double($0.seq)] }, [7.6, Double(w5)],
   "nothing new starts within the debounce after the update")
sim.clock.advance(to: 12.6)
eq(sim.starts.last?.seq, w6, "the next evaluation starts 1 s after the update ends, at the later write's count")
sim.clock.advance(to: 14.7)
eq(sim.state(after: w6), .pending, "so at the write's 7 s deadline it is still pending")
sim.clock.advance(to: 16.6)
eq(sim.state(after: w6), .applied, "and get_routing shows applied once that update ends (8.9 s after the write)")
eq(sim.record.domains.suffix(2), ["c.example", "d.example"], "with both entries applied")
sim.connected = false
sim.log.disconnected()
eq(sim.state(after: nil), .notConnected, "disconnected: not_connected, the outcome dropped")
sim.connected = true
eq(sim.log.latest == nil, true, "and nothing is left to report on the next connect")
// ── Result shapes ──────────────────────────────────────────────────────────
print("== Result shapes ==")
let srText = """
anyway-server-routes 1
session 4242 utun11 include 1700000000
gateway 13.215.245.246
dns 172.17.192.154
domain corp.example
inc4 10.0.0.0/8 overridden-by-list
exc4 52.84.0.0/15 dropped-include-mode
exc4 invalid dropped-include-mode
inc6 fd00::/8 dropped-include-mode
exc6 2600:1f00::/24 applied

"""
let sr = ServerRoutes.parseServerRoutes(srText).map(MCPServerRoutes.init)
eq(sr?.entries.map { "\($0.direction)/\($0.family)/\($0.range)/\($0.status)" },
   ["vpn/ipv4/10.0.0.0/8/overridden-by-list", "direct/ipv4/52.84.0.0/15/dropped-include-mode",
    "direct/ipv4/invalid/dropped-include-mode", "vpn/ipv6/fd00::/8/dropped-include-mode",
    "direct/ipv6/2600:1f00::/24/applied"], "server routes: direction, family, range and status from the report")
let summaryObj = MCPRoutingTools.serverRoutesObject(sr, full: false)
eq(summaryObj["counts"] as? [String: Int], ["ipv4_vpn": 1, "ipv4_direct": 2, "ipv6_vpn": 1, "ipv6_direct": 1, "applied": 1,
                                            "dropped_include_mode": 3, "overridden_by_list": 1, "invalid": 1],
   "server routes: counts")
check(summaryObj["entries"] == nil, "server routes: no entries unless asked")
eq((MCPRoutingTools.serverRoutesObject(sr, full: true)["entries"] as? [Any])?.count, 5, "server routes: every entry when asked")
eq(MCPRoutingTools.serverRoutesObject(nil, full: true) as? [String: Bool], ["available": false], "no session -> available false")
let gr = MCPRoutingTools.routingResult(id: "p1", name: "Work", active: true, settings: s0,
                                       live: MCPRoutingTools.liveView(live, profileID: "p1", profileName: names),
                                       serverRoutes: sr, full: true)
matchesOutput("get_routing", gr, "get_routing with server routes")
matchesOutput("get_routing", MCPRoutingTools.routingResult(id: "p1", name: "Work", active: false, settings: s0,
    live: applied, serverRoutes: nil, full: false), "get_routing without a session")
eq(gr["max_entries_per_list"] as? Int, 512, "get_routing: max_entries_per_list 512")
// session_routes: Status ▸ Routes with its two times, ISO 8601.
let srRows = [
    MCPSessionRoute(destination: "52.20.0.1/32", path: "vpn", owner: "corp.example (wiki.corp.example)", state: "in_place",
                    added: Date(timeIntervalSince1970: 1_790_000_100), addedSource: "first_answer",
                    lastAnswer: Date(timeIntervalSince1970: 1_790_000_400)),
    MCPSessionRoute(destination: "10.0.0.0/8", path: "vpn", owner: "Server", state: "unknown",
                    added: nil, addedSource: "unrecorded", lastAnswer: nil),
]
eq(MCPRoutingTools.isoTime(Date(timeIntervalSince1970: 1_790_000_100)), "2026-09-21T14:15:00Z", "times are ISO 8601, UTC")
let srFull = MCPRoutingTools.sessionRoutesObject(srRows, full: true)
let srE = srFull["entries"] as? [[String: Any]] ?? []
check(srFull["available"] as? Bool == true && srFull["count"] as? Int == 2 && srE.count == 2, "session_routes: available, count, entries")
check(srE.first?["added"] as? String == "2026-09-21T14:15:00Z" && srE.first?["last_answer"] as? String == "2026-09-21T14:20:00Z"
      && srE.first?["added_source"] as? String == "first_answer", "a domain route: added and last_answer")
check(srE.last?["added"] is NSNull && srE.last?["last_answer"] is NSNull, "unrecorded: null times")
eq(Set(srE.first.map { Array($0.keys) } ?? []), ["destination", "path", "owner", "state", "added", "added_source", "last_answer"],
   "session_routes entry keys")
check(MCPRoutingTools.sessionRoutesObject(srRows, full: false)["entries"] == nil, "session_routes: no entries unless asked")
eq(MCPRoutingTools.sessionRoutesObject(nil, full: true) as? [String: Bool], ["available": false],
   "no session (or another profile's): available false")
matchesOutput("get_routing", MCPRoutingTools.routingResult(id: "p1", name: "Work", active: true, settings: s0,
    live: applied, serverRoutes: sr, full: true, sessionRoutes: srRows, fullSessionRoutes: true),
    "get_routing with session routes")
eq(inputProps("get_routing")["include_session_routes"].flatMap { ($0 as? [String: Any])?["type"] as? String }, "boolean",
   "get_routing: include_session_routes is a boolean")
func writeShape(_ tool: String, _ e: MCPRoutingEdit) {
    guard let r = edit(e) else { check(false, "\(tool): edit failed"); return }
    var o = MCPRoutingTools.writeResult(e, r, before: base, id: "p1", name: "Work", active: true)
    o["live_update"] = MCPRoutingTools.liveObject(applied)
    o["message"] = MCPRoutingTools.summary(e, r, profileName: "Work") + " " + applied.message
    matchesOutput(tool, o, tool)
}
writeShape("add_routing_entries", .add(entries: ["github.com", "corp.example"], mode: nil))
writeShape("remove_routing_entries", .remove(entries: ["corp.example", "x.example"], mode: .include))
writeShape("set_routing_mode", .setMode(.exclude))
writeShape("set_local_vpn_proxy", .setProxy(true))
let addR = edit(.add(entries: ["github.com", "corp.example"], mode: nil))!
eq(MCPRoutingTools.summary(.add(entries: [], mode: nil), addR, profileName: "Work"),
   "Added github.com to the Include list of ‘Work’. Already in the Include list of ‘Work’: corp.example.", "add summary")
let hint = "‘Work’ uses Include mode, so its Exclude list has no effect until the profile is switched to Exclude mode (set_routing_mode)."
let inactiveAdd = edit(.add(entries: ["10.2.0.0/16"], mode: .exclude))!
eq(MCPRoutingTools.summary(.add(entries: [], mode: .exclude), inactiveAdd, profileName: "Work"),
   "Added 10.2.0.0/16 to the Exclude list of ‘Work’. " + hint, "add to the other mode's list: the hint follows")
let inactiveRemove = edit(.remove(entries: ["192.168.1.0/24", "nope.example"], mode: .exclude))!
eq(MCPRoutingTools.summary(.remove(entries: [], mode: .exclude), inactiveRemove, profileName: "Work"),
   "Removed 192.168.1.0/24 from the Exclude list of ‘Work’. Not in the Exclude list of ‘Work’: nope.example. " + hint,
   "remove from the other mode's list: the hint follows")
let inactiveDup = edit(.add(entries: ["192.168.1.0/24"], mode: .exclude))!
check(MCPRoutingTools.summary(.add(entries: [], mode: .exclude), inactiveDup, profileName: "Work").hasSuffix(hint),
      "already listed in the other mode's list: still hinted")
eq(MCPRoutingTools.inactiveListHint(edit(.add(entries: ["a.example"], mode: .include))!, profile: "‘Work’"), nil,
   "an explicit mode naming the current one: no hint")
eq(MCPRoutingTools.inactiveListHint(addR, profile: "‘Work’"), nil, "the default list: no hint")
eq(MCPRoutingTools.inactiveListHint(edit(.setMode(.exclude))!, profile: "‘Work’"), nil, "a mode switch: no hint")
var exBase = base
exBase.mode = .exclude
eq(MCPRoutingTools.inactiveListHint(edit(.add(entries: ["a.example"], mode: .include), exBase)!, profile: "‘Work’"),
   "‘Work’ uses Exclude mode, so its Include list has no effect until the profile is switched to Include mode (set_routing_mode).",
   "an Exclude-mode profile's Include list: the hint names both modes")
func listActive(_ e: MCPRoutingEdit, _ b: MCPRoutingSettings = base) -> Bool? {
    edit(e, b).flatMap { MCPRoutingTools.writeResult(e, $0, before: b, id: "p1", name: "Work", active: true)["list_active"] as? Bool }
}
eq(listActive(.add(entries: ["a.example"], mode: nil)), true, "list_active: the default list is the active one")
eq(listActive(.add(entries: ["10.2.0.0/16"], mode: .exclude)), false, "list_active: false for the other mode's list")
eq(listActive(.remove(entries: ["192.168.1.0/24"], mode: .exclude)), false, "list_active: a remove from the other list too")
eq(listActive(.remove(entries: ["a.example"], mode: .exclude), exBase), true, "list_active: an Exclude-mode profile's Exclude list")
let modeR = edit(.setMode(.exclude))!
let modeObj = MCPRoutingTools.writeResult(.setMode(.exclude), modeR, before: base, id: "p1", name: "Work", active: true)
eq([modeObj["mode"] as? String, modeObj["previous_mode"] as? String], ["exclude", "include"], "set_routing_mode: mode and previous_mode")
eq(MCPRoutingTools.quoted("a\nb" + String(repeating: "x", count: 100)).count, 80, "echoed values: one line, at most 80 characters")
check(!MCPRoutingTools.quoted("a\nb").contains("\n"), "echoed values carry no newline")

// ── Proxy rule tools ───────────────────────────────────────────────────────
print("== Proxy rule tools: schemas ==")
func annot(_ name: String) -> [Bool?] {
    let a = toolsByName[name]?["annotations"] as? [String: Any] ?? [:]
    return ["readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"].map { a[$0] as? Bool }
}
eq(annot("get_proxy_rules"), [true, false, true, false], "get_proxy_rules annotations (D6)")
eq(annot("add_proxy_rules"), [false, false, true, false], "add_proxy_rules annotations (D6)")
eq(annot("remove_proxy_rules"), [false, true, true, false], "remove_proxy_rules annotations (D6)")
eq(annot("move_proxy_rule"), [false, false, true, false], "move_proxy_rule annotations (D6)")
eq(annot("set_proxy_default_action"), [false, true, true, false], "set_proxy_default_action annotations (D6)")
for name in proxyRuleTools {
    let t = toolsByName[name] ?? [:]
    let cat = name == "get_proxy_rules" ? "read" : "settings"
    eq((t["_meta"] as? [String: String]) ?? [:], [kMCPMetaCategoryKey: cat], "\(name): _meta category \(cat)")
}
func required(_ name: String) -> [String] {
    ((toolsByName[name]?["inputSchema"] as? [String: Any])?["required"] as? [String]) ?? ["?"]
}
eq(required("get_proxy_rules"), [], "get_proxy_rules: nothing required")
eq(Set(inputProps("get_proxy_rules").keys), ["profile"], "get_proxy_rules: only profile")
eq(required("add_proxy_rules"), ["rules"], "add_proxy_rules: rules required")
eq(Set(inputProps("add_proxy_rules").keys), ["profile", "rules"], "add_proxy_rules: profile and rules")
let rulesIn = inputProps("add_proxy_rules")["rules"] as? [String: Any] ?? [:]
let ruleItem = rulesIn["items"] as? [String: Any] ?? [:]
eq([rulesIn["minItems"] as? Int, rulesIn["maxItems"] as? Int], [1, 20], "add_proxy_rules: 1...20 rules")
eq(ruleItem["required"] as? [String], ["pattern", "action"], "a rule needs pattern and action")
eq(ruleItem["additionalProperties"] as? Bool, false, "and nothing else")
eq(((ruleItem["properties"] as? [String: Any])?["pattern"] as? [String: Any])?["maxLength"] as? Int, 255, "a rule's pattern: at most 255")
eq(((ruleItem["properties"] as? [String: Any])?["action"] as? [String: Any])?["enum"] as? [String], ["proxy", "direct"],
   "a rule's action: proxy or direct")
eq(required("remove_proxy_rules"), ["patterns"], "remove_proxy_rules: patterns required")
let patIn = inputProps("remove_proxy_rules")["patterns"] as? [String: Any] ?? [:]
eq([patIn["minItems"] as? Int, patIn["maxItems"] as? Int, (patIn["items"] as? [String: Any])?["maxLength"] as? Int],
   [1, 20, 255], "remove_proxy_rules: patterns bounds as entries")
eq(required("move_proxy_rule"), ["pattern", "to"], "move_proxy_rule: pattern and to required")
let toIn = inputProps("move_proxy_rule")["to"] as? [String: Any] ?? [:]
eq([toIn["type"] as? String, "\(toIn["minimum"] ?? "")", "\(toIn["maximum"] ?? "")"], ["integer", "0", "511"],
   "move_proxy_rule: to is an integer 0...511")
eq(required("set_proxy_default_action"), ["action"], "set_proxy_default_action: action required")
eq((inputProps("set_proxy_default_action")["action"] as? [String: Any])?["enum"] as? [String], ["proxy", "direct"],
   "set_proxy_default_action: action enum")
check(MCPCore.instructions.contains("get_proxy_rules") && MCPCore.instructions.contains("set_proxy_default_action")
      && MCPCore.instructions.contains("never touch the tunnel"), "the instructions mention the proxy rule tools")
// Intent to action, per mode: "through the VPN" is an add in include mode and a remove in
// exclude mode; "direct" the other way round. A client told only the definitions tends to
// add to whichever list is current, which does the opposite in exclude mode.
let ins = MCPCore.instructions
check(ins.contains("Only the list of a profile's current mode routes anything"), "the instructions: only the current mode's list routes")
check(ins.contains("in include mode add it to the include list") && ins.contains("unless an exclude entry covers it, so remove that entry")
      && ins.contains("in exclude mode add it to the exclude list") && ins.contains("include mode remove the include entry that covers it"),
      "the instructions: what to do for VPN and for direct, in each mode")
check(ins.contains("Call get_routing first"), "the instructions: read the mode first")
for name in proxyRuleTools {
    check(((toolsByName[name]?["description"] as? String) ?? "").contains("Local VPN proxy"), "\(name): description names the Local VPN proxy")
}
eq(MCPArgs.proxyRulePositionRange.upperBound, ProxyRules.maxRules - 1, "the position range ends at maxRules - 1")
eq(MCPArgs.proxyRulePositionRange.upperBound, SplitTunnelRules.maxEntriesPerList - 1, "and at maxEntriesPerList - 1")
eq(MCPArgs.proxyActions, [ProxyAction.proxy.rawValue, ProxyAction.direct.rawValue], "proxyActions are ProxyAction's raw values")

print("== Proxy rule tools: arguments ==")
let rp = ["pattern": "a.example", "action": "proxy"]
eq(argOK(.getProxyRules, [:]), .getProxyRules(profile: nil), "get_proxy_rules {}")
eq(argOK(.getProxyRules, ["profile": "Work"]), .getProxyRules(profile: "Work"), "get_proxy_rules with profile")
eq(argErr(.getProxyRules, ["mode": "include"])?.message, "unknown argument 'mode'", "get_proxy_rules: an unknown key")
eq(argErr(.getProxyRules, ["profile": ""])?.field, "profile", "get_proxy_rules: an empty profile")
eq(argOK(.addProxyRules, ["rules": [rp, ["pattern": "10.0.0.0/8", "action": "direct"]]]),
   .addProxyRules(profile: nil, rules: [MCPProxyRuleArg(pattern: "a.example", action: "proxy"),
                                        MCPProxyRuleArg(pattern: "10.0.0.0/8", action: "direct")]), "add_proxy_rules: two rules")
eq(argErr(.addProxyRules, [:])?.message, "rules is required", "add_proxy_rules: rules missing")
eq(argErr(.addProxyRules, ["rules": [rp], "entries": ["x"]])?.message, "unknown argument 'entries'", "add_proxy_rules: an unknown key")
eq(argErr(.addProxyRules, ["rules": rp])?.message, "rules must be an array of objects with pattern and action", "rules as an object")
eq(argErr(.addProxyRules, ["rules": ["a.example"]])?.message, "rules must be an array of objects with pattern and action",
   "rules holding a string")
eq(argErr(.addProxyRules, ["rules": [[String: String]]()])?.message, "rules must hold 1 to 20 items", "no rules")
eq(argErr(.addProxyRules, ["rules": Array(repeating: rp, count: 21)])?.message, "rules must hold 1 to 20 items", "21 rules")
check(argOK(.addProxyRules, ["rules": Array(repeating: rp, count: 20)]) != nil, "20 rules accepted")
eq(argErr(.addProxyRules, ["rules": [["pattern": "a.example", "action": "proxy", "note": "x"]]])?.message,
   "each rule needs exactly pattern and action", "a rule with an extra key")
eq(argErr(.addProxyRules, ["rules": [["pattern": "a.example"]]])?.message, "each rule needs exactly pattern and action",
   "a rule without an action")
eq(argErr(.addProxyRules, ["rules": [["action": "proxy"]]])?.message, "each rule needs exactly pattern and action",
   "a rule without a pattern")
eq(argErr(.addProxyRules, ["rules": [["pattern": "a.example", "action": "vpn"]]])?.message, "action must be \"proxy\" or \"direct\"",
   "a bad action")
eq(argErr(.addProxyRules, ["rules": [["pattern": "a.example", "action": "Proxy"]]])?.field, "action", "action is case-sensitive")
eq(argErr(.addProxyRules, ["rules": [["pattern": "a.example", "action": T]]])?.field, "action", "action true")
eq(argErr(.addProxyRules, ["rules": [["pattern": "", "action": "proxy"]]])?.message, "a pattern must not be empty", "an empty pattern")
eq(argErr(.addProxyRules, ["rules": [["pattern": String(repeating: "a", count: 256), "action": "proxy"]]])?.message,
   "a pattern must be at most 255 characters", "a 256-character pattern")
eq(argErr(.addProxyRules, ["rules": [["pattern": String(repeating: "é", count: 151), "action": "proxy"]]])?.message,
   "a pattern must be at most 300 bytes", "a 302-byte pattern")
eq(argErr(.addProxyRules, ["rules": [["pattern": "a.example\t", "action": "proxy"]]])?.message,
   "a pattern must not contain control characters", "a tab in a pattern")
eq(argErr(.addProxyRules, ["rules": [["pattern": 5, "action": "proxy"]]])?.field, "rules", "a number as a pattern")
eq(argOK(.removeProxyRules, ["patterns": ["a.example"], "profile": "p1"]), .removeProxyRules(profile: "p1", patterns: ["a.example"]),
   "remove_proxy_rules with every argument")
eq(argErr(.removeProxyRules, [:])?.message, "patterns is required", "patterns missing")
eq(argErr(.removeProxyRules, ["patterns": "a.example"])?.message, "patterns must be an array of strings", "patterns as a string")
eq(argErr(.removeProxyRules, ["patterns": [1]])?.message, "patterns must be an array of strings", "a number in patterns")
eq(argErr(.removeProxyRules, ["patterns": [String]()])?.message, "patterns must hold 1 to 20 items", "no patterns")
eq(argErr(.removeProxyRules, ["patterns": Array(repeating: "a.example", count: 21)])?.message, "patterns must hold 1 to 20 items",
   "21 patterns")
eq(argErr(.removeProxyRules, ["patterns": [""]])?.message, "a pattern must not be empty", "an empty pattern to remove")
eq(argErr(.removeProxyRules, ["patterns": ["a\u{7F}"]])?.field, "patterns", "DEL in a pattern to remove")
eq(argErr(.removeProxyRules, ["entries": ["a.example"]])?.message, "unknown argument 'entries'", "remove_proxy_rules takes no entries")
eq(argOK(.moveProxyRule, ["pattern": "a.example", "to": 0]), .moveProxyRule(profile: nil, pattern: "a.example", to: 0), "move to 0")
eq(argOK(.moveProxyRule, ["pattern": "a.example", "to": 511]), .moveProxyRule(profile: nil, pattern: "a.example", to: 511), "move to 511")
eq(argErr(.moveProxyRule, ["to": 0])?.message, "pattern is required", "move without pattern")
eq(argErr(.moveProxyRule, ["pattern": "a.example"])?.message, "to is required", "move without to")
eq(argErr(.moveProxyRule, ["pattern": 1, "to": 0])?.message, "pattern must be a string", "a number as pattern")
eq(argErr(.moveProxyRule, ["pattern": "", "to": 0])?.message, "a pattern must not be empty", "an empty pattern to move")
eq(argErr(.moveProxyRule, ["pattern": String(repeating: "a", count: 256), "to": 0])?.field, "pattern", "an overlong pattern to move")
for bad: Any in [-1, 512, "1", 1.5, T] {
    eq(argErr(.moveProxyRule, ["pattern": "a.example", "to": bad])?.message, "to must be an integer from 0 to 511", "to \(bad) -> refused")
}
eq(argErr(.moveProxyRule, ["pattern": "a.example", "to": 0, "from": 1])?.message, "unknown argument 'from'", "move takes no from")
eq(argOK(.setProxyDefaultAction, ["action": "direct"]), .setProxyDefaultAction(profile: nil, action: "direct"), "default direct")
eq(argOK(.setProxyDefaultAction, ["action": "proxy", "profile": "p"]), .setProxyDefaultAction(profile: "p", action: "proxy"),
   "default proxy with profile")
eq(argErr(.setProxyDefaultAction, [:])?.message, "action is required", "default without action")
eq(argErr(.setProxyDefaultAction, ["action": "DIRECT"])?.message, "action must be \"proxy\" or \"direct\"", "default DIRECT")
eq(argErr(.setProxyDefaultAction, ["action": 1])?.field, "action", "default 1")
eq(argErr(.setProxyDefaultAction, ["action": "proxy", "enabled": T])?.message, "unknown argument 'enabled'", "default takes no enabled")
for c in [MCPCall.getProxyRules(profile: nil), .getProxyRules(profile: "Work"),
          .addProxyRules(profile: "p", rules: [MCPProxyRuleArg(pattern: "a.example", action: "proxy"),
                                               MCPProxyRuleArg(pattern: "10.0.0.0/8", action: "direct")]),
          .removeProxyRules(profile: nil, patterns: ["a.example"]),
          .moveProxyRule(profile: "p", pattern: "a.example", to: 3),
          .setProxyDefaultAction(profile: nil, action: "proxy")] {
    let back = MCPWire.encodeRequest(c).flatMap { d -> MCPCall? in
        var line = d; line.removeLast()
        return try? MCPWire.parseRequest(line).get()
    }
    eq(back, c, "wire round trip: \(c.op.rawValue)")
}
let worstRules = MCPCall.addProxyRules(profile: String(repeating: "\"", count: 200),
    rules: Array(repeating: MCPProxyRuleArg(pattern: String(repeating: "\"", count: 255), action: "direct"), count: 20))
check((MCPWire.encodeRequest(worstRules)?.count ?? .max) <= kMCPMaxRequestBytes,
      "20 rules of 255 escaped characters plus a 200-character profile fit kMCPMaxRequestBytes (\(MCPWire.encodeRequest(worstRules)?.count ?? -1) bytes)")

print("== Proxy rule tools: edits ==")
func pr2(_ p: String, _ a: ProxyAction) -> ProxyRule { ProxyRule(pattern: p, action: a) }
var pbase = base
pbase.proxyEnabled = true
pbase.proxyRules = [pr2("a.example", .proxy), pr2("10.0.0.0/8", .direct), pr2("b.example", .direct)]
func pedit(_ e: MCPProxyRuleEdit, _ s: MCPRoutingSettings = pbase) -> MCPProxyRuleEditResult? {
    try? MCPProxyRuleEditor.apply(e, to: s).get()
}
func peditErr(_ e: MCPProxyRuleEdit, _ s: MCPRoutingSettings = pbase) -> MCPWireError? {
    if case .failure(let x) = MCPProxyRuleEditor.apply(e, to: s) { return x }
    return nil
}
var pr = pedit(.add([pr2(" c.example ", .proxy), pr2("192.168.0.0/16", .direct)]))
eq(pr?.settings.proxyRules, pbase.proxyRules + [pr2("c.example", .proxy), pr2("192.168.0.0/16", .direct)],
   "add: appended in order, trimmed")
eq(pr?.added, [pr2("c.example", .proxy), pr2("192.168.0.0/16", .direct)], "add: reports what it added")
eq(pr?.changed, true, "add: changed")
eq(pr?.settings.include, pbase.include, "add: the routing lists untouched")
eq(pr?.settings.exclude, pbase.exclude, "add: the Exclude list untouched")
pr = pedit(.add([pr2("*.a.example", .direct), pr2(".A.example", .proxy), pr2("10.1.2.3/8", .proxy)]))
eq(pr?.changed, false, "add: x, *.x and .x are the same rule")
eq(pr?.alreadyListed, [pr2("a.example", .proxy), pr2("a.example", .proxy), pr2("10.0.0.0/8", .direct)],
   "add: already_listed holds the stored rules, actions unchanged")
eq(pr?.settings.proxyRules, pbase.proxyRules, "add: nothing changes for already listed patterns")
pr = pedit(.add([pr2("d.example", .proxy), pr2("*.d.example", .direct)]))
eq(pr?.added, [pr2("d.example", .proxy)], "add: a duplicate within one call is added once")
eq(pr?.alreadyListed, [pr2("d.example", .proxy)], "add: and reported with the rule added earlier in the call")
let pbad = peditErr(.add([pr2("ok.example", .proxy), pr2("fd00::/8", .direct), pr2("a.*.b", .proxy)]))
eq(pbad?.code, "invalid_entry", "add: one invalid pattern refuses the call")
eq(pbad?.message, "Nothing was changed. 'fd00::/8': \(SplitEntryError.ipv6.message) 'a.*.b': \(SplitEntryError.badWildcard.message)",
   "add: the message names every bad pattern with Settings' reason")
var pfull = pbase
pfull.proxyRules = (0..<511).map { pr2("10.\($0 / 256).\($0 % 256).0/24", .proxy) }
eq(pedit(.add([pr2("a.example", .proxy)]), pfull)?.settings.proxyRules.count, 512, "add: up to 512 rules")
let pfullErr = peditErr(.add([pr2("a.example", .proxy), pr2("b.example", .proxy)]), pfull)
eq(pfullErr?.code, "list_full", "add: past 512 -> list_full")
eq(pfullErr?.message, "The proxy rule list holds at most 512 rules. It has 511, and this would add 2. Nothing was changed.",
   "list_full message")
eq(pedit(.add([pr2("10.0.0.0/24", .direct)]), pfull)?.changed, false, "a full list still reports an already listed pattern")
pr = pedit(.remove(["*.A.example", "nope.example"]))
eq(pr?.settings.proxyRules, [pr2("10.0.0.0/8", .direct), pr2("b.example", .direct)], "remove: by the same domain written another way")
eq(pr?.removed, [pr2("a.example", .proxy)], "remove: reports the stored rule")
eq(pr?.notFound, ["nope.example"], "remove: reports what was not listed")
eq(pr?.changed, true, "remove: changed")
var podd = pbase
podd.proxyRules = [pr2("a.example", .proxy), pr2("not a domain", .direct), pr2("*.a.example", .direct)]
eq(pedit(.remove(["a.example"]), podd)?.removed, [pr2("a.example", .proxy), pr2("*.a.example", .direct)],
   "remove: every form of the domain goes")
eq(pedit(.remove([" not a domain "]), podd)?.settings.proxyRules, [pr2("a.example", .proxy), pr2("*.a.example", .direct)],
   "remove: an invalid stored pattern goes by its exact (trimmed) text")
eq(pedit(.remove(["10.1.0.0/8"]))?.removed, [pr2("10.0.0.0/8", .direct)], "remove: a network written another way")
eq(pedit(.remove(["x.example"]))?.changed, false, "remove of nothing listed: not changed")
pr = pedit(.move(pattern: "b.example", to: 0))
eq(pr?.settings.proxyRules, [pr2("b.example", .direct), pr2("a.example", .proxy), pr2("10.0.0.0/8", .direct)], "move: to the top")
eq([pr?.from, pr?.to], [2, 0], "move: from and to")
eq(pr?.changed, true, "move: changed")
pr = pedit(.move(pattern: "*.a.example", to: 2))
eq(pr?.settings.proxyRules, [pr2("10.0.0.0/8", .direct), pr2("b.example", .direct), pr2("a.example", .proxy)],
   "move: by match key, to the end (the final list's index)")
pr = pedit(.move(pattern: "a.example", to: 0))
eq(pr?.changed, false, "move: to its own index is not a change")
eq(pr?.settings.proxyRules, pbase.proxyRules, "move: and leaves the list alone")
var pdup = pbase
pdup.proxyRules = [pr2("x.example", .proxy), pr2("*.x.example", .direct), pr2("y.example", .proxy)]
eq(pedit(.move(pattern: "x.example", to: 2), pdup)?.settings.proxyRules,
   [pr2("*.x.example", .direct), pr2("y.example", .proxy), pr2("x.example", .proxy)], "move: the first matching rule moves")
let pnf = peditErr(.move(pattern: "nope.example", to: 0))
eq([pnf?.code, pnf?.message], ["not_found", "No proxy rule 'nope.example'."], "move: no match -> not_found")
let pbig = peditErr(.move(pattern: "a.example", to: 3))
eq([pbig?.code, pbig?.message], ["invalid", "to must be from 0 to 2: there are 3 rules."], "move: to past the end -> invalid")
pr = pedit(.setDefault(.proxy))
eq(pr?.settings.proxyDefault, .proxy, "default: set to proxy")
eq([pr?.changed, pr?.previousDefault == .direct], [true, true], "default: changed, previous direct")
eq(pr?.settings.proxyRules, pbase.proxyRules, "default: the rules untouched")
eq(pedit(.setDefault(.direct))?.changed, false, "default: the same one is not a change")

print("== Proxy rule tools: results ==")
let pget = MCPRoutingTools.proxyRulesResult(id: "p1", name: "Work", active: true, settings: podd)
eq(Set(pget.keys), ["profile", "local_proxy", "rules", "default_action", "max_rules"], "get_proxy_rules: result keys, no pac_url")
matchesOutput("get_proxy_rules", pget, "get_proxy_rules")
eq(pget["max_rules"] as? Int, 512, "get_proxy_rules: max_rules 512")
eq(pget["default_action"] as? String, "direct", "get_proxy_rules: default_action")
let prules = pget["rules"] as? [[String: Any]] ?? []
eq(prules.map { $0["pattern"] as? String ?? "" }, ["a.example", "not a domain", "*.a.example"], "get_proxy_rules: rules in order")
eq(prules.map { $0["valid"] as? Bool ?? false }, [true, false, true], "get_proxy_rules: valid per rule")
eq(prules[1]["problem"] as? String, ProxyRules.problem("not a domain")?.message, "an invalid rule carries its problem")
check(prules[0]["problem"] == nil, "a valid rule has no problem key")
eq(Set(prules[0].keys), ["pattern", "action", "valid"], "a valid rule object's keys")
func pwrite(_ tool: String, _ e: MCPProxyRuleEdit, _ extra: Set<String>) {
    guard let r = pedit(e) else { check(false, "\(tool): edit failed"); return }
    var o = MCPRoutingTools.proxyWriteResult(e, r, id: "p1", name: "Work", active: true)
    o["message"] = MCPRoutingTools.proxySummary(e, r, profileName: "Work", proxyEnabled: true, isActive: true)
    eq(Set(o.keys), Set(["changed", "profile", "rules", "default_action", "message"]).union(extra), "\(tool): result keys")
    check(o["live_update"] == nil, "\(tool): no live_update")
    matchesOutput(tool, o, tool)
}
pwrite("add_proxy_rules", .add([pr2("c.example", .proxy), pr2("a.example", .direct)]), ["added", "already_listed"])
pwrite("remove_proxy_rules", .remove(["a.example", "x.example"]), ["removed", "not_found"])
pwrite("move_proxy_rule", .move(pattern: "b.example", to: 0), ["from", "to"])
pwrite("set_proxy_default_action", .setDefault(.proxy), ["previous_default_action"])
eq(Set(gr.keys), ["profile", "mode", "exclude", "include", "local_network", "local_proxy", "max_entries_per_list",
                  "live_update", "server_routes", "session_routes"],
   "get_routing: result keys (no proxy rules; session_routes added)")
eq(Set((gr["local_proxy"] as? [String: Any] ?? [:]).keys), ["enabled", "port"], "get_routing: local_proxy is enabled and port only")
func psum(_ e: MCPProxyRuleEdit, on: Bool = true, active: Bool = true) -> String {
    MCPRoutingTools.proxySummary(e, pedit(e)!, profileName: "Work", proxyEnabled: on, isActive: active)
}
let served = "New connections through the proxy follow the new rules now."
eq(psum(.add([pr2("c.example", .proxy), pr2("*.a.example", .direct)])),
   "Added c.example (proxy) to the proxy rules of ‘Work’. Already in the proxy rules of ‘Work’: a.example (proxy). " + served,
   "add summary")
eq(psum(.remove(["a.example", "x.example"])),
   "Removed a.example from the proxy rules of ‘Work’. Not in the proxy rules of ‘Work’: x.example. " + served, "remove summary")
eq(psum(.move(pattern: "b.example", to: 0)), "Moved b.example from 2 to 0 in the proxy rules of ‘Work’. " + served, "move summary")
eq(psum(.move(pattern: "a.example", to: 0)), "‘Work’ already has a.example at 0. " + served, "move to the same index")
eq(psum(.setDefault(.proxy)), "Default for ‘Work’ is now proxy. " + served, "default summary")
eq(psum(.setDefault(.direct)), "Default for ‘Work’ is already direct. " + served, "default unchanged")
eq(psum(.setDefault(.proxy), on: false),
   "Default for ‘Work’ is now proxy. The Local VPN proxy is off for ‘Work’; the rules take effect when it is turned on.",
   "proxy off: the note says so")
eq(psum(.setDefault(.proxy), active: false),
   "Default for ‘Work’ is now proxy. ‘Work’ isn't the active profile; its rules are served when it is.",
   "another profile: the note says so")
let paud = pedit(.add([pr2("c.example", .proxy), pr2("10.9.0.0/16", .direct)]))!
eq(MCPServer.proxyAuditText(.add([]), paud), "add_proxy_rules 'c.example'=proxy,'10.9.0.0/16'=direct", "audit: add")
eq(MCPServer.proxyAuditText(.remove([]), pedit(.remove(["a.example"]))!), "remove_proxy_rules 'a.example'", "audit: remove")
eq(MCPServer.proxyAuditText(.move(pattern: "b.example", to: 0), pedit(.move(pattern: "b.example", to: 0))!),
   "move_proxy_rule 'b.example' 2->0", "audit: move")
eq(MCPServer.proxyAuditText(.setDefault(.direct), pedit(.setDefault(.direct))!), "set_proxy_default_action direct", "audit: default")

print("== Proxy rule tools: config round trip ==")
let pjson = """
{"version":2,"activeProfileID":"p1","profiles":[
 {"id":"p1","name":"Work","lanAccess":{"splitMode":"include","includeRoutes":["corp.example"],
  "localProxy":{"enabled":true,"port":12000,"rulesVersion":1,"defaultAction":"proxy",
                "rules":[{"pattern":"zoom.us","action":"direct"},{"pattern":"10.0.0.0/8","action":"proxy"}]}}}]}
"""
let pcfg = try! JSONDecoder().decode(AppConfig.self, from: Data(pjson.utf8))
let ps0 = pcfg.profiles[0].lanAccess.mcpRouting
eq(ps0.proxyRules, [pr2("zoom.us", .direct), pr2("10.0.0.0/8", .proxy)], "read: the proxy rules")
eq(ps0.proxyDefault, .proxy, "read: the Default")
let pmoved = try! MCPProxyRuleEditor.apply(.move(pattern: "10.0.0.0/8", to: 0), to: ps0).get()
let pdef = try! MCPProxyRuleEditor.apply(.setDefault(.direct), to: pmoved.settings).get()
var pcfg1 = pcfg
pcfg1.profiles[0].lanAccess.applyMCPRouting(pdef.settings)
let pcfg2 = try! JSONDecoder().decode(AppConfig.self, from: try! JSONEncoder().encode(pcfg1))
let pla = pcfg2.profiles[0].lanAccess
eq(pla.localProxy.rules, [pr2("10.0.0.0/8", .proxy), pr2("zoom.us", .direct)], "write: the rules, in their new order")
eq(pla.localProxy.defaultAction, .direct, "write: the Default")
eq(pla.localProxy.rulesVersion, 1, "write: rulesVersion kept")
eq(pla.localProxy.port, 12000, "write: the port kept")
eq(pla.includeRoutes, ["corp.example"], "write: the Include list untouched")
eq(pla.mcpRouting, pdef.settings, "read back: what get_proxy_rules shows after the writes")

print("== Proxy rule tools: access levels ==")
check(MCPAccess.readOnly.permits(.getProxyRules), "Read only permits get_proxy_rules")
for op in [MCPOp.addProxyRules, .removeProxyRules, .moveProxyRule, .setProxyDefaultAction] {
    check(!MCPAccess.readOnly.permits(op), "Read only refuses \(op.rawValue)")
}
for op in [MCPOp.getProxyRules, .addProxyRules, .removeProxyRules, .moveProxyRule, .setProxyDefaultAction] {
    check(MCPAccess.readAndSettings.permits(op), "Read and change settings permits \(op.rawValue)")
}

// ── Profile selection ──────────────────────────────────────────────────────
print("== Profile selection ==")
let ids = ["p1", "p2", "lab-a", "lab-b"], pnames = ["Work", "Home", "Lab", "Lab"]
eq(try? MCPRoutingTools.resolveProfile(nil, ids: ids, names: pnames, active: 1).get(), 1, "no profile -> the active one")
eq(try? MCPRoutingTools.resolveProfile("p1", ids: ids, names: pnames, active: 1).get(), 0, "by id")
eq(try? MCPRoutingTools.resolveProfile("Home", ids: ids, names: pnames, active: 0).get(), 1, "by exact name")
func profErr(_ s: String?, active: Int? = 0, ids i: [String] = ids) -> String? {
    if case .failure(let e) = MCPRoutingTools.resolveProfile(s, ids: i, names: i == ids ? pnames : [], active: active) { return e.code }
    return nil
}
eq(profErr("Lab"), "ambiguous", "a shared name -> ambiguous")
eq(profErr("work"), "not_found", "names are case-sensitive")
eq(profErr(nil, active: nil), "no_profile", "no active profile -> no_profile")
eq(profErr(nil, ids: []), "no_profile", "no profiles -> no_profile")

// ── Changing an access level (MCPHostApprovals.setAccess) ──────────────────
print("== Changing an AI assistant's access level ==")
/// Records every ask and holds its completion, so a test answers when it wants.
final class StubPrompt: MCPApprovalPrompting {
    var asked: [(key: String, tool: MCPOp)] = []
    var escalations: [(key: String, tool: MCPOp, current: MCPAccess)] = []
    var dismissed: [String] = []
    /// Keep a dismissed prompt answerable, as a click that lands as the panel closes.
    var keepOnDismiss = false
    private var first: [String: (MCPPromptOutcome) -> Void] = [:]
    private var esc: [String: (MCPEscalationAnswer) -> Void] = [:]
    func ask(_ host: MCPHost, tool: MCPOp, completion: @escaping (MCPPromptOutcome) -> Void) {
        asked.append((host.key, tool))
        first[host.key] = completion
    }
    func askEscalation(_ host: MCPHost, tool: MCPOp, current: MCPAccess,
                       completion: @escaping (MCPEscalationAnswer) -> Void) {
        escalations.append((host.key, tool, current))
        esc[MCPHostApprovals.escalationKey(host.key, tool)] = completion
    }
    func dismiss(key: String) {
        dismissed.append(key)
        if keepOnDismiss { return }
        first[key] = nil
        esc[key] = nil
    }
    func answer(_ key: String, _ o: MCPPromptOutcome) { first.removeValue(forKey: key)?(o) }
    func answerEscalation(_ key: String, _ op: MCPOp, _ a: MCPEscalationAnswer) {
        esc.removeValue(forKey: MCPHostApprovals.escalationKey(key, op))?(a)
    }
}
func spin() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
final class Got { var v: MCPGateVerdict?; var id: Int? }
@discardableResult
func call(_ a: MCPHostApprovals, _ h: MCPHost, _ op: MCPOp) -> Got {
    let g = Got()
    g.id = a.gate(h, op: op) { g.v = $0 }
    spin()
    return g
}
func verdict(_ a: MCPHostApprovals, _ h: MCPHost, _ op: MCPOp = .getStatus) -> MCPGateVerdict? { call(a, h, op).v }
func isDeclined(_ v: MCPGateVerdict?) -> Bool { if case .declined = v { return true }; return false }
func outOfLevel(_ v: MCPGateVerdict?) -> MCPGateVerdict.OutOfLevelReason? {
    if case .outOfLevel(_, _, let why) = v { return why }
    return nil
}
let dir = "/tmp/anyway-scratch/mcp-unit"
try? FileManager.default.removeItem(atPath: dir)
mkdir(dir, 0o700)
let storePath = dir + "/approved-hosts.json"
let permPath = dir + "/mcp-permissions.json"
func permStore() -> MCPPermissionStore { MCPPermissionStore(path: permPath, legacyPath: storePath) }
func clearStores() {
    try? FileManager.default.removeItem(atPath: storePath)
    try? FileManager.default.removeItem(atPath: permPath)
}
let req = "anchor apple generic and identifier \"com.example.kiro\" and certificate leaf[subject.OU] = \"ABCDE12345\""
let kiro = MCPHost(kind: .signed(team: "ABCDE12345", identifier: "com.example.kiro", requirement: req),
                   key: MCPHost.key(team: "ABCDE12345", identifier: "com.example.kiro"),
                   path: "/Applications/Kiro.app/Contents/MacOS/Kiro", name: "Kiro", isInterpreter: false)
func signedHost(_ id: String, name: String) -> MCPHost {
    let r = "anchor apple generic and identifier \"\(id)\" and certificate leaf[subject.OU] = \"ABCDE12345\""
    return MCPHost(kind: .signed(team: "ABCDE12345", identifier: id, requirement: r),
                   key: MCPHost.key(team: "ABCDE12345", identifier: id),
                   path: "/Applications/\(name).app/Contents/MacOS/\(name)", name: name, isInterpreter: false)
}
let claude = signedHost("com.example.claude", name: "Claude")
var now = Date(timeIntervalSince1970: 1_800_000_000)
let prompt = StubPrompt()
// A Not allowed on file, as the first-use prompt's Don't Allow leaves it.
try! permStore().save([MCPApprovalRecord(host: kiro, access: .notAllowed, at: now)])
let ap2 = MCPHostApprovals(store: permStore(), prompt: prompt, clock: { now })
eq(ap2.loadProblem, nil, "the permissions file loads (setup)")
var posts = 0
let obs2 = NotificationCenter.default.addObserver(forName: MCPHostApprovals.didChangeNotification, object: ap2, queue: nil) { _ in posts += 1 }
check(isDeclined(verdict(ap2, kiro)), "a stored Not allowed declines")
now = now.addingTimeInterval(3600)
ap2.setAccess(key: kiro.key, to: .fullControl)
eq(verdict(ap2, kiro, .connect), .allowed, "changed to Full control: the next call is allowed, with no restart")
eq(prompt.asked.count + prompt.escalations.count, 0, "and nothing is asked")
eq(ap2.records.first?.decidedAt, now, "the record's date is the change's")
eq(ap2.records.first?.requirement, req, "the record keeps the identity it was answered for")
eq(posts, 1, "one change notification, so Settings reloads its list")
let reread = permStore().load()
eq(reread.records[kiro.key]?.access, .fullControl, "the change is saved to the permissions file")
eq(reread.problems, [], "the saved file reads back cleanly")
eq(MCPApprovalStore(path: storePath).load().records[kiro.key]?.access, .fullControl, "and mirrored as allowed in approved-hosts.json")
ap2.setAccess(key: kiro.key, to: .fullControl)
eq(posts, 1, "setting the same level again changes nothing")
ap2.setAccess(key: "v1:team:ABCDE12345:com.example.nobody", to: .fullControl)
eq(ap2.records.count, 1, "an unknown key is ignored, never created")
let resigned = MCPHost(kind: .signed(team: "ABCDE12345", identifier: "com.example.kiro",
                                     requirement: req + " and certificate leaf = H\"00\""),
                       key: kiro.key, path: kiro.path, name: "Kiro", isInterpreter: false)
_ = verdict(ap2, resigned)
eq(prompt.asked.count, 1, "Full control in Settings still only speaks for the recorded signature: another one is asked about")
ap2.cancelPending()
eq(prompt.dismissed, [kiro.key], "turning the setting off dismisses that first prompt by its host key")
ap2.setAccess(key: kiro.key, to: .readOnly)
eq(verdict(ap2, kiro), .allowed, "changed to Read only: a read tool is allowed")
ap2.setAccess(key: kiro.key, to: .notAllowed)
check(isDeclined(verdict(ap2, kiro)), "changed back to Not allowed: the next call is declined")
eq(permStore().load().records[kiro.key]?.access, .notAllowed, "and that is saved too")
ap2.remove(key: kiro.key)
eq(ap2.records.count, 0, "Remove still forgets the app")
NotificationCenter.default.removeObserver(obs2)
let unsignedHost = MCPHost(kind: .unsigned, key: MCPHost.key(path: "/tmp/anyway-scratch/tool"),
                           path: "/tmp/anyway-scratch/tool", name: "tool", isInterpreter: false)
clearStores()
try! permStore().save([MCPApprovalRecord(host: unsignedHost, access: .fullControl, at: now)])
let ap4 = MCPHostApprovals(store: permStore(), prompt: prompt, clock: { now })
ap4.setAccess(key: unsignedHost.key, to: .notAllowed)
check(isDeclined(verdict(ap4, unsignedHost)), "an unsigned host's level changes in place too")
eq(ap4.records.first?.kind, .unsigned, "and stays identified by path")
clearStores()

// ── Tool categories ─────────────────────────────────────────────────────────
print("== Tool categories ==")
let wantCategory: [String: MCPToolCategory] = [
    "get_status": .read, "list_endpoints": .read, "get_routing": .read, "get_logs": .read,
    "switch_profile": .settings, "add_routing_entries": .settings, "remove_routing_entries": .settings,
    "set_routing_mode": .settings, "set_local_vpn_proxy": .settings, "refresh_public_ip": .settings,
    "connect": .control, "disconnect": .control,
    "get_proxy_rules": .read, "add_proxy_rules": .settings, "remove_proxy_rules": .settings,
    "move_proxy_rule": .settings, "set_proxy_default_action": .settings,
    "check_route": .read,
]
eq(MCPOp.allCases.count, 18, "MCPOp has exactly eighteen tools")
eq(Set(MCPOp.allCases.map(\.rawValue)), Set(wantCategory.keys), "the table names every tool")
for op in MCPOp.allCases { eq(op.category, wantCategory[op.rawValue], "\(op.rawValue) is \(wantCategory[op.rawValue].map { "\($0)" } ?? "?")") }
eq(MCPToolCategory.allCases.map(\.displayName), ["Read", "Change settings", "Control"], "category display names")
eq(MCPToolCategory.allCases.map(\.neededLevelName), ["Read only", "Read and change settings", "Full control"],
   "the level each category needs")
eq(kMCPMetaCategoryKey, "me.kairyu.anywayconnect/category", "the _meta key")
for t in MCPCore.tools {
    let name = t["name"] as? String ?? ""
    guard let op = MCPOp(rawValue: name) else { check(false, "\(name) is an MCPOp"); continue }
    eq((t["_meta"] as? [String: String]) ?? [:], [kMCPMetaCategoryKey: op.category.rawValue], "\(name): _meta category")
    eq(t["title"] as? String, op.title, "\(name): title is op.title")
    check(((t["description"] as? String) ?? "").hasSuffix(". AnywayConnect permission: \(op.category.rawValue)."),
          "\(name): description ends with its permission sentence")
}
check(MCPCore.instructions.contains("permission level (Read only, Read and change settings, Full control, or Custom per tool)"),
      "instructions name the levels")
check(MCPCore.instructions.contains("get_routing") && MCPCore.instructions.contains("live_update"),
      "instructions keep get_routing and live_update")
check(MCPCore.instructions.hasSuffix("A permission error names the level needed."), "instructions end with the D4 text")

// ── Levels ──────────────────────────────────────────────────────────────────
print("== Access levels ==")
eq(MCPAccessLevel.allCases.map(\.rawValue), ["not_allowed", "read_only", "read_and_settings", "full_control", "custom"],
   "stored level names")
eq(MCPAccessLevel.allCases.map(\.displayName), ["Not allowed", "Read only", "Read and change settings", "Full control", "Custom"],
   "level display names")
let levelGrants: [MCPAccessLevel: Set<MCPToolCategory>] = [
    .notAllowed: [], .readOnly: [.read], .readAndSettings: [.read, .settings], .fullControl: [.read, .settings, .control],
]
for (level, cats) in levelGrants.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
    for op in MCPOp.allCases {
        let want = cats.contains(wantCategory[op.rawValue]!)
        eq(MCPAccess(level: level).permits(op), want, "\(level.rawValue) \(want ? "permits" : "refuses") \(op.rawValue)")
    }
}
eq(MCPAccess(level: .readOnly, tools: ["connect"]).tools, [], "a level that is not Custom carries no tools")

// ── Custom ──────────────────────────────────────────────────────────────────
print("== Custom ==")
let custom = MCPAccess(level: .custom, tools: ["connect", "future_tool", "get_status", "connect"])
eq(custom.tools, ["connect", "future_tool", "get_status"], "Custom tools are sorted and distinct, unknown names kept")
eq(custom.allowedOps, [.getStatus, .connect], "Custom permits exactly its known tools")
check(!custom.permits(.disconnect) && !custom.permits(.getLogs), "and nothing else")
eq(MCPAccess(level: .custom, tools: ["future_tool"]).allowedOps, [], "an unknown name never grants")
eq(custom.adding(.disconnect), MCPAccess(level: .custom, tools: ["connect", "disconnect", "future_tool", "get_status"]),
   "adding keeps the Custom tools, unknown names included, plus the tool")
eq(MCPAccess.readOnly.adding(.connect).tools, ["check_route", "connect", "get_logs", "get_proxy_rules", "get_routing", "get_status", "list_endpoints"],
   "adding to Read only: Custom with the read tools plus the tool")
eq(MCPAccess.readOnly.adding(.connect).level, .custom, "and it is Custom")
eq(MCPAccess.notAllowed.adding(.getStatus).tools, ["get_status"], "adding to Not allowed: just the tool")
check(MCPAccess.fullControl.widens(over: .readOnly), "Full control widens Read only")
check(!MCPAccess.readOnly.widens(over: .readAndSettings), "Read only does not widen Read and change settings")
check(!MCPAccess(level: .custom, tools: ["get_status", "future_tool"]).widens(over: .readOnly),
      "Custom within Read only does not widen it (unknown names do not count)")
check(MCPAccess(level: .custom, tools: ["get_status", "connect"]).widens(over: .readAndSettings),
      "Custom with connect widens Read and change settings")
check(!MCPAccess.notAllowed.widens(over: .notAllowed), "Not allowed widens nothing")

// ── The v2 file ─────────────────────────────────────────────────────────────
print("== mcp-permissions.json ==")
func writeFile(_ path: String, _ data: Data, mode: mode_t = 0o600) {
    try? FileManager.default.removeItem(atPath: path)
    FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: Int(mode)])
    chmod(path, mode)
}
func json(_ o: Any) -> Data { try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) }
let t0 = now
let sample = [
    MCPApprovalRecord(host: kiro, access: .readOnly, at: t0),
    MCPApprovalRecord(host: claude, access: MCPAccess(level: .custom, tools: ["get_status", "connect", "future_tool"]), at: t0),
    MCPApprovalRecord(host: unsignedHost, access: .notAllowed, at: t0),
    MCPApprovalRecord(host: signedHost("com.example.full", name: "Full"), access: .fullControl, at: t0),
    MCPApprovalRecord(host: signedHost("com.example.rs", name: "RS"), access: .readAndSettings, at: t0),
]
clearStores()
try! permStore().save(sample)
let rt = permStore().load()
eq(rt.problems, [], "round trip: no problem")
eq(rt.records, Dictionary(uniqueKeysWithValues: sample.map { ($0.key, $0) }), "round trip: every level and identity comes back")
eq(rt.knownTools, Set(MCPOp.allCases.map(\.rawValue)), "round trip: knownTools is every current tool")
var stp = stat()
check(stat(permPath, &stp) == 0 && stp.st_mode & 0o777 == 0o600, "the file is 0600")
let validObj = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: permPath))) as! [String: Any]
func mutated(_ f: (inout [String: Any]) -> Void) -> Data { var o = validObj; f(&o); return json(o) }
func mutatedClient(_ i: Int = 0, _ f: (inout [String: Any]) -> Void) -> Data {
    mutated { o in
        var cs = o["clients"] as! [[String: Any]]
        f(&cs[i])
        o["clients"] = cs
    }
}
func rejects(_ data: Data, _ what: String, mode: mode_t = 0o600) {
    writeFile(permPath, data, mode: mode)
    let l = permStore().load()
    check(l.records.isEmpty && !l.problems.isEmpty, "rejected, reads as empty: \(what)" + (l.problems.first.map { " (\($0))" } ?? ""))
}
let customIndex = (validObj["clients"] as! [[String: Any]]).firstIndex { ($0["level"] as? String) == "custom" }!
let levelIndex = (validObj["clients"] as! [[String: Any]]).firstIndex { ($0["level"] as? String) == "read_only" }!
rejects(mutatedClient { $0["level"] = "everything" }, "a bad level")
rejects(mutatedClient(levelIndex) { $0["tools"] = ["get_status"] }, "tools on a level that is not Custom")
rejects(mutatedClient(customIndex) { $0["tools"] = ["Get_Status"] }, "a bad tool name")
rejects(mutatedClient(customIndex) { $0["tools"] = ["get_status", "get_status"] }, "a repeated tool name")
rejects(mutatedClient(customIndex) { $0["tools"] = (0..<65).map { "tool_\($0)" } }, "65 tool names")
rejects(mutated { $0["knownTools"] = (0..<65).map { "tool_\($0)" } }, "65 knownTools")
rejects(mutated { $0["knownTools"] = ["9tool"] }, "a bad knownTools name")
rejects(mutated { $0["extra"] = true }, "an extra top-level key")
rejects(mutated { $0["knownTools"] = nil }, "a missing top-level key")
rejects(mutatedClient { $0["note"] = "x" }, "an extra client key")
rejects(mutatedClient { $0["tools"] = nil }, "a missing client key")
rejects(mutated { $0["version"] = 1 }, "version 1")
rejects(mutated { $0["version"] = 3 }, "version 3")
rejects(mutatedClient { $0["key"] = "v1:team:ABCDE12345:com.example.other" }, "a key that does not match its fields")
rejects(mutated { o in var cs = o["clients"] as! [Any]; cs.append(cs[0]); o["clients"] = cs }, "a duplicate client")
rejects(Data("not json".utf8), "not JSON")
rejects(mutated { _ in }, "mode 0644", mode: 0o644)
writeFile(dir + "/real.json", mutated { _ in })
try? FileManager.default.removeItem(atPath: permPath)
symlink(dir + "/real.json", permPath)
let viaLink = permStore().load()
check(viaLink.records.isEmpty && viaLink.problems.contains { $0.contains("symlink") }, "rejected, reads as empty: a symlink")
try? FileManager.default.removeItem(atPath: dir + "/real.json")
// A corrupt v2 file is never replaced by a readable v1 one.
clearStores()
try! MCPApprovalStore(path: storePath).save([MCPApprovalRecord(host: kiro, access: .fullControl, at: t0)])
writeFile(permPath, Data("{".utf8))
let corrupt = permStore().load()
check(corrupt.records.isEmpty && !corrupt.problems.isEmpty, "a corrupt v2 file with a valid v1 file: empty, no fallback")
let apCorrupt = MCPHostApprovals(store: permStore(), prompt: StubPrompt(), clock: { now })
check(apCorrupt.loadProblem != nil, "the gate reports the unusable file")
eq(verdict(apCorrupt, kiro), nil, "and a corrupt store allows nothing: the call waits for a prompt")
apCorrupt.cancelPending()

// ── Migration and the downgrade mirror ──────────────────────────────────────
print("== Migration ==")
clearStores()
try! MCPApprovalStore(path: storePath).save([MCPApprovalRecord(host: kiro, access: .fullControl, at: t0),
                                             MCPApprovalRecord(host: claude, access: .notAllowed, at: t0)])
let v1Bytes = try! Data(contentsOf: URL(fileURLWithPath: storePath))
let mig = permStore().load()
eq(mig.problems, [], "migration: no problem")
eq(mig.records[kiro.key]?.access, .fullControl, "migration: v1 allowed becomes Full control")
eq(mig.records[claude.key]?.access, .notAllowed, "migration: v1 declined becomes Not allowed")
eq(mig.records[kiro.key]?.decidedAt, t0, "migration keeps the date")
eq(mig.records[claude.key]?.requirement, claude.requirement, "migration keeps the identity")
eq(mig.knownTools, Set(MCPOp.allCases.map(\.rawValue)), "migration: knownTools is every current tool")
let apMig = MCPHostApprovals(store: permStore(), prompt: StubPrompt(), clock: { now })
eq(apMig.records.count, 2, "the gate loads the migrated records")
eq(verdict(apMig, kiro, .connect), .allowed, "a migrated allow keeps full use")
check(isDeclined(verdict(apMig, claude)), "a migrated decline still declines")
check(!FileManager.default.fileExists(atPath: permPath), "nothing is written at launch: no mcp-permissions.json")
eq(try? Data(contentsOf: URL(fileURLWithPath: storePath)), v1Bytes, "and approved-hosts.json is untouched")
clearStores()
let none = permStore().load()
check(none.records.isEmpty && none.problems.isEmpty, "neither file: empty, with no problem")
// The v1 file is read by the old parser's rules: an unreadable one migrates nothing.
writeFile(storePath, Data("{\"version\":1,\"hosts\":[{}]}".utf8))
let badV1 = permStore().load()
check(badV1.records.isEmpty && !badV1.problems.isEmpty, "an unreadable v1 file migrates as empty")
clearStores()

print("== Downgrade mirror and reconcile ==")
try! permStore().save(sample)
let mirror = MCPApprovalStore(path: storePath).load()
eq(mirror.problem, nil, "the mirror reads with the v1 parser")
eq(Set(mirror.records.keys), Set([unsignedHost.key, MCPHost.key(team: "ABCDE12345", identifier: "com.example.full")]),
   "the mirror holds only Full control and Not allowed clients")
eq(mirror.records[MCPHost.key(team: "ABCDE12345", identifier: "com.example.full")]?.access, .fullControl, "Full control is mirrored as allowed")
eq(mirror.records[unsignedHost.key]?.access, .notAllowed, "Not allowed is mirrored as declined")
let rawMirror = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: storePath))) as! [String: Any]
eq(((rawMirror["hosts"] as? [[String: Any]]) ?? []).compactMap { $0["decision"] as? String }.sorted(), ["allowed", "declined"],
   "written as v1 allowed / declined")
eq(permStore().load().records.count, sample.count, "steady state: reconcile with the mirror changes nothing")
eq(permStore().load().records, Dictionary(uniqueKeysWithValues: sample.map { ($0.key, $0) }), "steady state: records identical")
// An older build answered in approved-hosts.json only.
let later = t0.addingTimeInterval(86_400)
let newcomer = signedHost("com.example.new", name: "New")
try! MCPApprovalStore(path: storePath).save([
    MCPApprovalRecord(host: kiro, access: .notAllowed, at: later),          // v2: Read only
    MCPApprovalRecord(host: claude, access: .fullControl, at: later),       // v2: Custom
    MCPApprovalRecord(host: newcomer, access: .fullControl, at: later),     // v2: absent
    MCPApprovalRecord(host: signedHost("com.example.rs", name: "RS"), access: .fullControl, at: later),
])
let recon = permStore().load()
eq(recon.records[kiro.key]?.access, .notAllowed, "reconcile: a v1 decline always wins")
eq(recon.records[kiro.key]?.decidedAt, later, "with the v1 record's date")
eq(recon.records[newcomer.key]?.access, .fullControl, "reconcile: a v1 allow adds a client the v2 file lacks as Full control")
eq(recon.records[claude.key]?.access.level, .custom, "reconcile: a v1 allow never raises a Custom client")
eq(recon.records[MCPHost.key(team: "ABCDE12345", identifier: "com.example.rs")]?.access, .readAndSettings,
   "reconcile: a v1 allow never raises Read and change settings")
eq(recon.records[unsignedHost.key]?.access, .notAllowed, "reconcile: a client the old build forgot is still in v2")
clearStores()

// ── New tools in a later build ──────────────────────────────────────────────
print("== New-tool rule ==")
let synthetic: [(name: String, category: MCPToolCategory)] = [
    ("r1", .read), ("r2", .read), ("r3", .read), ("s1", .settings), ("c1", .control), ("c2", .control), ("c3", .control),
]
let knownSyn: Set<String> = ["r1", "r2", "s1", "c1", "c2"]
let allRead = MCPAccess.newToolRule(MCPAccess(level: .custom, tools: ["r1", "r2"]), knownTools: knownSyn, current: synthetic)
eq(allRead.access.tools, ["r1", "r2", "r3"], "a new read tool is added when every known read tool is allowed")
eq(allRead.added, ["r3"], "reported as added")
eq(allRead.denied, ["c3"], "and the new control tool is denied")
eq(MCPAccess.newToolRule(MCPAccess(level: .custom, tools: ["r1"]), knownTools: knownSyn, current: synthetic).access.tools,
   ["r1"], "a new read tool is denied when a known read tool is not allowed")
eq(MCPAccess.newToolRule(MCPAccess(level: .custom, tools: ["r1", "r2", "c1"]), knownTools: knownSyn, current: synthetic).access.tools,
   ["c1", "r1", "r2", "r3"], "a new control tool is denied for a client missing one known control tool")
eq(MCPAccess.newToolRule(MCPAccess(level: .custom, tools: ["c1", "c2"]), knownTools: knownSyn, current: synthetic).access.tools,
   ["c1", "c2", "c3"], "and added for one with every known control tool")
let noKnown = MCPAccess.newToolRule(MCPAccess(level: .custom, tools: ["r1"]), knownTools: ["r1"],
                                    current: [("r1", .read), ("s9", .settings)])
eq(noKnown.access.tools, ["r1"], "a category with no known tool denies")
eq(noKnown.denied, ["s9"], "reported as denied")
for a in [MCPAccess.readOnly, .readAndSettings, .fullControl, .notAllowed] {
    let r = MCPAccess.newToolRule(a, knownTools: knownSyn, current: synthetic)
    check(r.access == a && r.added.isEmpty && r.denied.isEmpty, "\(a.level.rawValue) is unaffected (it gets new tools by category)")
}
// The proxy rule tools reach a Custom client of a build without them by this rule.
let currentOps = MCPOp.allCases.map { (name: $0.rawValue, category: $0.category) }
let knownBefore = Set(MCPOp.allCases.map(\.rawValue)).subtracting(proxyRuleTools)
let oldOps = MCPOp.allCases.filter { knownBefore.contains($0.rawValue) }
let allSettingsOld = MCPAccess(level: .custom, tools: oldOps.filter { $0.category == .settings }.map(\.rawValue))
let ruledSettings = MCPAccess.newToolRule(allSettingsOld, knownTools: knownBefore, current: currentOps)
eq(ruledSettings.added.sorted(), ["add_proxy_rules", "move_proxy_rule", "remove_proxy_rules", "set_proxy_default_action"],
   "a Custom client with every known settings tool gets the four proxy rule writes")
check(!ruledSettings.access.permits(.getProxyRules), "and not get_proxy_rules (it holds no read tool)")
let allReadOld = MCPAccess(level: .custom, tools: oldOps.filter { $0.category == .read }.map(\.rawValue))
let ruledRead = MCPAccess.newToolRule(allReadOld, knownTools: knownBefore, current: currentOps)
eq(ruledRead.added, ["get_proxy_rules"], "a Custom client with every known read tool gets get_proxy_rules")
check(!ruledRead.access.permits(.addProxyRules), "and none of the proxy rule writes")
// Applied at load, on the real tool list with a file from an "older" build.
clearStores()
try! permStore().save([
    MCPApprovalRecord(host: kiro, access: MCPAccess(level: .custom, tools: ["get_status", "list_endpoints", "get_routing"]), at: t0),
    MCPApprovalRecord(host: claude, access: MCPAccess(level: .custom, tools: ["get_status"]), at: t0),
    MCPApprovalRecord(host: newcomer, access: MCPAccess(level: .custom, tools: ["get_status", "list_endpoints", "get_routing"]), at: t0),
])
var older = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: permPath))) as! [String: Any]
older["knownTools"] = MCPOp.allCases.map(\.rawValue).filter { $0 != "get_logs" && $0 != "connect" && $0 != "check_route"
                                                              && !proxyRuleTools.contains($0) }
    + ["future_tool"]
var olderClients = older["clients"] as! [[String: Any]]
for i in olderClients.indices where (olderClients[i]["key"] as? String) == newcomer.key {
    olderClients[i]["tools"] = ["disconnect", "get_routing", "get_status", "list_endpoints"]
}
older["clients"] = olderClients
writeFile(permPath, json(older))
let ruled = permStore().load()
eq(ruled.problems, [], "the older file loads")
check(ruled.records[kiro.key]?.access.permits(.getLogs) == true, "load: a Custom client with every known read tool gets the new read tool")
check(ruled.records[claude.key]?.access.permits(.getLogs) == false, "load: one missing a known read tool does not")
check(ruled.records[kiro.key]?.access.permits(.checkRoute) == true, "load: check_route arrives the same way as a new read tool")
check(ruled.records[kiro.key]?.access.permits(.connect) == false, "load: no known control tool allowed -> the new control tool is denied")
check(ruled.records[newcomer.key]?.access.permits(.connect) == true, "load: every known control tool allowed -> the new one is added")
let keepStore = permStore()
let kept = keepStore.load()
try! keepStore.save(Array(kept.records.values))
let savedObj = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: permPath))) as! [String: Any]
eq((savedObj["knownTools"] as? [String]) ?? [], (MCPOp.allCases.map(\.rawValue) + ["future_tool"]).sorted(),
   "save: knownTools is every current tool plus the unknown names it loaded")
eq(keepStore.load().records[kiro.key]?.access.permits(.getLogs), true, "save: the rule's result is stored")
clearStores()

// ── The gate: first prompt ──────────────────────────────────────────────────
print("== Gate: first prompt ==")
now = t0
let p1 = StubPrompt()
let g1 = MCPHostApprovals(store: nil, prompt: p1, clock: { now })
let a1 = call(g1, kiro, .getStatus)
let b1 = call(g1, kiro, .connect)
eq(p1.asked.count, 1, "two calls share one first prompt")
eq(p1.asked.first?.tool, .getStatus, "the prompt names the first call's tool")
check(a1.v == nil && b1.v == nil, "both wait")
eq(call(g1, kiro, .disconnect).v, .pending(.waiterLimit), "a third waiter is refused")
p1.answer(kiro.key, .answered(.readOnly))
eq(a1.v, .allowed, "Read only chosen: the read call is allowed")
eq(outOfLevel(b1.v), .levelChosen, "the control call gets permission_required (level chosen)")
eq(g1.records.first?.access, .readOnly, "the record is Read only")
eq(outOfLevel(call(g1, kiro, .connect).v), .rateLimited(seconds: 60), "the refused tool is in its cooldown")
eq(outOfLevel(call(g1, kiro, .disconnect).v), .rateLimited(seconds: 60), "so is a tool asked for while the prompt was up")
eq(p1.escalations.count, 0, "and nothing is asked")
now = now.addingTimeInterval(61)
_ = call(g1, kiro, .connect)
eq(p1.escalations.count, 1, "after the cooldown a call outside the level asks")
g1.cancelPending()
eq(p1.dismissed, [MCPHostApprovals.escalationKey(kiro.key, .connect)], "cancelPending dismisses an out-of-level prompt by its key")
let p2 = StubPrompt()
let g2 = MCPHostApprovals(store: nil, prompt: p2, clock: { now })
let a2 = call(g2, kiro, .getStatus)
p2.answer(kiro.key, .answered(.notAllowed))
check(isDeclined(a2.v), "Don't Allow (Not allowed): the waiter is declined")
check(isDeclined(call(g2, kiro, .connect).v) && p2.escalations.isEmpty, "Not allowed never escalates")
let a3 = call(g2, claude, .connect)
p2.answer(claude.key, .answered(.fullControl))
eq(a3.v, .allowed, "Full control chosen: allowed")
let unsignedFirst = call(g2, unsignedHost, .getStatus)
p2.answer(unsignedHost.key, .failed)
eq(unsignedFirst.v, .pending(.timedOut), "a prompt that could not be shown: pending")
eq(g2.records.count, 2, "and nothing is stored for it")
let pr3 = StubPrompt()
let g3 = MCPHostApprovals(store: nil, prompt: pr3, clock: { now })
for h in [kiro, claude, unsignedHost] { _ = call(g3, h, .getStatus) }
eq(call(g3, newcomer, .getStatus).v, .pending(.promptLimit), "a fourth prompt is refused (3 open at once)")
g3.cancelPending()

// ── The gate: out of level ──────────────────────────────────────────────────
print("== Gate: out-of-level calls ==")
func levelGate(_ access: MCPAccess, store: MCPPermissionStore? = nil) -> (MCPHostApprovals, StubPrompt) {
    let p = StubPrompt()
    if let store { try! store.save([MCPApprovalRecord(host: kiro, access: access, at: t0)]) }
    let g = MCPHostApprovals(store: store, prompt: p, clock: { now })
    if store == nil {
        // Give it a record the way a first prompt does.
        let w = call(g, kiro, .getStatus)
        p.answer(kiro.key, .answered(access.level == .custom ? .fullControl : access.level))
        if access.level == .custom { g.setAccess(key: kiro.key, to: access) }
        _ = w
    }
    return (g, p)
}
now = t0
var (g, p) = levelGate(.readOnly)
var w = call(g, kiro, .connect)
eq(p.escalations.count, 1, "a call outside Read only raises the out-of-level prompt")
eq(p.escalations.first?.current, .readOnly, "it carries the current level")
check(w.v == nil, "and the call waits")
eq(call(g, kiro, .disconnect).v, .pending(.clientPrompt), "another tool from the same client meanwhile: client busy, at once")
eq(p.escalations.count, 1, "with no second prompt")
let shared = call(g, kiro, .connect)
check(shared.v == nil, "the same tool shares the prompt")
p.answerEscalation(kiro.key, .connect, .once)
check(w.v == .allowed && shared.v == .allowed, "Allow Once: the waiting calls are allowed")
eq(g.records.first?.access, .readOnly, "and the level is unchanged")
_ = call(g, kiro, .connect)
eq(p.escalations.count, 2, "Allow Once covers only those calls: the next call asks again")
// Allow Once with nobody left waiting carries over to one call within 60 s.
p.answerEscalation(kiro.key, .connect, .deny)
(g, p) = levelGate(.readOnly)
w = call(g, kiro, .connect)
g.withdraw(waiter: w.id!)
p.answerEscalation(kiro.key, .connect, .once)
eq(w.v, nil, "a withdrawn waiter hears nothing")
now = now.addingTimeInterval(30)
eq(call(g, kiro, .connect).v, .allowed, "the next call within 60 s uses the Allow Once")
eq(p.escalations.count, 1, "without asking")
w = call(g, kiro, .connect)
eq(p.escalations.count, 2, "it is used once: the call after asks again")
g.withdraw(waiter: w.id!)
p.answerEscalation(kiro.key, .connect, .once)
now = now.addingTimeInterval(61)
check(call(g, kiro, .connect).v == nil && p.escalations.count == 3, "an Allow Once older than 60 s is dropped: it asks again")
g.cancelPending()
// Always Allow This Tool.
clearStores()
now = t0
(g, p) = levelGate(.readOnly, store: permStore())
w = call(g, kiro, .connect)
p.answerEscalation(kiro.key, .connect, .always)
eq(w.v, .allowed, "Always Allow: the waiting call is allowed")
let wantAlways = MCPAccess(level: .custom, tools: ["check_route", "connect", "get_logs", "get_proxy_rules", "get_routing", "get_status", "list_endpoints"])
eq(g.records.first?.access, wantAlways, "the client becomes Custom: the read tools plus connect")
eq(permStore().load().records[kiro.key]?.access, wantAlways, "saved to mcp-permissions.json")
eq(MCPApprovalStore(path: storePath).load().records[kiro.key], nil, "and no longer listed in approved-hosts.json")
eq(call(g, kiro, .connect).v, .allowed, "the next connect is allowed")
eq(p.escalations.count, 1, "with no prompt")
_ = call(g, kiro, .disconnect)
eq(p.escalations.last?.tool, .disconnect, "disconnect still asks")
eq(p.escalations.last?.current, wantAlways, "with the Custom level as current")
g.cancelPending()
clearStores()
// Deny, cooldown, and asking again.
now = t0
(g, p) = levelGate(.readOnly)
w = call(g, kiro, .connect)
p.answerEscalation(kiro.key, .connect, .deny)
eq(outOfLevel(w.v), .denied, "Deny: permission_required (denied)")
eq(g.records.first?.access, .readOnly, "the level is unchanged")
eq(outOfLevel(call(g, kiro, .connect).v), .rateLimited(seconds: 60), "an immediate retry is rate-limited, 60 s")
now = now.addingTimeInterval(30)
eq(outOfLevel(call(g, kiro, .connect).v), .rateLimited(seconds: 30), "30 s later: 30 s left")
now = now.addingTimeInterval(29.5)
eq(outOfLevel(call(g, kiro, .connect).v), .rateLimited(seconds: 1), "half a second left: rounded up to 1 s")
eq(p.escalations.count, 1, "no prompt during the cooldown")
now = now.addingTimeInterval(0.6)
_ = call(g, kiro, .connect)
eq(p.escalations.count, 2, "after the cooldown it asks again")
p.answerEscalation(kiro.key, .connect, .unanswered)
eq(outOfLevel(call(g, kiro, .connect).v), .rateLimited(seconds: 60), "no answer starts the cooldown too")
eq(call(g, kiro, .getStatus).v, .allowed, "a tool in the level is still allowed during a cooldown")
g.setAccess(key: kiro.key, to: .readAndSettings)
_ = call(g, kiro, .connect)
eq(p.escalations.count, 3, "a level change in Settings clears the client's cooldowns")
g.cancelPending()
(g, p) = levelGate(.readOnly)
w = call(g, kiro, .connect)
p.answerEscalation(kiro.key, .connect, .unanswered)
eq(outOfLevel(w.v), .unanswered, "unanswered: permission_required (unanswered)")
// Removed while the prompt was up.
clearStores()
now = t0
(g, p) = levelGate(.readOnly, store: permStore())
w = call(g, kiro, .connect)
g.remove(key: kiro.key)
eq(p.dismissed, [MCPHostApprovals.escalationKey(kiro.key, .connect)], "Remove closes the client's open out-of-level prompt")
eq(outOfLevel(w.v), .unanswered, "and its waiting call is refused as unanswered at once")
eq(g.openPromptCount, 0, "no prompt is left open")
p.answerEscalation(kiro.key, .connect, .always)
eq(outOfLevel(w.v), .unanswered, "record removed during the prompt: Always stores nothing, the call is unanswered")
eq(g.records.count, 0, "nothing is stored")
eq(permStore().load().records.count, 0, "nor saved")
clearStores()

// Settings changed the level while the prompt was up.
print("== Gate: Settings changes during an out-of-level prompt ==")
func recordAccess(_ v: MCPGateVerdict?) -> MCPAccess? {
    switch v {
    case .outOfLevel(let r, _, _)?, .declined(let r)?: return r.access
    default: return nil
    }
}
let ckey = MCPHostApprovals.escalationKey(kiro.key, .connect)
now = t0
(g, p) = levelGate(.readOnly)
w = call(g, kiro, .connect)
g.setAccess(key: kiro.key, to: .notAllowed)
eq(p.dismissed, [ckey], "Not allowed in Settings closes the open out-of-level prompt")
check(isDeclined(w.v) && recordAccess(w.v) == .notAllowed, "the waiting call is declined with the Not allowed record")
eq(g.openPromptCount, 0, "no prompt is left open")
p.answerEscalation(kiro.key, .connect, .always)
eq(g.records.first?.access, .notAllowed, "a late Always Allow cannot make a Not allowed client Custom")
check(isDeclined(call(g, kiro, .connect).v) && p.escalations.count == 1, "and Not allowed never asks again")
(g, p) = levelGate(.readOnly)
w = call(g, kiro, .connect)
g.setAccess(key: kiro.key, to: .readAndSettings)
eq(outOfLevel(w.v), .unanswered, "another level that still lacks the tool: unanswered")
eq(recordAccess(w.v), .readAndSettings, "naming the level it is set to now")
_ = call(g, kiro, .connect)
eq(p.escalations.count, 2, "with no cooldown: the next call asks again")
eq(p.escalations.last?.current, .readAndSettings, "about the new level")
g.cancelPending()
(g, p) = levelGate(.readOnly)
w = call(g, kiro, .connect)
let claudeFirst = call(g, claude, .getStatus)
p.answer(claude.key, .answered(.readOnly))
let otherEsc = call(g, claude, .connect)
check(otherEsc.v == nil && g.openPromptCount == 2, "two clients each have an out-of-level prompt up")
g.setAccess(key: kiro.key, to: .fullControl)
eq(w.v, .allowed, "a level that now includes the tool allows the waiting call")
eq(p.dismissed, [ckey], "only that client's prompt is closed")
check(otherEsc.v == nil && g.openPromptCount == 1, "the other client's prompt stays up")
g.removeAll()
eq(outOfLevel(otherEsc.v), .unanswered, "Remove All closes every out-of-level prompt, unanswered")
eq(g.openPromptCount, 0, "none is left open")
_ = claudeFirst
// The answer itself is checked against the record it asked about.
(g, p) = levelGate(.readOnly)
p.keepOnDismiss = true
w = call(g, kiro, .connect)
g.setAccess(key: kiro.key, to: .notAllowed)
g.setAccess(key: kiro.key, to: .readOnly)
p.answerEscalation(kiro.key, .connect, .always)
eq(g.records.first?.access, .readOnly, "a closed prompt's answer is ignored, even with the level back to the one it asked about")
w = call(g, kiro, .connect)
eq(p.escalations.count, 2, "the next call asks again")
g.withdraw(waiter: w.id!)
p.answerEscalation(kiro.key, .connect, .once)
p.keepOnDismiss = false
g.setAccess(key: kiro.key, to: .readAndSettings)
check(call(g, kiro, .connect).v == nil && p.escalations.count == 3,
      "an Allow Once given before a level change is not carried over to the new level")
g.cancelPending()
// Remove clears a cooldown; the next call is a first prompt.
(g, p) = levelGate(.readOnly)
w = call(g, kiro, .connect)
p.answerEscalation(kiro.key, .connect, .deny)
g.remove(key: kiro.key)
check(call(g, kiro, .connect).v == nil && p.asked.count == 2, "after Remove the client is asked from the start")
g.cancelPending()
// Custom: permits by its tools; an unknown name never grants.
(g, p) = levelGate(MCPAccess(level: .custom, tools: ["connect", "future_tool"]))
eq(call(g, kiro, .connect).v, .allowed, "Custom: a checked tool is allowed")
check(call(g, kiro, .getStatus).v == nil && p.escalations.last?.tool == .getStatus, "an unchecked one asks")
g.cancelPending()

// ── Fail closed and the messages ────────────────────────────────────────────
print("== Fail closed and permission messages ==")
if case .failure(let e) = MCPWire.parseRequest(Data("{\"v\":1,\"op\":\"reconnect\",\"args\":{}}".utf8)) {
    eq(e.code, "invalid", "an unknown tool name is rejected on the wire")
} else { check(false, "an unknown tool name is rejected on the wire") }
let rRO = MCPApprovalRecord(host: kiro, access: .readOnly, at: t0)
let tail = " To allow it, set “Kiro” to Full control, or to Custom with connect checked, in AnywayConnect's "
    + "Settings ▸ AI Assistants, then call this tool again."
let head = "“Kiro” is set to Read only in AnywayConnect, and connect is a Control tool. "
eq(MCPServer.permissionError(rRO, .connect, .denied), MCPWireError(code: "permission_required",
   message: head + "The user denied this call." + tail), "permission_required text: denied")
eq(MCPServer.permissionError(rRO, .connect, .unanswered).message, head + "The request was not answered." + tail,
   "permission_required text: unanswered")
eq(MCPServer.permissionError(rRO, .connect, .rateLimited(seconds: 42)).message,
   head + "AnywayConnect asked about this tool less than a minute ago and won't ask again for 42 s." + tail,
   "permission_required text: cooldown")
eq(MCPServer.permissionError(rRO, .connect, .levelChosen).message,
   head + "That level was just chosen in AnywayConnect." + tail, "permission_required text: level chosen")
eq(MCPServer.permissionError(MCPApprovalRecord(host: kiro, access: MCPAccess(level: .custom, tools: ["get_status"]), at: t0),
                             .addRoutingEntries, .denied).message,
   "“Kiro” is set to Custom in AnywayConnect, and add_routing_entries is a Change settings tool. The user denied this call. "
   + "To allow it, set “Kiro” to Read and change settings, or to Custom with add_routing_entries checked, in "
   + "AnywayConnect's Settings ▸ AI Assistants, then call this tool again.", "permission_required text: a settings tool")
eq(MCPServer.pendingError(.timedOut, name: "Kiro", tool: .connect).message, "Waiting for approval in AnywayConnect. "
   + "It is asking whether “Kiro” may use connect; answer the prompt there, then call this tool again.", "approval_pending text")
eq(MCPServer.pendingError(.clientPrompt, name: "Kiro", tool: .connect),
   MCPWireError(code: "approval_pending", message: "AnywayConnect is already asking about another tool for “Kiro”. "
   + "Answer that prompt in AnywayConnect, then call this tool again."), "approval_pending text: client busy")
eq(MCPServer.declinedError(MCPApprovalRecord(host: kiro, access: .notAllowed, at: Date(timeIntervalSince1970: 1_800_000_000))),
   MCPWireError(code: "approval_declined", message: "AnywayConnect is set to not allow “Kiro” (Not allowed since 2027-01-15). "
   + "To change this, open AnywayConnect's Settings ▸ AI Assistants and choose an access level for “Kiro”, then call this tool again."),
   "approval_declined text")
try? FileManager.default.removeItem(atPath: dir)

// ── Both public IPs (split routing) ──
print("== public_ips ==")
for tool in ["get_status", "refresh_public_ip"] {
    let o = outputSchema(tool)
    let props = (o["properties"] as? [String: Any]) ?? [:]
    let pips = (props["public_ips"] as? [String: Any]) ?? [:]
    check(!pips.isEmpty, "\(tool): public_ips in its outputSchema")
    check(!((o["required"] as? [String]) ?? []).contains("public_ips"), "\(tool): public_ips is optional")
    check(((o["required"] as? [String]) ?? []).contains("public_ip"), "\(tool): public_ip stays required")
    eq((pips["required"] as? [String]) ?? [], ["direct", "vpn"], "\(tool): public_ips has direct and vpn")
    let side = ((pips["properties"] as? [String: Any])?["vpn"] as? [String: Any]) ?? [:]
    let st = ((side["properties"] as? [String: Any])?["status"] as? [String: Any]) ?? [:]
    eq((st["enum"] as? [String]) ?? [], ["checking", "known", "unavailable", "not_measured"], "\(tool): side states")
    let old = ((props["public_ip"] as? [String: Any])?["properties"] as? [String: Any])?["status"] as? [String: Any]
    eq((old?["enum"] as? [String]) ?? [], ["off", "checking", "known", "unavailable"], "\(tool): public_ip's states unchanged")
}
let splitIPs: [String: Any] = [
    "direct": ["status": "known", "ip": "219.104.140.147", "country": "JP"],
    "vpn": ["status": "not_measured", "reason": "The VPN's address isn't checked."],
]
matchesOutput("refresh_public_ip", ["public_ip": ["status": "known", "ip": "219.104.140.147", "country": "JP"],
                                    "public_ips": splitIPs], "refresh_public_ip with both")
matchesOutput("refresh_public_ip", ["public_ip": ["status": "known", "ip": "219.104.140.147"]],
              "refresh_public_ip with one address (no public_ips)")
check(schemaProblem(["public_ip": ["status": "known", "ip": "1.2.3.4"],
                     "public_ips": ["direct": ["status": "known", "ip": "1.2.3.4"]]],
                    outputSchema("refresh_public_ip")) != nil, "public_ips without vpn: refused by the schema")
check(schemaProblem(["public_ip": ["status": "not_measured"]], outputSchema("refresh_public_ip")) != nil,
      "public_ip can't be not_measured")
check(((toolsByName["get_status"]?["description"] as? String) ?? "").contains("public_ips"),
      "get_status's description names public_ips")
check(((toolsByName["refresh_public_ip"]?["description"] as? String) ?? "").contains("public_ips"),
      "refresh_public_ip's description names public_ips")
// ── Logs: the helper log's rotation and reads, get_logs' source ────────────────
print("== Logs: PrivilegedFile.rotateLog ==")
let logDir = "/tmp/anyway-scratch/mcp-unit/logs"
let fm = FileManager.default
func resetLogDir() {
    chmod(logDir, 0o755)
    for f in (try? fm.contentsOfDirectory(atPath: logDir)) ?? [] { try? fm.removeItem(atPath: logDir + "/" + f) }
    try? fm.createDirectory(atPath: logDir, withIntermediateDirectories: true)
}
func put(_ path: String, _ text: String) { try? Data(text.utf8).write(to: URL(fileURLWithPath: path)) }
func text(_ path: String) -> String? { (try? Data(contentsOf: URL(fileURLWithPath: path))).map { String(decoding: $0, as: UTF8.self) } }
func names() -> [String] { ((try? fm.contentsOfDirectory(atPath: logDir)) ?? []).sorted() }
let hl = logDir + "/helper.log"
/// A stand-in for the daemon's stderr: rotateLog redirects it, and writes through it
/// show where the daemon's next lines go.
func sinkFD() -> Int32 { open(logDir + "/sink", O_WRONLY | O_CREAT | O_APPEND, 0o644) }
func say(_ fd: Int32, _ s: String) { _ = s.withCString { write(fd, $0, strlen($0)) } }
resetLogDir()
put(hl, "cur\n"); put(hl + ".1", "one\n"); put(hl + ".2", "two\n")
var sink = sinkFD()
eq(PrivilegedFile.rotateLog(path: hl, keep: 2, redirect: [sink]), .rotated, "rotate: .rotated")
eq([text(hl), text(hl + ".1"), text(hl + ".2")], ["", "cur\n", "one\n"],
   "rotate: .2 deleted, .1 renamed to .2, the current file to .1, a fresh current file")
say(sink, "next\n")
eq(text(hl), "next\n", "rotate: the redirected descriptor now writes to the fresh file")
eq(text(hl + ".1"), "cur\n", "and no longer to the old one")
_ = PrivilegedFile.rotateLog(path: hl, keep: 2, redirect: [sink])
say(sink, "third\n")
_ = PrivilegedFile.rotateLog(path: hl, keep: 2, redirect: [sink])
eq(names(), ["helper.log", "helper.log.1", "helper.log.2", "sink"], "after three rotations: the current file and two previous ones")
eq([text(hl), text(hl + ".1"), text(hl + ".2")], ["", "third\n", "next\n"], "each step moved down by one; the oldest is gone")
close(sink)
resetLogDir()
put(hl, "only\n")
sink = sinkFD()
eq(PrivilegedFile.rotateLog(path: hl, keep: 2, redirect: [sink]), .rotated, "missing .1 and .2: still .rotated")
eq(names(), ["helper.log", "helper.log.1", "sink"], "missing .1 and .2: the current file becomes .1, no .2 appears")
eq(text(hl + ".1"), "only\n", "with its content")
close(sink)
resetLogDir()
sink = sinkFD()
eq(PrivilegedFile.rotateLog(path: hl, keep: 2, redirect: [sink]), .created, "no current file: one is created, nothing renamed")
eq(names(), ["helper.log", "sink"], "and no .1")
close(sink)
print("== Logs: rotateLog keeps the mode and owner ==")
resetLogDir()
put(hl, "x\n")
chmod(hl, 0o640)
var before = stat(); lstat(hl, &before)
sink = sinkFD()
_ = PrivilegedFile.rotateLog(path: hl, keep: 2, redirect: [sink])
var after = stat(); lstat(hl, &after)
eq(after.st_mode & 0o7777, 0o640, "the new file has the old file's mode (0640, not the umask's)")
eq([after.st_uid, after.st_gid], [before.st_uid, before.st_gid], "and its owner and group")
close(sink)
resetLogDir()
put(hl, "x\n")
chmod(hl, 0o644)
sink = sinkFD()
_ = PrivilegedFile.rotateLog(path: hl, keep: 2, redirect: [sink])
lstat(hl, &after)
eq(after.st_mode & 0o7777, 0o644, "0644 stays 0644 (the daemon's root:wheel 0644 file)")
close(sink)
print("== Logs: rotateLog refuses a symlink and survives a rename failure ==")
resetLogDir()
put(logDir + "/target", "victim\n")
symlink(logDir + "/target", hl)
sink = sinkFD()
if case .failed(let why) = PrivilegedFile.rotateLog(path: hl, keep: 2, redirect: [sink]) {
    check(why.contains("not a regular file"), "a symlink at the log path is refused (\(why))")
} else { check(false, "a symlink at the log path is refused") }
var lk = stat()
check(lstat(hl, &lk) == 0 && (lk.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK) && !fm.fileExists(atPath: hl + ".1")
      && text(logDir + "/target") == "victim\n", "nothing renamed or created, the link's target untouched")
say(sink, "still\n")
eq(text(logDir + "/sink"), "still\n", "the descriptor still writes where it did")
close(sink)
resetLogDir()
put(hl, "keep\n")
let hardLink = logDir + "/hard"
link(hl, hardLink)
if case .failed = PrivilegedFile.rotateLog(path: hl, keep: 2, redirect: []) {
    check(!fm.fileExists(atPath: hl + ".1"), "a hard-linked log is refused, nothing renamed")
} else { check(false, "a hard-linked log is refused") }
resetLogDir()
put(hl, "keep\n")
sink = sinkFD()
chmod(logDir, 0o555)
let failedRotation = PrivilegedFile.rotateLog(path: hl, keep: 2, redirect: [sink])
if case .failed(let why) = failedRotation {
    check(true, "a rename failure is returned, not thrown (\(why))")
} else { check(false, "a rename failure is returned (got \(failedRotation))") }
say(sink, "connect goes on\n")
chmod(logDir, 0o755)
check(text(hl) == "keep\n" && text(logDir + "/sink") == "connect goes on\n" && !fm.fileExists(atPath: hl + ".1"),
      "after it the log is unchanged and the descriptor keeps writing where it did")
close(sink)
print("== Logs: HelperLog.tailLines ==")
resetLogDir()
check(HelperLog.tailLines(url: URL(fileURLWithPath: hl)) == nil, "no file: nil")
put(hl, "")
eq(HelperLog.tailLines(url: URL(fileURLWithPath: hl)), [], "empty file: no lines")
put(hl, "aaaa\nbbbb\ncccc\n")
eq(HelperLog.tailLines(url: URL(fileURLWithPath: hl), maxBytes: 100), ["aaaa", "bbbb", "cccc"], "within the bound: every line")
eq(HelperLog.tailLines(url: URL(fileURLWithPath: hl), maxBytes: 7), ["cccc"], "the bound cuts bbbb: the cut line is dropped")
eq(HelperLog.tailLines(url: URL(fileURLWithPath: hl), maxBytes: 10), ["bbbb", "cccc"], "the bound lands just after a newline: that line is whole and kept")
eq(HelperLog.tailLines(url: URL(fileURLWithPath: hl), maxBytes: 3), [], "the bound inside the last line: nothing whole")
let bigLine = String(repeating: "x", count: 99) + "\n"
put(hl, String(repeating: bigLine, count: 15_000) + "[last] end\n")
let big = HelperLog.tailLines(url: URL(fileURLWithPath: hl)) ?? []
// 1 MiB holds "[last] end\n" (11 bytes) and 10485 whole 100-byte lines.
eq(HelperLog.maxReadBytes, 1 << 20, "the bound is 1 MiB")
eq(big.count, 10486, "a 1.5 MB file: only the lines in its last 1 MiB")
check(big.last == "[last] end" && big.dropLast().allSatisfy { $0.count == 99 }, "each line returned is whole (\(big.first?.count ?? -1))")
eq(HelperLog.previous(of: URL(fileURLWithPath: hl)).path, hl + ".1", "the previous session is the .1 file")
eq(HelperLog.displayText(nil, previous: false), HelperLog.noFileText, "no current file: its own empty state")
eq(HelperLog.displayText(nil, previous: true), HelperLog.noPreviousText, "no .1: its own empty state")
eq(HelperLog.displayText([], previous: false), HelperLog.emptyText, "an empty file: its own empty state")
eq(HelperLog.displayText(["a", "b"], previous: true), "a\nb\n", "lines as they are")
print("== Logs: get_logs source ==")
func logsCall(_ a: [String: Any]) -> MCPCall? { if case .success(let c) = MCPArgs.validate(op: .getLogs, args: a) { return c }; return nil }
func logsError(_ a: [String: Any]) -> MCPArgError? { if case .failure(let e) = MCPArgs.validate(op: .getLogs, args: a) { return e }; return nil }
eq(logsCall([:]), .getLogs(lines: 50, source: "connection"), "no source: connection, as before")
eq(logsCall(["source": "helper", "lines": 5]), .getLogs(lines: 5, source: "helper"), "source helper")
eq(logsCall(["source": "helper_previous"]), .getLogs(lines: 50, source: "helper_previous"), "source helper_previous")
for bad: Any in ["both", "Helper", "", 5, NSNull(), ["helper"]] {
    eq(logsError(["source": bad])?.field, "source", "source \(bad) is refused, naming source")
}
eq(logsError(["source": "both"])?.message, "source must be connection, helper or helper_previous", "the message lists the sources")
eq(logsError(["source": "helper", "lines": 0])?.field, "lines", "lines is still checked with a source")
eq(MCPCall.getLogs(lines: 5, source: "helper").wireArgs as NSDictionary, ["lines": 5, "source": "helper"] as NSDictionary,
   "the shim forwards the source")
eq(MCPOp.getLogs.category, .read, "get_logs stays a Read tool")
eq((inputProps("get_logs")["source"] as? [String: Any])?["enum"] as? [String], ["connection", "helper", "helper_previous"],
   "inputSchema: source's enum")
check(((toolsByName["get_logs"]?["description"] as? String) ?? "").contains("privileged helper"),
      "get_logs' description names the privileged helper's log")
resetLogDir()
put(hl, "[2026-12-14 10:01:00] [anyway-helper] tunnel started pid=1 host=10.0.0.1 mode=include\n"
        + "Set-Cookie: webvpn=HELPERSECRET\n" + "GET https://sso.example/a?code=HELPERSECRET2\n")
let ht = MCPLogRedactor.helperTail(url: URL(fileURLWithPath: hl), previous: false, lines: 50)
let htLines = ht["lines"] as? [String] ?? []
check(ht["source"] as? String == "helper" && htLines.count == 3 && htLines[0].hasPrefix("[2026-12-14 10:01:00]"),
      "helperTail: the whole current file, source helper")
check(!htLines.joined().contains("HELPERSECRET") && htLines.contains("Set-Cookie: <redacted>")
      && (ht["redactions"] as? Int ?? 0) >= 2, "helperTail goes through MCPLogRedactor's redaction")
matchesOutput("get_logs", ht, "helperTail's result")
eq(MCPLogRedactor.helperTail(url: URL(fileURLWithPath: hl), previous: false, lines: 1)["lines"] as? [String],
   ["GET https://sso.example/a?<redacted>"], "lines: 1 is the last line")
let hp = MCPLogRedactor.helperTail(url: HelperLog.previous(of: URL(fileURLWithPath: hl)), previous: true, lines: 50)
check(hp["source"] as? String == "helper_previous" && (hp["lines"] as? [String])?.isEmpty == true
      && hp["message"] as? String == "No previous privileged helper session", "helper_previous with no .1: a message")
matchesOutput("get_logs", hp, "helper_previous's empty result")
resetLogDir()
print("== Logs: the Connection log's rotation (SessionLog.rotate) ==")
let cl = logDir + "/openconnect.log"
let clURL = URL(fileURLWithPath: cl)
func inode(_ p: String) -> UInt64? { var st = stat(); return lstat(p, &st) == 0 ? UInt64(st.st_ino) : nil }
func modeOf(_ p: String) -> mode_t? { var st = stat(); return lstat(p, &st) == 0 ? st.st_mode & 0o7777 : nil }
eq(SessionLog.rotate(clURL), nil, "no file yet: a fresh one, nothing renamed")
eq(names(), ["openconnect.log"], "only the current file")
eq(text(cl), "", "and it is empty")
put(cl, "session A\n")
chmod(cl, 0o640)
let inoA = inode(cl)
eq(SessionLog.rotate(clURL), nil, "rotation 1")
eq(names(), ["openconnect.log", "openconnect.log.1"], "rotation 1: current and .1")
check(text(cl + ".1") == "session A\n" && inode(cl + ".1") == inoA, "the old file was renamed to .1, not copied")
check(text(cl) == "" && inode(cl) != inoA, "a new, empty current file (a new inode, which the daemon keys on)")
eq(modeOf(cl), 0o640, "the old file's mode 0640 is kept")
put(cl, "session B\n")
eq(SessionLog.rotate(clURL), nil, "rotation 2")
put(cl, "session C\n")
eq(SessionLog.rotate(clURL), nil, "rotation 3")
put(cl, "session D\n")
eq(SessionLog.rotate(clURL), nil, "rotation 4")
eq(names(), ["openconnect.log", "openconnect.log.1", "openconnect.log.2"], "after four: the current file and two before")
eq([text(cl), text(cl + ".1"), text(cl + ".2")], ["", "session D\n", "session C\n"], "newest first: .1 is the last, .2 the one before")
chmod(cl, 0o600)
eq(SessionLog.rotate(clURL), nil, "rotation with mode 0600")
eq(modeOf(cl), 0o600, "0600 kept")
eq(text(cl + ".2"), "session D\n", "C dropped out, D moved to .2")
// A missing .1 in the chain is skipped.
try? fm.removeItem(atPath: cl + ".1")
put(cl, "session E\n")
eq(SessionLog.rotate(clURL), nil, "rotation with no .1")
check(text(cl + ".1") == "session E\n" && text(cl + ".2") == nil, "no .1: nothing moved to .2, the old .2 is dropped")
// A symlink at the path is refused, and its target untouched.
resetLogDir()
put(logDir + "/target", "keep\n")
symlink(logDir + "/target", cl)
check(SessionLog.rotate(clURL)?.contains("not a regular file") == true, "a symlink is refused")
check(text(logDir + "/target") == "keep\n" && names() == ["openconnect.log", "target"], "and nothing is renamed")
resetLogDir()
print("== Logs: each session's start ==")
var tzUTC = Calendar(identifier: .gregorian)
tzUTC.timeZone = TimeZone(identifier: "UTC")!
let sStart = Date(timeIntervalSince1970: 1_798_512_130) // 2026-12-29T02:42:10Z
let sHeader = SessionLog.header(start: sStart, mode: "include", host: "vpn.example.com", name: "Office")
eq(sHeader, "[anyway] session start 2026-12-29T02:42:10Z mode=include endpoint=vpn.example.com name=Office", "the header")
eq(SessionLog.header(start: sStart, mode: "exclude", host: "vpn.example.com", name: ""),
   "[anyway] session start 2026-12-29T02:42:10Z mode=exclude endpoint=vpn.example.com", "no label: the host only")
let sParsed = SessionLog.parseHeader("[2026-12-29 11:42:10] " + sHeader)
check(sParsed?.start == sStart && sParsed?.endpoint == "Office", "parsed back: start and the label")
eq(SessionLog.parseHeader("[x] [anyway] session start 2026-12-29T02:42:10Z mode=exclude endpoint=vpn.example.com")?.endpoint,
   "vpn.example.com", "no name: the host")
eq(SessionLog.parseHeader("[anyway] session start 2026-12-29T02:42:10Z mode=include endpoint=vpn.example.com name=Data Center 2")?.endpoint,
   "Data Center 2", "a label with spaces")
check(SessionLog.parseHeader("[2026-12-29 11:42:10] [anyway] phase 1 OK") == nil
      && SessionLog.parseHeader("[anyway] session start yesterday") == nil, "other lines and a bad time are not a header")
let utcZone = TimeZone(identifier: "UTC")!
eq(SessionLog.parseStamp("[2026-12-29 02:42:10] [anyway] x", timeZone: utcZone), sStart, "a line stamp")
check(SessionLog.parseStamp("no stamp", timeZone: utcZone) == nil && SessionLog.parseStamp("[2026-12-29 02:42] x", timeZone: utcZone) == nil,
      "lines without a whole stamp have none")
put(cl, "[2026-12-29 11:42:10] " + sHeader + "\n[2026-12-29 11:42:11] [anyway] phase 1 OK\n")
put(cl + ".1", "[2026-12-28 09:00:00] [anyway] phase 1 OK, an older app's file with no header\n")
put(cl + ".2", "no stamps at all\n")
let sMtime = Date(timeIntervalSince1970: 1_790_000_000)
try? fm.setAttributes([.modificationDate: sMtime], ofItemAtPath: cl + ".2")
let connSessions = SessionLog.sessions(.connection, base: clURL, timeZone: utcZone)
eq(connSessions.map(\.index), [0, 1, 2], "Connection: Current, 1 and 2")
check(connSessions[0].start == sStart && connSessions[0].startSource == .header && connSessions[0].endpoint == "Office", "the current file: from its header")
check(connSessions[1].start == SessionLog.parseStamp("[2026-12-28 09:00:00]", timeZone: utcZone) && connSessions[1].startSource == .firstLine
      && connSessions[1].endpoint == nil, "no header: the first stamped line")
check(connSessions[2].start == sMtime && connSessions[2].startSource == .modified, "no stamp: the file's mtime")
put(hl, "[2026-12-29 02:40:00] [anyway-helper] helper log not rotated: x\n"
        + "[2026-12-29 02:42:12] [anyway-helper] tunnel started pid=1 host=10.0.0.1 mode=include\n")
put(hl + ".1", "[2026-12-28 08:00:00] [anyway-helper] listening on x\n")
let helperSessions = SessionLog.sessions(.helper, base: URL(fileURLWithPath: hl), timeZone: utcZone)
eq(helperSessions.map(\.index), [0, 1], "Privileged helper: Current and the one .1 there is")
check(helperSessions[0].start == SessionLog.parseStamp("[2026-12-29 02:42:12]", timeZone: utcZone) && helperSessions[0].startSource == .header,
      "the helper: its tunnel started line, not the earlier line")
check(helperSessions[1].startSource == .firstLine && helperSessions[1].endpoint == nil, "no tunnel started: the first stamped line")
try? fm.removeItem(atPath: hl)
let noCurrent = SessionLog.sessions(.helper, base: URL(fileURLWithPath: hl), timeZone: utcZone)
check(noCurrent.first?.index == 0 && noCurrent.first?.start == nil, "a missing current file is still listed, with no start")
print("== Logs: the Session pop-up's labels ==")
let labelNow = Date(timeIntervalSince1970: 1_798_600_000) // 2026-12-30
func mkSess(_ i: Int, _ d: Date?, _ ep: String?) -> LogSessionInfo {
    LogSessionInfo(index: i, url: clURL, start: d, startSource: d == nil ? .none : .header, endpoint: ep)
}
eq(SessionLog.label(mkSess(0, sStart, "Singapore, SG"), now: labelNow, calendar: tzUTC), "Dec 29 02:42 · Singapore, SG (Current)",
   "the current session: its start and endpoint, then (Current)")
eq(SessionLog.label(mkSess(0, sStart, nil), now: labelNow, calendar: tzUTC), "Dec 29 02:42 (Current)", "current, no endpoint")
eq(SessionLog.label(mkSess(0, sStart, "Office"), now: labelNow.addingTimeInterval(5 * 86400), calendar: tzUTC),
   "Dec 29 2026 02:42 · Office (Current)", "current in another year: with the year")
eq(SessionLog.label(LogSessionInfo(index: 0, url: clURL, start: sStart, startSource: .firstLine, endpoint: nil), now: labelNow, calendar: tzUTC),
   "Dec 29 02:42 (Current)", "current from its first stamped line (the helper's form)")
eq(SessionLog.label(mkSess(0, nil, nil), now: labelNow, calendar: tzUTC), "Current", "current, start unknown: Current alone")
eq(SessionLog.label(LogSessionInfo(index: 0, url: clURL, start: sStart, startSource: .modified, endpoint: nil), now: labelNow, calendar: tzUTC),
   "Current", "current with only an mtime (its last write, not its start): Current alone")
eq(SessionLog.label(mkSess(1, sStart, "Office"), now: labelNow, calendar: tzUTC), "Dec 29 02:42 · Office", "this year: date, time and endpoint")
eq(SessionLog.label(mkSess(2, sStart, nil), now: labelNow, calendar: tzUTC), "Dec 29 02:42", "no endpoint: the time only")
eq(SessionLog.label(mkSess(1, sStart, nil), now: labelNow.addingTimeInterval(5 * 86400), calendar: tzUTC), "Dec 29 2026 02:42",
   "another year: with the year")
eq(SessionLog.label(mkSess(2, nil, nil), now: labelNow, calendar: tzUTC), "Session 2", "no start at all")
print("== Logs: get_logs session ==")
eq(logsCall(["session": "1"]), .getLogs(lines: 50, source: "connection", session: "1"), "session 1 of the connection log")
eq(logsCall(["source": "helper", "session": 2]), .getLogs(lines: 50, source: "helper", session: "2"), "session as a number")
eq(logsCall(["session": 0]), .getLogs(lines: 50, source: "connection", session: "current"), "0 is current")
eq(logsCall(["session": "2026-12-29T02:42:10Z", "lines": 3]),
   .getLogs(lines: 3, source: "connection", session: "2026-12-29T02:42:10Z"), "session by its ISO start")
eq(logsCall(["source": "helper_previous"]), .getLogs(lines: 50, source: "helper_previous", session: "current"),
   "helper_previous is still accepted")
eq(logsCall(["source": "helper_previous", "session": "current"]), .getLogs(lines: 50, source: "helper_previous"),
   "helper_previous with session current")
eq(logsError(["source": "helper_previous", "session": "2"])?.field, "session", "helper_previous with another session is refused")
for bad: Any in ["3", 3, -1, "previous", "", "yesterday", true, NSNull(), ["1"], String(repeating: "1", count: 41)] {
    eq(logsError(["session": bad])?.field, "session", "session \(bad) is refused, naming session")
}
eq(logsError(["session": "x"])?.message, "session must be current, 1, 2 or a session's start time in ISO 8601", "the message")
eq(MCPCall.getLogs(lines: 5, source: "helper", session: "1").wireArgs as NSDictionary,
   ["lines": 5, "source": "helper", "session": "1"] as NSDictionary, "the shim forwards the session")
eq(MCPCall.getLogs(lines: 5, source: "helper").wireArgs as NSDictionary, ["lines": 5, "source": "helper"] as NSDictionary,
   "current is left out, as before")
let sessionProp = inputProps("get_logs")["session"] as? [String: Any]
check(sessionProp?["type"] as? String == "string" && sessionProp?["default"] as? String == "current"
      && ((sessionProp?["description"] as? String) ?? "").contains("ISO 8601"), "inputSchema: session")
check(((toolsByName["get_logs"]?["description"] as? String) ?? "").contains("deprecated"),
      "the description says helper_previous is deprecated")
resetLogDir()
put(cl, "[2026-12-29 11:42:10] " + sHeader + "\nGET https://sso.example/a?code=SECRETNOW\n")
put(cl + ".1", "[2026-12-28 09:00:00] [anyway] " + SessionLog.header(start: Date(timeIntervalSince1970: 1_798_448_400),
    mode: "exclude", host: "vpn2.example.com", name: "") + "\nSet-Cookie: webvpn=SECRETOLD\n")
func logOK(_ r: Result<[String: Any], MCPWireError>) -> [String: Any]? { if case .success(let v) = r { return v }; return nil }
let c0 = logOK(MCPServer.logResult(type: .connection, base: clURL, source: "connection", session: "current", lines: 50))
check(c0?["session"] as? String == "current" && c0?["session_start"] as? String == "2026-12-29T02:42:10Z"
      && (c0?["lines"] as? [String])?.count == 2, "current: its lines and its start")
check(!((c0?["lines"] as? [String]) ?? []).joined().contains("SECRETNOW"), "redacted as before")
let sListed = (c0?["sessions"] as? [[String: Any]]) ?? []
eq(sListed.map { $0["session"] as? String ?? "" }, ["current", "1"], "sessions lists the files there are")
eq(sListed.last?["start"] as? String, "2026-12-28T09:00:00Z", "with each start")
eq(sListed.first?["endpoint"] as? String, "Office", "and the endpoint where known")
if let c0 { matchesOutput("get_logs", c0, "the session result") }
let c1 = logOK(MCPServer.logResult(type: .connection, base: clURL, source: "connection", session: "1", lines: 50))
check(c1?["session"] as? String == "1" && (c1?["lines"] as? [String])?.last == "Set-Cookie: <redacted>", "session 1: the .1 file, redacted")
let sByTime = logOK(MCPServer.logResult(type: .connection, base: clURL, source: "connection",
                                         session: "2026-12-28T18:00:00+09:00", lines: 50))
eq(sByTime?["session"] as? String, "1", "a start time with an offset picks the same session")
if case .failure(let e) = MCPServer.logResult(type: .connection, base: clURL, source: "connection",
                                                 session: "2026-01-01T00:00:00Z", lines: 50) {
    check(e.code == "not_found" && e.message.contains("sessions"), "a time no session started at: not_found")
} else { check(false, "an unknown start time fails") }
let c2 = logOK(MCPServer.logResult(type: .connection, base: clURL, source: "connection", session: "2", lines: 50))
check(c2?["message"] as? String == "No previous connection session" && (c2?["lines"] as? [String])?.isEmpty == true
      && c2?["session_start"] is NSNull, "session 2 with no .2: a message, no start")
put(hl + ".1", "[2026-12-14 09:00:00] [anyway-helper] tunnel started pid=1 host=10.0.0.1 mode=exclude\n")
let sAlias = logOK(MCPServer.logResult(type: .helper, base: URL(fileURLWithPath: hl), source: "helper_previous",
                                         session: "1", lines: 50))
check(sAlias?["source"] as? String == "helper_previous" && sAlias?["session"] as? String == "1"
      && (sAlias?["lines"] as? [String])?.count == 1, "helper_previous reads the helper's session 1")
resetLogDir()
print("== Proxy rules: plain names ==")
for n in ["localhost", "intranet", "*.intranet", ".intranet", "LOCALHOST", "printer-2"] {
    eq(ProxyRules.problem(n), .plainName, "proxy rule '\(n)': a plain name, always direct anyway")
}
eq(ProxyRules.problem("git.corp.example"), nil, "a dotted name is a rule")
eq(ProxyRules.problem("bad_name.example"), .badName, "a malformed dotted name is still badName")
eq(ProxyRules.problem("fd00::1"), .ipv6, "IPv6 keeps its own message")
check(SplitEntryError.plainName.message.contains("always go direct"), "the message says why the rule isn't needed")
if case .failure(let e) = SplitTunnelRules.parse("intranet") { eq(e, .badName, "routing lists keep badName for a plain name") }
do {
    let r = try? MCPProxyRuleEditor.apply(.add([ProxyRule(pattern: "localhost", action: .direct)]), to: base).get()
    check(r == nil, "add_proxy_rules refuses localhost")
    if case .failure(let e) = MCPProxyRuleEditor.apply(.add([ProxyRule(pattern: "localhost", action: .direct)]), to: base) {
        check(e.message.contains("always go direct"), "with the plain-name reason (\(e.message))")
    }
}
print("== check_route ==")
do {
    eq(argOK(.checkRoute, ["host": "Git.Corp.Example."]), .checkRoute(profile: nil, host: "git.corp.example"),
       "check_route: lowercased, trailing dot dropped")
    eq(argOK(.checkRoute, ["host": "10.1.2.3", "profile": "Work"]), .checkRoute(profile: "Work", host: "10.1.2.3"),
       "check_route: an IPv4 address and a profile")
    eq(argErr(.checkRoute, [:])?.message, "host is required", "check_route: host required")
    eq(argErr(.checkRoute, ["host": 1])?.field, "host", "check_route: host must be a string")
    for (bad, why) in [("*.corp.example", "pattern"), (".corp.example", "pattern"), ("10.0.0.0/8", "network"),
                       ("fd00::1", "IPv6"), ("a b.example", "host name"), ("", "empty"), ("a..b", "host name")] {
        check(argErr(.checkRoute, ["host": bad])?.message.contains(why) == true,
              "check_route: '\(bad)' refused (\(argErr(.checkRoute, ["host": bad])?.message ?? "accepted"))")
    }
    eq(argErr(.checkRoute, ["host": "a.example", "mode": "include"])?.message, "unknown argument 'mode'",
       "check_route: no mode argument")
    eq(MCPOp.checkRoute.category, .read, "check_route is a read tool")
    check(MCPAccess.readOnly.permits(.checkRoute), "Read only permits check_route")
    eq(annot("check_route"), [true, false, true, true], "check_route annotations: read-only, open world (DNS)")
    eq(required("check_route"), ["host"], "check_route: host required in the schema")
    check(MCPCore.instructions.contains("check_route"), "the instructions mention check_route")

    // Include mode, not connected: the settings alone.
    let inc = MCPRoutingSettings(mode: .include, exclude: ["192.168.1.0/24"], include: ["*.corp.example", "10.0.0.0/8"],
                                 localNetwork: true, proxyEnabled: true, proxyPort: 11080,
                                 proxyRules: [ProxyRule(pattern: "git.corp.example", action: .proxy)], proxyDefault: .direct)
    var c = MCPRouteCheck.evaluate(host: "git.corp.example", addresses: ["52.20.0.9"], settings: inc, live: nil, kernel: nil)
    eq(c, [MCPRouteCheckAddress(address: "52.20.0.9", path: "vpn", expectedPath: "vpn", decidedBy: "list",
                                entry: "*.corp.example", route: nil)], "include, offline: a name under a listed domain goes through the VPN")
    c = MCPRouteCheck.evaluate(host: "example.org", addresses: ["93.184.216.34"], settings: inc, live: nil, kernel: nil)
    eq(c.first?.path, "direct", "include, offline: an unlisted name goes direct")
    eq(c.first?.decidedBy, "default", "include, offline: by the mode's default")
    eq(MCPRouteCheck.evaluate(host: "10.1.2.3", addresses: ["10.1.2.3"], settings: inc, live: nil, kernel: nil).first?.entry,
       "10.0.0.0/8", "include, offline: an address inside a listed network")
    eq(MCPRouteCheck.coveringDomain("corp.example", inc.include), "*.corp.example", "a wildcard entry covers its apex")
    eq(MCPRouteCheck.coveringDomain("xcorp.example", inc.include), nil, "a suffix that isn't a parent domain doesn't match")
    // Exclude mode: the list is direct, everything else through the VPN.
    var ex = inc
    ex.mode = .exclude
    ex.exclude = ["github.com", "192.168.1.0/24"]
    eq(MCPRouteCheck.evaluate(host: "api.github.com", addresses: ["20.27.177.116"], settings: ex, live: nil, kernel: nil).first?.path,
       "direct", "exclude, offline: a name under an excluded domain goes direct")
    eq(MCPRouteCheck.evaluate(host: "intranet.example", addresses: ["10.9.9.9"], settings: ex, live: nil, kernel: nil).first?.path,
       "vpn", "exclude, offline: anything else goes through the VPN")

    // Connected: the routing table decides, the session routes say why.
    let rows = [MCPSessionRoute(destination: "52.20.0.9/32", path: "vpn", owner: "*.corp.example (git.corp.example)",
                                state: "in_place", added: nil, addedSource: "first_answer", lastAnswer: nil),
                MCPSessionRoute(destination: "172.17.0.0/16", path: "vpn", owner: "Server", state: "in_place",
                                added: nil, addedSource: "session_start", lastAnswer: nil),
                MCPSessionRoute(destination: "10.9.0.53/32", path: "vpn", owner: "VPN DNS", state: "in_place",
                                added: nil, addedSource: "session_start", lastAnswer: nil),
                MCPSessionRoute(destination: "0.0.0.0/0", path: "vpn", owner: "Scoped default", state: "in_place",
                                added: nil, addedSource: "session_start", lastAnswer: nil)]
    let kernel = [MCPKernelRoute(destination: "0.0.0.0/0", netif: "en0", scoped: false),
                  MCPKernelRoute(destination: "0.0.0.0/0", netif: "utun4", scoped: true),
                  MCPKernelRoute(destination: "10.0.0.0/8", netif: "utun4", scoped: false),
                  MCPKernelRoute(destination: "172.17.0.0/16", netif: "utun4", scoped: false),
                  MCPKernelRoute(destination: "10.9.0.53/32", netif: "utun4", scoped: false),
                  MCPKernelRoute(destination: "52.20.0.9/32", netif: "utun4", scoped: false),
                  MCPKernelRoute(destination: "52.20.0.10/32", netif: "utun4", scoped: false)]
    let live = MCPRouteCheckLive(tundev: "utun4", mode: .include, rows: rows)
    c = MCPRouteCheck.evaluate(host: "git.corp.example", addresses: ["52.20.0.9"], settings: inc, live: live, kernel: kernel)
    eq(c, [MCPRouteCheckAddress(address: "52.20.0.9", path: "vpn", expectedPath: "vpn", decidedBy: "list",
                                entry: "*.corp.example", route: "52.20.0.9/32")], "connected: a listed domain's /32 on the utun")
    c = MCPRouteCheck.evaluate(host: "build.corp.example", addresses: ["52.20.0.10"], settings: inc, live: live, kernel: kernel)
    eq([c.first?.decidedBy, c.first?.entry, c.first?.route], ["list", "*.corp.example", "52.20.0.10/32"],
       "connected: a new /32 the Routes tab hasn't picked up yet still reads as the list's")
    c = MCPRouteCheck.evaluate(host: "172.17.4.4", addresses: ["172.17.4.4"], settings: inc, live: live, kernel: kernel)
    eq([c.first?.path, c.first?.expectedPath, c.first?.decidedBy, c.first?.entry], ["vpn", "direct", "server", "Server"],
       "connected: a server-pushed route takes an unlisted address through the VPN")
    eq(MCPRouteCheck.evaluate(host: "10.9.0.53", addresses: ["10.9.0.53"], settings: inc, live: live, kernel: kernel).first?.decidedBy,
       "vpn_dns", "connected: the VPN DNS server's own route")
    c = MCPRouteCheck.evaluate(host: "example.org", addresses: ["93.184.216.34"], settings: inc, live: live, kernel: kernel)
    eq([c.first?.path, c.first?.decidedBy, c.first?.route], ["direct", "default", "0.0.0.0/0"],
       "connected: the scoped default is ignored, the physical default carries an unlisted host")
    var saved = inc
    saved.mode = .exclude
    eq(MCPRouteCheck.evaluate(host: "example.org", addresses: ["93.184.216.34"], settings: saved, live: live, kernel: kernel).first?.expectedPath,
       "direct", "connected: expectations follow the session's mode, not a saved switch")

    // The result object and its message.
    var o = MCPRoutingTools.routeCheckResult(host: "git.corp.example", id: "p1", name: "Work", active: true, settings: inc,
                                             live: live, kernel: kernel, addresses: ["52.20.0.9"], resolveError: nil)
    matchesOutput("check_route", o, "check_route connected")
    eq(o["path"] as? String, "vpn", "result: path")
    eq(o["connected"] as? Bool, true, "result: connected")
    eq(o["name_entry"] as? String, "*.corp.example", "result: the name's entry")
    eq((o["local_proxy"] as? [String: Any])?["rule"] as? String, "git.corp.example", "result: the proxy rule that matched")
    eq(o["message"] as? String, "git.corp.example goes through the VPN: the Include list's entry *.corp.example covers it.",
       "result: message")
    o = MCPRoutingTools.routeCheckResult(host: "nowhere.invalid", id: "p1", name: "Work", active: true, settings: inc,
                                         live: nil, kernel: nil, addresses: [], resolveError: "not known")
    matchesOutput("check_route", o, "check_route unresolved, offline")
    eq(o["path"] as? String, "direct", "unresolved, offline: the name's own entry (none) decides")
    check((o["message"] as? String)?.contains("would go direct") == true && (o["message"] as? String)?.contains("didn't resolve") == true
          && (o["message"] as? String)?.contains("Not connected") == true, "unresolved, offline: the message says all three")
    o = MCPRoutingTools.routeCheckResult(host: "split.example", id: "p1", name: "Work", active: true, settings: inc,
                                         live: live, kernel: kernel, addresses: ["52.20.0.9", "93.184.216.34"], resolveError: nil)
    eq(o["path"] as? String, "mixed", "two addresses on two paths: mixed")
    check((o["message"] as? String)?.contains("differs from the settings for 52.20.0.9") == true,
          "mixed: the message names the address the table routes differently (\(o["message"] as? String ?? ""))")
    o = MCPRoutingTools.routeCheckResult(host: "10.9.0.53", id: "p1", name: "Work", active: true, settings: inc,
                                         live: live, kernel: kernel, addresses: ["10.9.0.53"], resolveError: nil)
    check((o["message"] as? String)?.contains("differs") == false,
          "an explained difference (the VPN DNS route) isn't flagged (\(o["message"] as? String ?? ""))")
    // The resolver: localhost answers without the network; an invalid name fails fast.
    eq(try? HostResolver.ipv4("localhost").get(), ["127.0.0.1"], "resolver: localhost")
    if case .failure = HostResolver.ipv4("nowhere.invalid", timeout: 5) { check(true, "resolver: .invalid fails") }
    else { check(false, "resolver: .invalid fails") }
}
print("== RESULT: \(passed) passed, \(failed) failed ==")
exit(failed == 0 ? 0 : 1)
