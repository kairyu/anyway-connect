import Darwin
import Foundation
import Security

// ── Contract between the app and the anyway-mcp helper ───────────────────────
//
// Compiled into the app, into the helper (Contents/MacOS/anyway-mcp) and into the
// MCP end-to-end test host, so it must stay Foundation/Security/Darwin-only, like
// PrivilegedProtocol.swift.
//
// The helper is what an AI client launches as a stdio MCP server. It holds no VPN
// logic: each tools/call becomes one request over a Unix domain socket to the running
// app, which runs it through the same functions the menu calls. Nothing here listens
// on the network; the socket is AF_UNIX only.
//
// Both ends authenticate each other on every connection: same uid (getpeereid), then
// the peer's code signature, looked up race-free from its audit token
// (LOCAL_PEERTOKEN) and checked against a requirement naming the other side's
// identifier and our own team. Any check that cannot be performed fails closed.
//
// The argument rules live here too, so the two ends cannot disagree about what is a
// valid request — the same reason PrivilegedValidation is shared with the daemon.

/// Bumped when the request or reply shape changes. Only ever raised.
public let kMCPWireVersion = 1

/// Suffix distinguishing the helper's signing identifier from the app's. build-app.sh
/// signs the helper as "${APP_ID}.mcp"; verify-bundle.sh compares the two spellings.
public let kMCPHelperIdentifierSuffix = ".mcp"

/// Largest request line the app reads, newline excluded.
let kMCPMaxRequestBytes = 16 * 1024
/// Largest reply the helper accepts.
let kMCPMaxReplyBytes = 1024 * 1024
/// The app's deadline for the whole request line, measured from accept.
let kMCPRequestReadTimeout: TimeInterval = 2
/// The helper's deadline for the whole reply. Longer than the app's worst case (2 s to
/// read the request, 25 s waiting for the user to answer an approval prompt, 10 s for
/// the action), so the helper never gives up before the app has replied.
let kMCPReplyReadTimeout: TimeInterval = 40

// ── Integers in JSON ──────────────────────────────────────────────────────────

/// The one integer recipe for `id`, `v` and `lines`.
///
/// JSONSerialization hands `true`, `1.0` and `5.0` back as NSNumbers that cast to Int,
/// so a plain `as? Int` accepts all three. A value outside Int64 is rejected rather
/// than wrapped: 9223372036854775808 would otherwise come back as Int64.min and an `id`
/// would be echoed with a different value than the one sent.
func jsonInt(_ v: Any) -> Int? {
    guard let n = v as? NSNumber, !(n is NSDecimalNumber),
          CFGetTypeID(n) != CFBooleanGetTypeID(),
          !CFNumberIsFloatType(n) else { return nil }
    if n.compare(NSNumber(value: Int64.max)) == .orderedDescending { return nil }
    if n.compare(NSNumber(value: Int64.min)) == .orderedAscending { return nil }
    return n.intValue
}

// ── Socket path ──────────────────────────────────────────────────────────────

enum MCPPaths {
    /// sizeof(sockaddr_un.sun_path). A path this long or longer cannot be bound.
    static let maxPathBytes = 104

    /// The user's home from the password database, never from the environment.
    ///
    /// `$HOME`, NSHomeDirectory() and homeDirectoryForCurrentUser all follow
    /// CFFIXED_USER_HOME or HOME, and an MCP client sets the helper's environment. The
    /// socket path must not be something the client can redirect.
    static func passwdHome() -> String? {
        var pw = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buf = [CChar](repeating: 0, count: 4096)
        guard getpwuid_r(getuid(), &pw, &buf, buf.count, &result) == 0,
              result != nil, let dir = pw.pw_dir else { return nil }
        let home = String(cString: dir)
        return home.hasPrefix("/") ? home : nil
    }

