import Foundation

// ── Stub host for the MCP end-to-end test ────────────────────────────────────
//
// Built by test/mcp-e2e/run.sh into /tmp/anyway-scratch/mcp-e2e/Host.app, signed
// me.kairyu.anywayconnect.mcpe2e, from PrivilegedProtocol.swift, MCPWire.swift,
// MCPHostIdentity.swift, MCPHostApprovals.swift, MCPServer.swift, MCPLogRedactor.swift,
// PrivilegedRoute.swift and this file only. Its approvals store is a scratch path under the e2e directory. Config.swift, VPNRunner.swift
// and AppDelegate.swift are not compiled in, so it cannot read the real config, start
// a tunnel or reach the privileged daemon. Its socket lives under its own identifier's
// Application Support folder, never the real app's.
//
// The MCPAppControl stub is an in-memory state machine that mirrors the real app's
// phases, including a switch keeping `connecting` across both halves. Its profile
// switch only moves the active index, as the real one only changes the active profile.
//
//   host --log <fixture.log> --store <e2e dir>/state/approved-hosts.json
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

    init(logURL: URL) { self.logURL = logURL }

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
            appBuild: info["CFBundleVersion"] as? String ?? "0")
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
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectDelay) {
            self.connected = (key, host)
            self.busy = false
            self.connectingKey = nil
            NSLog("stub: connected %@", key)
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
}

/// The approval prompt, driven by the test through a control file instead of a person.
/// SIGUSR2 makes the host read `--ctl`; each line is one of
///   mode hold|allow|decline   how future prompts are answered (0.2 s after asking)
///   answer allow|decline      answer every prompt that is open now
/// Every ask is logged as `stub-prompt: ask key=… kind=… name=… label=… interpreter=…`.
final class CtlPrompt: MCPApprovalPrompting {
    enum Mode: String { case hold, allow, decline }
    var mode: Mode = .hold
    private var open: [String: (MCPPromptOutcome) -> Void] = [:]

    func ask(_ host: MCPHost, completion: @escaping (MCPPromptOutcome) -> Void) {
        let label: String
        switch host.kind {
        case .signed(let team, let id, _): label = "\(team ?? "no team") · \(id)"
        case .unsigned:                    label = "unsigned, identified by path"
        }
        NSLog("stub-prompt: ask key=%@ kind=%@ name=%@ label=\"%@\" interpreter=%@", host.key,
              host.isSigned ? "signed" : "unsigned", host.name, label, host.isInterpreter ? "yes" : "no")
        open[host.key] = completion
        let key = host.key
        switch mode {
        case .hold: break
        case .allow, .decline:
            let d: MCPHostDecision = mode == .allow ? .allowed : .declined
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.answer(key, d) }
        }
    }

    func dismiss(key: String) {
        if open.removeValue(forKey: key) != nil { NSLog("stub-prompt: dismiss key=%@", key) }
    }

    private func answer(_ key: String, _ d: MCPHostDecision) {
        guard let c = open.removeValue(forKey: key) else { return }
        NSLog("stub-prompt: answer key=%@ %@", key, d.rawValue)
        c(.answered(d))
    }

    func control(_ text: String) {
        for line in text.split(separator: "\n") {
            let w = line.split(separator: " ").map(String.init)
            guard w.count == 2 else { continue }
            switch w[0] {
            case "mode":
                if let m = Mode(rawValue: w[1]) { mode = m; NSLog("stub-prompt: mode %@", m.rawValue) }
            case "answer":
                let d: MCPHostDecision = w[1] == "allow" ? .allowed : .declined
                for k in open.keys.sorted() { answer(k, d) }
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
            fail("usage: host --log <file> --store <path> [--approval-wait <s>] [--ctl <file>] [--disabled]")
        }
        // The approvals store must live in the e2e scratch directory; never a default.
        guard let storePath = argValue("--store") else { fail("--store is required") }
        let storeDir = (storePath as NSString).deletingLastPathComponent
        guard let real = realpath(storeDir, nil) else { fail("the store's directory \(storeDir) does not exist") }
        let realDir = String(cString: real); free(real)
        guard realDir.hasPrefix(kE2E + "/") else { fail("refusing a store outside \(kE2E): \(realDir)") }
        let wait = argValue("--approval-wait").flatMap(TimeInterval.init) ?? MCPServer.defaultApprovalWait
        let ctlPath = argValue("--ctl")

        var enabled = !args.contains("--disabled")
        let stub = StubControl(logURL: URL(fileURLWithPath: log))
        let prompt = CtlPrompt()
        let approvals = MCPHostApprovals(store: MCPApprovalStore(path: storePath), prompt: prompt)
        let server = MCPServer(control: stub, isEnabled: { enabled }, approvals: approvals, approvalWait: wait)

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
