import Foundation

// ── Session and server-routes files ──────────────────────────────────────────
//
// The route wrapper (root) writes two small text files under
// /var/run/anyway-connect on connect and removes them on disconnect:
//
//   session        what this tunnel is: device, address, mode, VPN DNS, whether the
//                  forwarder and the proxy's scoped default route are up
//   server-routes  what the server pushed and what the wrapper did with each route
//
// The app reads them for the menu, the Status window and the Local VPN proxy.
// Nothing in them is secret: `netstat -rn` and `ifconfig` show the same to anyone.
// They are still treated as untrusted input: opened without following symlinks,
// required to be a regular root-owned file that isn't group- or world-writable, size
// capped, and parsed against a strict grammar. Any failure reads as "no file".
//
// Foundation only. The dir and owner parameters on the loaders are the test seam:
// the harnesses point them at a fixture they own.

enum DNSRouteState: String {
    case off, running, failed
}

struct SplitSession: Equatable {
    var vpnpid: Int32
    var tundev: String
    var tunAddr: String
    var mode: SplitMode
    var vpnDNS: [String]
    var tunnelIPv6: Bool
    var dnsroute: DNSRouteState
    var proxyRoute: Bool
    /// `route_owner up|down` (wrapper protocol 1 on): down means the route owner didn't
    /// start or confirm the session, so none of the user's routes are applied. nil from
    /// an older wrapper, which wrote no such line.
    var routeOwner: Bool? = nil
}

struct ServerRoutesReport: Equatable {
    struct Session: Equatable {
        var vpnpid: Int32
        var tundev: String
        var mode: SplitMode
        var epoch: Int
    }
    enum Kind: String { case inc4, exc4, inc6, exc6 }
    enum Status: String {
        case applied
        case droppedIncludeMode = "dropped-include-mode"
        case overriddenByList = "overridden-by-list"
    }
    struct Entry: Equatable {
        var kind: Kind
        /// "net/len", or "invalid" when the wrapper refused to write the raw value.
        var range: String
        var status: Status
        var isValid: Bool { range != "invalid" }
    }

    var session: Session
    /// "invalid" when the wrapper refused the value; nil when the line was absent.
    var gateway: String?
    var dns: [String] = []
    var domains: [String] = []
    var entries: [Entry] = []
    /// Lines that didn't fit the grammar. They are skipped, not fatal: one odd line
    /// shouldn't hide the other few hundred.
    var badLines: Int = 0
}

enum ServerRoutes {
    static let sessionFile = "session"
    static let serverRoutesFile = "server-routes"
    static let maxSessionBytes = 4 * 1024
    static let maxServerRoutesBytes = 512 * 1024
    /// The wrapper caps entry lines at the same number.
    static let maxEntries = 4000

    // ── Pure parsers ─────────────────────────────────────────────────────────