    /// `<home>/Library/Application Support/<app identifier>/mcp`.
    ///
    /// Keyed by the app's signing identifier, so a test host signed with its own
    /// identifier gets its own directory and can never touch the real app's socket.
    static func socketDirectory(appIdentifier: String, home: String) -> String {
        home + "/Library/Application Support/" + appIdentifier + "/mcp"
    }

    static func socketPath(appIdentifier: String, home: String) -> String {
        socketDirectory(appIdentifier: appIdentifier, home: home) + "/mcp.sock"
    }

    static func fits(_ path: String) -> Bool {
        path.utf8.count < maxPathBytes
    }

    struct DirectoryProblem: Error { let message: String }

    /// `<socket directory>/approved-hosts.json`: the record of which AI assistant hosts
    /// the user allowed or declined, beside the socket in the same 0700 directory.
    static func approvalStorePath(appIdentifier: String, home: String) -> String {
        socketDirectory(appIdentifier: appIdentifier, home: home) + "/approved-hosts.json"
    }

    /// mkdir 0700 down to the leaf (two parents and the leaf), then check the leaf
    /// through a descriptor: a real directory, ours, with no group or other access
    /// (repaired with fchmod when it has some). Returns that directory's descriptor,
    /// which the caller closes, so later file work can be anchored to it with
    /// openat/renameat; or a problem.
    static func preparePrivateDirectory(_ dir: String) -> Result<Int32, DirectoryProblem> {
        let parent = (dir as NSString).deletingLastPathComponent
        let support = (parent as NSString).deletingLastPathComponent
        for d in [support, parent, dir] where mkdir(d, 0o700) != 0 && errno != EEXIST {
            return .failure(DirectoryProblem(message: "mkdir \(d) errno \(errno)"))
        }
        let dfd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dfd >= 0 else { return .failure(DirectoryProblem(message: "open \(dir) errno \(errno)")) }
        var st = stat()
        let problem: String?
        if fstat(dfd, &st) != 0 {
            problem = "fstat errno \(errno)"
        } else if (st.st_mode & S_IFMT) != S_IFDIR {
            problem = "\(dir) is not a directory"
        } else if st.st_uid != getuid() {
            problem = "\(dir) is owned by uid \(st.st_uid)"
        } else if st.st_mode & 0o077 != 0,
                  !(fchmod(dfd, 0o700) == 0 && fstat(dfd, &st) == 0 && st.st_mode & 0o077 == 0) {
            problem = "\(dir) could not be made private"
        } else {
            problem = nil
        }
        if let problem { close(dfd); return .failure(DirectoryProblem(message: problem)) }
        return .success(dfd)
    }
}

// ── Identity and requirements ────────────────────────────────────────────────

enum MCPIdentity {
    /// Identifiers and teams are spliced into a requirement string, so only the
    /// characters a bundle identifier or Team ID can legitimately hold are accepted.
    static func isSafeIdentifier(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 255 && s.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-")
        }
    }

    static func isSafeTeam(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 20 && s.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
    }

    /// The app's identifier as seen from the app: its own identifier. nil when unsigned
    /// or ad-hoc, or when the identity holds characters a requirement cannot carry.
    static func appSide(_ me: (identifier: String, team: String)?) -> (base: String, team: String)? {
        guard let me, isSafeIdentifier(me.identifier), isSafeTeam(me.team),
              !me.identifier.hasSuffix(kMCPHelperIdentifierSuffix) else { return nil }
        return (me.identifier, me.team)
    }

    /// The app's identifier as seen from the helper: its own minus ".mcp". nil when the
    /// suffix is missing, which fails closed rather than guessing a base.
    static func helperSide(_ me: (identifier: String, team: String)?) -> (base: String, team: String)? {
        guard let me, isSafeIdentifier(me.identifier), isSafeTeam(me.team),
              me.identifier.hasSuffix(kMCPHelperIdentifierSuffix) else { return nil }
        let base = String(me.identifier.dropLast(kMCPHelperIdentifierSuffix.count))
        guard isSafeIdentifier(base) else { return nil }
        return (base, me.team)
    }
}

