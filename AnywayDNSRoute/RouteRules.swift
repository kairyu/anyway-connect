import Foundation
// ── RouteRules: the route commands, ported from route-wrapper.sh ─────────────
//
// Every /sbin/route command the route owner runs is built here, and nowhere else.
// The rules are the wrapper's (add_route, add_onlink_route, del_route and the
// proxy's scoped default), ported with the comments that explain them, plus the
// forwarder's reply-path pair add that RouteBook used. RouteOwner decides what to
// add and delete; this file only decides how.
//
// One spelling per destination: a /32 is `-host a.b.c.d`, anything else `-net
// a.b.c.d/len`. The kernel keeps one entry either way, but the old forwarder's
// `-host X` add hit "File exists" against the wrapper's `-net X/32`. With one
// spelling per key an add and its delete always match, and handing a destination
// from one owner to another never needs a command.
//
// Every loop checks stopRequested between commands, so a disconnect arriving in the
// middle of a long reconcile waits for at most one route spawn.

protocol RouteExecutor {
    func run(_ args: [String]) -> (status: Int32, stderr: String)
}

/// /sbin/route: posix_spawn, an argument vector, no shell, an explicit environment.
///
/// posix_spawn and a blocking waitpid, not Foundation's Process. Process's
/// waitUntilExit spins a run loop until the termination notice arrives, which cost
/// about 70 ms per command after `route` had already exited (5 ms with waitpid, as an
/// unprivileged user), and in the root owner about 3 s per route of four commands:
/// 11 connect-time routes took 28 s where the wrapper's shell took 9 ms per `route`, and disconnect,
/// which shares openconnect's 10 s budget, deletes with the same executor.
struct ProcessRouteExecutor: RouteExecutor {
    var path = "/sbin/route"

    func run(_ args: [String]) -> (status: Int32, stderr: String) {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return (-1, "cannot run \(path): pipe: \(String(cString: strerror(errno)))") }
        let (rd, wr) = (fds[0], fds[1])
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        // route prints the failure reason ("…: File exists") on stdout and warn()s
        // the errno on stderr, so both go into the one pipe and are matched together.
        posix_spawn_file_actions_adddup2(&actions, wr, 1)
        posix_spawn_file_actions_adddup2(&actions, wr, 2)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Only 0-2 reach the child (the listeners and the ledger stay ours), with the
        // default dispositions and an empty mask: the owner ignores HUP, TERM and INT
        // and route must not inherit that.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF
                                              | POSIX_SPAWN_SETSIGMASK))
        var all = sigset_t()
        sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin:/usr/sbin:/sbin"), nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &actions, &attr, argv, envp)
        close(wr)
        guard rc == 0 else {
            close(rd)
            return (-1, "cannot run \(path): \(String(cString: strerror(rc)))")
        }
        // Read to EOF before waiting, so a full pipe can't deadlock the child.
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(rd, &buf, buf.count)
            if n > 0 { data.append(contentsOf: buf[0..<n]); continue }
            if n < 0 && errno == EINTR { continue }
            break
        }
        close(rd)
        var st: Int32 = 0
        while waitpid(pid, &st, 0) < 0 {
            guard errno == EINTR else { return (-1, "cannot wait for \(path): \(String(cString: strerror(errno)))") }
        }
        // WIFEXITED / WEXITSTATUS; a signal reads as -1, which no caller takes for success.
        let status: Int32 = (st & 0x7f) == 0 ? (st >> 8) & 0xff : -1
        return (status, String(decoding: data, as: UTF8.self))
    }
}

enum InstallResult: Equatable {
    case added
    /// Already in the table and not ours ("File exists"), or already routed by this
    /// session.
    case present
    case skipped(String)
    case failed(String)
}

/// The forms of a gateway pair that were really added: the plain route and its
/// `-ifscope` twin.
struct PairForms: OptionSet, Hashable {
    let rawValue: Int
    static let plain = PairForms(rawValue: 1)
    static let scoped = PairForms(rawValue: 2)
    static let both: PairForms = [.plain, .scoped]
}

/// What a single add into the tunnel came to.
enum AddOutcome: Equatable {
    case added
    /// "File exists": a route for this destination is already in the table.
    case exists
    case failed(String)
}

