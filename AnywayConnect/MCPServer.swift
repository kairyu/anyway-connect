import Darwin
import Foundation

// ── MCP socket server (app side) ─────────────────────────────────────────────
//
// Listens on a Unix domain socket for the bundled anyway-mcp helper, and only while
// Settings ▸ AI Assistants ▸ "Allow AI assistants to control AnywayConnect (MCP)" is
// on. Off means no socket file and no directory work at all.
//
// Every tool call is gated on the host that started the helper (its live parent,
// identified by code signature in MCPHostIdentity.swift) having been allowed by the
// user (MCPHostApprovals.swift). The first call from a new host raises a prompt and
// waits for the answer on its worker, for at most `approvalWait`.
//
// Talks to the app only through MCPAppControl, so it never touches ConfigStore or
// AppDelegate and the end-to-end test host can run exactly this code against a stub.
//
// Threading:
//  - acceptQueue (serial) owns the listening fd, the accept source, the in-flight
//    count and the rate-limit window. Nothing on it ever waits on main.
//  - sync() and stop() are called on main and do their socket work inside
//    acceptQueue.sync, so stop() returns only once the socket file is gone.
//  - Each connection is authenticated, read, validated and its host resolved on
//    workQueue. The approval gate and then the action run on main and complete
//    through callbacks; the worker waits for both, so main never waits for anything
//    here.

/// What the server may read and do. Main thread only.
protocol MCPAppControl: AnyObject {
    var mcpSnapshot: MCPSnapshot { get }
    /// The privileged method connects use now, as Settings' "Currently:" line says.
    /// Separate from the snapshot because it can cost an XPC probe; only get_status reads it.
    var mcpPrivilegedRoute: PrivilegedRoute { get }
    /// The menu's connect path: connect, or switch when already connected.
    func mcpRequestConnect(key: String)
    /// The menu's Disconnect.
    func mcpRequestDisconnect()
    /// The menu's Profile switch. Never touches the tunnel.
    func mcpSwitchProfile(id: String)
    /// The menu's Refresh status, which also looks the public IP up again.
    func mcpRefreshStatus()
    var mcpPublicIPInFlight: Bool { get }
    var mcpLogURL: URL { get }
    /// The privileged helper's log, for get_logs {source: "helper"}.
    var mcpHelperLogURL: URL { get }
    /// A profile's routing as saved, by profile id; nil for an unknown id.
    func mcpRouting(profileID: String) -> MCPRoutingSettings?
    /// Save a profile's routing through the path Settings ▸ Profiles ▸ Routing saves
    /// through, so the same debounced live update follows. false for an unknown id.
    func mcpSaveRouting(profileID: String, _ settings: MCPRoutingSettings) -> Bool
    /// Where the live update of the connected session stands.
    var mcpLiveStatus: MCPLiveStatus { get }
    /// What the server pushed for the running session; nil without a live session.
    var mcpServerRoutes: MCPServerRoutes? { get }
    /// Status ▸ Routes for the connected session, when `profileID` is its profile; nil
    /// otherwise.
    func mcpSessionRoutes(profileID: String) -> [MCPSessionRoute]?
    /// check_route's view of the connected session, when `profileID` is its profile.
    func mcpRouteCheckLive(profileID: String) -> MCPRouteCheckLive?
    /// The routing table's IPv4 rows. Called on the MCP work queue: reads the table
    /// afresh and touches no app state.
    func mcpKernelRoutes() -> [MCPKernelRoute]?
    /// The IPv4 addresses a name resolves to, as an app's lookup gets them (which, for a
    /// listed domain, goes through the route owner and installs its route first). Called
    /// on the MCP work queue.
    func mcpResolve(_ host: String) -> Result<[String], ResolveError>
}

/// A read-only view of the app's state, built without side effects.
struct MCPSnapshot {
    enum Phase: String { case disconnected, connecting, connected, disconnecting }

    struct Endpoint {
        let key: String
        let label: String
        let host: String
        let favorite: Bool
    }

    struct Profile {
        let id: String
        let name: String
        let endpoints: [Endpoint]
    }

    enum PublicIP {
        case off, checking, unavailable
        case known(ip: String, country: String?)
        /// Only in `publicIPs`: that side has no route to ask over.
        case notMeasured(reason: String)
    }

    /// Both addresses with split routing: what destinations that bypass the VPN see,
    /// and what those through it see.
    struct PublicIPs {
        var direct: PublicIP
        var vpn: PublicIP
    }

    var phase: Phase
    var busy: Bool
    /// From the app's `state`: set while the tunnel is up (including mid-teardown).
    var connectedKey: String?
    var connectedHost: String?
    var connectingKey: String?
    var profiles: [Profile]
    var activeProfileIndex: Int?
    var publicIP: PublicIP
    var appVersion: String
    var appBuild: String
    /// nil with one address: not connected, a full tunnel, or the lookup off.
    var publicIPs: PublicIPs? = nil

    var activeProfile: Profile? {
        guard let i = activeProfileIndex, profiles.indices.contains(i) else { return nil }
        return profiles[i]
    }

    /// The profile and endpoint a tunnel key refers to. The tunnel can belong to a
    /// profile other than the active one (after a profile switch), and keys are unique
    /// only within a profile, so a known host is matched first, then the key alone.
    /// The active profile is searched before the others in both passes.
    func resolve(key: String, host: String?) -> (profile: Int, endpoint: Endpoint)? {
        var order = Array(profiles.indices)
        if let i = activeProfileIndex, let at = order.firstIndex(of: i) {
            order.remove(at: at); order.insert(i, at: 0)
        }
        if let host {
            for i in order {
                if let e = profiles[i].endpoints.first(where: { $0.key == key && $0.host == host }) { return (i, e) }
            }
        }
        for i in order {
            if let e = profiles[i].endpoints.first(where: { $0.key == key }) { return (i, e) }
        }
        return nil
    }

    /// The endpoint the tunnel is up on, from `state`.
    var connectedEndpoint: (profile: Int, endpoint: Endpoint)? {
        connectedKey.flatMap { resolve(key: $0, host: connectedHost) }
    }
}