/// What the app requires of a peer: the bundled helper, signed by our team.
func mcpHelperRequirement(team: String, base: String) -> String {
    "anchor apple generic and identifier \"\(base)\(kMCPHelperIdentifierSuffix)\""
        + " and certificate leaf[subject.OU] = \"\(team)\""
}

/// What the helper requires of the app on the socket: the app itself, our team.
func mcpAppRequirement(team: String, base: String) -> String {
    "anchor apple generic and identifier \"\(base)\""
        + " and certificate leaf[subject.OU] = \"\(team)\""
}

// ── Peer authentication ──────────────────────────────────────────────────────

enum MCPPeerError: Error, Equatable {
    case uidUnavailable
    case uidMismatch(uid_t)
    case tokenUnavailable
    case tokenSize(Int)
    case guest(OSStatus)
    case signature(OSStatus)
    case ownIdentityUnavailable

    /// Short step name for log lines.
    var step: String {
        switch self {
        case .uidUnavailable, .uidMismatch: return "uid"
        case .tokenUnavailable, .tokenSize: return "token"
        case .guest:                        return "guest"
        case .signature:                    return "signature"
        case .ownIdentityUnavailable:       return "identity"
        }
    }

    var status: Int {
        switch self {
        case .uidMismatch(let u):  return Int(u)
        case .tokenSize(let n):    return n
        case .guest(let s), .signature(let s): return Int(s)
        default:                   return 0
        }
    }
}

enum MCPPeer {
    // From <sys/un.h>. Spelled out because not every SDK's Darwin overlay exports them.
    static let solLocal: Int32 = 0           // SOL_LOCAL
    static let localPeerPID: Int32 = 0x002   // LOCAL_PEERPID
    static let localPeerToken: Int32 = 0x006 // LOCAL_PEERTOKEN

    /// Stand-in for a step that did not run, so `decide` never sees success for it.
    static let notRun: OSStatus = errSecInternalComponent

    /// The decision, as a pure function of what the syscalls returned. Checked in step
    /// order; the first failure wins. nil means the syscall failed.
    static func decide(myUID: uid_t, peerUID: uid_t?, tokenSize: Int?,
                       guestStatus: OSStatus, validityStatus: OSStatus) -> Result<Void, MCPPeerError> {
        guard let peerUID else { return .failure(.uidUnavailable) }
        guard peerUID == myUID else { return .failure(.uidMismatch(peerUID)) }
        guard let tokenSize else { return .failure(.tokenUnavailable) }
        guard tokenSize == MemoryLayout<audit_token_t>.size else { return .failure(.tokenSize(tokenSize)) }
        guard guestStatus == errSecSuccess else { return .failure(.guest(guestStatus)) }
        guard validityStatus == errSecSuccess else { return .failure(.signature(validityStatus)) }
        return .success(())
    }

    struct Outcome {
        let result: Result<Void, MCPPeerError>
        /// For log lines only; never used to decide anything.
        let pid: Int32
        /// errno of a failed LOCAL_PEERTOKEN, so an older macOS can be diagnosed.
        let tokenErrno: Int32
        /// The peer's 32-byte audit token, set when the result is success. The app
        /// resolves the helper's parent (the AI assistant host) from it.
        var token: Data? = nil
    }

