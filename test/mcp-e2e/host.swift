import Foundation

// ── Stub host for the MCP end-to-end test ────────────────────────────────────
//
// Built by test/mcp-e2e/run.sh into /tmp/anyway-scratch/mcp-e2e/Host.app, signed
// me.kairyu.anywayconnect.mcpe2e, from PrivilegedProtocol.swift, MCPWire.swift,
// MCPHostIdentity.swift, MCPHostApprovals.swift, MCPServer.swift, MCPLogRedactor.swift, HelperLog.swift,
// PrivilegedRoute.swift, SplitTunnelRules.swift, ProxyRules.swift, MCPRouting.swift and this file only. Its approvals store is a scratch path under the e2e directory. Config.swift, VPNRunner.swift
// and AppDelegate.swift are not compiled in, so it cannot read the real config, start
// a tunnel or reach the privileged daemon. Its socket lives under its own identifier's
// Application Support folder, never the real app's.
//
// The MCPAppControl stub is an in-memory state machine that mirrors the real app's
// phases, including a switch keeping `connecting` across both halves. Its profile
// switch only moves the active index, as the real one only changes the active profile.
// Routing is held per profile in memory. A save bumps the change count and, 0.6 s later
// while connected, evaluates the session's profile as the app does: a mode other than
// the session's needs a reconnect, a list holding refuse.example is refused, an
// unchanged one is up to date, anything else is applied. "Unchanged" compares what the
// tunnel gets (the mode, that mode's list and the proxy switch), so an edit to the
// other mode's list is up to date, as LiveSplit.decide finds. One evaluation runs at a
// time: an applied one takes `apply-delay` seconds (0 unless the control file sets it),
// and a save during it is evaluated 0.6 s after it ends, as LiveSplitScheduler does.
//
//   host --log <fixture.log> [--helper-log <fixture-helper.log>] --store <e2e dir>/state/approved-hosts.json
//        [--approval-wait <seconds>] [--ctl <file>] [--disabled]
//   SIGUSR1 toggles the setting; SIGUSR2 reads --ctl (see CtlPrompt); SIGTERM/SIGINT
//   remove the socket and exit. The pid goes to /tmp/anyway-scratch/mcp-e2e/host.pid.

final class StubControl: MCPAppControl {
    static let connectDelay = 2.5
    static let switchDisconnectDelay = 1.5
    // Long enough for the driver to switch profiles and poll, paced, while busy.
    static let disconnectDelay = 2.5

    var busy = false
    var connectingKey: String?
    var connected: (key: String, host: String)?
    var inFlight = false
    var activeIndex = 0
    let logURL: URL
    let helperLogURL: URL

    // Home has its own "office" key, so a tunnel left on Work's office after a switch
    // must still be reported as Work's. The two "Lab" profiles share a name.
    let profiles = [
        MCPSnapshot.Profile(id: "p-work", name: "Work", endpoints: [
            .init(key: "office", label: "Office", host: "vpn-office.example.com", favorite: true),
            .init(key: "dc2", label: "Data Center 2", host: "vpn-dc2.example.com", favorite: false),
            .init(key: "dup1", label: "Dup", host: "dup1.example.com", favorite: false),
            .init(key: "dup2", label: "Dup", host: "dup2.example.com", favorite: false),
        ]),
        MCPSnapshot.Profile(id: "p-home", name: "Home", endpoints: [
            .init(key: "home", label: "Home Gateway", host: "vpn-home.example.com", favorite: false),
            .init(key: "office", label: "Home Office", host: "vpn-homeoffice.example.com", favorite: false),
        ]),
        MCPSnapshot.Profile(id: "lab-a", name: "Lab", endpoints: [
            .init(key: "lab", label: "Lab A", host: "lab-a.example.com", favorite: false),
        ]),
        MCPSnapshot.Profile(id: "lab-b", name: "Lab", endpoints: [
            .init(key: "lab", label: "Lab B", host: "lab-b.example.com", favorite: false),
        ]),
    ]

