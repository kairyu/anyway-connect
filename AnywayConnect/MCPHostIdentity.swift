import Darwin
import Foundation
import Security

// ── Who started the anyway-mcp helper ────────────────────────────────────────
//
// Compiled into the app, the MCP end-to-end test host and the unit harness, so it
// stays Foundation/Security/Darwin-only.
//
// The helper is a deputy: any process running as the user can start it, so knowing
// that the peer on the socket is our signed helper says nothing about who drives it.
// The process that started it, its live parent, is the AI assistant host (Kiro,
// Claude Desktop, a script). This file identifies that parent from the kernel and
// Security.framework, never from anything the helper says, on every connection.
//
// Taken from kairyu/annotate (ADR 0017, PeerAuthority, DarwinPeerProcessInspector,
// HostIdentity, SecurityCodeSignatureAuthority):
//  - the parent is the authority, and a parent pid <= 1 (reparented to launchd)
//    means the host is gone;
//  - pid reuse: the helper is named by its audit token, which resolves to "no such
//    code" for a recycled pid. The parent has no public generation number, so it must
//    not have started after its child, and its start time must be unchanged after its
//    identity has been resolved;
//  - a signed host is remembered as its own designated requirement (a hand-built
//    requirement is not satisfied by Apple-signed code), keyed separately so that an
//    update keeps the answer;
//  - flags are [] throughout, never kSecCSEnforceRevocationChecks, which can reach the
//    network.
// Different here: an unsigned host (ad-hoc, linker-signed, self-signed or enterprise
// certificate, or none) is identified by its executable path, as the user decided;
// see "Unsigned hosts" in docs/FEATURES.md for what that does and does not protect.

/// An identified host. `kind`, `key` and `path` decide; `name` and `isInterpreter`
/// are only shown.
struct MCPHost: Equatable {
    enum Kind: Equatable {
        case signed(team: String?, identifier: String, requirement: String)
        case unsigned
    }
    let kind: Kind
    /// `v1:team:<TEAM>:<identifier>`, `v1:id:<identifier>` or `v1:path:<path>`.
    let key: String
    /// The kernel's path to the parent's executable (symlinks resolved).
    let path: String
    /// A hint: the outermost enclosing app's name, sanitized. Never trusted.
    let name: String
    let isInterpreter: Bool

    var requirement: String? {
        if case .signed(_, _, let r) = kind { return r }
        return nil
    }

    var isSigned: Bool {
        if case .signed = kind { return true }
        return false
    }

    /// The authoritative line of the prompt and the list.
    var identityLabel: String {
        switch kind {
        case .signed(let team?, let identifier, _): return "Signed by team \(team) as \(identifier)"
        case .signed(nil, let identifier, _):       return "Signed as \(identifier) (no team ID)"
        case .unsigned:                             return "unsigned, identified by path"
        }
    }

    static func key(team: String?, identifier: String) -> String {
        if let team { return "v1:team:\(team):\(identifier)" }
        return "v1:id:\(identifier)"
    }

    static func key(path: String) -> String { "v1:path:\(path)" }
}

enum MCPHostError: Error, Equatable {
    /// The parent has exited, was reparented to launchd, or its pid was recycled.
    case parentGone
    /// Its signature could not be read or checked; the status says why (0: bad path).
    case unverifiable(OSStatus)
}

/// What the syscalls said, as plain values, so the decision is a pure function.
/// Gathering stops at the first failing step; later fields keep their sentinels and
/// are never looked at, because `classify` returns at the first failure.
struct MCPParentFacts {
    /// Step 1: the helper's start time, or nil when its pid could not be read.
    var helperStart: timeval?
    /// Step 2: re-resolving the helper's audit token after step 1.
    var helperReresolve: OSStatus = MCPHostClassifier.notRun
    /// Step 3.
    var ppid: pid_t = 0
    /// Step 4.
    var parentStart: timeval?
    /// Step 5: SecCodeCopyGuestWithAttributes(pid).
    var guestStatus: OSStatus = MCPHostClassifier.notRun
    /// Step 6: SecCodeCopySigningInformation, and what it returned.
    var infoStatus: OSStatus = MCPHostClassifier.notRun
    var identifier: String?
    var team: String?
    var requirement: String?
    /// Step 7: proc_pidpath.
    var path: String?
    /// Step 8: `anchor apple generic`, then the designated requirement against itself.
    var anchorStatus: OSStatus = MCPHostClassifier.notRun
    var requirementSelfCheck: OSStatus = MCPHostClassifier.notRun
    /// Step 9: the parent's start time read again.
    var parentStartAgain: timeval?
}

