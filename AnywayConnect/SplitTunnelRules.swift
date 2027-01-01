import Foundation

// ── Split-tunnel rules shared by every binary ────────────────────────────────
//
// Foundation only, on purpose: this file is compiled into the app, the root XPC
// daemon and the root DNS forwarder (anyway-dnsroute), and the two root binaries are
// built without Config.swift. That is also why SplitMode lives here rather than next
// to the config model that stores it.
//
// One parser decides what a list entry means for all of them. Settings validates on
// entry with it, the app re-parses at connect with it, and the root side re-checks
// the normalised domains it receives with isValidNormalizedDomain, so the three can
// never disagree about what is a valid entry.

/// Which list a profile routes by.
///
/// `exclude` is today's behaviour and the default: the server's routes apply and the
/// list is sent around the tunnel. `include` keeps only the list (and the VPN's DNS
/// servers) inside the tunnel and sends everything else out the physical path.
enum SplitMode: String, Codable {
    case exclude
    case include
}

/// One normalised list entry.
enum SplitEntry: Equatable {
    /// "a.b.c.d/len" with the host bits cleared.
    case cidr(String)
    /// Lowercase, no trailing dot, no wildcard prefix. `wildcardForm` records that the
    /// user wrote `*.x` or `.x`; matching is the same either way (apex and every
    /// subdomain), but only a plain name is resolved ahead of connect in Exclude mode.
    case domain(name: String, wildcardForm: Bool)
}

enum SplitEntryError: Error, Equatable {
    case empty, ipv6, badCIDR, badWildcard, badName, tooLong, nonASCII
    /// Proxy rules only (ProxyRules.problem): a name without a dot, or localhost.
    case plainName

    /// Shown under the entry field in Settings.
    var message: String {
        switch self {
        case .empty:
            return "Enter an address, a network such as 10.0.0.0/8, or a domain."
        case .ipv6:
            return "IPv6 entries aren't supported; use an IPv4 address or network."
        case .badCIDR:
            return "A network must be an IPv4 address and a prefix from 0 to 32, such as 10.0.0.0/8."
        case .badWildcard:
            return "A wildcard is only allowed at the start, as in *.example.com."
        case .badName:
            return "Not a valid domain: use letters, digits and hyphens, with at least two labels."
        case .tooLong:
            return "Too long: a domain is at most 253 characters and each label at most 63."
        case .nonASCII:
            return "Use the xn-- (punycode) form for international domain names."
        case .plainName:
            return "Not needed: names without a dot, and localhost, always go direct, before any rule."
        }
    }
}

enum SplitTunnelRules {
    /// Settings stops a list here, and the connect path cuts to it.
    static let maxEntriesPerList = 512
    /// The most domains handed to the forwarder; each one is a resolver entry and a
    /// suffix the forwarder matches every query against.
    static let maxDomains = 256

    /// The five ordered rules from the design, applied after trimming whitespace.
    static func parse(_ raw: String) -> Result<SplitEntry, SplitEntryError> {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 1.
        if s.isEmpty { return .failure(.empty) }
        // 2. IPv4 only: the wrapper routes exceptions through the physical IPv4 gateway
        //    and the root side validates numeric IPv4, so a v6 entry would only move
        //    the failure to connect time.
        if s.contains(":") { return .failure(.ipv6) }
        // 3.
        if s.contains("/") {
            let parts = s.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let addr = ipv4Value(String(parts[0])),
                  let len = prefixLength(String(parts[1])) else { return .failure(.badCIDR) }
            return .success(.cidr("\(dotted(addr & mask(len)))/\(len)"))
        }
        // 4.
        if let addr = ipv4Value(s) { return .success(.cidr("\(dotted(addr))/32")) }
        // 5. A domain.
        var name = s.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        var wildcard = false
        if name.hasPrefix("*.") {
            name.removeFirst(2); wildcard = true
        } else if name.hasPrefix(".") {
            name.removeFirst(); wildcard = true
        }
        if name.contains("*") { return .failure(.badWildcard) }
        if name.unicodeScalars.contains(where: { !$0.isASCII }) { return .failure(.nonASCII) }
        if name.utf8.count > 253 { return .failure(.tooLong) }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        if labels.contains(where: { $0.utf8.count > 63 }) { return .failure(.tooLong) }
        guard isValidNormalizedDomain(name) else { return .failure(.badName) }
        return .success(.domain(name: name, wildcardForm: wildcard))
    }

    /// The root side's check on a domain it is handed: exactly what parse() produces
    /// for a domain, and nothing else. Lowercase `[a-z0-9-]` labels of 1–63 characters
    /// without an edge hyphen, at least two labels, at most 253 characters, no
    /// leading or trailing dot.
    static func isValidNormalizedDomain(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty, bytes.count <= 253 else { return false }
        let labels = bytes.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard (1...63).contains(label.count),
                  label.first != UInt8(ascii: "-"), label.last != UInt8(ascii: "-") else { return false }
            for b in label {
                let ok = (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
                    || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                    || b == UInt8(ascii: "-")
                if !ok { return false }
            }
        }
        return true
    }

