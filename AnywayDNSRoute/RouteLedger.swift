import Foundation
// ── RouteLedger: what the route owner holds, and what it should hold ─────────
//
// The pure half of the route owner: the ledger model, the desired set for a context
// and an input, the plan that turns one into the other, and the text format of
// /var/run/anyway-connect/routes.ledger. No I/O here; RouteOwner reads, writes and
// runs commands.
//
// One ledger entry per destination, carrying every owner of it: `static` (the user's
// list), `lan` (the local subnet kept on-link), `proxy` (the Local VPN proxy's
// scoped default), `egress` (the same scoped default, held for every Include-mode
// session so a socket bound to the utun, such as the app's VPN public-IP check, has a
// route) and `domain:<name>` (a listed domain answered with it). A
// destination that moves from one owner to another is an owner-set change on one
// entry and runs no route command, so there is no withdraw-then-adopt order left to
// get wrong.
//
// File grammar, strict, one record per line:
//
//   anyway-ledger 1
//   session <vpnpid> <tundev> <exclude|include>
//   route <dest> <form> <via> <iface> <forms> <owners>
//   added <dest> <unix-seconds> <recorded|adopted>
//
// `dest` is a masked `a.b.c.d/len`, or `default` for the scoped default only. `form`
// is `pair` (gateway route plus its -ifscope twin), `tunnel` (`-interface utunN`),
// `onlink` (unscoped `-interface <phys>`) or `scoped-default`. `via` is the physical
// gateway of a pair, `-` otherwise. `iface` is the physical interface of a pair or
// on-link route (never a tunnel) and the utun otherwise. `forms` is what was really
// added of a pair (`both|plain|scoped`), `-` otherwise. `owners` is a comma list of at
// least one owner. The header number only ever goes up, and a reader accepts exactly
// the versions it knows.
//
// `added` lines carry when each destination was first installed (Status ▸ Routes'
// Added column), `adopted` when that is only the time a restarted owner took the
// route over because no earlier time was recorded. They are optional and the last one
// for a destination wins. A reader that predates them counts each as a bad line and
// skips it, so the header stays at 1 and a downgrade still sweeps every route.

enum LedgerForm: String {
    case pair, tunnel, onlink
    case scopedDefault = "scoped-default"
}

enum RouteOwnerTag: Hashable {
    case `static`, lan, proxy, egress
    case domain(String)

    var text: String {
        switch self {
        case .static: return "static"
        case .lan: return "lan"
        case .proxy: return "proxy"
        case .egress: return "egress"
        case .domain(let name): return "domain:" + name
        }
    }

    init?(text: String) {
        switch text {
        case "static": self = .static
        case "lan": self = .lan
        case "proxy": self = .proxy
        case "egress": self = .egress
        default:
            guard text.hasPrefix("domain:") else { return nil }
            let name = String(text.dropFirst(7))
            guard SplitTunnelRules.isValidNormalizedDomain(name) else { return nil }
            self = .domain(name)
        }
    }

    var isDomain: Bool { if case .domain = self { return true }; return false }

    /// The order owners are written in: static, lan, proxy, egress, then domains by name.
    fileprivate var sortKey: String {
        switch self {
        case .static: return "0"
        case .lan: return "1"
        case .proxy: return "2"
        case .egress: return "25"
        case .domain(let name): return "3" + name
        }
    }
}

struct LedgerEntry: Equatable {
    var dest: String
    var form: LedgerForm
    /// The physical gateway of a pair; nil otherwise.
    var via: String?
    var iface: String
    /// What was really added of a pair; empty otherwise.
    var forms: PairForms
    var owners: Set<RouteOwnerTag>

    /// The same route in the table: form, gateway and interface. Owners and the forms
    /// of a pair may differ.
    func sameVariant(_ o: LedgerEntry) -> Bool {
        form == o.form && via == o.via && iface == o.iface
    }

    /// Only listed domains own it: the reply path's entry, re-added cheaply on the next
    /// answer rather than in bulk.
    var isDomainOnly: Bool { !owners.isEmpty && owners.allSatisfy(\.isDomain) }
}