    init(logURL: URL, helperLogURL: URL) { self.logURL = logURL; self.helperLogURL = helperLogURL }

    // ── Routing ──
    static let evaluateDelay = 0.6
    var routing: [String: MCPRoutingSettings] = [
        "p-work": MCPRoutingSettings(mode: .include, exclude: ["192.168.1.0/24"], include: ["corp.example"],
                                     localNetwork: true, proxyEnabled: false, proxyPort: 11080),
        "p-home": MCPRoutingSettings(mode: .exclude, exclude: ["8.8.8.8"], include: [],
                                     localNetwork: false, proxyEnabled: false, proxyPort: 11081),
        "lab-a": MCPRoutingSettings(mode: .exclude, exclude: [], include: [], localNetwork: false,
                                    proxyEnabled: false, proxyPort: 11080),
        "lab-b": MCPRoutingSettings(mode: .exclude, exclude: [], include: [], localNetwork: false,
                                    proxyEnabled: false, proxyPort: 11080),
    ]
    var changeSeq = 0
    var outcome: MCPLiveStatus.Outcome?
    var session: (profileID: String, mode: SplitMode)?
    var lastApplied: MCPRoutingSettings?
    /// How long an update that sends something takes; set by `apply-delay <s>`.
    var applyDelay: TimeInterval = 0
    private var evaluating = false
    private var evaluateAgain = false

    func mcpRouting(profileID: String) -> MCPRoutingSettings? { routing[profileID] }

    func mcpSaveRouting(profileID: String, _ settings: MCPRoutingSettings) -> Bool {
        guard routing[profileID] != nil else { return false }
        routing[profileID] = settings
        changeSeq += 1
        NSLog("stub: routing saved %@ mode=%@ include=%@ exclude=%@ proxy=%@ proxy_rules=%d default=%@", profileID,
              settings.mode.rawValue, settings.include.joined(separator: ","), settings.exclude.joined(separator: ","),
              settings.proxyEnabled ? "on" : "off", settings.proxyRules.count, settings.proxyDefault.rawValue)
        scheduleEvaluation()
        return true
    }