final class MCPServer {
    enum Status: Equatable { case off, listening, unavailable(String), unsigned }
    static let statusDidChangeNotification = Notification.Name("MCPServerStatusDidChange")

    static let maxInFlight = 4
    static let rateLimit = 20
    static let rateWindow: TimeInterval = 10
    static let actionTimeout: TimeInterval = 10
    /// How long a call waits for the user to answer an approval prompt in the app.
    static let defaultApprovalWait: TimeInterval = 25

    /// Main thread only.
    private(set) var status: Status = .off

    private weak var control: MCPAppControl?
    private let isEnabled: () -> Bool
    /// Main thread only. Never optional: without a store it is memory-only, and a
    /// missing identity keeps the server from listening at all.
    let approvals: MCPHostApprovals
    private let approvalWait: TimeInterval

    private let acceptQueue = DispatchQueue(label: "anyway.mcp.accept", qos: .userInitiated)
    private let workQueue = DispatchQueue(label: "anyway.mcp.work", qos: .userInitiated,
                                          attributes: .concurrent)
    // acceptQueue state.
    private var source: DispatchSourceRead?
    private var socketPath: String?
    private var socketID: (dev: dev_t, ino: ino_t)?
    private var inFlight = 0
    private var window: [Date] = []
    // Fixed at start; read by workers.
    private var helperRequirement: String?

    private let denyLog = ThrottledLog(perMinute: 10)
    private let invalidLog = ThrottledLog(perMinute: 10)
    private let hostLog = ThrottledLog(perMinute: 10)

    init(control: MCPAppControl, isEnabled: @escaping () -> Bool,
         approvals: MCPHostApprovals, approvalWait: TimeInterval = MCPServer.defaultApprovalWait) {
        self.control = control
        self.isEnabled = isEnabled
        self.approvals = approvals
        self.approvalWait = approvalWait
    }

    // MARK: - Lifecycle

    /// Bring the socket in line with the setting. Does nothing when it already is, so an
    /// unrelated config save never drops a connection in flight. `.unavailable` retries.
    func sync() {
        dispatchPrecondition(condition: .onQueue(.main))
        let identity = MCPIdentity.appSide(currentCodeIdentity())
        let want = isEnabled()
        let next: Status
        if identity == nil {
            next = acceptQueue.sync { stopLocked(); return .unsigned }
            approvals.cancelPending()
        } else if !want {
            next = acceptQueue.sync { stopLocked(); return .off }
            // Open prompts close unanswered; the stored answers are kept.
            approvals.cancelPending()
        } else if status == .listening {
            return
        } else {
            next = acceptQueue.sync { startLocked(identity!) }
        }
        setStatus(next)
    }