/// When a destination was first installed, in whole seconds since 1970. `adopted`: a
/// restarted owner found no recorded time, so `at` is when it adopted the route.
struct RouteAdded: Equatable {
    var at: Int
    var adopted: Bool
}

struct LedgerSession: Equatable {
    var vpnpid: Int32
    var tundev: String
    var mode: SplitMode
}

/// Everything the desired set depends on besides the input: the session's tunnel and
/// the physical path.
struct RouteContext: Equatable {
    var mode: SplitMode
    var tundev: String
    var tunAddr: String
    var tunSubnet: String?
    var vpnGateway: String
    var vpnDNS: [String]
    var physIF: String
    /// nil only in Include mode, whose routes go into the tunnel.
    var physGW: String?
    var localSubnet: String?
    /// The server's includes minus its default, as `a.b.c.d/len`: vpnc-script's routes
    /// in Include mode, which the owner never adds or deletes.
    var serverInc: [String] = []
}

/// What the wrapper hands over: the user's routes, whether to keep the LAN on-link,
/// whether the proxy needs its scoped default, and the listed domains.
struct RouteInput: Equatable {
    var routes: [String]
    var lan: Bool
    var proxyRoute: Bool
    var domains: [String]
}

struct SkippedRoute: Equatable {
    var dest: String
    var reason: String
}

struct DesiredRoutes: Equatable {
    /// In the order they would be added: the LAN, the user's routes, the proxy's
    /// default, then the domain entries in ledger order.
    var entries: [LedgerEntry]
    var skipped: [SkippedRoute]
}

struct LedgerPlan {
    /// In ledger order; run newest first.
    var removes: [LedgerEntry] = []
    /// The old variant is deleted, then the new one added.
    var changes: [(old: LedgerEntry, new: LedgerEntry)] = []
    /// Same variant: no route command (owners may differ).
    var keeps: [(old: LedgerEntry, new: LedgerEntry)] = []
    var adds: [LedgerEntry] = []
}

struct ParsedLedger: Equatable {
    var session: LedgerSession
    /// One per destination, in the order first seen. A later line for the same variant
    /// replaces the owners (the last line wins) and adds its forms.
    var entries: [LedgerEntry]
    /// Another variant of a destination already in `entries`: a change cut off half-way.
    /// The sweep deletes it and the next reconcile removes it.
    var stale: [LedgerEntry]
    var badLines: Int
    /// The `added` lines, by destination, for destinations in `entries` or `stale` only.
    var added: [String: RouteAdded] = [:]
}

enum RouteLedger {
    static let header = "anyway-ledger 1"
    /// Checked by the reader before parse, and the only bound on a ledger's size. Lines
    /// are not counted: the reply path appends a line for every new owner and partial
    /// retry, so a ledger legitimately repeats destinations between two rewrites, and a
    /// line cap that refused it (and so had it unlinked) would leave a crash sweep
    /// nothing to delete. The writer keeps the file far below this: at most 512 static
    /// entries, the LAN, the proxy and 2000 domain entries, a stale variant for each at
    /// worst, and RouteOwner rewrites it once the appended lines reach the entry count.
    static let maxBytes = 4 * 1024 * 1024

    // ── Desired set ──────────────────────────────────────────────────────────