    /// Authenticate the process on the other end of `fd` against `requirement`.
    /// A nil requirement means our own identity is unavailable, and fails closed before
    /// the descriptor is touched.
    static func verify(fd: Int32, requirement: String?) -> Outcome {
        guard let requirement else {
            return Outcome(result: .failure(.ownIdentityUnavailable), pid: -1, tokenErrno: 0)
        }
        var pid: Int32 = -1
        var pidLen = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(fd, solLocal, localPeerPID, &pid, &pidLen) != 0 { pid = -1 }

        var uid = uid_t(0), gid = gid_t(0)
        let peerUID: uid_t? = getpeereid(fd, &uid, &gid) == 0 ? uid : nil

        var tokenSize: Int?
        var tokenErrno: Int32 = 0
        var token = audit_token_t()
        var guestStatus = notRun
        var validityStatus = notRun
        var tokenData: Data?
        if peerUID != nil {
            var len = socklen_t(MemoryLayout<audit_token_t>.size)
            if getsockopt(fd, solLocal, localPeerToken, &token, &len) == 0 {
                tokenSize = Int(len)
            } else {
                tokenErrno = errno
            }
        }
        if tokenSize == MemoryLayout<audit_token_t>.size {
            let bytes = withUnsafeBytes(of: &token) { Data($0) }
            tokenData = bytes
            var code: SecCode?
            guestStatus = SecCodeCopyGuestWithAttributes(
                nil, [kSecGuestAttributeAudit: bytes] as CFDictionary, SecCSFlags(), &code)
            if guestStatus == errSecSuccess, let code {
                var req: SecRequirement?
                let rs = SecRequirementCreateWithString(requirement as CFString, SecCSFlags(), &req)
                if rs == errSecSuccess, let req {
                    validityStatus = SecCodeCheckValidity(code, SecCSFlags(), req)
                } else {
                    validityStatus = rs == errSecSuccess ? notRun : rs
                }
            } else if guestStatus == errSecSuccess {
                guestStatus = notRun
            }
        }
        let result = decide(myUID: getuid(), peerUID: peerUID, tokenSize: tokenSize,
                            guestStatus: guestStatus, validityStatus: validityStatus)
        var outcome = Outcome(result: result, pid: pid, tokenErrno: tokenErrno)
        if case .success = result { outcome.token = tokenData }
        return outcome
    }
}

// ── Socket plumbing ──────────────────────────────────────────────────────────

enum MCPSocket {
    /// Close-on-exec, blocking, and no SIGPIPE on write. Every descriptor on either end
    /// gets this: VPNRunner spawns children while connections can be open.
    static func prepare(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// A sockaddr_un for `path`, or nil when it does not fit.
    static func address(_ path: String) -> sockaddr_un? {
        guard MCPPaths.fits(path) else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    struct Errno: Error, Equatable { let code: Int32 }

    /// connect() to a Unix socket. Returns the fd, or the errno.
    static func connect(path: String) -> Result<Int32, Errno> {
        guard var addr = address(path) else { return .failure(Errno(code: ENAMETOOLONG)) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(Errno(code: errno)) }
        prepare(fd)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            let e = errno
            close(fd)
            return .failure(Errno(code: e))
        }
        return .success(fd)
    }

    enum ReadError: Error, Equatable {
        case timeout, tooLong, eof, io(Int32)
    }

    /// Read up to the first newline (excluded), against one absolute deadline. A peer
    /// that trickles a byte at a time cannot extend it. EOF after some bytes counts as
    /// the end of the line when `eofEndsLine` is set.
    static func readLine(fd: Int32, max: Int, timeout: TimeInterval,
                         eofEndsLine: Bool = false) -> Result<Data, ReadError> {
        let deadline = Date().addingTimeInterval(timeout)
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return .failure(.timeout) }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ms = Int32(min(remaining * 1000, Double(Int32.max)).rounded(.up))
            let pr = poll(&pfd, 1, ms)
            if pr < 0 {
                if errno == EINTR { continue }
                return .failure(.io(errno))
            }
            if pr == 0 { return .failure(.timeout) }
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return .failure(.io(errno))
            }
            if n == 0 {
                if eofEndsLine, !out.isEmpty { return .success(out) }
                return .failure(.eof)
            }
            if let nl = buf[0..<n].firstIndex(of: 0x0A) {
                out.append(contentsOf: buf[0..<nl])
                if out.count > max { return .failure(.tooLong) }
                return .success(out)
            }
            out.append(contentsOf: buf[0..<n])
            if out.count > max { return .failure(.tooLong) }
        }
    }

    /// Write everything, retrying short writes and EINTR. False on any other error.
    @discardableResult
    static func writeAll(fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base + off, raw.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                off += n
            }
            return true
        }
    }
}

