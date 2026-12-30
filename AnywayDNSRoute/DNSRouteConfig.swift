import Foundation
// ── dnsroute.conf: the route owner's only input ──────────────────────────────
//
// anyway-dnsroute runs as root, takes no arguments and reads no environment. The
// wrapper (scripts/route-wrapper.sh, write_dnsroute_conf) writes this file 0600 into
// the root-owned /var/run/anyway-connect with mktemp + rename, and the owner reads it
// at start and on SIGHUP. Nothing else steers the process, so this parser is the
// whole of its attack surface besides DNS itself, and it is strict: an unknown key, a
// duplicate, a missing key or one bad value fails the whole load, and the owner exits
// 2 naming the key (or, on a reload, keeps the old config) rather than run with a
// guess.
//
// Version 2 carries the whole desired input of the session: the user's routes, the
// LAN flag, the proxy's scoped default and the listed domains, plus the server's
// Include ranges the owner must leave to vpnc-script. `reason` says why it was written
// (a reconnect reasserts the static routes), and `token` names the request, which
// the owner repeats in dnsroute.ack so the wrapper knows its own change was applied.
//
// The wrapper checks every value too, so a failure here names a real disagreement
// between the two, never a routine condition.
struct DNSRouteConfig: Equatable {
    enum Reason: String {
        case connect, reconnect, update
    }

    var reason: Reason
    /// 1-24 digits, repeated in every ack for this conf.
    var token: String
    var mode: SplitMode
    var tundev: String
    var vpnpid: Int32
    var tunAddr: String
    /// nil for "-": the server gave no netmask.
    var tunSubnet: String?
    var vpnGateway: String
    /// 1–3 addresses, in the server's order; empty ("-") only when no domain is listed,
    /// because only the DNS forwarder asks them.
    var vpnDNS: [String]
    var physIF: String
    /// nil for "-", which only Include mode allows: its routes go into the tunnel and
    /// it only needs the interface for the physical DNS.
    var physGW: String?
    /// nil for "-": the wrapper couldn't work out the LAN.
    var localSubnet: String?
    var tunnelIPv6: Bool
    /// The server's Include ranges minus its default, masked ("-" for none, and always
    /// "-" in Exclude mode): vpnc-script's routes, never added or deleted here.
    var serverInc: [String]
    /// The user's routes for the mode, masked ("-" for none).
    var routes: [String]
    /// Keep the local subnet on-link.
    var lan: Bool
    /// The Local VPN proxy needs its scoped default on the utun.
    var proxyRoute: Bool
    /// The listed domains; empty ("-") when none are listed, and then the DNS service
    /// does not run.
    var domains: [String]

    static let defaultPath = "/var/run/anyway-connect/dnsroute.conf"
    /// 256 domains of up to 253 bytes, 512 routes and 4096 server includes of up to 18
    /// bytes each come to about 150 KiB; the wrapper and both privileged paths accept
    /// that many, so the file cap has to hold them with room for the other keys.
    static let maxBytes = 256 * 1024
    static let maxDomains = 256
    /// The wrapper, the daemon and the helper allow 512 user routes.
    static let maxRoutes = 512
    /// The wrapper's route-count rule for the server's lists.
    static let maxServerInc = 4096

    /// Names the key, so the log line points at the value the wrapper got wrong.
    struct ConfigError: Error, Equatable, CustomStringConvertible {
        let key: String
        let detail: String
        var description: String { "\(key) (\(detail))" }
    }

    static let keys = ["version", "reason", "token", "mode", "tundev", "vpnpid", "tun_addr", "tun_subnet",
                       "vpn_gateway", "vpn_dns", "phys_if", "phys_gw", "local_subnet", "tunnel_ipv6",
                       "server_inc", "routes", "lan", "proxy_route", "domains"]

    /// What the desired routes depend on besides the input.
    var context: RouteContext {
        RouteContext(mode: mode, tundev: tundev, tunAddr: tunAddr, tunSubnet: tunSubnet,
                     vpnGateway: vpnGateway, vpnDNS: vpnDNS, physIF: physIF, physGW: physGW,
                     localSubnet: localSubnet, serverInc: serverInc)
    }

    /// The list the wrapper handed over.
    var input: RouteInput {
        RouteInput(routes: routes, lan: lan, proxyRoute: proxyRoute, domains: domains)
    }

    /// The session the ledger is kept for: a ledger naming another one is swept, never
    /// adopted.
    var session: LedgerSession {
        LedgerSession(vpnpid: vpnpid, tundev: tundev, mode: mode)
    }

