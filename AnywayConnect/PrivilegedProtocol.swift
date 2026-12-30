import Foundation
import Security

// ── Contract between the app and the privileged daemon ───────────────────────
//
// Compiled into BOTH targets, so it must stay Foundation-only.
//
// This replaces the `sudo /usr/local/sbin/anyway-root-helper.sh` path. The
// difference that matters is authentication: a NOPASSWD sudoers rule can be
// invoked by *anything* running as the desktop user, so its safety rested
// entirely on the shell script's argument validation. An XPC listener can
// instead demand that the peer be a specific, correctly-signed binary — so an
// arbitrary process can't reach these operations at all, however carefully it
// crafts its arguments.
//
// Argument validation is still performed daemon-side. Authentication says *who*
// may ask; validation still decides *what* may be asked.

/// launchd label, the plist filename in Contents/Library/LaunchDaemons, the Mach
/// service name and the daemon binary's own name all have to agree. Derived from
/// the app's bundle identifier so nothing is hardcoded here either.
public func privilegedDaemonLabel() -> String {
    let appID = Bundle.main.bundleIdentifier
        ?? currentCodeIdentity()?.identifier
        ?? "unknown.app"
    return appID.hasSuffix(kHelperIdentifierSuffix) ? appID : appID + kHelperIdentifierSuffix
}

/// Bumped when this protocol changes, so an app paired with an older installed
/// daemon can detect the mismatch rather than call it with arguments that mean
/// something else. Same reasoning as the shell helper's `version` subcommand.
///
/// Version 1 is the first release of this protocol, in step with the app's own 1.0.
/// Version 2 (1.0.1-1.0.2) changed `restoreDefaultRoute` to take an interface and
/// added `reconcile`. Version 3 (1.0.3) returns to version 1's method set and
/// arguments. It is numbered above 2 rather than reusing 1 because the app accepts
/// any daemon at or above the version it expects, so a 1 would accept a 1.0.2
/// daemon whose `restoreDefaultRoute` means something else.
///
/// Bump it whenever an argument's meaning changes — and only ever bump it. Lowering it
/// would tell the app to accept a daemon that predates whatever the raise was protecting
/// against, and the check exists precisely so a mismatched pair falls back to sudo rather
/// than calling each other with arguments that mean something else.
///
/// Version 4 (this branch, one step above 1.0.8's 3) adds split tunnelling:
/// `startTunnel` takes the split mode, domains and local-proxy arguments
/// (`exceptionRoutes` becomes `routes`, whose meaning now depends on the mode), and
/// `updateSplit` applies a changed split list to the running tunnel. `updateSplit`
/// needs the route wrapper of kRouteWrapperProtocol and the route owner binary
/// (anyway-dnsroute owns every user-list route), with or without domains, and may
/// answer exit 17's text. It replies off the connection's queue (PrivilegedWork), so
/// a `stopTunnel` sent while an update runs is delivered at once instead of waiting
/// up to 33 s behind it. The `startTunnel` selector changes, so a v3 daemon could not
/// even be called with it and has no `updateSplit`; the version check makes the app
/// see that before it tries, and fall back to sudo as for any stale daemon.
public let kPrivilegedProtocolVersion = 4
/// The split-tunnel protocol of the route wrapper, separate from the XPC version above.
///
/// The wrapper carries a line `ANYWAY_WRAPPER_PROTOCOL=<n>`. The daemon and the shell
/// helper refuse Include mode, domains and live updates unless the installed
/// wrapper's n is at least this, because a wrapper that predates Include mode ignores
/// the mode and installs the server's full tunnel, silently. scripts/verify-bundle.sh
/// checks that the bundled wrapper's n equals this constant. Every released wrapper
/// (1.0.8 and earlier) carries no line at all, which reads as 0. Version 1 adds
/// Include mode, domain routing, split.state and `reason=update` (the live list
/// update), and makes anyway-dnsroute the single owner of user-list routes (the
/// wrapper hands the whole list over in dnsroute.conf and waits for dnsroute.ack,
/// exit 17), so a live update also needs the owner binary installed with it.
/// Only ever bump it.
public let kRouteWrapperProtocol = 1