// ── Requests ─────────────────────────────────────────────────────────────────

/// The seven tools, which are also the seven wire operations.
enum MCPOp: String, CaseIterable {
    case getStatus = "get_status"
    case listEndpoints = "list_endpoints"
    case switchProfile = "switch_profile"
    case connect = "connect"
    case disconnect = "disconnect"
    case refreshPublicIP = "refresh_public_ip"
    case getLogs = "get_logs"
}

/// A validated call: the op with its arguments already typed and range-checked.
enum MCPCall: Equatable {
    case getStatus
    case listEndpoints
    case switchProfile(profile: String)
    case connect(endpoint: String)
    case disconnect
    case refreshPublicIP
    case getLogs(lines: Int)

    var op: MCPOp {
        switch self {
        case .getStatus:       return .getStatus
        case .listEndpoints:   return .listEndpoints
        case .switchProfile:   return .switchProfile
        case .connect:         return .connect
        case .disconnect:      return .disconnect
        case .refreshPublicIP: return .refreshPublicIP
        case .getLogs:         return .getLogs
        }
    }

    /// The arguments as they go on the wire. The app validates them again.
    var wireArgs: [String: Any] {
        switch self {
        case .connect(let e):  return ["endpoint": e]
        case .switchProfile(let p): return ["profile": p]
        case .getLogs(let n):  return ["lines": n]
        default:               return [:]
        }
    }
}

struct MCPArgError: Error, Equatable {
    let field: String
    let message: String
}

enum MCPArgs {
    /// Limits for a selector string: an endpoint key or label, a profile id or name.
    static let endpointMaxCharacters = 200
    static let endpointMaxBytes = 800
    static let linesRange = 1...500
    static let linesDefault = 50

    /// Exact keys, exact types. Unknown keys are rejected, never ignored.
    static func validate(op: MCPOp, args: [String: Any]) -> Result<MCPCall, MCPArgError> {
        let allowed: Set<String>
        switch op {
        case .connect: allowed = ["endpoint"]
        case .switchProfile: allowed = ["profile"]
        case .getLogs: allowed = ["lines"]
        default:       allowed = []
        }
        if let extra = args.keys.sorted().first(where: { !allowed.contains($0) }) {
            return .failure(MCPArgError(field: extra, message: "unknown argument '\(extra)'"))
        }
        switch op {
        case .getStatus:       return .success(.getStatus)
        case .listEndpoints:   return .success(.listEndpoints)
        case .disconnect:      return .success(.disconnect)
        case .refreshPublicIP: return .success(.refreshPublicIP)
        case .connect:
            return selector("endpoint", args).map { .connect(endpoint: $0) }
        case .switchProfile:
            return selector("profile", args).map { .switchProfile(profile: $0) }
        case .getLogs:
            guard let raw = args["lines"] else { return .success(.getLogs(lines: linesDefault)) }
            guard let n = jsonInt(raw) else {
                return .failure(MCPArgError(field: "lines", message: "lines must be an integer"))
            }
            guard linesRange.contains(n) else {
                return .failure(MCPArgError(field: "lines",
                    message: "lines must be between \(linesRange.lowerBound) and \(linesRange.upperBound)"))
            }
            return .success(.getLogs(lines: n))
        }
    }

    /// A required selector string, under the same rules for `endpoint` and `profile`.
    private static func selector(_ field: String, _ args: [String: Any]) -> Result<String, MCPArgError> {
        guard let raw = args[field] else {
            return .failure(MCPArgError(field: field, message: "\(field) is required"))
        }
        guard let s = raw as? String else {
            return .failure(MCPArgError(field: field, message: "\(field) must be a string"))
        }
        if let reason = selectorProblem(s, field: field) {
            return .failure(MCPArgError(field: field, message: reason))
        }
        return .success(s)
    }