    // ── Parsing ──────────────────────────────────────────────────────────────

    static func parse(_ text: String,
                      pidExists: (Int32) -> Bool = { kill($0, 0) == 0 }) throws -> DNSRouteConfig {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        // The wrapper ends the file with a newline; anything else empty is a fault.
        if lines.last == "" { lines.removeLast() }
        var values: [String: String] = [:]
        for (i, line) in lines.enumerated() {
            guard let eq = line.firstIndex(of: "=") else {
                throw ConfigError(key: "line \(i + 1)", detail: "not key=value")
            }
            let key = String(line[..<eq])
            guard keys.contains(key) else {
                // Not echoed verbatim: it could be anything. Its length is enough to find it.
                throw ConfigError(key: "line \(i + 1)", detail: "unknown key of \(key.utf8.count) bytes")
            }
            guard values[key] == nil else { throw ConfigError(key: key, detail: "duplicate") }
            values[key] = String(line[line.index(after: eq)...])
        }
        for key in keys where values[key] == nil {
            throw ConfigError(key: key, detail: "missing")
        }
        func bad(_ key: String, _ detail: String) -> ConfigError { ConfigError(key: key, detail: detail) }
        let v = values  // every key present from here on

        guard v["version"] == "2" else { throw bad("version", "must be 2") }
        guard let reason = Reason(rawValue: v["reason"]!) else {
            throw bad("reason", "must be connect, reconnect or update")
        }
        let token = v["token"]!
        guard (1...24).contains(token.utf8.count), token.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else {
            throw bad("token", "must be 1-24 digits")
        }
        guard let mode = SplitMode(rawValue: v["mode"]!) else { throw bad("mode", "must be exclude or include") }

        let tundev = v["tundev"]!
        guard isUtun(tundev) else { throw bad("tundev", "must be utun and 1-4 digits") }

        let pidText = v["vpnpid"]!
        guard (1...5).contains(pidText.utf8.count), pidText.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let pid = Int32(pidText), (2...99999).contains(pid) else {
            throw bad("vpnpid", "must be 2-99999")
        }
        guard pidExists(pid) else { throw bad("vpnpid", "no such process") }

        let tunAddr = v["tun_addr"]!
        guard PrivilegedValidation.isValidIPv4(tunAddr) else { throw bad("tun_addr", "not an IPv4 address") }
        let gateway = v["vpn_gateway"]!
        guard PrivilegedValidation.isValidIPv4(gateway) else { throw bad("vpn_gateway", "not an IPv4 address") }

        var physGW: String? = v["phys_gw"]!
        if physGW == "-" {
            guard mode == .include else { throw bad("phys_gw", "'-' is only allowed in include mode") }
            physGW = nil
        } else if !PrivilegedValidation.isValidIPv4(physGW!) {
            throw bad("phys_gw", "not an IPv4 address")
        }

        func optionalCIDR(_ key: String) throws -> String? {
            let s = v[key]!
            if s == "-" { return nil }
            guard PrivilegedValidation.isValidCIDR(s) else { throw bad(key, "not an IPv4 CIDR or '-'") }
            return s
        }
        let tunSubnet = try optionalCIDR("tun_subnet")
        let localSubnet = try optionalCIDR("local_subnet")

        // "-" only without domains: the DNS service is the only user of the VPN DNS, and
        // a list with domains but nothing to ask would answer every name SERVFAIL.
        var dns: [String] = []
        if v["vpn_dns"]! == "-" {
            guard v["domains"]! == "-" else { throw bad("vpn_dns", "'-' is only allowed with domains '-'") }
        } else {
            dns = v["vpn_dns"]!.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            // openconnect sends at most 3.
            guard (1...3).contains(dns.count) else { throw bad("vpn_dns", "must be '-' or 1-3 addresses") }
            guard dns.allSatisfy(PrivilegedValidation.isValidIPv4) else { throw bad("vpn_dns", "not an IPv4 address") }
        }

        let physIF = v["phys_if"]!
        guard PrivilegedValidation.isValidInterface(physIF) else { throw bad("phys_if", "not an interface name") }
        // Never mistake a tunnel for the physical path: the wrapper's rule, enforced
        // again on the root side that acts on it.
        guard !isTunnelInterface(physIF) else { throw bad("phys_if", "is a tunnel interface") }

        let v6: Bool
        switch v["tunnel_ipv6"]! {
        case "0": v6 = false
        case "1": v6 = true
        default: throw bad("tunnel_ipv6", "must be 0 or 1")
        }

        /// "-" or a space-separated list of 1...max masked `a.b.c.d/len`, exactly as the
        /// wrapper's parse_cidr spells them.
        func cidrList(_ key: String, max: Int) throws -> [String] {
            let s = v[key]!
            if s == "-" { return [] }
            let list = s.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard (1...max).contains(list.count) else { throw bad(key, "must be '-' or 1-\(max) entries") }
            guard list.allSatisfy({ $0.contains("/") && RouteDest.masked($0) == $0 }) else {
                throw bad(key, "not a masked IPv4 CIDR")
            }
            return list
        }
        let serverInc = try cidrList("server_inc", max: maxServerInc)
        let routes = try cidrList("routes", max: maxRoutes)

        func flag(_ key: String) throws -> Bool {
            switch v[key]! {
            case "0": return false
            case "1": return true
            default: throw bad(key, "must be 0 or 1")
            }
        }
        let lan = try flag("lan")
        let proxyRoute = try flag("proxy_route")

        var domains: [String] = []
        if v["domains"]! != "-" {
            domains = v["domains"]!.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard (1...maxDomains).contains(domains.count) else {
                throw bad("domains", "must be '-' or 1-\(maxDomains) entries")
            }
            guard domains.allSatisfy(SplitTunnelRules.isValidNormalizedDomain) else {
                throw bad("domains", "not a normalised domain")
            }
        }
        return DNSRouteConfig(reason: reason, token: token, mode: mode, tundev: tundev, vpnpid: pid,
                              tunAddr: tunAddr, tunSubnet: tunSubnet, vpnGateway: gateway, vpnDNS: dns,
                              physIF: physIF, physGW: physGW, localSubnet: localSubnet, tunnelIPv6: v6,
                              serverInc: serverInc, routes: routes, lan: lan, proxyRoute: proxyRoute,
                              domains: domains)
    }