// ── Destinations ─────────────────────────────────────────────────────────────

enum RouteDest {
    /// The one spelling of a destination: `/32` → `-host ip`, anything else `-net cidr`.
    static func args(_ dest: String) -> [String] {
        if dest.hasSuffix("/32") { return ["-host", String(dest.dropLast(3))] }
        return ["-net", dest]
    }

    /// `a.b.c.d` or `a.b.c.d/len` (0–32) as `a.b.c.d/len` with the host bits cleared, or
    /// nil for anything else: no IPv6, no shortened quads, no leading `+`, no spaces.
    static func masked(_ s: String) -> String? {
        guard let (net, len) = network(s) else { return nil }
        return "\(SplitTunnelRules.dotted(net))/\(len)"
    }

    /// True when every address of `inner` (an address or a CIDR) lies inside `outer`.
    static func contains(_ outer: String, _ inner: String) -> Bool {
        guard let (o, ol) = network(outer), let (i, il) = network(inner), il >= ol else { return false }
        return i & mask(ol) == o
    }

    /// The masked network and prefix length of a strict dotted quad with an optional
    /// `/0-32`.
    private static func network(_ s: String) -> (UInt32, Int)? {
        let parts = s.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let addr = SplitTunnelRules.ipv4Value(String(parts[0])) else { return nil }
        var len = 32
        if parts.count == 2 {
            let p = parts[1]
            guard (1...2).contains(p.count), p.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(p), (0...32).contains(n) else { return nil }
            len = n
        }
        return (addr & mask(len), len)
    }

    private static func mask(_ len: Int) -> UInt32 {
        len == 0 ? 0 : UInt32.max << UInt32(32 - len)
    }
}

// ── The rules ────────────────────────────────────────────────────────────────

struct RouteRules {
    let run: RouteExecutor
    var stopRequested: () -> Bool = { false }

    /// The wrapper's drain bound.
    static let drainLimit = 8

    // A destination reached through a router. Correct for anything OUTSIDE the local
    // subnet — and wrong for anything inside it, which is what addOnlink is for.
    //
    // Returns the forms that were really added; `ok` is the plain add's status, which
    // is what the wrapper logged as "kept" or "FAILED to keep".
    func addRoute(_ dest: String, gw: String, iface: String) -> (forms: PairForms, ok: Bool) {
        let d = RouteDest.args(dest)
        // Both forms, for the same reason as addOnlink: a surviving
        // interface-scoped duplicate would keep winning over whatever we install.
        guard drain(["-n", "delete"] + d), drain(["-n", "delete"] + d + ["-ifscope", iface]) else {
            return ([], false)
        }
        var forms: PairForms = []
        guard !stopRequested() else { return (forms, false) }
        if run.run(["-n", "add"] + d + [gw, "-ifscope", iface]).status == 0 { forms.insert(.scoped) }
        guard !stopRequested() else { return (forms, false) }
        let ok = run.run(["-n", "add"] + d + [gw]).status == 0
        if ok { forms.insert(.plain) }
        return (forms, ok)
    }