/// The n of the first `ANYWAY_WRAPPER_PROTOCOL=<n>` line (column 0, 1-6 digits,
/// nothing after them) in a route wrapper's text, or 0 when there is none: every
/// released wrapper, 1.0.8 and earlier. The daemon reads the installed wrapper with
/// it; the shell helper and verify-bundle.sh use the equivalent sed.
public func routeWrapperProtocol(in text: String) -> Int {
    let prefix = "ANYWAY_WRAPPER_PROTOCOL="
    for line in text.split(separator: "\n") {
        guard line.hasPrefix(prefix) else { continue }
        let digits = line.dropFirst(prefix.count)
        guard !digits.isEmpty, digits.count <= 6,
              digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let n = Int(digits) else { continue }
        return n
    }
    return 0
}

/// startTunnel's gate on the installed wrapper: Include mode is refused (nil) below
/// kRouteWrapperProtocol, because such a wrapper ignores the mode and installs the
/// server's full tunnel; Exclude keeps connecting there but without its domains, which
/// that wrapper would ignore. At or above it the domains go through unchanged,
/// Exclude-mode host names included (they reach the forwarder as well as getting the
/// app's connect-time /32s).
public func splitDomainsAllowed(include: Bool, domains: [String], wrapperProtocol: Int) -> [String]? {
    guard wrapperProtocol < kRouteWrapperProtocol, include || !domains.isEmpty else { return domains }
    return include ? nil : []
}
/// Suffix distinguishing the daemon's signing identifier from the app's.
public let kHelperIdentifierSuffix = ".privhelper"

// ── Identity, read from our own signature rather than hardcoded ───────────────
//
// An earlier version had the team ID and bundle identifier as literals. That was
// two problems in one: it put the author's team ID in the source, and — worse —
// it silently broke the build for anyone else, since a requirement naming
// someone else's team can never be satisfied by your own signature.
//
// The app and the daemon are signed by the same team by construction, so each
// can read its own identity and require the peer to match. Nothing to configure,
// and it stays correct whoever builds it.

/// Signing identity of the running code: (identifier, teamID).
/// Returns nil when unsigned or ad-hoc signed — there is no team then, and the
/// XPC path must fail closed and let the caller fall back to sudo.
public func currentCodeIdentity() -> (identifier: String, team: String)? {
    var code: SecCode?
    guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code = code else { return nil }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess,
          let staticCode = staticCode else { return nil }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode,
                                        SecCSFlags(rawValue: kSecCSSigningInformation),
                                        &info) == errSecSuccess,
          let dict = info as? [String: Any],
          let identifier = dict[kSecCodeInfoIdentifier as String] as? String,
          let team = dict[kSecCodeInfoTeamIdentifier as String] as? String
    else { return nil }
    return (identifier, team)
}

/// Requirement the daemon applies to callers: our app, same team.
/// `anchor apple generic` pins the chain to Apple's roots, so a self-signed
/// binary claiming the identifier is rejected.
///
/// Called from the daemon, whose own identifier is the app's plus the helper
/// suffix — so the expected client identifier is derived, not configured.
/// The *app's* identifier, whichever side of the connection we happen to be on.
/// The daemon's identifier is the app's plus the suffix, so strip it if present.
/// Both requirement builders normalise through this, which makes them idempotent:
/// calling either from either side yields the same pair of strings. Without that,
/// a mistaken call site would silently produce `…privhelper.privhelper` — a
/// requirement nothing can satisfy, failing later as a puzzling refused
/// connection rather than an obvious error.
private func baseAppIdentifier(_ identifier: String) -> String {
    identifier.hasSuffix(kHelperIdentifierSuffix)
        ? String(identifier.dropLast(kHelperIdentifierSuffix.count))
        : identifier
}