    static func selectorProblem(_ s: String, field: String) -> String? {
        if s.isEmpty { return "\(field) must not be empty" }
        if s.count > endpointMaxCharacters {
            return "\(field) must be at most \(endpointMaxCharacters) characters"
        }
        if s.utf8.count > endpointMaxBytes { return "\(field) must be at most \(endpointMaxBytes) bytes" }
        if s.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "\(field) must not contain control characters"
        }
        return nil
    }
}

/// A failure the app reports in place of a result.
struct MCPWireError: Error, Equatable {
    let code: String
    let message: String
}

enum MCPWire {
    /// `{"v":1,"op":"<tool>","args":{…}}` — exactly those keys.
    static func parseRequest(_ line: Data) -> Result<MCPCall, MCPWireError> {
        guard line.count <= kMCPMaxRequestBytes else {
            return .failure(MCPWireError(code: "invalid", message: "request exceeds \(kMCPMaxRequestBytes) bytes"))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return .failure(MCPWireError(code: "invalid", message: "request is not a JSON object"))
        }
        guard Set(obj.keys) == ["v", "op", "args"] else {
            return .failure(MCPWireError(code: "invalid", message: "request must have exactly v, op and args"))
        }
        guard let v = obj["v"].flatMap(jsonInt), v == kMCPWireVersion else {
            return .failure(MCPWireError(code: "unsupported_version",
                                         message: "wire version must be \(kMCPWireVersion)"))
        }
        guard let opName = obj["op"] as? String, let op = MCPOp(rawValue: opName) else {
            return .failure(MCPWireError(code: "invalid", message: "unknown op"))
        }
        guard let args = obj["args"] as? [String: Any] else {
            return .failure(MCPWireError(code: "invalid", message: "args must be an object"))
        }
        switch MCPArgs.validate(op: op, args: args) {
        case .success(let call): return .success(call)
        case .failure(let e):    return .failure(MCPWireError(code: "invalid", message: e.message))
        }
    }

    static func encodeRequest(_ call: MCPCall) -> Data? {
        line(["v": kMCPWireVersion, "op": call.op.rawValue, "args": call.wireArgs])
    }

    static func encodeOK(_ result: [String: Any]) -> Data? {
        line(["v": kMCPWireVersion, "ok": true, "result": result])
    }

    static func encodeError(_ e: MCPWireError) -> Data {
        line(["v": kMCPWireVersion, "ok": false, "error": ["code": e.code, "message": e.message]])
            ?? Data("{\"v\":1,\"ok\":false,\"error\":{\"code\":\"internal\",\"message\":\"encode failed\"}}\n".utf8)
    }

    /// The app's reply, strictly: anything else is a malformed reply, never a result.
    static func parseResponse(_ data: Data) -> Result<[String: Any], MCPWireError> {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let v = obj["v"].flatMap(jsonInt), let ok = obj["ok"] as? Bool else {
            return .failure(MCPWireError(code: "malformed", message: "malformed reply from AnywayConnect"))
        }
        guard v == kMCPWireVersion else {
            return .failure(MCPWireError(code: "unsupported_version",
                                         message: "AnywayConnect replied with wire version \(v)"))
        }
        if ok, Set(obj.keys) == ["v", "ok", "result"], let result = obj["result"] as? [String: Any] {
            return .success(result)
        }
        if !ok, Set(obj.keys) == ["v", "ok", "error"], let err = obj["error"] as? [String: Any],
           let code = err["code"] as? String, let message = err["message"] as? String {
            return .failure(MCPWireError(code: code, message: message))
        }
        return .failure(MCPWireError(code: "malformed", message: "malformed reply from AnywayConnect"))
    }

    /// Compact JSON plus a newline. Compact output never holds a raw newline.
    static func line(_ obj: Any) -> Data? {
        guard JSONSerialization.isValidJSONObject(obj),
              var d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        d.append(0x0A)
        return d
    }
}