    // A destination on the same link, delivered by ARP rather than handed to a router.
    //
    // This distinction is the whole ballgame for the local subnet. Adding it as a
    // gateway route ("route add -net 10.0.1.0/24 10.0.1.1") replaces the on-link
    // entry macOS maintains, and every peer on the subnet then has its packets sent
    // to the router instead of being ARP'd directly. The router has no reason to
    // hairpin them back, so the LAN goes dark — while the gateway itself still
    // answers, because it is the next hop. The symptom is a reachable router, silent
    // peers, and no ARP entries for them at all.
    func addOnlink(_ dest: String, iface: String) -> Bool {
        let d = RouteDest.args(dest)
        // Clear EVERY existing form of this route, unscoped and interface-scoped.
        //
        // `route delete -net X` removes only the unscoped entry. An interface-scoped
        // duplicate — which the gateway-form path (addRoute) also installs — survives it
        // and still wins for traffic on that interface. That is exactly how a stale
        // "10.0.1/24 via 10.0.1.1 UGScI" kept beating the correct on-link route: the
        // on-link route was added successfully and simply never took effect.
        //
        // Bounded rather than an unbounded loop so a route that cannot be deleted
        // can't spin here forever.
        guard drain(["-n", "delete"] + d), drain(["-n", "delete"] + d + ["-ifscope", iface]) else {
            return false
        }
        // Unscoped only. An `-ifscope` copy used to be added here too, and it broke the
        // network on the next visit: nothing removes it (disconnect leaves on-link routes
        // alone), it outlives leaving the network, and it
        // stays bound to the address en0 had when it was added. Private Wi-Fi Address
        // rotation hands out a new address on almost every return, so traffic through the
        // stale copy fails with errno 49 — including to the router — and the whole network
        // is dead until it is deleted. Confirmed on 2026-10-29 by deleting just that route
        // on a broken network and watching it recover. The drain above still removes any
        // copy an older version left, the next time this subnet is connected on.
        guard !stopRequested() else { return false }
        return run.run(["-n", "add"] + d + ["-interface", iface]).status == 0
    }

    // Withdraw BOTH forms, because addRoute installs both.
    //
    // `route delete -net X GW` removes only the unscoped entry. The `-ifscope` duplicate
    // survives it, and this file already explains twice over what that costs — then did not
    // undo it. The leaked entry is harmless while the physical gateway is unchanged, because
    // it names the same router the system would pick anyway. It turns harmful at the next
    // NETWORK CHANGE: it keeps naming the old gateway, still wins for traffic on that
    // interface, and blackholes its destination. Measured on 2026-10-27: 129 exception routes
    // while connected, 10 after a clean disconnect, and every one of the nine survivors was
    // `-ifscope`d.
    //
    // ONE scoped delete, not the bounded drain addRoute uses, and the asymmetry is deliberate
    // rather than an oversight to tidy away. addRoute installs exactly one scoped entry per
    // add and this removes exactly one, so they cannot accumulate. Time matters here:
    // this runs inside openconnect's disconnect, which the stop path gives 10s after SIGINT
    // before escalating to SIGTERM, and a teardown cut off part-way through leaves routes
    // behind. A `route` spawn measured 8.9 ms on a loaded machine, so ~130 exceptions cost
    // 1.15s as this stood, 2.31s with the second delete, and 3.46s with a drain. Entries left
    // by an older build, or belonging to a destination no longer in the exception list, are
    // out of reach here either way, because this only iterates what the ledger recorded.
    //
    // Neither command form is invented. The unscoped delete keeps its gateway argument, which
    // is what has been in production. The scoped one takes `-ifscope` last and no gateway,
    // which is the form addRoute's own pre-add drain uses. `route` refuses to parse-check
    // without root — it answers "must be root to alter routing table" even for a deliberate
    // typo — so a third spelling could not have been validated before shipping it.
    //
    // Returns nothing: a delete that legitimately finds nothing to remove must not read as
    // a failure. `forms` limits it to the forms the ledger recorded as added.
    func delRoute(_ dest: String, gw: String, iface: String, forms: PairForms = .both) {
        let d = RouteDest.args(dest)
        if forms.contains(.plain) {
            guard !stopRequested() else { return }
            _ = run.run(["-n", "delete"] + d + [gw])
        }
        if forms.contains(.scoped) {
            guard !stopRequested() else { return }
            _ = run.run(["-n", "delete"] + d + ["-ifscope", iface])
        }
    }

    /// An interface route into the tunnel: Include mode's static entries and domain
    /// answers alike, so a hand-over between the two never needs a command. Not
    /// vpnc-script's `-netmask M <tun_addr>` form, which depends on the tunnel address
    /// and that changes on reconnect.
    func addTunnel(_ dest: String, tundev: String) -> AddOutcome {
        guard !stopRequested() else { return .failed("stopping") }
        let r = run.run(["-n", "add"] + RouteDest.args(dest) + ["-interface", tundev])
        if r.status == 0 { return .added }
        if Self.isFileExists(r.stderr) { return .exists }
        return .failed(Self.reason(r))
    }