    func scheduleEvaluation() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.evaluateDelay) { self.evaluate() }
    }

    /// What the tunnel gets from these settings.
    private static func sent(_ s: MCPRoutingSettings?) -> [String]? {
        s.map { [$0.mode.rawValue, $0.proxyEnabled ? "proxy" : "-"] + $0.list($0.mode) }
    }

    private func evaluate() {
        if evaluating { evaluateAgain = true; return }
        guard connected != nil, !busy, let session, let s = routing[session.profileID] else { return }
        let seq = changeSeq
        let mode = { (m: SplitMode) in m == .include ? "Include" : "Exclude" }
        let o: MCPLiveStatus.Outcome
        if s.mode != session.mode {
            o = .init(seq: seq, state: .needsReconnect, message: "Connected in \(mode(session.mode)) mode. Switching to "
                + "\(mode(s.mode)) takes effect when you reconnect.", willRetry: false, profileID: session.profileID)
        } else if s.list(s.mode).contains("refuse.example") {
            o = .init(seq: seq, state: .refused, message: "Couldn't apply the change to the running VPN: the stub "
                + "refuses refuse.example. It takes effect when you reconnect.", willRetry: false, profileID: session.profileID)
        } else if Self.sent(s) == Self.sent(lastApplied) {
            o = .init(seq: seq, state: .upToDate, message: "The connected VPN already has these settings.",
                      willRetry: false, profileID: session.profileID)
        } else {
            o = .init(seq: seq, state: .applied, message: "Applied to the connected VPN.", willRetry: false,
                      profileID: session.profileID)
        }
        let delay = o.state == .applied ? applyDelay : 0
        evaluating = true
        NSLog("stub: evaluating seq=%d for %.1f s", seq, delay)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            self.evaluating = false
            if self.connected != nil {
                if o.state == .applied { self.lastApplied = s }
                self.outcome = o
                NSLog("stub: live %@ seq=%d", o.state.rawValue, seq)
            }
            if self.evaluateAgain {
                self.evaluateAgain = false
                self.scheduleEvaluation()
            }
        }
    }

    func control(_ w: [String]) {
        if w.count == 2, w[0] == "apply-delay", let d = TimeInterval(w[1]) {
            applyDelay = d
            NSLog("stub: apply-delay %.1f", d)
        } else if w.count == 3, w[0] == "settings-add", var s = routing[w[1]] {
            s.setList(s.mode, s.list(s.mode) + [w[2]])
            _ = mcpSaveRouting(profileID: w[1], s)
        }
    }

    var mcpLiveStatus: MCPLiveStatus {
        MCPLiveStatus(connected: connected != nil, busy: busy, changeSeq: changeSeq, outcome: outcome)
    }

    var mcpServerRoutes: MCPServerRoutes? {
        guard connected != nil, let session else { return nil }
        return MCPServerRoutes(sessionMode: session.mode, gateway: "198.51.100.1", dns: ["10.9.0.53"],
                               domains: ["corp.example"], entries: [
            .init(direction: "vpn", family: "ipv4", range: "10.0.0.0/8", status: "overridden-by-list"),
            .init(direction: "direct", family: "ipv4", range: "52.84.0.0/15", status: "dropped-include-mode"),
            .init(direction: "vpn", family: "ipv6", range: "fd00::/8", status: "dropped-include-mode"),
        ])
    }

    /// Status ▸ Routes for the session's profile: a domain route answered 30 s ago,
    /// a static one and a server route (session start), none for other profiles.
    func mcpSessionRoutes(profileID: String) -> [MCPSessionRoute]? {
        guard connected != nil, let session, session.profileID == profileID else { return nil }
        let start = Date(timeIntervalSince1970: 1_798_000_000)
        return [
            .init(destination: "52.20.0.1/32", path: "vpn", owner: "corp.example (wiki.corp.example)", state: "in_place",
                  added: start.addingTimeInterval(65), addedSource: "first_answer",
                  lastAnswer: start.addingTimeInterval(600)),
            .init(destination: "10.20.0.0/16", path: "vpn", owner: "10.20.0.0/16", state: "in_place",
                  added: start.addingTimeInterval(2), addedSource: "adopted", lastAnswer: nil),
            .init(destination: "10.0.0.0/8", path: "vpn", owner: "Server", state: "unknown",
                  added: start, addedSource: "session_start", lastAnswer: nil),
        ]
    }
    // check_route: a fixed table matching mcpSessionRoutes, and fixed answers.
    func mcpRouteCheckLive(profileID: String) -> MCPRouteCheckLive? {
        guard let rows = mcpSessionRoutes(profileID: profileID), let session else { return nil }
        return MCPRouteCheckLive(tundev: "utun9", mode: session.mode, rows: rows)
    }
    func mcpKernelRoutes() -> [MCPKernelRoute]? {
        [.init(destination: "0.0.0.0/0", netif: "en0", scoped: false),
         .init(destination: "0.0.0.0/0", netif: "utun9", scoped: true),
         .init(destination: "10.0.0.0/8", netif: "utun9", scoped: false),
         .init(destination: "10.20.0.0/16", netif: "utun9", scoped: false),
         .init(destination: "52.20.0.1/32", netif: "utun9", scoped: false)]
    }
    func mcpResolve(_ host: String) -> Result<[String], ResolveError> {
        switch host {
        case "wiki.corp.example": return .success(["52.20.0.1"])
        case "nowhere.invalid":   return .failure(.init(message: "nodename nor servname provided, or not known"))
        default:                  return .success(["93.184.216.34"])
        }
    }
    var mcpSnapshot: MCPSnapshot {
        let phase: MCPSnapshot.Phase = busy
            ? (connectingKey != nil ? .connecting : .disconnecting)
            : (connected != nil ? .connected : .disconnected)
        let info = Bundle.main.infoDictionary ?? [:]
        return MCPSnapshot(
            phase: phase, busy: busy,
            connectedKey: connected?.key, connectedHost: connected?.host,
            connectingKey: connectingKey,
            profiles: profiles, activeProfileIndex: activeIndex,
            publicIP: .known(ip: "198.51.100.7", country: "JP"),
            appVersion: info["CFBundleShortVersionString"] as? String ?? "0.0.0",
            appBuild: info["CFBundleVersion"] as? String ?? "0",
            // Split routing while connected, as an Include session without the Local
            // VPN proxy reads: the direct side known, the VPN side not checked.
            publicIPs: connected == nil ? nil : .init(direct: .known(ip: "198.51.100.7", country: "JP"),
                                                       vpn: .notMeasured(reason: "no route through the VPN")))
    }

    /// As on a Mac with no privileged method installed, so get_status carries `detail`.
    var mcpPrivilegedRoute: PrivilegedRoute {
        .make(inUse: .none, selected: .daemon, daemon: .notInstalled, rootHelperInstalled: false)
    }
    /// The host from the profile active when the connect half starts, as the real
    /// startConnect reads the active profile.
    private func host(_ key: String) -> String {
        profiles[activeIndex].endpoints.first { $0.key == key }?.host ?? "?"
    }

    private func connectHalf(_ key: String) {
        busy = true
        connectingKey = key
        let host = host(key)
        let profileID = profiles[activeIndex].id
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectDelay) {
            self.connected = (key, host)
            self.busy = false
            self.connectingKey = nil
            let s = self.routing[profileID]
            self.session = (profileID, s?.mode ?? .exclude)
            self.lastApplied = s
            self.outcome = nil
            NSLog("stub: connected %@", key)
            // The app's connect-complete evaluation.
            self.scheduleEvaluation()
        }
    }

    func mcpRequestConnect(key: String) {
        guard !busy else { return }
        NSLog("stub: connect %@", key)
        if connected != nil {
            busy = true
            connectingKey = key
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.switchDisconnectDelay) {
                self.connected = nil
                self.session = nil
                self.outcome = nil
                self.connectHalf(key)
            }
        } else {
            connectHalf(key)
        }
    }

    func mcpRequestDisconnect() {
        guard !busy else { return }
        NSLog("stub: disconnect")
        busy = true
        connectingKey = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.disconnectDelay) {
            self.connected = nil
            self.busy = false
            self.session = nil
            self.outcome = nil
        }
    }

    func mcpSwitchProfile(id: String) {
        NSLog("stub: switch_profile %@", id)
        if let i = profiles.firstIndex(where: { $0.id == id }) { activeIndex = i }
    }

    func mcpRefreshStatus() {
        inFlight = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.inFlight = false }
    }

    var mcpPublicIPInFlight: Bool { inFlight }
    var mcpLogURL: URL { logURL }
    var mcpHelperLogURL: URL { helperLogURL }
}