    /// Strict: every known key exactly once with a valid value, or nil. Unknown keys
    /// are ignored, so a later wrapper can add one without a format bump; a change in
    /// meaning bumps the version on the first line instead.
    static func parseSession(_ text: String) -> SplitSession? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last == "" { lines.removeLast() }
        guard lines.first == "anyway-session 1" else { return nil }
        var seen = Set<String>()
        var pid: Int32?, dev: String?, addr: String?, mode: SplitMode?
        var dns: [String]?, v6: Bool?, dr: DNSRouteState?, pr: Bool?, ro: Bool?
        for line in lines.dropFirst() {
            let f = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard let key = f.first, !key.isEmpty, !f.contains("") else { return nil }
            guard seen.insert(key).inserted else { return nil }
            let vals = Array(f.dropFirst())
            switch key {
            case "vpnpid":
                guard vals.count == 1, let v = positivePID(vals[0]) else { return nil }
                pid = v
            case "tundev":
                guard vals.count == 1, isUtun(vals[0]) else { return nil }
                dev = vals[0]
            case "tun_addr":
                guard vals.count == 1, isIPv4(vals[0]) else { return nil }
                addr = vals[0]
            case "mode":
                guard vals.count == 1, let m = SplitMode(rawValue: vals[0]) else { return nil }
                mode = m
            case "vpn_dns":
                guard vals.count <= 16, vals.allSatisfy(isIPv4) else { return nil }
                dns = vals
            case "tunnel_ipv6":
                guard vals.count == 1, let b = bit(vals[0]) else { return nil }
                v6 = b
            case "dnsroute":
                guard vals.count == 1, let s = DNSRouteState(rawValue: vals[0]) else { return nil }
                dr = s
            case "proxy_route":
                guard vals.count == 1, let b = bit(vals[0]) else { return nil }
                pr = b
            case "route_owner":
                // Optional, as older wrappers don't write it; strict when present.
                guard vals.count == 1, vals[0] == "up" || vals[0] == "down" else { return nil }
                ro = vals[0] == "up"
            default:
                continue
            }
        }
        guard let pid, let dev, let addr, let mode, let dns, let v6, let dr, let pr else { return nil }
        return SplitSession(vpnpid: pid, tundev: dev, tunAddr: addr, mode: mode, vpnDNS: dns,
                            tunnelIPv6: v6, dnsroute: dr, proxyRoute: pr, routeOwner: ro)
    }

    /// The version line and the session line are required; every other line that
    /// doesn't fit is counted in badLines and skipped.
    static func parseServerRoutes(_ text: String) -> ServerRoutesReport? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last == "" { lines.removeLast() }
        guard lines.count >= 2, lines[0] == "anyway-server-routes 1" else { return nil }
        let s = lines[1].split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard s.count == 5, s[0] == "session", let pid = positivePID(s[1]), isUtun(s[2]),
              let mode = SplitMode(rawValue: s[3]), let epoch = digits(s[4]) else { return nil }
        var r = ServerRoutesReport(session: .init(vpnpid: pid, tundev: s[2], mode: mode, epoch: epoch))
        for line in lines.dropFirst(2) {
            let f = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            switch (f.first ?? "", f.count) {
            case ("gateway", 2) where r.gateway == nil && (isIPv4(f[1]) || f[1] == "invalid"):
                r.gateway = f[1]
            case ("dns", 2) where isIPv4(f[1]) || f[1] == "invalid":
                r.dns.append(f[1])
            case ("domain", 2) where isDomainText(f[1]) || f[1] == "invalid":
                // Servers can push the same search domain twice; the file keeps what
                // was pushed, the report lists each once.
                if f[1] == "invalid" || !r.domains.contains(f[1]) { r.domains.append(f[1]) }
            case (let k, 3):
                guard r.entries.count < maxEntries, let kind = ServerRoutesReport.Kind(rawValue: k),
                      let st = ServerRoutesReport.Status(rawValue: f[2]),
                      st != .overriddenByList || kind == .inc4 else { r.badLines += 1; continue }
                let ok = f[1] == "invalid"
                    || ((kind == .inc4 || kind == .exc4) ? isIPv4CIDR(f[1]) : isIPv6CIDR(f[1]))
                guard ok else { r.badLines += 1; continue }
                r.entries.append(.init(kind: kind, range: f[1], status: st))
            default:
                r.badLines += 1
            }
        }
        return r
    }

    // ── File readers ─────────────────────────────────────────────────────────

    static func loadSession(dir: String = "/var/run/anyway-connect",
                            expectedOwner: uid_t = 0) -> SplitSession? {
        guard let text = readSafely(dir + "/" + sessionFile, owner: expectedOwner,
                                    cap: maxSessionBytes) else { return nil }
        return parseSession(text)
    }

    static func loadServerRoutes(dir: String = "/var/run/anyway-connect",
                                 expectedOwner: uid_t = 0) -> ServerRoutesReport? {
        guard let text = readSafely(dir + "/" + serverRoutesFile, owner: expectedOwner,
                                    cap: maxServerRoutesBytes) else { return nil }
        return parseServerRoutes(text)
    }

    /// O_NOFOLLOW, then fstat on the open descriptor (not the path, so the file can't
    /// be swapped between the check and the read): a regular file, owned by `owner`,
    /// not group- or world-writable, no larger than `cap`.
    static func readSafely(_ path: String, owner: uid_t, cap: Int) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == owner,
              st.st_mode & 0o022 == 0,
              st.st_size >= 0, st.st_size <= off_t(cap) else { return nil }
        var buf = [UInt8](repeating: 0, count: cap + 1)
        var total = 0
        while total <= cap {
            let n = buf.withUnsafeMutableBytes { p in
                read(fd, p.baseAddress! + total, cap + 1 - total)
            }
            if n < 0 { return nil }
            if n == 0 { break }
            total += n
        }
        // Grown since fstat: refuse rather than parse a torn prefix.
        guard total <= cap else { return nil }
        return String(bytes: buf[0..<total], encoding: .utf8)
    }

    // ── Field checks ─────────────────────────────────────────────────────────

    private static func positivePID(_ s: String) -> Int32? {
        guard let n = digits(s), n > 0, n <= Int(Int32.max) else { return nil }
        return Int32(n)
    }

    private static func digits(_ s: String) -> Int? {
        guard !s.isEmpty, s.count <= 18, s.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
        return Int(s)
    }

    private static func bit(_ s: String) -> Bool? {
        s == "1" ? true : (s == "0" ? false : nil)
    }

    private static func isUtun(_ s: String) -> Bool {
        guard s.hasPrefix("utun") else { return false }
        let n = s.dropFirst(4)
        // 1-4 digits, as the wrapper and dnsroute.conf accept.
        return (1...4).contains(n.count) && n.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    private static func isIPv4(_ s: String) -> Bool { SplitTunnelRules.ipv4Value(s) != nil }

    static func isIPv4CIDR(_ s: String) -> Bool {
        let p = s.split(separator: "/", omittingEmptySubsequences: false)
        guard p.count == 2, isIPv4(String(p[0])), let n = digits(String(p[1])) else { return false }
        return n <= 32
    }

    private static func isIPv6CIDR(_ s: String) -> Bool {
        let p = s.split(separator: "/", omittingEmptySubsequences: false)
        guard p.count == 2, (2...39).contains(p[0].count),
              p[0].utf8.allSatisfy({ ($0 >= 48 && $0 <= 58) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102) }),
              let n = digits(String(p[1])) else { return false }
        return n <= 128
    }

    /// The wrapper writes domains lowercased and limited to `[a-z0-9.-]`.
    private static func isDomainText(_ s: String) -> Bool {
        (1...253).contains(s.utf8.count) && s.utf8.allSatisfy {
            ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 46 || $0 == 45
        }
    }
}