    /// Why the root side refuses a split argument set, or nil when it is acceptable.
    ///
    /// The one check behind both privileged calls that take a list, `startTunnel` and
    /// `updateSplit`, so the daemon cannot accept at connect what it refuses in a live
    /// update or the other way round. The order and the texts are what startTunnel
    /// replied before this was factored out: mode, route count, each route, domain
    /// count, each domain. The counts are the app's own limits, so anything over them
    /// did not come from a build that respects them.
    static func splitArgumentProblem(mode: String, routes: [String], domains: [String]) -> String? {
        guard mode == SplitMode.exclude.rawValue || mode == SplitMode.include.rawValue else {
            return "bad split mode"
        }
        guard routes.count <= maxEntriesPerList else { return "too many routes" }
        for route in routes where !PrivilegedValidation.isValidCIDR(route) {
            return "bad route '\(route)'"
        }
        guard domains.count <= maxDomains else { return "too many domains" }
        for domain in domains where !isValidNormalizedDomain(domain) {
            return "bad domain '\(domain)'"
        }
        return nil
    }

    /// The listed domain `qname` falls under, or nil. `d` matches when the name is `d`
    /// itself or ends with "." + d, and the longest match wins. Walking from the full
    /// name towards the root finds the longest first. `xcorp.example` does not match
    /// `corp.example`, because only whole labels are dropped.
    static func domainMatches(_ qname: String, _ domains: Set<String>) -> String? {
        var q = qname.lowercased()
        if q.hasSuffix(".") { q.removeLast() }
        var candidate = Substring(q)
        while !candidate.isEmpty {
            if domains.contains(String(candidate)) { return String(candidate) }
            guard let dot = candidate.firstIndex(of: ".") else { break }
            candidate = candidate[candidate.index(after: dot)...]
        }
        return nil
    }

    /// The proxy auto-configuration script for a list.
    ///
    /// Include mode sends listed traffic to the proxy only, with no DIRECT fallback, so
    /// it fails closed when the proxy is down. Exclude mode sends the list DIRECT and
    /// everything else to the proxy, falling back to DIRECT, which the tunnel carries
    /// anyway. isInNet is only reached for IP literals, so the browser never resolves a
    /// name locally to evaluate the script.
    ///
    /// Nothing is escaped because every input has already been normalised to
    /// `[a-z0-9./-]`. That is asserted here: anything else is dropped rather than
    /// written into JavaScript.
    static func pac(mode: SplitMode, entries: [SplitEntry], port: Int) -> String {
        var domainTerms: [String] = []
        var netTerms: [String] = []
        for e in entries {
            switch e {
            case .domain(let name, _):
                guard isPACSafe(name), isValidNormalizedDomain(name) else { continue }
                domainTerms.append("(host == \"\(name)\" || dnsDomainIs(host, \".\(name)\"))")
            case .cidr(let c):
                guard isPACSafe(c) else { continue }
                let parts = c.split(separator: "/", maxSplits: 1)
                guard parts.count == 2, let addr = ipv4Value(String(parts[0])),
                      let len = prefixLength(String(parts[1])) else { continue }
                netTerms.append("isInNet(host, \"\(dotted(addr))\", \"\(dotted(mask(len)))\")")
            }
        }
        var terms = domainTerms
        if netTerms.count == 1 {
            terms.append("(ip && \(netTerms[0]))")
        } else if netTerms.count > 1 {
            terms.append("(ip && (\(netTerms.joined(separator: " || "))))")
        }
        let listed = terms.isEmpty ? "false" : terms.joined(separator: "\n            || ")
        let ret = mode == .include
            ? "return listed ? vpn : \"DIRECT\";"
            : "return listed ? \"DIRECT\" : vpn + \"; DIRECT\";"
        return """
        function FindProxyForURL(url, host) {
          var vpn = "SOCKS5 127.0.0.1:\(port); SOCKS 127.0.0.1:\(port)";
          host = host.toLowerCase();
          if (isPlainHostName(host) || host == "localhost") return "DIRECT";
          var ip = /^\\d+\\.\\d+\\.\\d+\\.\\d+$/.test(host);
          var listed = \(listed);
          \(ret)
        }

        """
    }

    // ── Helpers ──────────────────────────────────────────────────────────────

    private static func isPACSafe(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy { b in
            (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
                || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                || b == UInt8(ascii: ".") || b == UInt8(ascii: "/") || b == UInt8(ascii: "-")
        }
    }

    /// A strict dotted quad: four decimal parts of 1–3 digits, each 0–255.
    static func ipv4Value(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var v: UInt32 = 0
        for p in parts {
            guard (1...3).contains(p.count), p.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = UInt32(p), n <= 255 else { return nil }
            v = (v << 8) | n
        }
        return v
    }

    private static func prefixLength(_ s: String) -> Int? {
        guard (1...2).contains(s.count), s.allSatisfy({ $0.isASCII && $0.isNumber }),
              let n = Int(s), (0...32).contains(n) else { return nil }
        return n
    }

    private static func mask(_ len: Int) -> UInt32 {
        len == 0 ? 0 : UInt32.max << UInt32(32 - len)
    }

    static func dotted(_ v: UInt32) -> String {
        "\(v >> 24).\((v >> 16) & 0xff).\((v >> 8) & 0xff).\(v & 0xff)"
    }
}