    /// The routes the owner should hold for `input` in `ctx`. `current` supplies the
    /// domain entries, which only the reply path creates: each is re-owned to the
    /// listed domains still covering one of its owners (`www.c.example` under
    /// `c.example`) and dropped when none does. A static or LAN form wins over a domain
    /// form for one destination, and the owners are merged.
    static func desired(ctx: RouteContext, input: RouteInput, current: [LedgerEntry]) -> DesiredRoutes {
        var out: [LedgerEntry] = []
        var index: [String: Int] = [:]
        var skipped: [SkippedRoute] = []
        func put(_ e: LedgerEntry) {
            if let i = index[e.dest] {
                out[i].owners.formUnion(e.owners)
            } else {
                index[e.dest] = out.count
                out.append(e)
            }
        }
        func onlink(_ dest: String, _ owner: RouteOwnerTag) -> LedgerEntry {
            LedgerEntry(dest: dest, form: .onlink, via: nil, iface: ctx.physIF, forms: [], owners: [owner])
        }
        func tunnel(_ dest: String, _ owners: Set<RouteOwnerTag>) -> LedgerEntry {
            LedgerEntry(dest: dest, form: .tunnel, via: nil, iface: ctx.tundev, forms: [], owners: owners)
        }

        if input.lan {
            if let ls = ctx.localSubnet.flatMap(RouteDest.masked) {
                put(onlink(ls, .lan))
            } else {
                skipped.append(SkippedRoute(dest: "lan", reason: "no local subnet"))
            }
        }

        let serverOwned = Set(ctx.serverInc + ctx.vpnDNS.map { $0 + "/32" })
        for raw in input.routes {
            guard let dest = RouteDest.masked(raw) else {
                skipped.append(SkippedRoute(dest: raw, reason: "not an IPv4 address or network"))
                continue
            }
            // Never route the VPN gateway: into the tunnel it loops the tunnel itself,
            // and around it, it is vpnc-script's pinned route. A range merely containing
            // it is kept; the gateway's own /32 still wins by longest-prefix match.
            if dest == ctx.vpnGateway + "/32" {
                skipped.append(SkippedRoute(dest: dest, reason: "the VPN gateway"))
                continue
            }
            switch ctx.mode {
            case .include:
                if dest.hasSuffix("/0") {
                    skipped.append(SkippedRoute(dest: dest, reason: "a default route"))
                    continue
                }
                // Neither the server's includes nor the VPN DNS /32s are the user's:
                // vpnc-script installed them, and a user entry equal to one only
                // duplicates it.
                if serverOwned.contains(dest) {
                    skipped.append(SkippedRoute(dest: dest, reason: "server-owned"))
                    continue
                }
                // Include routes inside the LAN are not filtered: that would make the
                // routes depend on the LAN. A broader include loses to the on-link route
                // by longest-prefix match, an equal one fails with "File exists", and a
                // narrower one sends those neighbours through the VPN, which is what the
                // user listed.
                put(tunnel(dest, [.static]))
            case .exclude:
                // An exception inside the local subnet is a neighbour, not something to
                // route through the router. Sending it via the gateway is what made LAN
                // peers unreachable.
                if let ls = ctx.localSubnet, RouteDest.contains(ls, dest) {
                    put(onlink(dest, .static))
                } else if let gw = ctx.physGW {
                    put(LedgerEntry(dest: dest, form: .pair, via: gw, iface: ctx.physIF, forms: .both, owners: [.static]))
                } else {
                    skipped.append(SkippedRoute(dest: dest, reason: "no physical gateway"))
                }
            }
        }

        // The utun's scoped default has two owners. The Local VPN proxy asks for it
        // (conf proxy_route) in either mode when the default is physical. Include mode
        // always holds it (egress): its default stays physical, so without it a socket
        // bound to the utun has no route at all, and the app's public-IP check of the
        // VPN's address fails with "Network is down". The route only serves bound
        // sockets; the system default stays on the physical interface. Turning the proxy
        // on or off in Include mode then only edits the owners column.
        var scopedOwners: Set<RouteOwnerTag> = []
        if input.proxyRoute { scopedOwners.insert(.proxy) }
        if ctx.mode == .include { scopedOwners.insert(.egress) }
        if !scopedOwners.isEmpty {
            put(LedgerEntry(dest: "default", form: .scopedDefault, via: nil, iface: ctx.tundev, forms: [],
                            owners: scopedOwners))
        }

        let listed = Set(input.domains)
        for e in current {
            let names = e.owners.compactMap { tag -> String? in
                if case .domain(let n) = tag { return n }
                return nil
            }
            guard !names.isEmpty else { continue }
            let still = Set(names.compactMap { SplitTunnelRules.domainMatches($0, listed) })
            guard !still.isEmpty else { continue }
            let tags = Set(still.map { RouteOwnerTag.domain($0) })
            if let i = index[e.dest] {
                out[i].owners.formUnion(tags)
                continue
            }
            // Only the reply path makes domain entries, and only /32s. The guard runs
            // again in the new context: after a network change an answer may sit inside
            // the new LAN, where a gateway /32 would blackhole a peer.
            guard e.dest.hasSuffix("/32"),
                  RouteRules.domainGuard(String(e.dest.dropLast(3)), ctx: ctx) == nil else { continue }
            switch ctx.mode {
            case .include:
                put(tunnel(e.dest, tags))
            case .exclude:
                guard let gw = ctx.physGW else { continue }
                put(LedgerEntry(dest: e.dest, form: .pair, via: gw, iface: ctx.physIF, forms: .both, owners: tags))
            }
        }
        return DesiredRoutes(entries: out, skipped: skipped)
    }