// ── The route owner's routes.view ────────────────────────────────────────────

/// /var/run/anyway-connect/routes.view (root 0644), written by the route owner
/// (anyway-dnsroute) from its root-only ledger: each destination it holds, its owners
/// and the names whose answers produced it.
///
///   anyway-routes 1
///   session <vpnpid> <tundev> <exclude|include>
///   route <dest> <owners> <names|->
///   time <dest> <added|-> <recorded|adopted|-> <answered|->
///
/// An older forwarder writes none. The header and session line are strict; a bad route
/// or time line is skipped and counted. `time` lines (when the route was added, and the
/// last DNS answer that confirmed it) come from a newer forwarder; a view without them
/// reads with no times, and an app that predates them skips them as bad lines.
struct RouteViewReport: Equatable {
    struct Route: Equatable {
        /// `a.b.c.d/len`, or `default` for the utun's scoped default.
        var destination: String
        /// The listed domains (normalised) among the owners, sorted.
        var domains: [String]
        /// Whether the user's list (`static`) owns it too.
        var isStatic: Bool
        /// The names looked up, oldest first, each under one of `domains`.
        var names: [String]
        /// When the owner installed it (a domain route: when its first answer was
        /// routed); nil when the view has no time for it.
        var added: Date? = nil
        /// `added` is only when a restarted owner adopted the route: its first install
        /// time wasn't recorded.
        var addedAdopted: Bool = false
        /// The last DNS answer that confirmed it for a listed domain.
        var lastAnswer: Date? = nil
    }
    var vpnpid: Int32
    var tundev: String
    var mode: SplitMode
    var routes: [Route]
    var badLines: Int = 0
    /// Any `time` line was read: the forwarder records times.
    var hasTimes: Bool = false

