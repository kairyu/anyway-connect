import Foundation

// ── AnywayConnect privileged daemon ──────────────────────────────────────────
//
// Registered by the app through SMAppService and run by launchd as root, on
// demand, reachable only over its Mach service.
//
// This exists to replace `sudo /usr/local/sbin/anyway-root-helper.sh` and the
// NOPASSWD sudoers rule behind it. That rule could be invoked by anything
// running as the desktop user, so its safety depended wholly on the shell
// script's argument checking. Here the listener refuses any peer that isn't our
// Developer-ID-signed app, so an arbitrary process cannot reach these
// operations at all — a categorically stronger position than validating the
// arguments of a caller you can't identify.
//
// Argument validation is still applied, from the shared PrivilegedValidation.
// Authentication decides *who* may ask; validation still decides *what*.
//
// Note what is NOT accepted from the caller: no script paths, no vpnc-script
// path, no pid-file path. Those are fixed below and verified root-owned before
// use, because openconnect executes the --script as root and a caller-supplied
// path there is arbitrary root code execution.

private let libexecDir = "/usr/local/libexec/anyway-connect"
private let routeWrapperPath = libexecDir + "/route-wrapper.sh"
private let vpncScriptPath = libexecDir + "/vpnc-script"
private let dnsRoutePath = libexecDir + "/anyway-dnsroute"
private let pidFilePath = "/var/run/anyway-connect.pid"
/// launchd's StandardErrorPath for this daemon (build-app.sh's plist).
private let helperLogPath = "/var/log/anyway-connect-helper.log"
/// Previous sessions kept beside it: .1 and .2.
private let helperLogKeep = 2

/// Searched in a fixed order, never taken from an argument.
private let openconnectCandidates = [
    "/opt/homebrew/bin/openconnect",
    "/usr/local/bin/openconnect",
    "/usr/bin/openconnect",
]

/// `[YYYY-MM-DD HH:MM:SS]`, local time — byte-for-byte the format
/// `VPNRunner.appendLog` stamps `openconnect.log` with, so the two logs can be
/// read side by side without converting anything.
///
/// `strftime` over a stack buffer rather than a `DateFormatter`: `log()` is
/// called from the privileged paths, including inside `startTunnel` and
/// `stopTunnel`, and a cached `DateFormatter` would still take a lock
/// and allocate per call. This is one 20-byte array and one `String`.
///
/// On the (impossible) short write, returns an empty stamp rather than a
/// partial one — a line with no timestamp is obviously unstamped, a line with
/// half a timestamp reads as a corrupt clock.
private func logStamp() -> String {
    var now = time(nil)
    var parts = tm()
    localtime_r(&now, &parts)
    // 19 characters plus the NUL.
    var buf = [CChar](repeating: 0, count: 20)
    guard strftime(&buf, 20, "%Y-%m-%d %H:%M:%S", &parts) == 19 else { return "" }
    return String(cString: buf)
}

private func log(_ message: String) {
    // Goes to the daemon's launchd stdout/stderr, see the plist.
    //
    // Timestamped because /var/log/anyway-connect-helper.log is the ONLY record
    // in this system that survives a reboot, and for the first two "network
    // unusable" incidents not one line of it carried a clock: every correlation
    // had to be reconstructed by matching transcripts against openconnect.log,
    // which is truncated on every connect and only survived by luck. The stamp
    // goes first, matching openconnect.log, so `[anyway-helper]` is still the
    // thing to grep for and the two files sort together by eye.
    FileHandle.standardError.write(Data("[\(logStamp())] [anyway-helper] \(message)\n".utf8))
}

// MARK: - Service

final class PrivilegedService: NSObject, PrivilegedHelperProtocol {

    /// uid of the connected client, so a log file we create stays writable by
    /// the unprivileged app rather than becoming root-owned.
    private let clientUID: uid_t
    private var tunnel: Process?
    /// The app's openconnect.log the helper log was last rotated for: its device, inode
    /// and birth time. Shared by every connection, so one app session rotates once.
    private static var rotatedFor: [Int] = []
    private static let rotationLock = NSLock()