    // ── Loading ──────────────────────────────────────────────────────────────

    /// O_NOFOLLOW, then fstat on the open descriptor (so the file can't be swapped
    /// between the check and the read): a regular file owned by `expectedOwner` (root
    /// in production; the harness passes its own uid), no group or other permission
    /// bits at all, at most `maxBytes`. O_NONBLOCK so a FIFO planted at the path can't
    /// hang the open; fstat then refuses it.
    static func load(path: String = defaultPath, expectedOwner: uid_t = 0) throws -> DNSRouteConfig {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ConfigError(key: "file", detail: "cannot open: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw ConfigError(key: "file", detail: "fstat failed") }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw ConfigError(key: "file", detail: "not a regular file") }
        guard st.st_uid == expectedOwner else { throw ConfigError(key: "file", detail: "owner uid \(st.st_uid)") }
        guard st.st_mode & 0o077 == 0 else {
            throw ConfigError(key: "file", detail: "mode \(String(st.st_mode & 0o777, radix: 8)) is readable or writable by others")
        }
        guard st.st_size >= 0, st.st_size <= off_t(maxBytes) else { throw ConfigError(key: "file", detail: "larger than \(maxBytes / 1024) KiB") }
        var buf = [UInt8](repeating: 0, count: maxBytes + 1)
        var total = 0
        while total <= maxBytes {
            let n = buf.withUnsafeMutableBytes { p in read(fd, p.baseAddress! + total, maxBytes + 1 - total) }
            if n < 0 { throw ConfigError(key: "file", detail: "read failed") }
            if n == 0 { break }
            total += n
        }
        // Grown since fstat: refuse rather than parse a torn prefix.
        guard total <= maxBytes else { throw ConfigError(key: "file", detail: "larger than \(maxBytes / 1024) KiB") }
        guard let text = String(bytes: buf[0..<total], encoding: .utf8) else {
            throw ConfigError(key: "file", detail: "not UTF-8")
        }
        return try parse(text)
    }

    // ── Shared checks ────────────────────────────────────────────────────────

    /// utun plus 1-4 digits, the same rule as the wrapper's TUN_OK.
    static func isUtun(_ s: String) -> Bool {
        guard s.hasPrefix("utun") else { return false }
        let digits = s.utf8.dropFirst(4)
        return (1...4).contains(digits.count) && digits.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    static func isTunnelInterface(_ s: String) -> Bool {
        s.hasPrefix("utun") || s.hasPrefix("ppp") || s.hasPrefix("ipsec")
    }
}