    func delTunnel(_ dest: String, tundev: String) {
        guard !stopRequested() else { return }
        _ = run.run(["-n", "delete"] + RouteDest.args(dest) + ["-interface", tundev])
    }

    /// The Local VPN proxy's scoped default on the utun. "File exists" on reconnect
    /// means the route is already there, so it counts as installed.
    func addScopedDefault(tundev: String) -> Bool {
        guard !stopRequested() else { return false }
        let r = run.run(["-n", "add", "-ifscope", tundev, "default", "-interface", tundev])
        return r.status == 0 || Self.isFileExists(r.stderr)
    }

    /// The -ifscope-last, no-gateway form is the one addRoute's drain already uses.
    /// Destroying the utun removes the route anyway, so a failure only matters if it
    /// survives.
    func delScopedDefault(tundev: String) {
        guard !stopRequested() else { return }
        _ = run.run(["-n", "delete", "default", "-ifscope", tundev])
    }

    /// Exclude mode on the DNS reply path, RouteBook's install for reply latency: the
    /// scoped twin first, then the plain form, no drain. "File exists" is not a failure:
    /// someone else owns that form. Only the forms missing from `have` are tried.
    /// Returns `have` plus the forms added now, and the last real failure.
    func addDomainPair(_ ip: String, gw: String, iface: String, have: PairForms = [])
        -> (forms: PairForms, failure: String?) {
        let d = RouteDest.args(ip + "/32")
        var forms = have
        var failure: String?
        for form in [PairForms.scoped, PairForms.plain] where !have.contains(form) {
            guard !stopRequested() else { return (forms, failure ?? "stopping") }
            let args = form == .scoped ? ["-n", "add"] + d + [gw, "-ifscope", iface] : ["-n", "add"] + d + [gw]
            let r = run.run(args)
            if r.status == 0 {
                forms.insert(form)
            } else if !Self.isFileExists(r.stderr) {
                failure = Self.reason(r)
            }
        }
        return (forms, failure)
    }

    /// Why an answered IP must never get a host route, or nil.
    static func domainGuard(_ ip: String, ctx: RouteContext) -> String? {
        guard let v = SplitTunnelRules.ipv4Value(ip) else { return "not an IPv4 address" }
        func inside(_ v: UInt32, _ net: UInt32, _ len: UInt32) -> Bool {
            let m: UInt32 = len == 0 ? 0 : UInt32.max << (32 - len)
            return v & m == net & m
        }
        func inside(cidr: String?) -> Bool {
            guard let cidr else { return false }
            return RouteDest.contains(cidr, ip)
        }
        if inside(v, 0, 8) { return "0.0.0.0/8" }
        if inside(v, 0x7f00_0000, 8) { return "loopback" }
        if inside(v, 0xa9fe_0000, 16) { return "link-local" }
        if inside(v, 0xe000_0000, 4) { return "multicast" }
        // 240/4 includes 255.255.255.255.
        if inside(v, 0xf000_0000, 4) { return "reserved or broadcast" }
        // A gateway /32 inside the LAN blackholes a peer; a utun /32 hijacks it.
        if inside(cidr: ctx.localSubnet) { return "inside the local subnet" }
        if inside(cidr: ctx.tunSubnet) { return "inside the tunnel subnet" }
        if ip == ctx.tunAddr { return "the tunnel address" }
        if ctx.vpnDNS.contains(ip) { return "a VPN DNS server" }
        // Into the tunnel in Include mode it would loop the tunnel itself.
        if ip == ctx.vpnGateway { return "the VPN gateway" }
        return nil
    }

    static func isFileExists(_ out: String) -> Bool { out.contains("File exists") }

    static func reason(_ r: (status: Int32, stderr: String)) -> String {
        let text = r.stderr.split(separator: "\n").last.map(String.init) ?? ""
        return text.isEmpty ? "exit \(r.status)" : text
    }

    /// Deletes `args` until it fails, at most drainLimit times. False when a stop was
    /// requested part-way.
    private func drain(_ args: [String]) -> Bool {
        var n = 0
        while n < Self.drainLimit {
            guard !stopRequested() else { return false }
            guard run.run(args).status == 0 else { break }
            n += 1
        }
        return !stopRequested()
    }
}