    static let file = "routes.view"
    static let header = "anyway-routes 1"
    static let maxBytes = 4 * 1024 * 1024

    static func parse(_ text: String) -> RouteViewReport? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last == "" { lines.removeLast() }
        guard lines.count >= 2, lines[0] == header else { return nil }
        let s = lines[1].split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard s.count == 4, s[0] == "session", s[1].count <= 10, s[1].utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let pid = Int32(s[1]), pid > 0, s[2].hasPrefix("utun"), (5...8).contains(s[2].count),
              s[2].dropFirst(4).utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let mode = SplitMode(rawValue: s[3]) else { return nil }
        var out = RouteViewReport(vpnpid: pid, tundev: s[2], mode: mode, routes: [])
        var times: [String: (added: Date?, adopted: Bool, answer: Date?)] = [:]
        for line in lines.dropFirst(2) {
            if line.hasPrefix("time ") {
                if let (dest, t) = parseTime(line) { times[dest] = t } else { out.badLines += 1 }
            } else if let r = parseRoute(line) {
                out.routes.append(r)
            } else {
                out.badLines += 1
            }
        }
        out.hasTimes = !times.isEmpty
        for i in out.routes.indices {
            guard let t = times[out.routes[i].destination] else { continue }
            out.routes[i].added = t.added
            out.routes[i].addedAdopted = t.added != nil && t.adopted
            out.routes[i].lastAnswer = t.answer
        }
        return out
    }

    private static func parseTime(_ line: String) -> (String, (added: Date?, adopted: Bool, answer: Date?))? {
        let f = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard f.count == 5, f[0] == "time", f[1] == "default" || ServerRoutes.isIPv4CIDR(f[1]) else { return nil }
        func seconds(_ s: String) -> Date?? {
            if s == "-" { return .some(nil) }
            guard (1...12).contains(s.utf8.count), s.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let n = Int(s)
            else { return nil }
            return .some(Date(timeIntervalSince1970: TimeInterval(n)))
        }
        guard let added = seconds(f[2]), let answer = seconds(f[4]) else { return nil }
        switch (added, f[3]) {
        case (nil, "-"), (_?, "recorded"), (_?, "adopted"): break
        default: return nil
        }
        return (f[1], (added, f[3] == "adopted", answer))
    }

    private static func parseRoute(_ line: String) -> Route? {
        let f = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard f.count == 4, f[0] == "route", f[1] == "default" || ServerRoutes.isIPv4CIDR(f[1]) else { return nil }
        var domains: [String] = [], isStatic = false
        for tag in f[2].split(separator: ",", omittingEmptySubsequences: false).map(String.init) {
            if tag.hasPrefix("domain:") {
                let d = String(tag.dropFirst(7))
                guard SplitTunnelRules.isValidNormalizedDomain(d) else { return nil }
                domains.append(d)
            } else {
                // static, lan, proxy, egress, or an owner a newer forwarder adds.
                guard (1...16).contains(tag.utf8.count), tag.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { return nil }
                if tag == "static" { isStatic = true }
            }
        }
        var names: [String] = []
        if f[3] != "-" {
            names = f[3].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard names.allSatisfy(SplitTunnelRules.isValidNormalizedDomain) else { return nil }
        }
        return Route(destination: f[1], domains: domains.sorted(), isStatic: isStatic, names: names)
    }

    static func load(dir: String = "/var/run/anyway-connect", owner: uid_t = 0) -> RouteViewReport? {
        ServerRoutes.readSafely(dir + "/" + file, owner: owner, cap: maxBytes).flatMap(parse)
    }

    /// Whether this view is the session's: an owner that crashed leaves its file behind.
    func describes(_ session: SplitSession) -> Bool {
        vpnpid == session.vpnpid && tundev == session.tundev
    }

    /// The routes `domain` owns, and the names under it that produced them, oldest
    /// first, each once. A name belongs to the longest listed domain it falls under
    /// among the route's owners, as the forwarder matched it.
    func held(by domain: String) -> (routes: [Route], names: [String]) {
        var routes: [Route] = [], names: [String] = []
        for r in self.routes where r.domains.contains(domain) {
            routes.append(r)
            for n in r.names where !names.contains(n)
                && SplitTunnelRules.domainMatches(n, Set(r.domains)) == domain {
                names.append(n)
            }
        }
        return (routes, names)
    }
}

