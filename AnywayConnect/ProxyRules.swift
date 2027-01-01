import Foundation

// The Local VPN proxy's own rules: an ordered list per profile, independent of the
// Exclude/Include routing lists, plus a Default for everything no rule matches. The
// SOCKS proxy applies them to every CONNECT (ProxyRuleSet.decide), so they steer every
// app that uses the proxy, whatever it is.
//
// Foundation only, like SplitTunnelRules, so the test harnesses and the MCP code can
// compile it. SplitTunnelRules.swift is compiled into the root daemon and must not
// change, which is why the matching for the rules lives here.

/// What a rule (or the Default) does with a matching request.
enum ProxyAction: String, Codable, Equatable {
    /// Through the VPN via the Local VPN proxy, with no direct fallback.
    case proxy
    case direct
}

struct ProxyRule: Codable, Equatable {
    /// As typed (trimmed). Kept verbatim even when invalid, so it can be shown and fixed.
    var pattern: String
    var action: ProxyAction

    init(pattern: String, action: ProxyAction) {
        self.pattern = pattern
        self.action = action
    }

    /// Tolerant: a missing pattern is blank, and an unknown or missing action is
    /// Proxy, the direction that never sends a site outside the VPN by mistake.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        pattern = (try? c.decodeIfPresent(String.self, forKey: .pattern)) ?? ""
        let raw = try? c.decodeIfPresent(String.self, forKey: .action)
        if let raw, let a = ProxyAction(rawValue: raw) {
            action = a
        } else {
            NSLog("AnywayConnect: proxy rule action '\(raw ?? "(missing)")' unknown; using proxy")
            action = .proxy
        }
    }
}

enum ProxyRules {
    /// `lanAccess.localProxy.rulesVersion`. Absent or lower means the rules are
    /// migrated from the mode's routing list on decode.
    static let currentVersion = 1
    /// The same limit as a routing list.
    static let maxRules = 512

    /// The text a rule is stored as: trimmed, as Settings and MCP trim list entries.
    static func typed(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespaces)
    }

    /// Why a pattern can't be used, or nil when it is valid.
    static func problem(_ pattern: String) -> SplitEntryError? {
        let t = typed(pattern)
        if case .failure(let e) = SplitTunnelRules.parse(t) {
            // The proxy sends these direct before reading any rule (decide()), so the
            // useful thing to say is that, not that the name is malformed.
            return isPlainName(t) ? .plainName : e
        }
        return nil
    }
    /// One label, with or without a wildcard prefix: "intranet", "*.intranet", "localhost".
    static func isPlainName(_ t: String) -> Bool {
        var n = t.lowercased()
        if n.hasPrefix("*.") { n.removeFirst(2) } else if n.hasPrefix(".") { n.removeFirst() }
        if n.hasSuffix(".") { n.removeLast() }
        guard !n.isEmpty, !n.contains("."), !n.contains("/"), !n.contains(":") else { return false }
        return n.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// The rules a profile saved before the rules existed starts with, so the proxy
    /// keeps deciding as its routing list did. Include: each listed entry goes through the proxy and
    /// the rest goes direct. Exclude: each exception goes direct and the rest through
    /// the proxy. Entries are trimmed, blank ones skipped, invalid ones kept verbatim,
    /// the order kept, and the list cut at maxRules.
    static func migrated(mode: SplitMode, exclude: [String], include: [String])
        -> (rules: [ProxyRule], defaultAction: ProxyAction) {
        let (list, action, fallback): ([String], ProxyAction, ProxyAction) = mode == .include
            ? (include, .proxy, .direct)
            : (exclude, .direct, .proxy)
        let rules = list.map(typed).filter { !$0.isEmpty }
            .prefix(maxRules)
            .map { ProxyRule(pattern: $0, action: action) }
        return (Array(rules), fallback)
    }

    // ── Helpers (private copies: SplitTunnelRules' are private and must not change) ──

    fileprivate static func networkMatcher(_ cidr: String) -> (base: UInt32, mask: UInt32)? {
        let parts = cidr.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let addr = SplitTunnelRules.ipv4Value(String(parts[0])),
              let len = prefixLength(String(parts[1])) else { return nil }
        let m = mask(len)
        return (addr & m, m)
    }

    private static func prefixLength(_ s: String) -> Int? {
        guard (1...2).contains(s.count), s.allSatisfy({ $0.isASCII && $0.isNumber }),
              let n = Int(s), (0...32).contains(n) else { return nil }
        return n
    }

    private static func mask(_ len: Int) -> UInt32 {
        len == 0 ? 0 : UInt32.max << UInt32(32 - len)
    }
}

/// What the proxy does with one CONNECT, and why (for the log).
struct ProxyDecision: Equatable {
    enum Reason: Equatable {
        /// A name without a dot, or localhost: always direct.
        case plainName
        /// The rule at this index (0-based) matched first.
        case rule(Int)
        case defaultAction
    }
    var action: ProxyAction
    var reason: Reason

    /// "rule 2", "default" or "plain name"; rules counted from 1, as listed.
    var reasonText: String {
        switch reason {
        case .plainName: return "plain name"
        case .rule(let i): return "rule \(i + 1)"
        case .defaultAction: return "default"
        }
    }
}

/// A profile's rules parsed once, so a CONNECT is decided without touching the config.
/// The app installs a new one on every save (AppDelegate.syncProxy), and the next
/// connection uses it.
struct ProxyRuleSet {
    private enum Matcher {
        case domain(String)
        case network(base: UInt32, mask: UInt32)
    }

    private let matchers: [(index: Int, matcher: Matcher, action: ProxyAction)]
    let defaultAction: ProxyAction

    /// Only the first maxRules rules count, and invalid ones are skipped, as Settings
    /// and MCP show them.
    init(rules: [ProxyRule], defaultAction: ProxyAction) {
        var m: [(Int, Matcher, ProxyAction)] = []
        for (i, rule) in rules.prefix(ProxyRules.maxRules).enumerated() {
            guard case .success(let entry) = SplitTunnelRules.parse(ProxyRules.typed(rule.pattern)) else { continue }
            switch entry {
            case .domain(let name, _):
                m.append((i, .domain(name), rule.action))
            case .cidr(let c):
                guard let n = ProxyRules.networkMatcher(c) else { continue }
                m.append((i, .network(base: n.base, mask: n.mask), rule.action))
            }
        }
        matchers = m
        self.defaultAction = defaultAction
    }

    /// Everything through the VPN: what the proxy does before the app gives it rules.
    static let allProxy = ProxyRuleSet(rules: [], defaultAction: .proxy)

    /// The requested host as the client sent it: a domain (socks5h) or an IPv4
    /// address. A name without a dot, and localhost, go direct before any rule. A
    /// domain rule matches the name and its subdomains. A network rule matches only an
    /// address the client sent as numbers: nothing is looked up to decide.
    func decide(_ host: String) -> ProxyDecision {
        var h = host.lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        if let ip = SplitTunnelRules.ipv4Value(h) {
            for (i, m, a) in matchers {
                if case .network(let base, let mask) = m, ip & mask == base {
                    return ProxyDecision(action: a, reason: .rule(i))
                }
            }
            return ProxyDecision(action: defaultAction, reason: .defaultAction)
        }
        if !h.contains(".") || h == "localhost" { return ProxyDecision(action: .direct, reason: .plainName) }
        for (i, m, a) in matchers {
            if case .domain(let name) = m, h == name || h.hasSuffix("." + name) {
                return ProxyDecision(action: a, reason: .rule(i))
            }
        }
        return ProxyDecision(action: defaultAction, reason: .defaultAction)
    }
}