enum MCPHostClassifier {
    /// Stand-in for a step that did not run, so `classify` never sees success for it.
    static let notRun: OSStatus = errSecInternalComponent
    static let noSuchCode: OSStatus = -67065          // errSecCSNoSuchCode
    static let reqFailed: OSStatus = -67050           // errSecCSReqFailed
    static let unsigned: OSStatus = -67062            // errSecCSUnsigned
    static let staticCodeChanged: OSStatus = -67034   // errSecCSStaticCodeChanged
    /// ESRCH as an OSStatus (100000 + errno), measured for a pid that has gone.
    static let esrch: OSStatus = 100_000 + ESRCH

    static func same(_ a: timeval, _ b: timeval) -> Bool {
        a.tv_sec == b.tv_sec && a.tv_usec == b.tv_usec
    }

    static func notAfter(_ a: timeval, _ b: timeval) -> Bool {
        a.tv_sec < b.tv_sec || (a.tv_sec == b.tv_sec && a.tv_usec <= b.tv_usec)
    }

    static func isValidIdentifier(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 255
            && !s.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
    }

    static func isValidPath(_ s: String) -> Bool {
        s.hasPrefix("/") && s.utf8.count <= 1024 && !s.utf8.contains(0)
    }

    static func isValidRequirement(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 4096
    }

    /// The decision, in step order; the first failure wins.
    static func classify(_ f: MCPParentFacts) -> Result<(kind: MCPHost.Kind, key: String, path: String), MCPHostError> {
        guard let helperStart = f.helperStart else { return .failure(.parentGone) }
        guard f.helperReresolve == errSecSuccess else { return .failure(.parentGone) }
        guard f.ppid > 1 else { return .failure(.parentGone) }
        guard let p1 = f.parentStart else { return .failure(.parentGone) }
        // A parent that started after its child is a recycled pid.
        guard notAfter(p1, helperStart) else { return .failure(.parentGone) }
        if f.guestStatus == noSuchCode || f.guestStatus == esrch { return .failure(.parentGone) }
        guard f.guestStatus == errSecSuccess else { return .failure(.unverifiable(f.guestStatus)) }
        guard f.infoStatus == errSecSuccess else { return .failure(.unverifiable(f.infoStatus)) }
        guard let path = f.path, isValidPath(path) else { return .failure(.unverifiable(0)) }
        let kind: MCPHost.Kind
        let key: String
        switch f.anchorStatus {
        case errSecSuccess:
            guard let identifier = f.identifier, isValidIdentifier(identifier),
                  let requirement = f.requirement, isValidRequirement(requirement) else {
                return .failure(.unverifiable(f.requirementSelfCheck == errSecSuccess ? 0 : f.requirementSelfCheck))
            }
            guard f.requirementSelfCheck == errSecSuccess else {
                return .failure(.unverifiable(f.requirementSelfCheck))
            }
            // A team that could not be spliced into a key is treated as absent
            // everywhere, so the store never holds a value its own loader rejects.
            let team = f.team.flatMap { MCPIdentity.isSafeTeam($0) ? $0 : nil }
            kind = .signed(team: team, identifier: identifier, requirement: requirement)
            key = MCPHost.key(team: team, identifier: identifier)
        case reqFailed, unsigned:
            kind = .unsigned
            key = MCPHost.key(path: path)
        default:
            return .failure(.unverifiable(f.anchorStatus))
        }
        guard let p2 = f.parentStartAgain else { return .failure(.parentGone) }
        // The pid was recycled underneath steps 5-8.
        guard same(p1, p2) else { return .failure(.parentGone) }
        return .success((kind, key, path))
    }
}

enum MCPHostResolver {
    /// `sysctl(KERN_PROC_PID)`: the only public route to both the parent pid and the
    /// start time. A pid that has gone makes sysctl return 0 with a zero-length,
    /// zeroed answer, which would otherwise read as "pid 0, started at the epoch"
    /// (annotate's DarwinPeerProcessInspector notes the same), hence the size and
    /// pid checks.
    static func procInfo(_ pid: pid_t) -> kinfo_proc? {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0,
              size >= MemoryLayout<kinfo_proc>.size,
              info.kp_proc.p_pid == pid else { return nil }
        return info
    }