/// The approval prompts, driven by the test through a control file instead of a person.
/// SIGUSR2 makes the host read `--ctl`; each line is one of
///   mode hold|allow|decline|level <raw level>   how future first prompts are answered
///                             (0.2 s after asking; allow is full_control, decline not_allowed)
///   escalate hold|once|always|deny|unanswered   how future out-of-level prompts are answered
///   answer allow|decline      answer every first prompt that is open now
///   answer-escalation once|always|deny|unanswered   answer every open out-of-level prompt
///   decide <key> allow|decline|<raw level>   change a stored level, as Settings ▸ AI Assistants does
///   apply-delay <seconds>     how long a live update that sends something takes
///   settings-add <profile id> <entry>   add to the profile's current list, as Settings saves
/// Every ask is logged as `stub-prompt: ask key=… kind=… name=… label=… interpreter=…`,
/// every out-of-level ask as `stub-prompt: escalate key=… tool=…`.
final class CtlPrompt: MCPApprovalPrompting {
    enum Mode: Equatable { case hold, answer(MCPAccessLevel) }
    var mode: Mode = .hold
    var escalate: MCPEscalationAnswer? = nil
    /// Settings' level change on a stored record.
    var onDecide: ((String, MCPAccess) -> Void)?
    /// The routing lines, handed to the stub control.
    var onRouting: (([String]) -> Void)?
    private var open: [String: (MCPPromptOutcome) -> Void] = [:]
    private var openEscalations: [String: (MCPEscalationAnswer) -> Void] = [:]