    /// Remove the socket. Returns once the file is gone.
    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        acceptQueue.sync { stopLocked() }
        approvals.cancelPending()
        setStatus(currentCodeIdentity() == nil ? .unsigned : .off)
    }

    private func setStatus(_ s: Status) {
        guard s != status else { return }
        status = s
        NotificationCenter.default.post(name: Self.statusDidChangeNotification, object: self)
    }

    // acceptQueue only.
    private func startLocked(_ id: (base: String, team: String)) -> Status {
        guard let home = MCPPaths.passwdHome() else {
            NSLog("AnywayConnect MCP: not starting: no home directory in the password database")
            return .unavailable("couldn't create the socket")
        }
        let dir = MCPPaths.socketDirectory(appIdentifier: id.base, home: home)
        let path = MCPPaths.socketPath(appIdentifier: id.base, home: home)
        guard MCPPaths.fits(path) else {
            NSLog("AnywayConnect MCP: not starting: socket path is %d bytes", path.utf8.count)
            return .unavailable("the socket path is too long")
        }
        switch MCPPaths.preparePrivateDirectory(dir) {
        case .success(let dfd):
            close(dfd)
        case .failure(let problem):
            NSLog("AnywayConnect MCP: not starting: %@", problem.message)
            return .unavailable("the socket folder is not safe")
        }

        // An existing file: a live server (another copy), a stale one, or something else.
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == getuid() else {
                NSLog("AnywayConnect MCP: not starting: %@ exists and is not our socket", path)
                return .unavailable("the socket folder is not safe")
            }
            switch MCPSocket.connect(path: path) {
            case .success(let fd):
                close(fd)
                NSLog("AnywayConnect MCP: not starting: another instance is serving %@", path)
                return .unavailable("another copy of AnywayConnect is serving MCP")
            case .failure(let e) where e.code == ECONNREFUSED:
                unlink(path)
            case .failure(let e):
                NSLog("AnywayConnect MCP: not starting: probing the old socket failed, errno %d", e.code)
                return .unavailable("couldn't create the socket")
            }
        } else if errno != ENOENT {
            NSLog("AnywayConnect MCP: not starting: lstat errno %d", errno)
            return .unavailable("couldn't create the socket")
        }

        guard var addr = MCPSocket.address(path) else { return .unavailable("the socket path is too long") }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            NSLog("AnywayConnect MCP: socket() errno %d", errno)
            return .unavailable("couldn't create the socket")
        }
        MCPSocket.prepare(fd)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            NSLog("AnywayConnect MCP: bind errno %d", errno)
            close(fd)
            return .unavailable("couldn't create the socket")
        }
        var sst = stat()
        guard chmod(path, 0o600) == 0, lstat(path, &sst) == 0,
              (sst.st_mode & S_IFMT) == S_IFSOCK, (sst.st_mode & 0o777) == 0o600,
              sst.st_uid == getuid() else {
            NSLog("AnywayConnect MCP: socket mode could not be set to 0600")
            close(fd); unlink(path)
            return .unavailable("couldn't create the socket")
        }
        guard listen(fd, 8) == 0 else {
            NSLog("AnywayConnect MCP: listen errno %d", errno)
            close(fd); unlink(path)
            return .unavailable("couldn't create the socket")
        }
        // Non-blocking only for the listener, so the accept loop can drain and stop.
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        helperRequirement = mcpHelperRequirement(team: id.team, base: id.base)
        socketPath = path
        socketID = (sst.st_dev, sst.st_ino)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        src.setEventHandler { [weak self] in self?.acceptReady(fd) }
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
        NSLog("AnywayConnect MCP: listening on %@", path)
        return .listening
    }

    // acceptQueue only.
    private func stopLocked() {
        guard let src = source else { return }
        source = nil
        src.cancel()
        if let path = socketPath, let id = socketID {
            // Only our own file: another instance may have replaced it since.
            var st = stat()
            if lstat(path, &st) == 0, st.st_dev == id.dev, st.st_ino == id.ino { unlink(path) }
        }
        socketPath = nil
        socketID = nil
        window.removeAll()
        NSLog("AnywayConnect MCP: stopped")
    }

    // MARK: - Connections

    // acceptQueue only.
    private func acceptReady(_ listenFD: Int32) {
        while source != nil {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 { return }  // EAGAIN: drained
            MCPSocket.prepare(fd)
            guard inFlight < Self.maxInFlight else { close(fd); continue }
            inFlight += 1
            let requirement = helperRequirement
            workQueue.async { [weak self] in
                guard let self else { close(fd); return }
                self.serve(fd, requirement: requirement)
                close(fd)
                self.acceptQueue.async { self.inFlight -= 1 }
            }
        }
    }

    // workQueue.
    private func serve(_ fd: Int32, requirement: String?) {
        let peer = MCPPeer.verify(fd: fd, requirement: requirement)
        if case .failure(let e) = peer.result {
            denyLog.log("AnywayConnect MCP: DENY pid=\(peer.pid) step=\(e.step) status=\(e.status)"
                + (peer.tokenErrno != 0 ? " errno=\(peer.tokenErrno)" : ""))
            reply(fd, .failure(MCPWireError(code: "unauthorized", message: "peer is not the AnywayConnect MCP helper")))
            return
        }
        let call: MCPCall
        switch MCPSocket.readLine(fd: fd, max: kMCPMaxRequestBytes, timeout: kMCPRequestReadTimeout,
                                  eofEndsLine: true) {
        case .failure(let e):
            invalidLog.log("AnywayConnect MCP: bad request from pid \(peer.pid): \(e)")
            let why = e == .tooLong ? "request exceeds \(kMCPMaxRequestBytes) bytes" : "no complete request"
            reply(fd, .failure(MCPWireError(code: "invalid", message: why)))
            return
        case .success(let line):
            switch MCPWire.parseRequest(line) {
            case .failure(let e):
                invalidLog.log("AnywayConnect MCP: rejected request from pid \(peer.pid): \(e.code)")
                reply(fd, .failure(e))
                return
            case .success(let c):
                call = c
            }
        }
        // Who started the helper, from the kernel and the code signature.
        let host: MCPHost
        switch MCPHostResolver.resolve(helperToken: peer.token, logPID: peer.pid) {
        case .failure(let e):
            hostLog.log("AnywayConnect MCP: HOST pid=\(peer.pid) refused reason=\(e)")
            reply(fd, .failure(Self.hostUnknownError(e)))
            return
        case .success(let h):
            host = h
        }

        // The approval gate, on main. The worker waits; main only appends and answers.
        let verdictBox = WaitBox<MCPGateVerdict>()
        let holder = WaiterHolder()
        let approvals = self.approvals
        DispatchQueue.main.async {
            holder.id = approvals.gate(host, op: call.op) { verdictBox.set($0) }
        }
        let verdict: MCPGateVerdict
        if let v = verdictBox.wait(timeout: approvalWait) {
            verdict = v
        } else {
            // Read on main, in order after the gate block, so the id never crosses threads.
            DispatchQueue.main.async { if let id = holder.id { approvals.withdraw(waiter: id) } }
            verdict = .pending(.timedOut)
        }
        switch verdict {
        case .allowed:
            break
        case .declined(let record):
            hostLog.log("AnywayConnect MCP: HOST \(host.key) declined")
            reply(fd, .failure(Self.declinedError(record)))
            return
        case .outOfLevel(let record, let op, let why):
            hostLog.log("AnywayConnect MCP: HOST \(host.key) \(op.rawValue) outside its level")
            reply(fd, .failure(Self.permissionError(record, op, why)))
            return
        case .pending(let why):
            reply(fd, .failure(Self.pendingError(why, name: host.name, tool: call.op)))
            return
        case .cancelled:
            reply(fd, .failure(MCPWireError(code: "disabled", message: Self.disabledMessage)))
            return
        }

        // Only approved requests count against the rate limit.
        let admitted = acceptQueue.sync { admitLocked(Date()) }
        guard admitted else {
            reply(fd, .failure(MCPWireError(code: "rate_limited",
                message: "Too many requests; at most \(Self.rateLimit) per \(Int(Self.rateWindow)) seconds")))
            return
        }

        let box = WaitBox<Result<[String: Any], MCPWireError>>()
        let by = host.key
        DispatchQueue.main.async { [weak self] in
            guard let self else { box.set(.failure(MCPWireError(code: "internal", message: "shutting down"))); return }
            self.perform(call, by: by) { box.set($0) }
        }
        reply(fd, box.wait(timeout: Self.actionTimeout)
              ?? .failure(MCPWireError(code: "timeout", message: "AnywayConnect did not answer in time")))
    }

    // MARK: - Approval errors

    static let disabledMessage = "AI assistant control is turned off in Settings ▸ AI Assistants"

    static func pendingError(_ why: MCPGateVerdict.PendingReason, name: String, tool: MCPOp) -> MCPWireError {
        switch why {
        case .timedOut, .waiterLimit:
            return MCPWireError(code: "approval_pending", message: "Waiting for approval in AnywayConnect. "
                + "It is asking whether “\(name)” may use \(tool.rawValue); answer the prompt there, then call this tool again.")
        case .clientPrompt:
            return MCPWireError(code: "approval_pending", message: "AnywayConnect is already asking about another "
                + "tool for “\(name)”. Answer that prompt in AnywayConnect, then call this tool again.")
        case .promptLimit:
            return MCPWireError(code: "approval_pending", message: "AnywayConnect is already asking about "
                + "other apps. Answer those prompts in AnywayConnect, then call this tool again.")
        }
    }

    static func declinedError(_ r: MCPApprovalRecord) -> MCPWireError {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        let name = MCPText.oneLine(r.name, max: MCPHostName.maxCharacters)
        return MCPWireError(code: "approval_declined", message: "AnywayConnect is set to not allow “\(name)” "
            + "(Not allowed since \(f.string(from: r.decidedAt))). To change this, open AnywayConnect's "
            + "Settings ▸ AI Assistants and choose an access level for “\(name)”, then call this tool again.")
    }
    /// A call outside the client's level, refused: says the level, the tool's category,
    /// why, and the level that would include it.
    static func permissionError(_ r: MCPApprovalRecord, _ op: MCPOp,
                                _ why: MCPGateVerdict.OutOfLevelReason) -> MCPWireError {
        let name = MCPText.oneLine(r.name, max: MCPHostName.maxCharacters)
        let tool = op.rawValue
        let reason: String
        switch why {
        case .denied:     reason = "The user denied this call."
        case .unanswered: reason = "The request was not answered."
        case .rateLimited(let n):
            reason = "AnywayConnect asked about this tool less than a minute ago and won't ask again for \(max(1, n)) s."
        case .levelChosen: reason = "That level was just chosen in AnywayConnect."
        }
        return MCPWireError(code: "permission_required", message: "“\(name)” is set to \(r.access.level.displayName) "
            + "in AnywayConnect, and \(tool) is a \(op.category.displayName) tool. \(reason) To allow it, set "
            + "“\(name)” to \(op.category.neededLevelName), or to Custom with \(tool) checked, in AnywayConnect's "
            + "Settings ▸ AI Assistants, then call this tool again.")
    }

    static func hostUnknownError(_ e: MCPHostError) -> MCPWireError {
        switch e {
        case .parentGone:
            return MCPWireError(code: "host_unknown", message: "AnywayConnect couldn't tell which app started "
                + "this MCP server, because that process is no longer running. Restart the MCP server in your AI client.")
        case .unverifiable(MCPHostClassifier.staticCodeChanged):
            return MCPWireError(code: "host_unknown", message: "AnywayConnect couldn't verify the app that "
                + "started this MCP server, because its code changed on disk while it was running (for example, "
                + "after an update). Restart that app, then try again.")
        case .unverifiable(let status):
            return MCPWireError(code: "host_unknown", message: "AnywayConnect couldn't verify the code signature "
                + "of the app that started this MCP server (status \(status)), so it refused the request.")
        }
    }

    // acceptQueue only.
    private func admitLocked(_ now: Date) -> Bool {
        window.removeAll { now.timeIntervalSince($0) >= Self.rateWindow }
        guard window.count < Self.rateLimit else { return false }
        window.append(now)
        return true
    }

    private func reply(_ fd: Int32, _ r: Result<[String: Any], MCPWireError>) {
        let data: Data
        switch r {
        case .success(let result):
            data = MCPWire.encodeOK(result)
                ?? MCPWire.encodeError(MCPWireError(code: "internal", message: "could not encode the result"))
        case .failure(let e):
            data = MCPWire.encodeError(e)
        }
        MCPSocket.writeAll(fd: fd, data)
    }

    // MARK: - Actions (main thread)

    typealias Completion = (Result<[String: Any], MCPWireError>) -> Void

    /// get_logs for one session's file: the lines as MCPLogRedactor shapes them, the
    /// source as asked, the session as a number or "current", its start (ISO 8601 or
    /// null) and every session there is, so a caller can pick one by its start.
    static func logResult(type: LogType, base: URL, source: String, session: String,
                          lines: Int) -> Result<[String: Any], MCPWireError> {
        let all = SessionLog.sessions(type, base: base)
        guard let pick = SessionLog.find(session, type: type, base: base) else {
            return .failure(MCPWireError(code: "not_found",
                message: "No \(type == .connection ? "connection" : "privileged helper") log session started at "
                    + "\(session). get_logs lists the sessions there are under sessions."))
        }
        var r = type == .helper
            ? MCPLogRedactor.helperTail(url: pick.url, previous: pick.index > 0, lines: lines)
            : MCPLogRedactor.tail(url: pick.url, lines: lines)
        if type == .connection, pick.index > 0, !FileManager.default.fileExists(atPath: pick.url.path) {
            r["message"] = "No previous connection session"
        }
        r["source"] = source
        r["session"] = Self.sessionName(pick.index)
        r["session_start"] = pick.start.map(SessionLog.iso) ?? NSNull()
        r["sessions"] = all.map { s -> [String: Any] in
            var e: [String: Any] = ["session": Self.sessionName(s.index),
                                    "start": s.start.map(SessionLog.iso) ?? NSNull()]
            if let ep = s.endpoint { e["endpoint"] = ep }
            return e
        }
        return .success(r)
    }

    static func sessionName(_ index: Int) -> String { index == 0 ? "current" : String(index) }

    private func fail(_ code: String, _ message: String) -> Result<[String: Any], MCPWireError> {
        .failure(MCPWireError(code: code, message: message))
    }

    /// `by` is the approved host's key, for the audit lines.
    func perform(_ call: MCPCall, by: String = "", completion: @escaping Completion) {
        dispatchPrecondition(condition: .onQueue(.main))
        // The toggle can have gone off since the request was accepted.
        guard isEnabled(), status == .listening, let control else {
            completion(fail("disabled", Self.disabledMessage))
            return
        }
        let snap = control.mcpSnapshot
        switch call {
        case .getStatus:
            completion(.success(Self.statusResult(snap, privileged: control.mcpPrivilegedRoute)))

        case .listEndpoints:
            completion(.success(Self.endpointsResult(snap)))

        case .switchProfile(let selector):
            completion(switchProfile(selector, snap, control, by: by))

        case .connect(let selector):
            completion(connect(selector, snap, control, by: by))

        case .disconnect:
            if snap.busy {
                completion(fail("busy", "AnywayConnect is busy connecting or disconnecting; try again shortly"))
            } else if snap.connectedKey == nil {
                completion(.success(["stopping": false, "message": "Already disconnected"]))
            } else {
                let label = snap.connectedEndpoint?.endpoint.label ?? snap.connectedKey ?? ""
                NSLog("AnywayConnect MCP: action disconnect from %@ by %@", snap.connectedKey ?? "?", by)
                control.mcpRequestDisconnect()
                completion(.success(["stopping": true, "message": "Disconnecting from \(label)…"]))
            }

        case .refreshPublicIP:
            if case .off = snap.publicIP {
                // No public_ips: the lookup is off.
                completion(.success(["public_ip": Self.publicIPObject(.off),
                    "message": "Public IP lookup is off (Settings ▸ General ▸ Show public IP in the menu)"]))
                return
            }
            NSLog("AnywayConnect MCP: action refresh_public_ip by %@", by)
            control.mcpRefreshStatus()
            waitForPublicIP(deadline: Date().addingTimeInterval(7), completion: completion)

        case .getLogs(let lines, let source, let session):
            let type: LogType = source == "connection" ? .connection : .helper
            let base = type == .connection ? control.mcpLogURL : control.mcpHelperLogURL
            // helper_previous (deprecated) is helper's session 1.
            let wanted = source == "helper_previous" ? "1" : session
            workQueue.async {
                completion(Self.logResult(type: type, base: base, source: source, session: wanted, lines: lines))
            }
        case .getRouting(let selector, let full, let sessionFull):
            completion(getRouting(selector, full: full, sessionFull: sessionFull, snap, control))

        case .addRoutingEntries(let selector, let mode, let entries):
            editRouting(selector, .add(entries: entries, mode: mode.flatMap(SplitMode.init(rawValue:))),
                        snap, control, by: by, completion: completion)

        case .removeRoutingEntries(let selector, let mode, let entries):
            editRouting(selector, .remove(entries: entries, mode: mode.flatMap(SplitMode.init(rawValue:))),
                        snap, control, by: by, completion: completion)

        case .setRoutingMode(let selector, let mode):
            guard let m = SplitMode(rawValue: mode) else {
                completion(fail("invalid", "mode must be exclude or include")); return
            }
            editRouting(selector, .setMode(m), snap, control, by: by, completion: completion)

        case .setLocalVPNProxy(let selector, let on):
            editRouting(selector, .setProxy(on), snap, control, by: by, completion: completion)

        case .getProxyRules(let selector):
            completion(getProxyRules(selector, snap, control))
        case .checkRoute(let selector, let host):
            checkRoute(selector, host: host, snap, control, completion: completion)

        case .addProxyRules(let selector, let rules):
            var typed: [ProxyRule] = []
            for rule in rules {
                guard let a = ProxyAction(rawValue: rule.action) else {
                    completion(fail("invalid", "action must be proxy or direct")); return
                }
                typed.append(ProxyRule(pattern: rule.pattern, action: a))
            }
            editProxyRules(selector, .add(typed), snap, control, by: by, completion: completion)

        case .removeProxyRules(let selector, let patterns):
            editProxyRules(selector, .remove(patterns), snap, control, by: by, completion: completion)

        case .moveProxyRule(let selector, let pattern, let to):
            editProxyRules(selector, .move(pattern: pattern, to: to), snap, control, by: by, completion: completion)

        case .setProxyDefaultAction(let selector, let action):
            guard let a = ProxyAction(rawValue: action) else {
                completion(fail("invalid", "action must be proxy or direct")); return
            }
            editProxyRules(selector, .setDefault(a), snap, control, by: by, completion: completion)
        }
    }

    // MARK: - Routing

    private func routingProfile(_ selector: String?, _ snap: MCPSnapshot) -> Result<Int, MCPWireError> {
        MCPRoutingTools.resolveProfile(selector, ids: snap.profiles.map { $0.id },
                                       names: snap.profiles.map { $0.name }, active: snap.activeProfileIndex)
    }

    private func profileName(_ snap: MCPSnapshot) -> (String) -> String? {
        { id in snap.profiles.first { $0.id == id }?.name }
    }

    private func getRouting(_ selector: String?, full: Bool, sessionFull: Bool, _ snap: MCPSnapshot,
                            _ control: MCPAppControl) -> Result<[String: Any], MCPWireError> {
        let i: Int
        switch routingProfile(selector, snap) {
        case .failure(let e): return .failure(e)
        case .success(let x): i = x
        }
        let p = snap.profiles[i]
        guard let settings = control.mcpRouting(profileID: p.id) else {
            return fail("not_found", "The profile '\(MCPRoutingTools.quoted(p.name))' is gone")
        }
        let live = MCPRoutingTools.liveView(control.mcpLiveStatus, profileID: p.id, profileName: profileName(snap))
        return .success(MCPRoutingTools.routingResult(
            id: p.id, name: p.name, active: i == snap.activeProfileIndex, settings: settings,
            live: live, serverRoutes: control.mcpServerRoutes, full: full,
            sessionRoutes: control.mcpSessionRoutes(profileID: p.id), fullSessionRoutes: sessionFull))
    }

    /// Resolve the name and read the routing table off main, then answer from there.
    private func checkRoute(_ selector: String?, host: String, _ snap: MCPSnapshot,
                            _ control: MCPAppControl, completion: @escaping Completion) {
        let i: Int
        switch routingProfile(selector, snap) {
        case .failure(let e): completion(.failure(e)); return
        case .success(let x): i = x
        }
        let p = snap.profiles[i]
        guard let settings = control.mcpRouting(profileID: p.id) else {
            completion(fail("not_found", "The profile '\(MCPRoutingTools.quoted(p.name))' is gone")); return
        }
        let live = control.mcpRouteCheckLive(profileID: p.id)
        let active = i == snap.activeProfileIndex
        workQueue.async {
            var addresses: [String] = []
            var resolveError: String?
            if MCPRouteCheck.ipv4(host) != nil {
                addresses = [host]
            } else {
                switch control.mcpResolve(host) {
                case .success(let a): addresses = a
                case .failure(let e): resolveError = e.message
                }
            }
            // After the lookup, so a listed domain's new route is in the table.
            let kernel = live == nil ? nil : control.mcpKernelRoutes()
            completion(.success(MCPRoutingTools.routeCheckResult(
                host: host, id: p.id, name: p.name, active: active, settings: settings, live: live,
                kernel: kernel, addresses: addresses, resolveError: resolveError)))
        }
    }
    /// Validate, save as Settings saves, then wait (without blocking main) for the
    /// live update that save triggers, up to MCPRoutingTools.liveWait.
    private func editRouting(_ selector: String?, _ edit: MCPRoutingEdit, _ snap: MCPSnapshot,
                             _ control: MCPAppControl, by: String, completion: @escaping Completion) {
        let i: Int
        switch routingProfile(selector, snap) {
        case .failure(let e): completion(.failure(e)); return
        case .success(let x): i = x
        }
        let p = snap.profiles[i]
        guard let before = control.mcpRouting(profileID: p.id) else {
            completion(fail("not_found", "The profile '\(MCPRoutingTools.quoted(p.name))' is gone")); return
        }
        let r: MCPRoutingEditResult
        switch MCPRoutingEditor.apply(edit, to: before) {
        case .failure(let e): completion(.failure(e)); return
        case .success(let x): r = x
        }
        var after: Int?
        if r.changed {
            NSLog("AnywayConnect MCP: action %@ profile %@ by %@", Self.auditText(edit, r), p.id, by)
            guard control.mcpSaveRouting(profileID: p.id, r.settings) else {
                completion(fail("not_found", "The profile '\(MCPRoutingTools.quoted(p.name))' is gone")); return
            }
            after = control.mcpLiveStatus.changeSeq
        }
        var result = MCPRoutingTools.writeResult(edit, r, before: before, id: p.id, name: p.name,
                                                 active: i == snap.activeProfileIndex)
        let summary = MCPRoutingTools.summary(edit, r, profileName: p.name)
        let names = profileName(snap)
        guard r.changed else {
            // Nothing saved, so nothing to wait for, and the latest outcome is an
            // earlier change's: say so rather than echo it as this call's.
            let live = MCPRoutingTools.unchangedView(control.mcpLiveStatus, profileID: p.id, profileName: names)
            result["live_update"] = MCPRoutingTools.liveObject(live)
            result["message"] = summary + " " + live.message
            completion(.success(result))
            return
        }
        let deadline = Date().addingTimeInterval(MCPRoutingTools.liveWait)
        waitForLive(profileID: p.id, after: after, deadline: deadline, names: names) { live in
            result["live_update"] = MCPRoutingTools.liveObject(live)
            result["message"] = summary + " " + live.message
            completion(.success(result))
        }
    }

    // MARK: - Proxy rules

    private func getProxyRules(_ selector: String?, _ snap: MCPSnapshot,
                               _ control: MCPAppControl) -> Result<[String: Any], MCPWireError> {
        let i: Int
        switch routingProfile(selector, snap) {
        case .failure(let e): return .failure(e)
        case .success(let x): i = x
        }
        let p = snap.profiles[i]
        guard let settings = control.mcpRouting(profileID: p.id) else {
            return fail("not_found", "The profile '\(MCPRoutingTools.quoted(p.name))' is gone")
        }
        return .success(MCPRoutingTools.proxyRulesResult(
            id: p.id, name: p.name, active: i == snap.activeProfileIndex, settings: settings))
    }

    /// Validate and save as Settings saves, then answer at once: the proxy decides the
    /// next connection by the saved rules, and the tunnel is never touched, so there is
    /// no live update to wait for.
    private func editProxyRules(_ selector: String?, _ edit: MCPProxyRuleEdit, _ snap: MCPSnapshot,
                                _ control: MCPAppControl, by: String, completion: @escaping Completion) {
        let i: Int
        switch routingProfile(selector, snap) {
        case .failure(let e): completion(.failure(e)); return
        case .success(let x): i = x
        }
        let p = snap.profiles[i]
        guard let before = control.mcpRouting(profileID: p.id) else {
            completion(fail("not_found", "The profile '\(MCPRoutingTools.quoted(p.name))' is gone")); return
        }
        let r: MCPProxyRuleEditResult
        switch MCPProxyRuleEditor.apply(edit, to: before) {
        case .failure(let e): completion(.failure(e)); return
        case .success(let x): r = x
        }
        if r.changed {
            NSLog("AnywayConnect MCP: action %@ profile %@ by %@", Self.proxyAuditText(edit, r), p.id, by)
            guard control.mcpSaveRouting(profileID: p.id, r.settings) else {
                completion(fail("not_found", "The profile '\(MCPRoutingTools.quoted(p.name))' is gone")); return
            }
        }
        let active = i == snap.activeProfileIndex
        var result = MCPRoutingTools.proxyWriteResult(edit, r, id: p.id, name: p.name, active: active)
        result["message"] = MCPRoutingTools.proxySummary(edit, r, profileName: p.name,
                                                         proxyEnabled: r.settings.proxyEnabled, isActive: active)
        completion(.success(result))
    }

    /// The audit line's action for a proxy rule write, patterns quoted.
    static func proxyAuditText(_ edit: MCPProxyRuleEdit, _ r: MCPProxyRuleEditResult) -> String {
        let q = { (s: String) in "'" + MCPRoutingTools.quoted(s) + "'" }
        switch edit {
        case .add:
            return "add_proxy_rules " + r.added.map { q($0.pattern) + "=" + $0.action.rawValue }.joined(separator: ",")
        case .remove:
            return "remove_proxy_rules " + r.removed.map { q($0.pattern) }.joined(separator: ",")
        case .move:
            let to = r.to ?? 0
            let pattern = r.settings.proxyRules.indices.contains(to) ? r.settings.proxyRules[to].pattern : ""
            return "move_proxy_rule \(q(pattern)) \(r.from ?? 0)->\(to)"
        case .setDefault(let a):
            return "set_proxy_default_action \(a.rawValue)"
        }
    }

    /// Re-check without blocking main, so the app's evaluation can land. Only a write
    /// that changed something waits.
    private func waitForLive(profileID: String, after: Int?, deadline: Date,
                             names: @escaping (String) -> String?,
                             done: @escaping (MCPLiveStatus.Outcome) -> Void) {
        guard let control else {
            done(.init(seq: 0, state: .pending, message: "AnywayConnect is shutting down.", willRetry: false, profileID: nil))
            return
        }
        let v = MCPRoutingTools.liveView(control.mcpLiveStatus, profileID: profileID, after: after, profileName: names)
        if after == nil || v.state != .pending || Date() >= deadline {
            done(v)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + MCPRoutingTools.livePoll) { [weak self] in
            guard let self else {
                done(.init(seq: 0, state: .pending, message: "AnywayConnect is shutting down.", willRetry: false, profileID: nil))
                return
            }
            self.waitForLive(profileID: profileID, after: after, deadline: deadline, names: names, done: done)
        }
    }

    /// The audit line's action: the tool and what it changed, entries quoted.
    static func auditText(_ edit: MCPRoutingEdit, _ r: MCPRoutingEditResult) -> String {
        let list = { (xs: [String]) in xs.map { "'" + MCPRoutingTools.quoted($0) + "'" }.joined(separator: ",") }
        switch edit {
        case .add:          return "add_routing_entries \(r.listMode?.rawValue ?? "?") \(list(r.added))"
        case .remove:       return "remove_routing_entries \(r.listMode?.rawValue ?? "?") \(list(r.removed))"
        case .setMode(let m):  return "set_routing_mode \(m.rawValue)"
        case .setProxy(let on): return "set_local_vpn_proxy \(on ? "on" : "off")"
        }
    }

    /// Re-check without blocking main, so the lookup's own completion can land.
    private func waitForPublicIP(deadline: Date, completion: @escaping Completion) {
        guard let control else {
            completion(fail("internal", "AnywayConnect is shutting down")); return
        }
        if !control.mcpPublicIPInFlight || Date() >= deadline {
            let snap = control.mcpSnapshot
            var out: [String: Any] = ["public_ip": Self.publicIPObject(snap.publicIP)]
            if let both = snap.publicIPs { out["public_ips"] = Self.publicIPsObject(both) }
            completion(.success(out))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { completion(.failure(MCPWireError(code: "internal", message: "shutting down"))); return }
            self.waitForPublicIP(deadline: deadline, completion: completion)
        }
    }

    private func connect(_ selector: String, _ snap: MCPSnapshot,
                         _ control: MCPAppControl, by: String) -> Result<[String: Any], MCPWireError> {
        if snap.busy {
            return fail("busy", "AnywayConnect is busy connecting or disconnecting; poll get_status and try again")
        }
        guard let profile = snap.activeProfile else {
            return fail("no_profile", "No active profile. Set one up in AnywayConnect's Settings")
        }
        // Exact and case-sensitive: a key first, then a label.
        var target = profile.endpoints.first { $0.key == selector }
        if target == nil {
            let byLabel = profile.endpoints.filter { $0.label == selector }
            if byLabel.count > 1 {
                return fail("ambiguous", "Several endpoints are labelled '\(selector)'; use a key: "
                    + byLabel.map { $0.key }.joined(separator: ", "))
            }
            target = byLabel.first
        }
        guard let ep = target else {
            for (i, p) in snap.profiles.enumerated() where i != snap.activeProfileIndex {
                if p.endpoints.contains(where: { $0.key == selector || $0.label == selector }) {
                    return fail("not_found", "'\(selector)' is in profile '\(p.name)', not the active "
                        + "profile; switch to it with switch_profile first")
                }
            }
            let known = profile.endpoints.prefix(50).map { "\($0.key) (\($0.label))" }.joined(separator: ", ")
            return fail("not_found", "No endpoint '\(selector)' in profile '\(profile.name)'. "
                + "Endpoints: \(known.isEmpty ? "none" : known)")
        }
        let endpoint: [String: Any] = ["key": ep.key, "label": ep.label]
        if snap.phase == .connected, let c = snap.connectedEndpoint,
           c.profile == snap.activeProfileIndex, c.endpoint.key == ep.key {
            return .success(["started": false, "already_connected": true, "endpoint": endpoint,
                             "message": "Already connected to \(ep.label)"])
        }
        let switching = snap.connectedKey != nil
        NSLog("AnywayConnect MCP: action connect %@%@ by %@", ep.key, switching ? " (switch)" : "", by)
        control.mcpRequestConnect(key: ep.key)
        let message = switching
            ? "Switching to \(ep.label): the current tunnel is dropped first. Complete sign-in in your "
              + "browser, then poll get_status until state is connected."
            : "Connecting to \(ep.label). Complete sign-in in your browser, then poll get_status "
              + "until state is connected."
        return .success(["started": true, "already_connected": false,
                         "action": switching ? "switch" : "connect",
                         "endpoint": endpoint, "message": message])
    }

    /// Allowed while busy, like the menu's Profile items: switching only changes which
    /// profile the menu shows and the next connect uses, and never touches the tunnel.
    private func switchProfile(_ selector: String, _ snap: MCPSnapshot,
                               _ control: MCPAppControl, by: String) -> Result<[String: Any], MCPWireError> {
        guard !snap.profiles.isEmpty else {
            return fail("no_profile", "No profiles. Set one up in AnywayConnect's Settings")
        }
        // Exact and case-sensitive: an id first, then a name.
        var target = snap.profiles.firstIndex { $0.id == selector }
        if target == nil {
            let byName = snap.profiles.indices.filter { snap.profiles[$0].name == selector }
            if byName.count > 1 {
                return fail("ambiguous", "Several profiles are named '\(selector)'; use an id: "
                    + byName.map { snap.profiles[$0].id }.joined(separator: ", "))
            }
            target = byName.first
        }
        guard let i = target else {
            let known = snap.profiles.prefix(50).map { "\($0.id) (\($0.name))" }.joined(separator: ", ")
            return fail("not_found", "No profile '\(selector)'. Profiles: \(known)")
        }
        let id = snap.profiles[i].id
        if i == snap.activeProfileIndex {
            return .success(["changed": false, "profile": Self.profileObject(snap.profiles[i]),
                             "message": "'\(snap.profiles[i].name)' is already the active profile"])
        }
        NSLog("AnywayConnect MCP: action switch_profile %@ by %@", id, by)
        control.mcpSwitchProfile(id: id)
        // Report what the app now says, not what was asked for.
        let now = control.mcpSnapshot
        guard let active = now.activeProfile, active.id == id else {
            return fail("internal", "The active profile did not change")
        }
        var message = "Active profile: \(active.name)."
        if let c = now.connectedEndpoint, c.profile != now.activeProfileIndex {
            message += " The tunnel to \(c.endpoint.label) (profile '\(now.profiles[c.profile].name)') is unchanged."
        }
        return .success(["changed": true, "profile": Self.profileObject(active), "message": message])
    }

    // MARK: - Result shapes (mirrored by the outputSchemas in AnywayConnectMCP/MCPCore.swift)

    static func profileObject(_ p: MCPSnapshot.Profile) -> [String: Any] {
        ["id": p.id, "name": p.name, "endpoint_count": p.endpoints.count]
    }

    static func publicIPObject(_ p: MCPSnapshot.PublicIP) -> [String: Any] {
        switch p {
        case .off:         return ["status": "off"]
        case .checking:    return ["status": "checking"]
        case .unavailable: return ["status": "unavailable"]
        case .known(let ip, let country):
            var o: [String: Any] = ["status": "known", "ip": ip]
            if let country { o["country"] = country }
            return o
        case .notMeasured(let reason):
            return ["status": "not_measured", "reason": reason]
        }
    }

    /// `public_ips`, beside `public_ip`, which keeps the address an unbound request
    /// sees for clients that read only that.
    static func publicIPsObject(_ p: MCPSnapshot.PublicIPs) -> [String: Any] {
        ["direct": publicIPObject(p.direct), "vpn": publicIPObject(p.vpn)]
    }

    static func statusResult(_ s: MCPSnapshot, privileged: PrivilegedRoute) -> [String: Any] {
        // During a switch the phase is `connecting` and the target is connectingKey,
        // while `state` still names the old endpoint. Either can be in a profile other
        // than the active one, so both are resolved across all profiles.
        var endpoint: Any = NSNull()
        switch s.phase {
        case .connecting:
            if let k = s.connectingKey {
                let ep = s.resolve(key: k, host: nil)?.endpoint
                endpoint = ["key": k, "label": ep?.label ?? k, "host": ep?.host ?? ""]
            }
        case .connected:
            if let k = s.connectedKey {
                let ep = s.connectedEndpoint?.endpoint
                endpoint = ["key": k, "label": ep?.label ?? k,
                            "host": s.connectedHost ?? ep?.host ?? ""]
            }
        case .disconnected, .disconnecting:
            break
        }
        var out: [String: Any] = [
            "state": s.phase.rawValue,
            "endpoint": endpoint,
            "profile": s.activeProfile.map { $0.name as Any } ?? NSNull(),
            "public_ip": publicIPObject(s.publicIP),
            "privileged_helper": privileged.statusObject,
            "app_version": s.appVersion,
            "app_build": s.appBuild,
        ]
        if let both = s.publicIPs { out["public_ips"] = publicIPsObject(both) }
        return out
    }

    static func endpointsResult(_ s: MCPSnapshot) -> [String: Any] {
        // `current` only when the tunnel is on this profile's endpoint, not on a
        // same-key endpoint of another profile.
        let connected = s.connectedEndpoint
        let eps: [[String: Any]] = (s.activeProfile?.endpoints ?? []).map {
            ["key": $0.key, "label": $0.label, "favorite": $0.favorite,
             "current": connected?.profile == s.activeProfileIndex && connected?.endpoint.key == $0.key]
        }
        return [
            "profile": s.activeProfile.map { $0.name as Any } ?? NSNull(),
            "profiles": s.profiles.indices.map { i -> [String: Any] in
                var o = profileObject(s.profiles[i])
                o["active"] = i == s.activeProfileIndex
                return o
            },
            "endpoints": eps,
        ]
    }
}