    /// The pid inside an audit token: word 5 (annotate's AuditToken.pid).
    static func pid(fromToken token: Data) -> pid_t? {
        guard token.count == MemoryLayout<audit_token_t>.size else { return nil }
        return token.withUnsafeBytes { raw -> pid_t in
            pid_t(bitPattern: raw.load(fromByteOffset: 5 * 4, as: UInt32.self))
        }
    }

    /// The host that started the helper behind `helperToken`. `logPID` is printed only.
    static func resolve(helperToken: Data?, logPID: Int32) -> Result<MCPHost, MCPHostError> {
        guard let token = helperToken, let hpid = pid(fromToken: token) else { return .failure(.parentGone) }
        // 1. The helper's start and parent.
        guard let h = procInfo(hpid) else { return .failure(.parentGone) }
        // 2. The token still resolves, so step 1 described this helper and not a
        //    successor that got its pid after it exited.
        var code: SecCode?
        let again = SecCodeCopyGuestWithAttributes(
            nil, [kSecGuestAttributeAudit: token] as CFDictionary, [], &code)
        guard again == errSecSuccess else { return .failure(.parentGone) }
        // 3-10.
        return describe(pid: h.kp_eproc.e_ppid, startedNoLaterThan: h.kp_proc.p_starttime)
    }

    /// Steps 4-10 for any pid that must have started no later than `start`.
    static func describe(pid ppid: pid_t, startedNoLaterThan start: timeval) -> Result<MCPHost, MCPHostError> {
        var f = MCPParentFacts()
        f.helperStart = start
        f.helperReresolve = errSecSuccess
        f.ppid = ppid
        gather(&f)
        switch MCPHostClassifier.classify(f) {
        case .failure(let e):
            return .failure(e)
        case .success(let r):
            let exe = (r.path as NSString).lastPathComponent
            return .success(MCPHost(kind: r.kind, key: r.key, path: r.path,
                                    name: MCPHostName.displayName(forExecutable: r.path),
                                    isInterpreter: MCPHostName.isInterpreter(exe)))
        }
    }

    /// Fill in steps 4-9, stopping at the first failure.
    private static func gather(_ f: inout MCPParentFacts) {
        guard f.ppid > 1, let p1 = procInfo(f.ppid) else { return }
        f.parentStart = p1.kp_proc.p_starttime
        guard let helperStart = f.helperStart,
              MCPHostClassifier.notAfter(p1.kp_proc.p_starttime, helperStart) else { return }

        var code: SecCode?
        f.guestStatus = SecCodeCopyGuestWithAttributes(
            nil, [kSecGuestAttributePid: NSNumber(value: f.ppid)] as CFDictionary, [], &code)
        guard f.guestStatus == errSecSuccess, let code else {
            if f.guestStatus == errSecSuccess { f.guestStatus = MCPHostClassifier.notRun }
            return
        }

        var information: CFDictionary?
        // C makes SecCode a subtype of SecStaticCode and the Swift overlay does not,
        // so a live SecCode is handed over with unsafeBitCast (as annotate does).
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation
                                         | kSecCSDynamicInformation)
        f.infoStatus = SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self),
                                                     flags, &information)
        guard f.infoStatus == errSecSuccess, let info = information as? [String: Any] else {
            if f.infoStatus == errSecSuccess { f.infoStatus = MCPHostClassifier.notRun }
            return
        }
        f.identifier = info[kSecCodeInfoIdentifier as String] as? String
        f.team = info[kSecCodeInfoTeamIdentifier as String] as? String
        if let dr = info[kSecCodeInfoDesignatedRequirement as String],
           CFGetTypeID(dr as CFTypeRef) == SecRequirementGetTypeID() {
            var text: CFString?
            // The CFTypeID was checked just above.
            if SecRequirementCopyString(dr as! SecRequirement, [], &text) == errSecSuccess {
                f.requirement = text as String?
            }
        }

        f.path = executablePath(f.ppid)
        guard let path = f.path, MCPHostClassifier.isValidPath(path) else { return }

        f.anchorStatus = check(code, "anchor apple generic")
        if f.anchorStatus == errSecSuccess {
            if let r = f.requirement, MCPHostClassifier.isValidRequirement(r) {
                f.requirementSelfCheck = check(code, r)
            }
            guard f.requirementSelfCheck == errSecSuccess,
                  let id = f.identifier, MCPHostClassifier.isValidIdentifier(id) else { return }
        } else if f.anchorStatus != MCPHostClassifier.reqFailed && f.anchorStatus != MCPHostClassifier.unsigned {
            return
        }

        f.parentStartAgain = procInfo(f.ppid)?.kp_proc.p_starttime
    }

    private static func check(_ code: SecCode, _ requirement: String) -> OSStatus {
        var req: SecRequirement?
        let rs = SecRequirementCreateWithString(requirement as CFString, [], &req)
        guard rs == errSecSuccess, let req else { return rs == errSecSuccess ? MCPHostClassifier.notRun : rs }
        return SecCodeCheckValidity(code, [], req)
    }

    /// proc_pidpath, decoded from exactly the bytes written.
    static func executablePath(_ pid: pid_t) -> String? {
        var buf = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(decoding: buf[0..<Int(n)], as: UTF8.self)
    }
}