public func clientCodeRequirement() -> String? {
    guard let me = currentCodeIdentity() else { return nil }
    return "anchor apple generic and identifier \"\(baseAppIdentifier(me.identifier))\""
        + " and certificate leaf[subject.OU] = \"\(me.team)\""
}

/// Requirement the app applies to the daemon, so a hijacked Mach name can't
/// impersonate it. Called from the app, so the daemon's identifier is our own
/// plus the suffix.
public func daemonCodeRequirement() -> String? {
    guard let me = currentCodeIdentity() else { return nil }
    let identifier = baseAppIdentifier(me.identifier) + kHelperIdentifierSuffix
    return "anchor apple generic and identifier \"\(identifier)\""
        + " and certificate leaf[subject.OU] = \"\(me.team)\""
}

// ── Is the running daemon this build's? ──────────────────────────────────────
//
// The protocol number alone can't tell. launchd keeps a daemon process running after
// its binary is replaced, and an unreleased build can answer the same number with
// different code: the daemon of a dev build from 07d8abf (protocol 4, which then
// required wrapper marker 2 for domains) kept running under this branch's protocol 4
// (which installs marker 1), passed the version check, and dropped every listed
// domain with "installed route wrapper predates domain routing". So the app also
// checks that the running process is the code signed into the bundle's daemon binary.

/// True when process `pid` is running exactly the code (cdhash) signed into the file
/// at `path`, false when it runs something else (another build, or a binary replaced
/// since it started), nil when either side can't be read. Not a security check: the
/// XPC code requirement decides who may answer; this only decides whether the answer
/// comes from the build the app ships.
public func processRunsBinary(pid: pid_t, path: String) -> Bool? {
    guard pid > 0 else { return nil }
    var staticCode: SecStaticCode?
    guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode) == errSecSuccess,
          let staticCode else { return nil }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                        &info) == errSecSuccess,
          let cdhash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
          !cdhash.isEmpty else { return nil }
    var code: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code)
            == errSecSuccess, let code else { return nil }
    let hex = cdhash.map { String(format: "%02x", $0) }.joined()
    var requirement: SecRequirement?
    guard SecRequirementCreateWithString("cdhash H\"\(hex)\"" as CFString, [], &requirement) == errSecSuccess,
          let requirement else { return nil }
    return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
}

/// Whether a daemon answering `version` may be used: its protocol is at least
/// `expected` and it is not known to run other code than the bundled binary. nil
/// (can't tell) keeps the version-only answer.
public func daemonIsCurrent(version: Int, expected: Int, runsBundledBuild: Bool?) -> Bool {
    version >= expected && runsBundledBuild != false
}

/// Operations that need root. Deliberately a small, fixed surface — the same
/// three the shell helper exposed, plus status.
///
/// Note what is *absent*: no path arguments. The daemon owns the route-wrapper
/// and vpnc-script paths, exactly as the hardened shell helper does, because a
/// caller-supplied script path is arbitrary root code execution.
@objc public protocol PrivilegedHelperProtocol {

    /// Protocol version the installed daemon speaks.
    func version(reply: @escaping (Int) -> Void)