    // ── Plan ─────────────────────────────────────────────────────────────────

    /// How to get from `current` to `want`. A destination recorded once is kept (same
    /// variant) or changed; one recorded with several variants (a change cut off
    /// half-way) has every variant removed and is added again after the removes, so a
    /// delete of the stale variant can never take the wanted one's -ifscope twin.
    static func plan(current: [LedgerEntry], want: [LedgerEntry]) -> LedgerPlan {
        var count: [String: Int] = [:]
        for e in current { count[e.dest, default: 0] += 1 }
        var wantBy: [String: LedgerEntry] = [:]
        for w in want where wantBy[w.dest] == nil { wantBy[w.dest] = w }
        var p = LedgerPlan()
        for e in current {
            if let w = wantBy[e.dest], count[e.dest] == 1 {
                if e.sameVariant(w) { p.keeps.append((e, w)) } else { p.changes.append((e, w)) }
            } else {
                p.removes.append(e)
            }
        }
        for w in want where count[w.dest, default: 0] != 1 { p.adds.append(w) }
        return p
    }

    // ── Text format ──────────────────────────────────────────────────────────

    /// The route lines, then one `added` line per destination of `entries` that has a
    /// time in `added`.
    static func encode(session: LedgerSession, entries: [LedgerEntry], added: [String: RouteAdded] = [:]) -> String {
        var text = header + "\n"
        text += "session \(session.vpnpid) \(session.tundev) \(session.mode.rawValue)\n"
        for e in entries { text += line(e) + "\n" }
        var seen = Set<String>()
        for e in entries where seen.insert(e.dest).inserted {
            if let a = added[e.dest] { text += addedLine(e.dest, a) + "\n" }
        }
        return text
    }

    static func addedLine(_ dest: String, _ a: RouteAdded) -> String {
        "added \(dest) \(a.at) \(a.adopted ? "adopted" : "recorded")"
    }

    static func line(_ e: LedgerEntry) -> String {
        let forms: String
        if e.form == .pair {
            forms = e.forms == .both ? "both" : e.forms == .plain ? "plain" : "scoped"
        } else {
            forms = "-"
        }
        return "route \(e.dest) \(e.form.rawValue) \(e.via ?? "-") \(e.iface) \(forms) \(ownersText(e.owners))"
    }

    /// The owners column: static, lan, proxy, then domains by name, comma-separated.
    static func ownersText(_ owners: Set<RouteOwnerTag>) -> String {
        owners.sorted { $0.sortKey < $1.sortKey }.map(\.text).joined(separator: ",")
    }