// ── Is the route owner running? ──────────────────────────────────────────────
//
// From wrapper protocol 1 on, anyway-dnsroute owns every user-list route for the
// whole session. If it dies, the kernel routes and its ledger stay, but nothing
// answers updates or DNS for listed domains until it is started again, and only the
// wrapper starts it. The app's refresh poll asks this, and when a session that
// started with an owner has lost it, sends one forced live update so the wrapper
// restarts it (LiveSplitScheduler).
//
// Read without privileges: the pid file is world-readable, and the process's name
// comes from sysctl(KERN_PROC_PID), the kinfo_proc that ps reads, which any user may
// read for any process. proc_name and kill(pid, 0) can't tell: for a root process the
// first returns nothing to another user and the second answers EPERM, so a pid reused
// by another root daemon would read as the owner. A wrong answer here costs at most
// one unneeded update or one missed restart; it never changes a route by itself.
enum RouteOwnerProbe {
    static let pidFile = "dnsroute.pid"
    static let maxPIDBytes = 64

    /// Whether `dir/dnsroute.pid` names a live process called `name`. A missing,
    /// oversized, non-regular, symlinked or malformed file is "not running", and so is
    /// a pid outside 2...99999, a pid with no process or a zombie, and a pid that now
    /// belongs to a different program (a reused pid after a crash), whoever runs it.
    /// `name` is compared with the kernel's p_comm, the executable's name cut to 16
    /// bytes; "anyway-dnsroute" is 15.
    static func alive(dir: String = "/var/run/anyway-connect",
                      name: String = "anyway-dnsroute") -> Bool {
        guard let pid = readPID(dir + "/" + pidFile), let actual = processName(pid) else { return false }
        return actual == String(decoding: name.utf8.prefix(maxComLen), as: UTF8.self)
    }

    /// MAXCOMLEN in <sys/param.h>.
    static let maxComLen = 16

    /// The pid in a regular file of at most maxPIDBytes, opened without following a
    /// symlink and checked through the descriptor.
    private static func readPID(_ path: String) -> pid_t? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0, st.st_size <= off_t(maxPIDBytes) else { return nil }
        var buf = [UInt8](repeating: 0, count: maxPIDBytes + 1)
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress!, maxPIDBytes + 1) }
        guard n > 0, n <= maxPIDBytes,
              let text = String(bytes: buf[0..<n], encoding: .utf8) else { return nil }
        let digits = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !digits.isEmpty, digits.count <= 5, digits.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let v = Int32(digits), (2...99999).contains(v) else { return nil }
        return v
    }

    /// The process's p_comm from sysctl(KERN_PROC_PID), readable for every user's
    /// processes; nil when there is no such process or it is a zombie.
    static func processName(_ pid: pid_t) -> String? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0,
              size >= MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_pid == pid,
              info.kp_proc.p_stat != CChar(SZOMB) else { return nil }
        let bytes = withUnsafeBytes(of: info.kp_proc.p_comm) { raw in Array(raw.prefix(while: { $0 != 0 })) }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }
}