    static func level(_ word: String) -> MCPAccessLevel? {
        switch word {
        case "allow":   return .fullControl
        case "decline": return .notAllowed
        default:        return MCPAccessLevel(rawValue: word)
        }
    }
    static func escalation(_ word: String) -> MCPEscalationAnswer? {
        switch word {
        case "once":       return .once
        case "always":     return .always
        case "deny":       return .deny
        case "unanswered": return .unanswered
        default:           return nil
        }
    }

    func ask(_ host: MCPHost, tool: MCPOp, completion: @escaping (MCPPromptOutcome) -> Void) {
        let label: String
        switch host.kind {
        case .signed(let team, let id, _): label = "\(team ?? "no team") · \(id)"
        case .unsigned:                    label = "unsigned, identified by path"
        }
        NSLog("stub-prompt: ask key=%@ kind=%@ name=%@ label=\"%@\" interpreter=%@", host.key,
              host.isSigned ? "signed" : "unsigned", host.name, label, host.isInterpreter ? "yes" : "no")
        open[host.key] = completion
        let key = host.key
        if case .answer(let level) = mode {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.answer(key, level) }
        }
    }

    func askEscalation(_ host: MCPHost, tool: MCPOp, current: MCPAccess,
                       completion: @escaping (MCPEscalationAnswer) -> Void) {
        let key = MCPHostApprovals.escalationKey(host.key, tool)
        NSLog("stub-prompt: escalate key=%@ tool=%@", host.key, tool.rawValue)
        openEscalations[key] = completion
        if let a = escalate {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.answerEscalation(key, a) }
        }
    }

    func dismiss(key: String) {
        if open.removeValue(forKey: key) != nil || openEscalations.removeValue(forKey: key) != nil {
            NSLog("stub-prompt: dismiss key=%@", key)
        }
    }

    private func answer(_ key: String, _ level: MCPAccessLevel) {
        guard let c = open.removeValue(forKey: key) else { return }
        NSLog("stub-prompt: answer key=%@ %@", key, level.rawValue)
        c(.answered(level))
    }

    private func answerEscalation(_ key: String, _ a: MCPEscalationAnswer) {
        guard let c = openEscalations.removeValue(forKey: key) else { return }
        NSLog("stub-prompt: answer-escalation key=%@ %@", key.replacingOccurrences(of: "\u{1F}", with: " "), "\(a)")
        c(a)
    }

    func control(_ text: String) {
        for line in text.split(separator: "\n") {
            let w = line.split(separator: " ").map(String.init)
            if ["apply-delay", "settings-add"].contains(w.first ?? "") {
                onRouting?(w)
                continue
            }
            if w.count == 3, w[0] == "decide", let level = Self.level(w[2]), level != .custom {
                NSLog("stub-prompt: decide %@ %@", w[1], w[2])
                onDecide?(w[1], MCPAccess(level: level))
                continue
            }
            if w.count == 3, w[0] == "mode", w[1] == "level", let level = MCPAccessLevel(rawValue: w[2]) {
                mode = .answer(level)
                NSLog("stub-prompt: mode level %@", level.rawValue)
                continue
            }
            guard w.count == 2 else { continue }
            switch w[0] {
            case "mode":
                if w[1] == "hold" { mode = .hold; NSLog("stub-prompt: mode hold") }
                else if let level = Self.level(w[1]) { mode = .answer(level); NSLog("stub-prompt: mode %@", w[1]) }
            case "escalate":
                if w[1] == "hold" { escalate = nil; NSLog("stub-prompt: escalate hold") }
                else if let a = Self.escalation(w[1]) { escalate = a; NSLog("stub-prompt: escalate %@", w[1]) }
            case "answer":
                guard let level = Self.level(w[1]) else { break }
                for k in open.keys.sorted() { answer(k, level) }
            case "answer-escalation":
                guard let a = Self.escalation(w[1]) else { break }
                for k in openEscalations.keys.sorted() { answerEscalation(k, a) }
            default:
                break
            }
        }
    }
}