    /// nil for a wrong header, an unknown version or a bad session line: the whole file
    /// is refused. A bad route line is counted and skipped; the rest still count.
    /// Duplicate lines are expected (appends between rewrites) and merged per variant:
    /// the last line's owners win, because every append writes the entry's whole owner
    /// set, and the forms are unioned, so the sweep deletes everything any line said was
    /// added (a delete that finds nothing is harmless). Another variant of a destination
    /// is kept apart as stale, never merged and never dropped.
    static func parse(_ text: String) -> ParsedLedger? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        guard lines.count >= 2, lines[0] == header, let session = parseSession(lines[1]) else { return nil }
        var entries: [LedgerEntry] = []
        var index: [String: Int] = [:]
        var stale: [LedgerEntry] = []
        var staleIndex: [String: [Int]] = [:]
        var bad = 0
        var added: [String: RouteAdded] = [:]
        for raw in lines.dropFirst(2) {
            if raw.hasPrefix("added ") {
                guard let (dest, a) = parseAdded(raw) else { bad += 1; continue }
                added[dest] = a
                continue
            }
            guard let e = parseRoute(raw) else { bad += 1; continue }
            if let i = index[e.dest] {
                if entries[i].sameVariant(e) {
                    entries[i].forms.formUnion(e.forms)
                    entries[i].owners = e.owners
                } else if let j = staleIndex[e.dest]?.first(where: { stale[$0].sameVariant(e) }) {
                    stale[j].forms.formUnion(e.forms)
                    stale[j].owners = e.owners
                } else {
                    staleIndex[e.dest, default: []].append(stale.count)
                    stale.append(e)
                }
            } else {
                index[e.dest] = entries.count
                entries.append(e)
            }
        }
        return ParsedLedger(session: session, entries: entries, stale: stale, badLines: bad,
                            added: added.filter { index[$0.key] != nil })
    }

    private static func parseAdded(_ s: String) -> (String, RouteAdded)? {
        let f = s.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard f.count == 4, f[0] == "added", f[1] == "default" || RouteDest.masked(f[1]) == f[1],
              (1...12).contains(f[2].utf8.count), f[2].utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let at = Int(f[2]), f[3] == "recorded" || f[3] == "adopted" else { return nil }
        return (f[1], RouteAdded(at: at, adopted: f[3] == "adopted"))
    }

    private static func parseSession(_ s: String) -> LedgerSession? {
        let f = s.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard f.count == 4, f[0] == "session",
              (1...5).contains(f[1].utf8.count), f[1].utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let pid = Int32(f[1]), (2...99999).contains(pid),
              DNSRouteConfig.isUtun(f[2]), let mode = SplitMode(rawValue: f[3]) else { return nil }
        return LedgerSession(vpnpid: pid, tundev: f[2], mode: mode)
    }

    private static func parseRoute(_ s: String) -> LedgerEntry? {
        let f = s.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard f.count == 7, f[0] == "route", let form = LedgerForm(rawValue: f[2]) else { return nil }
        let dest = f[1]
        if form == .scopedDefault {
            guard dest == "default" else { return nil }
        } else {
            guard RouteDest.masked(dest) == dest else { return nil }
        }
        var via: String?
        if form == .pair {
            guard PrivilegedValidation.isValidIPv4(f[3]) else { return nil }
            via = f[3]
        } else {
            guard f[3] == "-" else { return nil }
        }
        let iface = f[4]
        switch form {
        case .pair, .onlink:
            // Never mistake a tunnel for the physical path.
            guard PrivilegedValidation.isValidInterface(iface), !DNSRouteConfig.isTunnelInterface(iface) else { return nil }
        case .tunnel, .scopedDefault:
            guard DNSRouteConfig.isUtun(iface) else { return nil }
        }
        var forms: PairForms = []
        if form == .pair {
            switch f[5] {
            case "both": forms = .both
            case "plain": forms = .plain
            case "scoped": forms = .scoped
            default: return nil
            }
        } else {
            guard f[5] == "-" else { return nil }
        }
        let tags = f[6].split(separator: ",", omittingEmptySubsequences: false).map { RouteOwnerTag(text: String($0)) }
        guard !tags.isEmpty, !tags.contains(where: { $0 == nil }) else { return nil }
        return LedgerEntry(dest: dest, form: form, via: via, iface: iface, forms: forms, owners: Set(tags.compactMap { $0 }))
    }
}