    /// Bring up the tunnel. The cookie is passed in-band rather than via a
    /// temp file — over XPC it never touches disk at all, which is strictly
    /// better than the mode-0600 file the shell path needed.
    ///
    /// - Parameters:
    ///   - logPath: where to append openconnect's output. NOT trusted: the daemon
    ///     derives the only acceptable path from the connected client's uid and
    ///     requires this to equal it, then opens it refusing symlinks in any
    ///     component and verifies ownership through the descriptor. Created owned by
    ///     the calling user if absent, so the unprivileged app can still write to it.
    ///   - splitMode: `exclude` or `include`, nothing else.
    ///   - routes: the active list's numeric IPv4 CIDRs, at most 512. Excluded from
    ///     the tunnel in Exclude mode, the only tunnelled networks in Include mode.
    ///   - domains: the active list's normalised domains for the DNS forwarder, at
    ///     most 256. Dropped (and logged) in Exclude mode when the installed wrapper
    ///     or forwarder can't route them; Include mode is refused instead.
    ///   - localProxy: whether the wrapper adds the scoped default route on the
    ///     tunnel that the app's local proxy binds through.
    ///
    /// A reply message starting `refused: ` is a validation or gating refusal. The
    /// app treats it as final and does not fall back to sudo, where the same request
    /// would be refused again or, on the interactive path, run with an old wrapper.
    /// Transport-level failures (openconnect missing, launch error, a tunnel already
    /// running, a missing install) carry no prefix, so the app still falls back.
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
                     reply: @escaping (Bool, String) -> Void)

    /// Apply a changed split list to the running tunnel, without reconnecting.
    ///
    /// Runs the installed route wrapper with `reason=update`. The wrapper reads the
    /// session (tunnel device, gateway, what it installed) from its own root-owned
    /// split.state, never from the caller, and adds and removes only the difference.
    /// The arguments mean what they mean for `startTunnel` and are validated with the
    /// same rules; `logPath` is checked and ignored the same way, the wrapper's
    /// output going to the calling user's openconnect.log.
    ///
    /// A reply message starting `refused: ` is a validation or gating refusal (a bad
    /// argument, a wrapper below kRouteWrapperProtocol, a route owner binary that is
    /// missing or not root-owned and executable); nothing touched the session. Otherwise
    /// the reply carries LiveSplitExit's text for the wrapper's exit status (0, 10-17),
    /// and `ok` is true only for status 0. The reply comes after the handler has
    /// returned (PrivilegedWork), so other messages on the connection are not held.
    func updateSplit(splitMode: String,
                     routes: [String],
                     domains: [String],
                     localProxy: Bool,
                     logPath: String,
                     reply: @escaping (Bool, String) -> Void)

    /// Signal the tunnel down gracefully, waiting for openconnect to run its
    /// own disconnect teardown before escalating.
    func stopTunnel(reply: @escaping (Bool, String) -> Void)

    /// Whether a tunnel process is alive, and its pid.
    func tunnelStatus(reply: @escaping (Bool, Int) -> Void)

    /// Put the physical default route back after a failed tunnel left it
    /// pointing at a dead utun.
    func restoreDefaultRoute(gateway: String, interface: String,
                             reply: @escaping (Bool, String) -> Void)
}

// ── Exit status of a live list update ────────────────────────────────────────

/// What `route-wrapper.sh reason=update` exit codes mean, in the words both the
/// daemon's reply and the app show. Shared so the XPC path and the sudo path, which
/// hands back the wrapper's exit status as its own, describe an outcome identically.
public enum LiveSplitExit {
    public static func text(status: Int32) -> String {
        switch status {
        case 0:  return "applied"
        case 10: return "no live session"
        case 11: return "mode change needs a reconnect"
        case 12: return "another update is running"
        case 13: return "unsafe state directory"
        case 14: return "interrupted"
        case 15: return "domain routing isn't running"
        case 16: return "no physical network path was found"
        case 17: return "the route owner didn't confirm the change"
        default: return "failed (status \(status))"
        }
    }
}

// ── Work that must not hold the XPC connection ──────────────────────────────

/// Where the daemon runs a handler's slow part, so the connection can deliver the
/// next message.
///
/// NSXPCConnection delivers one message at a time per connection: the next one is
/// not dispatched until the current handler returns, whether or not it has replied.
/// The app holds one shared connection, so an `updateSplit` that waited for the
/// route wrapper inside its handler (up to 30 s plus 3 s after a TERM) also held
/// back a `stopTunnel` sent during it, and Disconnect sat behind a list edit. A
/// handler that validates, hands the rest to this queue and returns lets the
/// connection go on; the reply block is safe to call from any thread, later.
///
/// Concurrent, because the work items are independent (the wrapper serialises
/// updates itself with update.lock) and one stuck item must not delay another.
public enum PrivilegedWork {
    public static let queue = DispatchQueue(label: "anyway.privileged.work",
                                            qos: .userInitiated, attributes: .concurrent)