/// One value, handed from main to a waiting worker. A value that arrives after the
/// worker gave up is dropped.
private final class WaitBox<T> {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var value: T?
    private var abandoned = false

    func set(_ v: T) {
        lock.lock()
        defer { lock.unlock() }
        guard !abandoned, value == nil else { return }
        value = v
        sem.signal()
    }

    func wait(timeout: TimeInterval) -> T? {
        _ = sem.wait(timeout: .now() + timeout)
        lock.lock()
        defer { lock.unlock() }
        if value == nil { abandoned = true }
        return value
    }
}

/// The gate's waiter id, written and read only on main.
private final class WaiterHolder {
    var id: Int?
}

/// NSLog at most `perMinute` lines a minute, then one "suppressed N" line.
private final class ThrottledLog {
    private let lock = NSLock()
    private let perMinute: Int
    private var windowStart = Date()
    private var count = 0
    private var suppressed = 0

    init(perMinute: Int) { self.perMinute = perMinute }

    func log(_ s: String) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        if now.timeIntervalSince(windowStart) >= 60 {
            if suppressed > 0 { NSLog("AnywayConnect MCP: suppressed %d similar lines", suppressed) }
            windowStart = now; count = 0; suppressed = 0
        }
        guard count < perMinute else { suppressed += 1; return }
        count += 1
        NSLog("%@", s)
    }
}