// ── routes.view: what the app may read of the ledger ─────────────────────────
//
// The ledger stays root 0600. /var/run/anyway-connect/routes.view (root 0644) is the
// part of it the app shows in Status ▸ Routes and the Routing tab: each destination,
// its owners and the names whose answers produced it. Nothing in it is more than
// `netstat -rn` already shows (the destinations) plus the listed domains and the names
// looked up under them; no gateway, form or token. Rewritten after every reconcile and,
// coalesced, after replies that change it, at most once per RouteOwner.viewMinInterval.
// The names are in memory only, so an owner that adopted a ledger after a restart lists
// none until the next answers.
//
//   anyway-routes 1
//   session <vpnpid> <tundev> <exclude|include>
//   route <dest> <owners> <names|->
//   time <dest> <added|-> <recorded|adopted|-> <answered|->
//
// `dest` and `owners` as in the ledger. `names` is a comma list of normalised names,
// each under one of the entry's domain owners, at most namesPerRoute of them; `-` for
// none. An older forwarder writes no such file.
//
// A `time` line follows its route line when the owner knows a time: `added` (seconds
// since 1970) and its kind as in the ledger's `added` lines, and `answered`, the last
// DNS answer that confirmed the address for a listed domain (in memory only, so `-`
// after a restart until the next answer). An app that predates them skips the line as
// a bad one; the route lines keep their four fields.
enum RouteView {
    static let header = "anyway-routes 1"
    static let file = "routes.view"
    static let namesPerRoute = 8
    /// The ledger's bound: without names the view is a subset of the ledger's columns.
    static let maxBytes = RouteLedger.maxBytes

    /// One line per destination, in ledger order; a stale variant's owners merge into
    /// the first. Names not under one of the entry's domain owners are left out. When
    /// the names would take the file past maxBytes it is written without them.
    static func encode(session: LedgerSession, entries: [LedgerEntry], names: [String: [String]],
                       added: [String: RouteAdded] = [:], answered: [String: Int] = [:]) -> String {
        var order: [String] = []
        var owners: [String: Set<RouteOwnerTag>] = [:]
        for e in entries {
            if owners[e.dest] == nil { order.append(e.dest) }
            owners[e.dest, default: []].formUnion(e.owners)
        }
        func text(withNames: Bool) -> String {
            var out = header + "\n" + "session \(session.vpnpid) \(session.tundev) \(session.mode.rawValue)\n"
            for dest in order {
                let o = owners[dest] ?? []
                var shown: [String] = []
                if withNames {
                    let domains = Set(o.compactMap { tag -> String? in
                        if case .domain(let d) = tag { return d }
                        return nil
                    })
                    for n in names[dest] ?? [] where shown.count < namesPerRoute && !shown.contains(n)
                        && SplitTunnelRules.isValidNormalizedDomain(n)
                        && SplitTunnelRules.domainMatches(n, domains) != nil {
                        shown.append(n)
                    }
                }
                out += "route \(dest) \(RouteLedger.ownersText(o)) \(shown.isEmpty ? "-" : shown.joined(separator: ","))\n"
                if let t = timeLine(dest, added: added[dest], answered: answered[dest]) { out += t + "\n" }
            }
            return out
        }
        let full = text(withNames: true)
        return full.utf8.count <= maxBytes ? full : text(withNames: false)
    }

    /// nil when neither time is known.
    static func timeLine(_ dest: String, added: RouteAdded?, answered: Int?) -> String? {
        guard added != nil || answered != nil else { return nil }
        let a = added.map { "\($0.at) \($0.adopted ? "adopted" : "recorded")" } ?? "- -"
        return "time \(dest) \(a) \(answered.map(String.init) ?? "-")"
    }

    /// A query name as the view records it: lowercased, without the root dot, and only
    /// a valid normalised domain; nil otherwise.
    static func normalisedName(_ qname: String) -> String? {
        var n = qname.lowercased()
        if n.hasSuffix(".") { n.removeLast() }
        return SplitTunnelRules.isValidNormalizedDomain(n) ? n : nil
    }
}