    /// Run `work` on `queue` and return at once. Whatever `work` touches must be
    /// safe off the connection's queue: nothing in it may read or write state the
    /// other handlers own.
    public static func offConnection(_ work: @escaping () -> Void) {
        queue.async(execute: work)
    }
}

// ── Opening a file in a directory someone else can write ─────────────────────

public enum PrivilegedFile {

    /// Refuses symlinks in *any* path component, not just the final one the way
    /// O_NOFOLLOW does. macOS 11+, absent from Darwin's Swift overlay.
    public static let oNoFollowAny: Int32 = 0x2000_0000

    public enum OpenResult {
        case opened(fd: Int32)
        case refused(String)
    }

    /// Open `path` for appending, safely enough for root to do it inside a directory
    /// the desktop user can write.
    ///
    /// The path cannot be trusted no matter how well the *caller* is authenticated,
    /// because any process running as that user can swap what sits there between a
    /// check and an open. So there is no check-then-open: the open is the check, and
    /// everything after it is verified through the descriptor rather than by looking
    /// up the path a second time.
    ///
    ///  - O_NOFOLLOW_ANY: a symlink anywhere in the path fails the open instead of
    ///    redirecting the write.
    ///  - O_CREAT|O_EXCL first: separates "we created it" from "it already existed"
    ///    without a racy existence probe, and refuses to create through a link.
    ///  - fstat on the fd: must be a plain file with exactly one link. The link count
    ///    is what defeats a hard link to someone else's file, which symlink
    ///    protection does nothing about.
    ///  - fchown on the fd, never chown on the path.
    ///  - O_NONBLOCK, or a planted FIFO would hang this call forever: opening a pipe
    ///    for writing blocks until someone opens the read end, so without it a local
    ///    attacker could wedge the root daemon — and every connect waiting on its
    ///    reply — with a single mkfifo. Cleared once the file is known to be regular,
    ///    for which the flag is a no-op anyway.
    public static func openAppendOnly(path: String, owner uid: uid_t) -> OpenResult {
        let base = O_WRONLY | O_APPEND | O_NONBLOCK | oNoFollowAny
        var created = false
        var fd = open(path, base | O_CREAT | O_EXCL, 0o644)
        if fd >= 0 {
            created = true
        } else if errno == EEXIST {
            fd = open(path, base)
        }
        guard fd >= 0 else {
            return .refused("open failed: \(String(cString: strerror(errno)))")
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            close(fd); return .refused("fstat failed")
        }
        guard (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            close(fd); return .refused("not a regular file")
        }
        guard st.st_nlink == 1 else {
            close(fd); return .refused("\(st.st_nlink) hard links")
        }
        if created {
            fchown(fd, uid, gid_t(bitPattern: -1))
        } else if st.st_uid != uid {
            close(fd); return .refused("owned by uid \(st.st_uid), not \(uid)")
        }
        // Safe now that the target is known to be a regular file.
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        return .opened(fd: fd)
    }
    public enum RotateResult: Equatable {
        case rotated
        /// Nothing was at `path`: a fresh file was created, nothing renamed.
        case created
        case failed(String)
    }
    /// Linux-style rotation of the daemon's own log, by rename, never by copy: delete
    /// `path.keep`, rename each `path.N` to `path.N+1`, rename `path` to `path.1`, then
    /// create a fresh `path` with the old file's owner, group and mode and point each
    /// descriptor in `redirect` (the daemon's stderr) at it. A missing `path.N` is
    /// skipped. `path` itself must be a plain file with one link: a symlink, a FIFO or
    /// a hard link there refuses the whole rotation before anything is renamed, and the
    /// new file is created with O_EXCL and O_NOFOLLOW, so it is never opened through a
    /// link. O_NOFOLLOW rather than openAppendOnly's O_NOFOLLOW_ANY: /var is itself a
    /// symlink to /private/var, and the directory, /var/log, is root's, not the user's.
    /// Renaming or unlinking `path.N` acts on the name, not on what a link there points to.
    ///
    /// Never throws and never blocks: a failure is returned for the caller to log, and
    /// the descriptors keep writing wherever they wrote before.
    public static func rotateLog(path: String, keep: Int, redirect: [Int32]) -> RotateResult {
        var st = stat()
        var mode: mode_t = 0o644
        var owner: (uid_t, gid_t) = (0, 0)
        var exists = false
        if lstat(path, &st) == 0 {
            guard (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return .failed("\(path) is not a regular file") }
            guard st.st_nlink == 1 else { return .failed("\(path) has \(st.st_nlink) hard links") }
            mode = st.st_mode & 0o7777
            owner = (st.st_uid, st.st_gid)
            exists = true
        } else if errno != ENOENT {
            return .failed("lstat \(path): \(String(cString: strerror(errno)))")
        }
        if exists, keep > 0 {
            if unlink("\(path).\(keep)") != 0, errno != ENOENT {
                return .failed("unlink \(path).\(keep): \(String(cString: strerror(errno)))")
            }
            for n in stride(from: keep - 1, through: 1, by: -1) {
                if rename("\(path).\(n)", "\(path).\(n + 1)") != 0, errno != ENOENT {
                    return .failed("rename \(path).\(n): \(String(cString: strerror(errno)))")
                }
            }
            if rename(path, "\(path).1") != 0 {
                return .failed("rename \(path): \(String(cString: strerror(errno)))")
            }
        }
        let fd = open(path, O_WRONLY | O_APPEND | O_NONBLOCK | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode)
        guard fd >= 0 else { return .failed("create \(path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        // The umask must not narrow the mode, and the owner is the old file's.
        _ = fchown(fd, owner.0, owner.1)
        _ = fchmod(fd, mode)
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        for target in redirect where dup2(fd, target) < 0 {
            return .failed("dup2 onto \(target): \(String(cString: strerror(errno)))")
        }
        return exists ? .rotated : .created
    }
}

// ── Validation shared by both sides ──────────────────────────────────────────
// Kept here so the daemon and the app cannot drift apart on what is acceptable.
// The daemon applies these regardless of what the app claims to have checked.

public enum PrivilegedValidation {

    public static let allowedProtocols: Set<String> = [
        "anyconnect", "nc", "gp", "pulse", "f5", "fortinet", "array",
    ]

    public static func isValidProtocol(_ s: String) -> Bool { allowedProtocols.contains(s) }

    /// Host names and addresses only. Rejects anything that could be read as an
    /// option, and anything carrying path or shell metacharacters.
    public static func isValidHost(_ s: String) -> Bool {
        guard !s.isEmpty, !s.hasPrefix("-") else { return false }
        return s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._:".contains($0)) }
    }

    public static func isValidFingerprint(_ s: String) -> Bool {
        if s == "-" { return true }
        guard !s.hasPrefix("-") else { return false }
        if s.hasPrefix("pin-sha256:") {
            let body = String(s.dropFirst("pin-sha256:".count))
            return !body.isEmpty && body.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || "+/=".contains($0))
            }
        }
        return !s.isEmpty && s.allSatisfy {
            $0.isASCII && ($0.isHexDigit || $0 == ":")
        }
    }

    /// "hostname:address", as emitted by `openconnect --authenticate`.
    public static func isValidResolve(_ s: String) -> Bool {
        if s == "-" { return true }
        guard s.contains(":"), !s.hasPrefix("-") else { return false }
        return s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._:".contains($0)) }
    }

    /// Numeric IPv4 CIDR only. Host names are resolved app-side before they get
    /// here, so the privileged surface never has to touch DNS.
    public static func isValidCIDR(_ s: String) -> Bool {
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let len = Int(parts[1]), (0...32).contains(len) else { return false }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { o in
            guard !o.isEmpty, o.count <= 3, let v = Int(o), (0...255).contains(v) else { return false }
            return true
        }
    }

    public static func isValidIPv4(_ s: String) -> Bool {
        isValidCIDR(s + "/32")
    }

    public static func isValidInterface(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) }
    }
}