    init(clientUID: uid_t) {
        self.clientUID = clientUID
        super.init()
    }

    // MARK: Preconditions

    /// Refuse to execute anything a non-root user could have edited. Everything
    /// here runs as root, so a user-writable file would be a straight
    /// privilege escalation — this is why the vpnc-script is used from libexec
    /// and not from Homebrew, whose prefix the desktop user owns.
    private func assertRootOwned(_ path: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return "missing \(path) — run scripts/install-privileged.sh"
        }
        guard (attrs[.ownerAccountID] as? NSNumber)?.intValue == 0 else {
            return "\(path) must be owned by root"
        }
        let perms = (attrs[.posixPermissions] as? NSNumber)?.int16Value ?? 0
        if perms & 0o022 != 0 { return "\(path) is group- or world-writable" }
        return nil
    }

    /// The n of the installed route wrapper's `ANYWAY_WRAPPER_PROTOCOL=<n>` line, or 0
    /// when it carries none (every released wrapper, 1.0.8 and earlier) or cannot be
    /// read. Include mode, domains and live updates need kRouteWrapperProtocol;
    /// connecting in plain Exclude mode does not. Reads 64 KiB at
    /// most: the line sits near the top, and a root path never slurps a file of
    /// unbounded size. Call only after assertRootOwned(routeWrapperPath) has passed.
    private func installedWrapperProtocol() -> Int {
        guard let fh = FileHandle(forReadingAtPath: routeWrapperPath) else { return 0 }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: 64 * 1024) else { return 0 }
        return routeWrapperProtocol(in: String(decoding: data, as: UTF8.self))
    }

    /// Why the DNS forwarder cannot be started as root, or nil when it can.
    private func dnsRouteProblem() -> String? {
        assertRootOwned(dnsRoutePath)
            ?? (FileManager.default.isExecutableFile(atPath: dnsRoutePath)
                ? nil : "\(dnsRoutePath) is not executable")
    }

    private func findOpenconnect() -> String? {
        openconnectCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The only log this daemon will ever write, derived from the connected client's
    /// uid rather than taken from the message it sent.
    ///
    /// The home prefix is resolved with realpath, deliberately, while everything below
    /// it is left alone. The split matters: /Users and the home directory entry itself
    /// are root-owned, so a symlink there is an administrator's decision and following
    /// it is fine — whereas `.config/anyway-connect/state/openconnect.log` sits in
    /// territory the desktop user (and therefore an attacker running as them) can
    /// rewrite, so those components must never be followed. Resolving the whole path
    /// instead would quietly defeat that; resolving none of it would refuse to log at
    /// all on any machine whose home is reached through a link, since the open below
    /// rejects symlinks in every component.
    private var expectedLogPath: String? {
        guard let pw = getpwuid(clientUID), let dir = pw.pointee.pw_dir else { return nil }
        let home = String(cString: dir)
        guard home.hasPrefix("/"), !home.contains("..") else { return nil }
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(home, &buf) != nil else { return nil }
        return String(cString: buf) + "/.config/anyway-connect/state/openconnect.log"
    }

    /// Append handle for the app's log. The hardening lives in PrivilegedFile so the
    /// app's test harness can exercise this exact code rather than a copy of it.
    private func logHandle(_ path: String) -> FileHandle? {
        switch PrivilegedFile.openAppendOnly(path: path, owner: clientUID) {
        case .opened(let fd):
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        case .refused(let why):
            log("refusing to open log \(path): \(why)")
            return nil
        }
    }

    /// Starts this session's helper log: the previous ones become .1 and .2. A session
    /// is one truncation of the app's openconnect.log, which the app does once per
    /// connect and which writes a new file, so the phase-2 attempts of one connect (a
    /// startTunnel each) share a file. Read with lstat: only the name's own metadata,
    /// nothing a link there points to. A failure is logged and the connect goes on.
    private func rotateHelperLogForSession(appLog: String) {
        var st = stat()
        let key = lstat(appLog, &st) == 0
            ? [Int(st.st_dev), Int(st.st_ino), Int(st.st_birthtimespec.tv_sec), Int(st.st_birthtimespec.tv_nsec)]
            : []
        Self.rotationLock.lock()
        defer { Self.rotationLock.unlock() }
        if !key.isEmpty, key == Self.rotatedFor { return }
        Self.rotatedFor = key
        if case .failed(let why) = PrivilegedFile.rotateLog(path: helperLogPath, keep: helperLogKeep,
                                                            redirect: [STDERR_FILENO]) {
            log("helper log not rotated: \(why)")
        }
    }
    // MARK: PrivilegedHelperProtocol

    func version(reply: @escaping (Int) -> Void) {
        reply(kPrivilegedProtocolVersion)
    }

    func startTunnel(protocolName: String,
                     host: String,
                     fingerprint: String,
                     resolve: String,
                     autoAddLocalSubnet: Bool,
                     splitMode: String,
                     routes: [String],
                     domains: [String],
                     localProxy: Bool,
                     logPath: String,
                     cookie: String,
                     reply: @escaping (Bool, String) -> Void) {

        // Validation and gating refusals carry the "refused: " prefix, which tells the
        // app not to fall back to sudo: the same request would only be refused again
        // there, or on the interactive path run with an old wrapper. Transport-level
        // failures further down (missing install, openconnect missing, launch error,
        // a tunnel already running) keep their old text so the fallback still happens.
        func refuse(_ why: String) { reply(false, "refused: " + why) }

        // Validate before touching anything, so a bad argument is reported as
        // such rather than as a missing install. The split arguments first, in the
        // order the design lists them, through the same check updateSplit uses.
        if let problem = SplitTunnelRules.splitArgumentProblem(mode: splitMode, routes: routes,
                                                                domains: domains) {
            return refuse(problem)
        }
        let include = splitMode == "include"
        guard PrivilegedValidation.isValidProtocol(protocolName) else {
            return refuse("bad protocol '\(protocolName)'")
        }
        guard PrivilegedValidation.isValidHost(host) else {
            return refuse("bad host '\(host)'")
        }
        guard PrivilegedValidation.isValidFingerprint(fingerprint) else {
            return refuse("bad fingerprint")
        }
        guard PrivilegedValidation.isValidResolve(resolve) else {
            return refuse("bad resolve '\(resolve)'")
        }
        guard !cookie.isEmpty else { return refuse("empty cookie") }
        // The log path used to be accepted on the caller's word, checked only for
        // "absolute, no .., ends in .log". That was a root-write redirection: those
        // three properties are all satisfied by a symlink, and the directory holding
        // it belongs to the desktop user, so any process running as that user could
        // point openconnect's root-owned stdout at a file of its choosing — or have
        // root CREATE one anywhere and hand ownership over, which is a straight path
        // to privilege escalation via, say, a LaunchDaemon plist.
        //
        // So the path is no longer information: it is derived from the connected
        // client's uid and the caller's value merely has to agree with it.
        guard let logTarget = expectedLogPath else {
            return reply(false, "cannot resolve the calling user's home directory")
        }
        // The caller's value is not rejected on mismatch, it is simply not used: the
        // two can legitimately differ by an unresolved home prefix, and refusing would
        // turn that into a failed connect rather than a cosmetic difference. Reported
        // so a genuine divergence is visible instead of silent.
        let pathNote = logPath == logTarget ? ""
            : " (ignored requested log path \(logPath), using \(logTarget))"
        rotateHelperLogForSession(appLog: logTarget)

        if let problem = assertRootOwned(routeWrapperPath) { return reply(false, problem) }
        if let problem = assertRootOwned(vpncScriptPath) { return reply(false, problem) }

        // An old wrapper ignores ANYWAY_SPLIT_MODE and installs the server's full
        // tunnel, silently, so Include mode must never reach one. The check reads the
        // root-owned file that will actually run; the app's view of it can be stale.
        // Exclude mode with domains on an old install degrades to today's behaviour
        // (the old wrapper would ignore the domains anyway) rather than failing.
        let staleFiles = "Include mode needs updated support files. Click Update in Settings ▸ General."
        var domains = domains
        if include || !domains.isEmpty {
            guard let allowed = splitDomainsAllowed(include: include, domains: domains,
                                                    wrapperProtocol: installedWrapperProtocol()) else {
                return refuse(staleFiles)
            }
            if allowed.count != domains.count {
                log("installed route wrapper predates domain routing; dropping \(domains.count) domain(s)")
            }
            domains = allowed
        }
        if !domains.isEmpty {
            if let problem = dnsRouteProblem() {
                if include { return refuse(staleFiles) }
                log("\(problem); dropping \(domains.count) domain(s)")
                domains = []
            }
        }
        guard let openconnect = findOpenconnect() else {
            return reply(false, "openconnect not found")
        }

        if isTunnelAlive() { return reply(false, "a tunnel is already running") }

        var args = ["--protocol=\(protocolName)", "--cookie-on-stdin", "--timestamp",
                    "--pid-file=\(pidFilePath)"]
        if fingerprint != "-" { args.append("--servercert=\(fingerprint)") }
        if resolve != "-" { args.append("--resolve=\(resolve)") }
        args.append("--script=\(routeWrapperPath)")
        // "--" ends option parsing, so a host can never be read as a flag.
        args.append("--")
        args.append(host)

        let task = Process()
        task.executableURL = URL(fileURLWithPath: openconnect)
        task.arguments = args
        var env = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "ANYWAY_AUTO_SUBNET": autoAddLocalSubnet ? "1" : "0",
            "ANYWAY_VPNC_SCRIPT": vpncScriptPath,
            "ANYWAY_SPLIT_MODE": splitMode,
            "ANYWAY_LOCAL_PROXY": localProxy ? "1" : "0",
        ]
        // Exclude keeps today's variable name, so an old wrapper still applies the
        // routes; each list goes only under its own mode's name.
        if !routes.isEmpty {
            env[include ? "ANYWAY_INCLUDE_ROUTES" : "ANYWAY_EXCEPTION_ROUTES"] =
                routes.joined(separator: " ")
        }
        if !domains.isEmpty {
            env["ANYWAY_SPLIT_DOMAINS"] = domains.joined(separator: " ")
        }
        task.environment = env

        let stdinPipe = Pipe()
        task.standardInput = stdinPipe
        // If the log cannot be opened safely, drop the output rather than retrying
        // with an unchecked open — but say so, because a silently vanishing log is
        // a support trap and it is also the signal that someone tampered with it.
        var logNote = pathNote
        if let handle = logHandle(logTarget) {
            task.standardOutput = handle
            task.standardError = handle
        } else {
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            logNote += " (tunnel log disabled: \(logTarget) could not be opened safely)"
        }

        do {
            try task.run()
        } catch {
            return reply(false, "could not launch openconnect: \(error.localizedDescription)")
        }
        // The cookie arrives over XPC and goes straight into the pipe: unlike
        // the shell path it never touches the filesystem at all.
        stdinPipe.fileHandleForWriting.write(Data((cookie + "\n").utf8))
        try? stdinPipe.fileHandleForWriting.close()

        tunnel = task
        writePIDFile(task.processIdentifier)
        log("tunnel started pid=\(task.processIdentifier) host=\(host) mode=\(splitMode)\(logNote)")
        reply(true, "started pid \(task.processIdentifier)\(logNote)")
    }

    func updateSplit(splitMode: String,
                     routes: [String],
                     domains: [String],
                     localProxy: Bool,
                     logPath: String,
                     reply: @escaping (Bool, String) -> Void) {

        // Every refusal here is final for the app and carries the prefix, including a
        // missing or tampered wrapper: there is no session-starting fallback to reach,
        // and the sudo helper applies the same gates.
        func refuse(_ why: String) { reply(false, "refused: " + why) }

        // Exactly startTunnel's split validation, so a list accepted at connect is
        // accepted live and the other way round.
        if let problem = SplitTunnelRules.splitArgumentProblem(mode: splitMode, routes: routes,
                                                                domains: domains) {
            return refuse(problem)
        }
        if let problem = assertRootOwned(routeWrapperPath) { return refuse(problem) }
        // A released wrapper (no marker) has no live update at all. The owner binary
        // is needed with or without domains: under kRouteWrapperProtocol it is the
        // only process that adds or removes a user-list route, so an update that
        // cannot start it could not apply anything while the reply said "applied".
        let staleFiles = "live updates need updated support files. Click Update in Settings ▸ General."
        if installedWrapperProtocol() < kRouteWrapperProtocol { return refuse(staleFiles) }
        if dnsRouteProblem() != nil { return refuse(staleFiles) }

        // The log is derived from the client's uid, as for startTunnel, and the
        // caller's value only compared.
        let logTarget = expectedLogPath
        var logNote = ""
        if let logTarget = logTarget, logPath != logTarget {
            logNote = " (ignored requested log path \(logPath), using \(logTarget))"
        }

        let include = splitMode == "include"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: routeWrapperPath)
        task.arguments = []
        // Exactly this environment and nothing inherited: the wrapper takes the
        // session from split.state, and anything else in launchd's environment would
        // only be more input to a root script.
        var env = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "reason": "update",
            "ANYWAY_SPLIT_MODE": splitMode,
            "ANYWAY_LOCAL_PROXY": localProxy ? "1" : "0",
        ]
        if !routes.isEmpty {
            env[include ? "ANYWAY_INCLUDE_ROUTES" : "ANYWAY_EXCEPTION_ROUTES"] =
                routes.joined(separator: " ")
        }
        if !domains.isEmpty {
            env["ANYWAY_SPLIT_DOMAINS"] = domains.joined(separator: " ")
        }
        task.environment = env
        task.standardInput = FileHandle.nullDevice
        // A file, never a pipe: an update that starts the forwarder leaves it running
        // in the background holding the wrapper's stderr, and a pipe read to EOF would
        // block until the forwarder exits.
        if let logTarget = logTarget, let handle = logHandle(logTarget) {
            task.standardOutput = handle
            task.standardError = handle
        } else {
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            logNote += " (update log disabled: \(logTarget ?? "the calling user's log") could not be opened safely)"
        }

        // Everything above is synchronous and quick, so a refusal still answers at once.
        // The wrapper run is not: it waits for the route owner's acknowledgement and
        // can take up to 30 s plus 3 s after a TERM. NSXPCConnection hands this
        // connection's next message to us only after this handler returns, so waiting
        // here held a Disconnect sent during an update for that long. The run, the
        // wait and the reply go to PrivilegedWork; the handler returns now. Nothing
        // below touches `tunnel` or any other state stopTunnel and startTunnel use.
        let note = logNote
        PrivilegedWork.offConnection {
            let exited = DispatchSemaphore(value: 0)
            task.terminationHandler = { _ in exited.signal() }
            do {
                try task.run()
            } catch {
                return reply(false, "could not run the route wrapper: \(error.localizedDescription)")
            }
            // Generous next to the wrapper's own work (its 25 s wait for the owner's
            // final acknowledgement), and inside the app's 40 s XPC timeout. On expiry
            // TERM, which the wrapper traps to record what it has handed over and exit 14.
            if exited.wait(timeout: .now() + 30) == .timedOut {
                log("live split update still running after 30s; sending SIGTERM")
                task.terminate()
                if exited.wait(timeout: .now() + 3) == .timedOut {
                    log("live split update did not exit after SIGTERM\(note)")
                    return reply(false, "the route wrapper did not finish")
                }
            }
            let status = task.terminationStatus
            let text = task.terminationReason == .uncaughtSignal
                ? "failed (signal \(status))" : LiveSplitExit.text(status: status)
            log("live split update mode=\(splitMode) routes=\(routes.count) domains=\(domains.count)"
                + " proxy=\(localProxy ? 1 : 0): \(text)\(note)")
            reply(task.terminationReason == .exit && status == 0, text)
        }
    }

    func stopTunnel(reply: @escaping (Bool, String) -> Void) {
        let pids = knownPIDs()
        guard !pids.isEmpty else { return reply(true, "no tunnel running") }

        // SIGINT asks openconnect to tear the tunnel down gracefully, which
        // includes running the route script for "disconnect" to remove its
        // routes. Escalating on a fixed timer interrupted that mid-spawn
        // ("Failed to spawn script ... Interrupted system call") and left routes
        // behind, so wait for it and only escalate if genuinely stuck.
        for pid in pids { kill(pid, SIGINT) }
        var waited = 0.0
        while waited < 10.0, pids.contains(where: { isAlive($0) }) {
            usleep(250_000); waited += 0.25
        }
        let stubborn = pids.filter { isAlive($0) }
        if !stubborn.isEmpty {
            log("still alive after 10s, escalating to SIGTERM: \(stubborn)")
            for pid in stubborn { kill(pid, SIGTERM) }
        }
        tunnel = nil
        try? FileManager.default.removeItem(atPath: pidFilePath)
        reply(true, stubborn.isEmpty ? "stopped" : "stopped (escalated)")
    }

    func tunnelStatus(reply: @escaping (Bool, Int) -> Void) {
        let pid = knownPIDs().first { isAlive($0) }
        reply(pid != nil, Int(pid ?? 0))
    }

    func restoreDefaultRoute(gateway: String, interface: String,
                             reply: @escaping (Bool, String) -> Void) {
        guard PrivilegedValidation.isValidIPv4(gateway) else {
            return reply(false, "bad gateway '\(gateway)'")
        }
        if !interface.isEmpty, !PrivilegedValidation.isValidInterface(interface) {
            return reply(false, "bad interface '\(interface)'")
        }
        run("/sbin/route", ["-n", "delete", "default"])
        if !interface.isEmpty {
            run("/sbin/route", ["-n", "add", "default", gateway, "-ifscope", interface])
        }
        run("/sbin/route", ["-n", "add", "default", gateway])
        log("restored default via \(gateway) \(interface)")
        reply(true, "restored default via \(gateway)")
    }

    // MARK: Process helpers

    private func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    private func isTunnelAlive() -> Bool { knownPIDs().contains { isAlive($0) } }

    /// The in-memory handle is the fast path; the pid file covers the case where
    /// launchd restarted this daemon while the tunnel kept running (openconnect
    /// is reparented to launchd rather than dying with us).
    private func knownPIDs() -> [pid_t] {
        var pids: [pid_t] = []
        if let task = tunnel, task.isRunning { pids.append(task.processIdentifier) }
        if let text = try? String(contentsOfFile: pidFilePath, encoding: .utf8),
           let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            if !pids.contains(pid) { pids.append(pid) }
        }
        return pids
    }

    private func writePIDFile(_ pid: pid_t) {
        try? "\(pid)\n".write(toFile: pidFilePath, atomically: true, encoding: .utf8)
    }

    @discardableResult
    private func run(_ path: String, _ args: [String]) -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return -1 }
        task.waitUntilExit()
        return task.terminationStatus
    }
}

// MARK: - Listener

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener,
                  shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The whole point of this daemon: only our correctly-signed app may
        // talk to it. Without this any local process could drive root
        // operations, which is precisely the weakness of a NOPASSWD sudo rule.
        guard let requirement = clientCodeRequirement() else {
            // No team means we cannot identify callers at all; refuse rather
            // than accept an unauthenticated peer with root powers.
            log("refusing connection: this build is not Developer ID signed")
            return false
        }
        connection.setCodeSigningRequirement(requirement)

        connection.exportedInterface = NSXPCInterface(with: PrivilegedHelperProtocol.self)
        connection.exportedObject = PrivilegedService(clientUID: connection.effectiveUserIdentifier)
        connection.resume()
        log("accepted connection from uid \(connection.effectiveUserIdentifier)")
        return true
    }
}

let delegate = ListenerDelegate()
let listener = NSXPCListener(machServiceName: currentCodeIdentity()?.identifier ?? "")
listener.delegate = delegate
log("listening on \(currentCodeIdentity()?.identifier ?? "<unsigned>") (protocol v\(kPrivilegedProtocolVersion))")
listener.resume()
RunLoop.main.run()