let kE2E = "/private/tmp/anyway-scratch/mcp-e2e"

func argValue(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

func fail(_ s: String) -> Never {
    FileHandle.standardError.write(Data("host: \(s)\n".utf8))
    exit(2)
}

@main
enum Host {
    static var keep: [Any] = []

    static func main() {
        let args = CommandLine.arguments
        guard let log = argValue("--log") else {
            fail("usage: host --log <file> [--helper-log <file>] --store <path> [--approval-wait <s>] [--escalation-cooldown <s>] "
                 + "[--ctl <file>] [--disabled]")
        }
        // The approvals store must live in the e2e scratch directory; never a default.
        guard let storePath = argValue("--store") else { fail("--store is required") }
        let storeDir = (storePath as NSString).deletingLastPathComponent
        guard let real = realpath(storeDir, nil) else { fail("the store's directory \(storeDir) does not exist") }
        let realDir = String(cString: real); free(real)
        guard realDir.hasPrefix(kE2E + "/") else { fail("refusing a store outside \(kE2E): \(realDir)") }
        let wait = argValue("--approval-wait").flatMap(TimeInterval.init) ?? MCPServer.defaultApprovalWait
        let cooldown = argValue("--escalation-cooldown").flatMap(TimeInterval.init) ?? 60
        let ctlPath = argValue("--ctl")

        var enabled = !args.contains("--disabled")
        // --helper-log is the stand-in for /var/log/anyway-connect-helper.log; without it,
        // a path that does not exist, never the real file.
        let helperLog = argValue("--helper-log") ?? kE2E + "/no-helper.log"
        let stub = StubControl(logURL: URL(fileURLWithPath: log), helperLogURL: URL(fileURLWithPath: helperLog))
        let prompt = CtlPrompt()
        // mcp-permissions.json beside --store (approved-hosts.json, the v1 mirror).
        let permissions = MCPPermissionStore(path: storeDir + "/mcp-permissions.json", legacyPath: storePath)
        let approvals = MCPHostApprovals(store: permissions, prompt: prompt, escalationCooldown: cooldown)
        let server = MCPServer(control: stub, isEnabled: { enabled }, approvals: approvals, approvalWait: wait)
        prompt.onDecide = { key, access in approvals.setAccess(key: key, to: access) }
        prompt.onRouting = { w in stub.control(w) }

        // host.pid, written atomically, so the driver can restart and signal this host.
        let pidTmp = kE2E + "/host.pid.tmp"
        try? "\(getpid())\n".write(toFile: pidTmp, atomically: false, encoding: .utf8)
        rename(pidTmp, kE2E + "/host.pid")

        signal(SIGUSR1, SIG_IGN)
        signal(SIGUSR2, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        usr1.setEventHandler {
            enabled.toggle()
            server.sync()
            NSLog("host: setting %@, status %@", enabled ? "on" : "off", "\(server.status)")
        }
        usr1.resume()
        let usr2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        usr2.setEventHandler {
            guard let ctlPath, let text = try? String(contentsOfFile: ctlPath, encoding: .utf8) else { return }
            prompt.control(text)
        }
        usr2.resume()
        for sig in [SIGTERM, SIGINT] {
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler {
                server.stop()
                NSLog("host: stopped")
                exit(0)
            }
            s.resume()
            keep.append(s)
        }
        keep.append(contentsOf: [usr1, usr2, stub, server, prompt, approvals])
        DispatchQueue.main.async {
            server.sync()
            NSLog("host: started pid=%d, setting %@, status %@", getpid(), enabled ? "on" : "off", "\(server.status)")
        }
        dispatchMain()
    }
}