// ── Display ──────────────────────────────────────────────────────────────────

enum MCPText {
    /// Stored and host-chosen strings are untrusted text: flatten line breaks, C0/C1
    /// controls and bidi overrides to spaces, collapse runs, trim, and clip (annotate's
    /// ApprovedHostsPanel.oneLine).
    static func oneLine(_ s: String, max: Int) -> String {
        var out = String.UnicodeScalarView()
        var lastSpace = true
        for u in s.unicodeScalars {
            let v = u.value
            let blank = v < 0x20 || (0x7F...0x9F).contains(v) || v == 0x2028 || v == 0x2029
                || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v)
                || u.properties.isWhitespace
            if blank {
                if !lastSpace { out.append(" ") }
                lastSpace = true
            } else {
                out.append(u)
                lastSpace = false
            }
        }
        var t = String(out)
        while t.hasSuffix(" ") { t.removeLast() }
        if t.count > max { t = String(t.prefix(max)) + "…" }
        return t
    }
}

enum MCPHostName {
    static let maxCharacters = 60
    static let maxPlistBytes = 1 << 20

    /// annotate's HostDescription.isInterpreter set, matched case-insensitively, plus
    /// any name starting with python, ruby or node (Homebrew's `Python`, `node22`).
    static let interpreters: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "fish", "npx", "npm", "pnpm", "yarn", "bun", "deno",
        "perl", "php", "osascript", "env", "uv", "uvx", "pipx",
    ]

    static func isInterpreter(_ executableName: String) -> Bool {
        let n = executableName.lowercased()
        return interpreters.contains(n) || n.hasPrefix("python") || n.hasPrefix("ruby") || n.hasPrefix("node")
    }

    /// The outermost enclosing `.app`'s display name, else the executable's name.
    /// A hint only: a nested helper's outer Info.plist is not sealed by the helper's
    /// own signature, and an unsigned host chooses it freely.
    static func displayName(forExecutable path: String) -> String {
        let fallback = MCPText.oneLine((path as NSString).lastPathComponent, max: maxCharacters)
        let parts = (path as NSString).pathComponents
        guard let i = parts.firstIndex(where: { $0.hasSuffix(".app") && $0.count > 4 }) else { return fallback }
        let bundle = NSString.path(withComponents: Array(parts[0...i]))
        let bundleName = String(parts[i].dropLast(4))
        var name = bundleName
        if let plist = readSmallRegularFile(bundle + "/Contents/Info.plist"),
           let dict = (try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil))
               as? [String: Any] {
            if let s = dict["CFBundleDisplayName"] as? String, !s.isEmpty { name = s }
            else if let s = dict["CFBundleName"] as? String, !s.isEmpty { name = s }
        }
        let clean = MCPText.oneLine(name, max: maxCharacters)
        if !clean.isEmpty { return clean }
        let b = MCPText.oneLine(bundleName, max: maxCharacters)
        return b.isEmpty ? fallback : b
    }

    /// The path is chosen by the host, so the read must not block or run long: no
    /// symlinks, non-blocking (a FIFO cannot hang it), a regular file of at most 1 MiB
    /// checked on the descriptor itself, and bounded reads.
    static func readSmallRegularFile(_ path: String) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0, st.st_size <= off_t(maxPlistBytes) else { return nil }
        let want = Int(st.st_size)
        var data = Data(count: want)
        var got = 0
        while got < want {
            let n = data.withUnsafeMutableBytes { raw in
                read(fd, raw.baseAddress! + got, want - got)
            }
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            got += n
        }
        return data.prefix(got)
    }
}
