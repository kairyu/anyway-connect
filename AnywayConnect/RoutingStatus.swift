import Foundation

// ── Routing status: what is actually in place for the connected session ─────
//
// The per-entry status icons on Settings ▸ Profiles ▸ Routing, the notice on its Split
// tunnel line and the Status window's Routes and Server Routes tabs are all made here,
// from what the app can read without privileges:
//
//   the session and server-routes files  (root 0644, ServerRoutes)
//   dnsroute.ack                         (root 0644): the route owner's last answer
//   routes.view                          (root 0644): the routes the owner holds, their
//                                        owners and the names looked up (RouteViewReport)
//   split-live.json                      (user 0600): what was last applied (LiveSplit.Record)
//   openconnect.log                      (user): the forwarder's "pre-route" lines
//   `netstat -rn -f inet`                (any user): every route the kernel has
//   the live-update view                 (MCPRoutingTools.liveView)
//
// routes.ledger, split.state and dnsroute.conf stay root 0600. Which listed domain owns
// a given /32, and the names behind it, come from routes.view; an older forwarder
// writes none, and its routes are listed with the owner "Listed domain". Nothing here
// asks the root side for anything.
//
// Foundation only, no AppKit: test/test-routing-status.sh compiles it with literal
// fixtures. The icons for each kind are chosen by the Settings pane.

// ── The kernel's routing table ───────────────────────────────────────────────

struct KernelRoute: Equatable {
    /// Always "a.b.c.d/len" with the host bits cleared; `default` is "0.0.0.0/0".
    var destination: String
    var gateway: String
    var flags: String
    var netif: String

    /// Scoped (flag I): used only by sockets bound to `netif`, so it never decides
    /// where ordinary traffic goes.
    var isScoped: Bool { flags.contains("I") }
}

enum KernelRoutes {
    static let netstatPath = "/usr/sbin/netstat"
    static let maxOutputBytes = 1 << 20

    /// The IPv4 rows of `netstat -rn -f inet`. Headers, IPv6 rows, names with a `%`
    /// scope and link-layer (flag L) entries, which are ARP cache rather than routes,
    /// are skipped, and so is any row whose destination doesn't read as IPv4.
    ///
    /// netstat shortens destinations: `default`, `10.0.1/24` (trailing zero octets
    /// dropped), a host as a bare address with flag H, and a classful network as its
    /// leading octets (`169.254` is 169.254.0.0/16).
    static func parse(_ netstat: String) -> [KernelRoute] {
        var out: [KernelRoute] = []
        var inIPv4 = true
        for line in netstat.split(whereSeparator: { $0.isNewline }) {
            let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let first = f.first else { continue }
            if first == "Internet:" { inIPv4 = true; continue }
            if first == "Internet6:" { inIPv4 = false; continue }
            guard inIPv4, f.count >= 4, first != "Destination", first != "Routing" else { continue }
            let flags = f[2]
            guard !flags.contains("L"), !first.contains("%"), !first.contains(":"),
                  let dest = normalise(first, host: flags.contains("H")) else { continue }
            out.append(KernelRoute(destination: dest, gateway: f[1], flags: flags, netif: f[3]))
        }
        return out
    }

    private static func normalise(_ s: String, host: Bool) -> String? {
        if s == "default" { return "0.0.0.0/0" }
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(octets.count) else { return nil }
        var v: UInt32 = 0
        for i in 0..<4 {
            var n: UInt32 = 0
            if i < octets.count {
                let o = octets[i]
                guard (1...3).contains(o.count), o.allSatisfy({ $0.isASCII && $0.isNumber }),
                      let x = UInt32(o), x <= 255 else { return nil }
                n = x
            }
            v = (v << 8) | n
        }
        let len: Int
        if parts.count == 2 {
            guard (1...2).contains(parts[1].count), parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
                  let l = Int(parts[1]), l <= 32 else { return nil }
            len = l
        } else if host {
            guard octets.count == 4 else { return nil }
            len = 32
        } else {
            len = octets.count * 8
        }
        return "\(SplitTunnelRules.dotted(v & IPv4Net.mask(len)))/\(len)"
    }

    /// The table now, or nil when netstat couldn't be run, didn't finish within
    /// `timeout`, failed, or wrote more than maxOutputBytes (a torn table would read
    /// as missing routes).
    static func read(timeout: TimeInterval = 2) -> [KernelRoute]? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: netstatPath)
        p.arguments = ["-rn", "-f", "inet"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { return nil }
        final class Box { var data = Data(); var over = false }
        let box = Box()
        let readDone = DispatchSemaphore(value: 0)
        let handle = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                if box.data.count + chunk.count > maxOutputBytes { box.over = true; break }
                box.data.append(chunk)
            }
            readDone.signal()
        }
        guard readDone.wait(timeout: .now() + timeout) == .success, !box.over else {
            p.terminate()
            return nil
        }
        guard exited.wait(timeout: .now() + timeout) == .success, p.terminationStatus == 0,
              let text = String(data: box.data, encoding: .utf8) else {
            p.terminate()
            return nil
        }
        return parse(text)
    }

    /// The route ordinary traffic to `address` takes: the longest unscoped prefix that
    /// contains it.
    static func lookup(_ address: UInt32, in routes: [KernelRoute]) -> KernelRoute? {
        var best: (KernelRoute, Int)?
        for r in routes where !r.isScoped {
            guard let n = IPv4Net(r.destination), n.contains(address) else { continue }
            if best == nil || n.len > best!.1 { best = (r, n.len) }
        }
        return best?.0
    }
}

/// An IPv4 network for containment checks. Written here on SplitTunnelRules.ipv4Value
/// rather than added to SplitTunnelRules, which is compiled into the root binaries.
struct IPv4Net: Equatable {
    var addr: UInt32
    var len: Int

    /// "a.b.c.d/len" or a bare "a.b.c.d" (a /32).
    init?(_ s: String) {
        let p = s.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(p.count), let a = SplitTunnelRules.ipv4Value(String(p[0])) else { return nil }
        var l = 32
        if p.count == 2 {
            guard (1...2).contains(p[1].count), p[1].allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(p[1]), n <= 32 else { return nil }
            l = n
        }
        addr = a & Self.mask(l)
        len = l
    }

    static func mask(_ len: Int) -> UInt32 { len == 0 ? 0 : UInt32.max << UInt32(32 - len) }

    func contains(_ address: UInt32) -> Bool { address & Self.mask(len) == addr }
    /// `other` lies wholly inside this network.
    func contains(_ other: IPv4Net) -> Bool { len <= other.len && contains(other.addr) }
    func overlaps(_ other: IPv4Net) -> Bool { contains(other) || other.contains(self) }
}

// ── The route owner's last answer ────────────────────────────────────────────

/// /var/run/anyway-connect/dnsroute.ack (root 0644), the route owner's answer to the
/// wrapper's last dnsroute.conf:
///
///   anyway-ack 1
///   token <digits>
///   status accepted|ok|refused|stopping
///   dns off|running|failed
///   proxy_route 0|1
///   routes <held> <failed>
struct RouteOwnerAck: Equatable {
    enum Status: String { case accepted, ok, refused, stopping }
    var status: Status
    var dns: DNSRouteState
    var proxyRoute: Bool
    /// The routes the owner holds after its last reconcile, and those it couldn't add.
    var held: Int
    var failed: Int

    static let file = "dnsroute.ack"
    static let maxBytes = 4 * 1024

    /// Strict: the header first, then every key exactly once with a valid value.
    static func parse(_ text: String) -> RouteOwnerAck? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last == "" { lines.removeLast() }
        guard lines.first == "anyway-ack 1" else { return nil }
        var seen = Set<String>()
        var status: Status?, dns: DNSRouteState?, proxy: Bool?, held: Int?, failed: Int?, token = false
        for line in lines.dropFirst() {
            let f = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard let key = f.first, !f.contains(""), seen.insert(key).inserted else { return nil }
            let v = Array(f.dropFirst())
            switch key {
            case "token":
                guard v.count == 1, count(v[0]) != nil else { return nil }
                token = true
            case "status":
                guard v.count == 1, let s = Status(rawValue: v[0]) else { return nil }
                status = s
            case "dns":
                guard v.count == 1, let d = DNSRouteState(rawValue: v[0]) else { return nil }
                dns = d
            case "proxy_route":
                guard v.count == 1, v[0] == "0" || v[0] == "1" else { return nil }
                proxy = v[0] == "1"
            case "routes":
                guard v.count == 2, let h = count(v[0]), let x = count(v[1]) else { return nil }
                held = h
                failed = x
            default:
                return nil
            }
        }
        guard token, let status, let dns, let proxy, let held, let failed else { return nil }
        return RouteOwnerAck(status: status, dns: dns, proxyRoute: proxy, held: held, failed: failed)
    }

    static func load(dir: String = "/var/run/anyway-connect", owner: uid_t = 0) -> RouteOwnerAck? {
        ServerRoutes.readSafely(dir + "/" + file, owner: owner, cap: maxBytes).flatMap(parse)
    }

    private static func count(_ s: String) -> Int? {
        guard (1...18).contains(s.count), s.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
        return Int(s)
    }
}

// ── The forwarder's pre-route lines ──────────────────────────────────────────

enum PreRouteLog {
    private static let marker = "[anyway-dns] pre-route "

    /// For each domain, the address count on its latest
    /// `[anyway-dns] pre-route <domain>: <n> addresses …` line. The log is truncated at
    /// every connect, so this is the session's. Summary lines (`pre-route (why): …`)
    /// and anything that isn't a normalised domain are skipped.
    static func addressCounts(_ log: String) -> [String: Int] {
        var out: [String: Int] = [:]
        for line in log.split(whereSeparator: { $0.isNewline }) {
            guard let r = line.range(of: marker) else { continue }
            let rest = line[r.upperBound...]
            guard let colon = rest.range(of: ": ") else { continue }
            let name = String(rest[..<colon.lowerBound])
            guard SplitTunnelRules.isValidNormalizedDomain(name) else { continue }
            let tail = rest[colon.upperBound...].split(separator: " ", maxSplits: 2)
            guard tail.count >= 2, tail[1] == "addresses" || tail[1] == "addresses," || tail[1] == "address",
                  tail[0].count <= 9, tail[0].allSatisfy({ $0.isASCII && $0.isNumber }),
                  let n = Int(tail[0]) else { continue }
            out[name] = n
        }
        return out
    }
}

// ── Everything read for one session ──────────────────────────────────────────

/// Gathered by the app off the main thread (AppDelegate.refreshRoutingInputs).
struct RoutingLiveInputs: Equatable {
    /// What was last applied (split-live.json); nil for a session started before
    /// live updates.
    var record: LiveSplit.Record?
    var session: SplitSession?
    /// Only when its session is still alive.
    var serverRoutes: ServerRoutesReport?
    var ack: RouteOwnerAck?
    /// nil when netstat couldn't be read: nothing is then judged against the kernel.
    var kernel: [KernelRoute]?
    /// PreRouteLog.addressCounts over the session's log.
    var preRoute: [String: Int] = [:]
    /// RouteOwnerProbe.alive().
    var ownerAlive: Bool = false
    /// RouteViewReport.load(); nil from an older forwarder.
    var view: RouteViewReport? = nil

    /// The view, only when it is this session's.
    var currentView: RouteViewReport? {
        guard let view, let session, view.describes(session) else { return nil }
        return view
    }
}

// ── One status per list entry ────────────────────────────────────────────────

struct EntryStatus: Equatable {
    /// Highest priority first, as entryStatuses checks them.
    enum Kind: String, CaseIterable {
        case invalid
        case warning
        /// Nothing to say: not connected, or connected with another profile.
        case none
        case failed
        case needsReconnect = "needs_reconnect"
        case pending
        case notRouted = "not_routed"
        case serverOverlap = "server_overlap"
        case active
    }
    var kind: Kind
    /// The tooltip; "" for none.
    var detail: String
    /// The routes behind an active entry, when known: 1 for a network, the
    /// connect-time lookup's count for an Exclude host name, the routes the domain
    /// holds (routes.view), or without a view the latest pre-route count.
    var routes: Int?

    static let noStatus = EntryStatus(kind: .none, detail: "", routes: nil)
}

/// The Split tunnel line's badge: a short title beside the icon, the reason in its
/// tooltip.
struct SplitLineNotice: Equatable {
    enum Kind: String {
        /// The privileged files are outdated.
        case update
        /// The live update was refused.
        case notApplied
        /// The change waits for the next connect.
        case reconnect
    }
    var kind: Kind
    var detail: String
    var title: String {
        switch kind {
        case .update: return "Update required"
        case .notApplied: return "Not applied"
        case .reconnect: return "Reconnect required"
        }
    }
}

/// A list entry removed while connected, shown as Removing… until the live update
/// that drops it has finished (Settings ▸ Profiles ▸ Routing).
struct PendingRemoval: Equatable {
    var entry: String
    /// Its row in the list when it was removed; it is shown there again.
    var index: Int
    var profileID: String
    var mode: SplitMode
    /// The saved-change count the removal was written at (LiveOutcomeLog.changeSeq).
    var seq: Int
}

enum RemovalPhase: Equatable {
    /// The update is on its way, or being retried.
    case removing
    /// It didn't go live: the row stays, with this status.
    case failed(EntryStatus)
    /// Gone from the VPN, or nothing left to wait for: the row goes.
    case done
}

enum RoutingStatus {
    static let ownerDownText = "Your routing list isn't applied: the route owner didn't start. See Status."
    static let domainRoutingDownText = "Domain routing isn't running."
    static let notAppliedText = "Not applied to the connected VPN; it takes effect when you reconnect."
    static let pendingText = "Being applied to the connected VPN…"
    static let connectingText = "Connecting; applied when the VPN is up."
    static let includeNeedsUpdateText = "Include mode needs updated privileged files. Click Update in Settings ▸ General."
    static let domainsNeedUpdateText = "Domain routing needs updated privileged files; host names are only looked up "
        + "at connect time."

    static func invalidText(_ e: SplitEntryError) -> String {
        var m = e.message
        while m.hasSuffix(".") { m.removeLast() }
        return "Not a valid entry: \(m). It is skipped at connect."
    }

    static func resolverText(_ domain: String, file: String) -> String {
        "\(domain) is handled by /etc/resolver/\(file), so it isn't routed by name."
    }

    /// The /etc/resolver file that takes `domain` away from the forwarder: one named
    /// like the domain or under it sends those names to its own server. Dot files are
    /// not resolver configurations.
    static func resolverFile(for domain: String, in files: [String]) -> String? {
        files.filter { !$0.hasPrefix(".") }.map { $0.lowercased() }.sorted()
            .first { SplitTunnelRules.domainMatches($0, [domain]) != nil }
    }

    /// One status per entry of `list`, in order.
    ///
    /// - Parameters:
    ///   - live: the live-update view for the profile shown (MCPRoutingTools.liveView).
    ///   - inputs: the connected session's files; nil when none were read.
    ///   - resolverFiles: the names in /etc/resolver.
    ///   - supportCurrent: PrivilegedInstaller.splitTunnelSupportCurrent().
    ///   - profileID: the profile shown. When given, a record of another profile's
    ///     session counts as not connected with this one, whatever `live` says (it
    ///     says pending for any profile while a change is being evaluated).
    static func entryStatuses(list: [String], mode: SplitMode, live: MCPLiveStatus.Outcome,
                              inputs: RoutingLiveInputs?, resolverFiles: [String],
                              supportCurrent: Bool, profileID: String? = nil) -> [EntryStatus] {
        let connected: Bool = {
            switch live.state {
            case .notConnected, .otherProfile: return false
            default: break
            }
            if let profileID, let rid = inputs?.record?.profileID, rid != profileID { return false }
            return true
        }()
        // What the record says was applied, for this mode only: after a mode switch
        // nothing in the selected mode's list is.
        let record = inputs?.record.flatMap { $0.mode == mode ? $0 : nil }
        let knowsApplied = inputs?.record != nil
        let session = inputs?.session
        let ownerDown = session?.routeOwner == false
        // A session that started with an owner and has lost it routes no domain until
        // the app's forced resend restarts it.
        let ownerLost = session?.routeOwner == true && inputs?.ownerAlive == false
        let dnsFailed = session?.dnsroute == .failed || inputs?.ack?.dns == .failed
        let dnsRunning = (inputs?.ack?.dns ?? session?.dnsroute) == .running
        let retry = live.willRetry ? " Retrying in \(Int(LiveSplit.retryDelay)) s." : ""

        return list.map { raw in
            let entry: SplitEntry
            switch SplitTunnelRules.parse(raw) {
            case .failure(let e): return EntryStatus(kind: .invalid, detail: invalidText(e), routes: nil)
            case .success(let e): entry = e
            }
            if case .domain(let name, _) = entry, let f = resolverFile(for: name, in: resolverFiles) {
                return EntryStatus(kind: .warning, detail: resolverText(name, file: f), routes: nil)
            }
            guard connected else { return .noStatus }

            var byName = false, hostCount = 0
            let applied: Bool
            switch entry {
            case .cidr(let c):
                applied = record?.routes.contains(c) ?? false
            case .domain(let name, let wildcard):
                byName = record?.domains.contains(name) ?? false
                if mode == .exclude && !wildcard { hostCount = record?.hostRoutes[name]?.count ?? 0 }
                applied = byName || hostCount > 0
            }

            if ownerDown { return EntryStatus(kind: .failed, detail: ownerDownText, routes: nil) }
            if byName && hostCount == 0 && (dnsFailed || ownerLost) {
                return EntryStatus(kind: .failed, detail: domainRoutingDownText, routes: nil)
            }
            if live.state == .refused && !applied {
                return EntryStatus(kind: .failed, detail: live.message + retry, routes: nil)
            }
            if case .cidr(let c) = entry, applied, let problem = pathProblem(c, mode: mode, inputs: inputs) {
                return EntryStatus(kind: .failed, detail: problem, routes: nil)
            }
            if !applied {
                switch live.state {
                case .needsReconnect:
                    return EntryStatus(kind: .needsReconnect, detail: notAppliedText + " " + live.message, routes: nil)
                case .pending:
                    return EntryStatus(kind: .pending, detail: live.message == connectingText ? connectingText
                                                                                              : pendingText, routes: nil)
                case .applied, .upToDate:
                    // Without a record nothing is known to be missing.
                    guard knowsApplied else { return .noStatus }
                    return EntryStatus(kind: .needsReconnect, detail: notAppliedText, routes: nil)
                default:
                    return .noStatus
                }
            }

            switch entry {
            case .cidr(let c):
                if let overlap = serverOverlap(c, mode: mode, report: inputs?.serverRoutes) {
                    return EntryStatus(kind: .serverOverlap, detail: overlap, routes: 1)
                }
                let path = mode == .include ? "through the VPN" : "direct"
                return EntryStatus(kind: .active, detail: "Active: 1 route \(path).", routes: 1)
            case .domain(let name, _):
                if hostCount > 0 {
                    return EntryStatus(kind: .active, detail: "Active: \(plural(hostCount, "route")) from the "
                        + "connect-time lookup.", routes: hostCount)
                }
                let path = mode == .include ? "through the VPN" : "direct"
                // The owner's view: every route held for the domain, whichever name
                // under it was looked up (a wildcard's apex often has no address).
                if let view = inputs?.currentView {
                    let held = view.held(by: name)
                    if !held.routes.isEmpty {
                        var text = "Active: \(plural(held.routes.count, "route")) \(path)"
                        if !held.names.isEmpty { text += " from " + someNames(held.names) }
                        text += ". Other names under \(name) are routed as they are looked up."
                        return EntryStatus(kind: .active, detail: text + " " + LiveSplit.openConnectionsHint,
                                           routes: held.routes.count)
                    }
                    if !ownerLost, dnsRunning {
                        return EntryStatus(kind: .notRouted, detail: "No answer for \(name) or a name under it has "
                            + "been routed yet; it is routed when something looks it up.", routes: 0)
                    }
                }
                // No view (an older forwarder): only the lookup of the name itself when
                // it was applied is known, and no address there says nothing about the
                // names under it.
                let found = inputs?.preRoute[name]
                var text = "Active: routed \(path) as it is looked up."
                if let found {
                    text += found > 0 ? " The lookup when it was applied found \(plural(found, "address"))."
                        : " \(name) itself had no address when it was applied; names under it are routed as "
                        + "they are looked up."
                }
                return EntryStatus(kind: .active, detail: text + " " + LiveSplit.openConnectionsHint,
                                   routes: found.flatMap { $0 > 0 ? $0 : nil })
            }
        }
    }

    /// Why an applied network isn't where it should be in the kernel, or nil when it
    /// is, or when there is no table or session to judge by.
    static func pathProblem(_ cidr: String, mode: SplitMode, inputs: RoutingLiveInputs?) -> String? {
        guard let kernel = inputs?.kernel, let tun = inputs?.session?.tundev,
              let net = IPv4Net(cidr) else { return nil }
        let wantVPN = mode == .include
        let onPath = { (r: KernelRoute) in (r.netif == tun) == wantVPN }
        if kernel.contains(where: { !$0.isScoped && $0.destination == cidr && onPath($0) }) { return nil }
        let expected = wantVPN ? "the VPN" : "your network"
        guard let used = KernelRoutes.lookup(net.addr, in: kernel) else {
            return "Applied, but the system has no route for \(cidr), not \(expected)."
        }
        return "Applied, but the system routes \(cidr) via \(used.netif), not \(expected)."
    }

    /// An active network that meets one of the server's own routes: in Exclude mode a
    /// server include inside it that the wrapper dropped for it, in Include mode an
    /// applied server include it overlaps.
    static func serverOverlap(_ cidr: String, mode: SplitMode, report: ServerRoutesReport?) -> String? {
        guard let report, let net = IPv4Net(cidr) else { return nil }
        let hits = report.entries.filter { e in
            guard e.kind == .inc4, let r = IPv4Net(e.range) else { return false }
            switch mode {
            case .exclude: return e.status == .overriddenByList && net.contains(r)
            case .include: return e.status == .applied && net.overlaps(r)
            }
        }
        guard let first = hits.first else { return nil }
        let more = hits.count > 1 ? " (and \(hits.count - 1) more)" : ""
        return mode == .exclude
            ? "Active. Overrides the server's route \(first.range)\(more)."
            : "Active. The server also routes \(first.range)\(more) through the VPN."
    }

    /// The live view for `profileID` while a connect runs. liveView answers pending
    /// for every profile then, before anything is connected, so every profile's rows
    /// would read "being applied to the connected VPN". Only the profile being
    /// connected has anything on its way: it reads as connecting, every other one as
    /// not connected. Any other state passes through.
    static func connectingView(_ live: MCPLiveStatus.Outcome, connectingProfileID: String?,
                               profileID: String) -> MCPLiveStatus.Outcome {
        guard live.state == .pending else { return live }
        var v = live
        if connectingProfileID == profileID {
            v.message = connectingText
        } else {
            v.state = .notConnected
            v.message = ""
        }
        return v
    }

    /// The live view while a disconnect runs: liveView answers pending then, but
    /// nothing is on its way to the VPN, so every profile reads as not connected.
    static func disconnectingView(_ live: MCPLiveStatus.Outcome) -> MCPLiveStatus.Outcome {
        guard live.state == .pending else { return live }
        var v = live
        v.state = .notConnected
        v.message = ""
        return v
    }

    /// The notice on the Split tunnel line, or nil when there is nothing to say.
    /// `live` is the view for the profile shown. A refused update is here as well as
    /// on the rows the VPN lacks: a refused removal or proxy toggle leaves no such
    /// row, and the old route stays in place.
    ///
    /// `localNetwork` is LiveSplit.localNetworkNotice for the profile shown while it is
    /// the connected one: Local network: Always direct applies at connect only.
    static func splitLineNotice(mode: SplitMode, list: [String], supportCurrent: Bool,
                                live: MCPLiveStatus.Outcome, localNetwork: String? = nil) -> String? {
        splitLineBadge(mode: mode, list: list, supportCurrent: supportCurrent, live: live,
                       localNetwork: localNetwork)?.detail
    }

    /// The same notice with its short title, which the badge shows beside the icon.
    /// Outdated privileged files are said alone; otherwise the live notice and the
    /// Local network one are both said, the title following the first.
    static func splitLineBadge(mode: SplitMode, list: [String], supportCurrent: Bool,
                               live: MCPLiveStatus.Outcome, localNetwork: String? = nil) -> SplitLineNotice? {
        if mode == .include && !supportCurrent { return SplitLineNotice(kind: .update, detail: includeNeedsUpdateText) }
        if mode == .exclude && !supportCurrent && list.contains(where: {
            if case .success(.domain) = SplitTunnelRules.parse($0) { return true }
            return false
        }) {
            return SplitLineNotice(kind: .update, detail: domainsNeedUpdateText)
        }
        var parts: [(SplitLineNotice.Kind, String)] = []
        switch live.state {
        case .needsReconnect:
            parts.append((.reconnect, live.message))
        case .refused:
            parts.append((.notApplied, live.message + (live.willRetry ? " Retrying in \(Int(LiveSplit.retryDelay)) s." : "")))
        default:
            break
        }
        if let localNetwork, !parts.contains(where: { $0.1 == localNetwork }) {
            parts.append((.reconnect, localNetwork))
        }
        guard let first = parts.first else { return nil }
        return SplitLineNotice(kind: first.0, detail: parts.map { $0.1 }.joined(separator: "\n\n"))
    }

    // ── An entry removed while connected ────────────────────────────────────────

    static let removingText = "Removing from the connected VPN…"

    /// Whether removing `entry` from the list shown has to wait for a live update: the
    /// connected session is this profile's in this mode and its record says the entry
    /// is applied. Otherwise the row goes at once. A session that can't take the
    /// update live (no transport, outdated files) still waits: its outcome is what
    /// says the entry stays routed until the next connect (removalPhase).
    static func removalWaitsForUpdate(entry: String, mode: SplitMode, profileID: String,
                                      live: MCPLiveStatus.Outcome, record: LiveSplit.Record?) -> Bool {
        switch live.state {
        case .notConnected, .otherProfile: return false
        default: break
        }
        guard let record, record.profileID == profileID, record.mode == mode else { return false }
        return recordHolds(entry, record)
    }

    /// The record lists `entry` as applied.
    static func recordHolds(_ entry: String, _ record: LiveSplit.Record) -> Bool {
        switch SplitTunnelRules.parse(entry) {
        case .failure: return false
        case .success(.cidr(let c)): return record.routes.contains(c)
        case .success(.domain(let name, _)): return record.domains.contains(name) || record.hostRoutes[name] != nil
        }
    }

    /// Where a pending removal stands.
    /// - Parameters:
    ///   - live: the live view for the removal's profile.
    ///   - list: the list it was removed from, as it is now.
    ///   - record: the session's record now.
    static func removalPhase(_ r: PendingRemoval, live: MCPLiveStatus.Outcome, list: [String],
                             record: LiveSplit.Record?) -> RemovalPhase {
        let key = r.entry.trimmingCharacters(in: .whitespaces)
        // Listed again: the row is the list's own once more.
        if list.contains(where: { $0.trimmingCharacters(in: .whitespaces) == key }) { return .done }
        switch live.state {
        case .notConnected, .otherProfile: return .done
        default: break
        }
        // The record moves only when an update succeeds; one that no longer holds the
        // entry is a removal applied, by this update or a later one.
        if let record, record.profileID == r.profileID, !(record.mode == r.mode && recordHolds(key, record)) {
            return .done
        }
        if live.seq < r.seq || live.state == .pending { return .removing }
        switch live.state {
        case .applied, .upToDate:
            return .done
        case .refused where live.willRetry:
            return .removing
        case .refused:
            return .failed(EntryStatus(kind: .failed, detail: "Still routed by the connected VPN. " + live.message,
                                       routes: nil))
        case .needsReconnect:
            return .failed(EntryStatus(kind: .needsReconnect,
                                       detail: "Still routed by the connected VPN until you reconnect. " + live.message,
                                       routes: nil))
        default:
            return .removing
        }
    }

    /// Up to three names, then how many more: "a, b, c and 2 more".
    static func someNames(_ names: [String], shown: Int = 3) -> String {
        let head = names.prefix(shown)
        let rest = names.count - head.count
        if rest > 0 { return head.joined(separator: ", ") + " and \(rest) more" }
        if head.count <= 1 { return head.first ?? "" }
        return head.dropLast().joined(separator: ", ") + " and " + head.last!
    }

    static func plural(_ n: Int, _ word: String) -> String {
        n == 1 ? "1 \(word)" : "\(n) \(word == "address" ? "addresses" : word + "s")"
    }
}

// ── The Status window's model ────────────────────────────────────────────────

struct StatusRow: Equatable {
    var label: String
    var value: String
}

struct UserRouteRow: Equatable {
    enum Path: String { case vpn = "VPN", direct = "Direct" }
    var destination: String
    var path: Path
    var owner: String
    /// Whether the kernel has it on that path; nil when the table couldn't be read.
    var present: Bool?
    /// The Owner column's tooltip when it says more than `owner`: every name looked up.
    var ownerDetail: String? = nil
    /// Where the Added time comes from.
    enum TimeSource: String {
        /// A listed domain's route: when its first answer was routed.
        case firstAnswer = "first_answer"
        /// A static entry: when the route owner installed it. (The Local network row is
        /// the system's own route, so it is `.unrecorded`.)
        case installed
        /// The route owner restarted and found no recorded time: when it adopted the route.
        case adopted
        /// vpnc-script's routes (server, VPN DNS, VPN gateway) and the scoped default:
        /// the session start.
        case sessionStart = "session_start"
        case unrecorded
    }
    /// The Added column; nil shows "—".
    var added: Date? = nil
    var addedSource: TimeSource = .unrecorded
    /// Why Added is unrecorded, for its tooltip.
    var addedNote: String? = nil
    /// A listed domain owns it, so Last answer applies.
    var isDomain: Bool = false
    /// The last DNS answer that confirmed the address for a listed domain.
    var lastAnswer: Date? = nil
}

extension MCPSessionRoute {
    /// A Status ▸ Routes row as get_routing's session_routes lists it.
    init(_ r: UserRouteRow) {
        self.init(destination: r.destination, path: r.path == .vpn ? "vpn" : "direct", owner: r.owner,
                  state: r.present.map { $0 ? "in_place" : "missing" } ?? "unknown",
                  added: r.added, addedSource: r.addedSource.rawValue, lastAnswer: r.lastAnswer)
    }
}

/// The Routes tab's sortable columns.
enum RouteSortKey: String {
    case owner, added, lastAnswer
}

enum StatusModel {
    static let notConnectedText = "Not connected."

    /// The form above the tabs: only rows that have a value.
    /// - Parameters:
    ///   - connection: the menu's state line ("Connected to …"); nil when not connected.
    ///   - localProxy: the Local VPN proxy's status line, when it is on.
    static func summary(connection: String?, profileName: String?, inputs: RoutingLiveInputs?,
                        localProxy: String?) -> [StatusRow] {
        var rows = [StatusRow(label: "Connection", value: connection ?? notConnectedText)]
        guard connection != nil else { return rows }
        if let profileName, !profileName.isEmpty { rows.append(.init(label: "Profile", value: profileName)) }
        let s = inputs?.session
        if let s { rows.append(.init(label: "Tunnel", value: "\(s.tundev) · \(s.tunAddr)")) }
        if let s, !s.vpnDNS.isEmpty { rows.append(.init(label: "VPN DNS", value: s.vpnDNS.joined(separator: ", "))) }
        if let s {
            var parts = ["\(s.mode == .include ? "Include" : "Exclude") mode"]
            switch (s.routeOwner, inputs?.ownerAlive ?? false) {
            case (false?, _): parts.append("route owner didn't start")
            case (true?, true): parts.append("route owner running")
            case (true?, false): parts.append("route owner not running")
            case (nil, _): break
            }
            switch inputs?.ack?.dns ?? s.dnsroute {
            case .running: parts.append("domain routing on")
            case .failed: parts.append("domain routing failed")
            case .off: break
            }
            if let a = inputs?.ack {
                parts.append(RoutingStatus.plural(a.held, "route") + " held"
                             + (a.failed > 0 ? ", \(a.failed) failed" : ""))
            }
            rows.append(.init(label: "Routing", value: parts.joined(separator: " · ")))
        }
        var proxy = localProxy
        // Include mode holds the scoped default with the proxy off too; it is part of
        // the proxy's line only while the proxy is on.
        if s?.proxyRoute == true, localProxy != nil {
            proxy = (proxy.map { $0 + " · " } ?? "") + "scoped default route through the VPN"
        }
        if let proxy, !proxy.isEmpty { rows.append(.init(label: "Local proxy", value: proxy)) }
        return rows
    }

    /// Every route the connected session put in place for `profile`'s settings, in
    /// this order: the list's networks, Exclude host names' connect-time /32s, listed
    /// domains' /32s, the server's applied routes, the VPN DNS servers, the VPN
    /// gateway, the local network (only with Always direct) and the utun's scoped
    /// default: the Local VPN proxy's in Exclude mode, held for every session in
    /// Include mode. Empty without a session.
    ///
    /// A list route's owner is its entry as written. A domain's /32s come from the
    /// owner's routes.view, each owned by its entry and the names looked up
    /// (provenance); without a view (an older forwarder), they are the kernel's
    /// unexplained host routes, owned by "Listed domain".
    ///
    /// Added: a domain route's first routed answer, a static entry's install (both from
    /// routes.view, kept across an owner restart through the ledger, or the adopt time
    /// when none was recorded); the session start (server-routes' epoch) for the
    /// server's routes, the VPN DNS and gateway routes and the scoped default; nothing
    /// for a kernel route the owner didn't record (the local network, and without a
    /// view the "Listed domain" rows). Last answer: domain routes only.
    static func userRoutes(profile: Profile, inputs: RoutingLiveInputs?) -> [UserRouteRow] {
        guard let inputs, let session = inputs.session else { return [] }
        let view = inputs.currentView
        var viewRoutes: [String: RouteViewReport.Route] = [:]
        for r in view?.routes ?? [] where viewRoutes[r.destination] == nil { viewRoutes[r.destination] = r }
        let sessionStart = inputs.serverRoutes.map { Date(timeIntervalSince1970: TimeInterval($0.session.epoch)) }
        var started = RowTime(added: sessionStart, source: sessionStart == nil ? .unrecorded : .sessionStart)
        if sessionStart == nil { started.note = noSessionStartNote }
        // A route the owner holds: its times from the view.
        func owned(_ dest: String, domain: Bool) -> RowTime {
            var t = RowTime(isDomain: domain)
            if let r = viewRoutes[dest], let a = r.added {
                t.added = a
                t.source = r.addedAdopted ? .adopted : (domain ? .firstAnswer : .installed)
                if domain { t.lastAnswer = r.lastAnswer }
            } else if domain, let r = viewRoutes[dest] {
                t.lastAnswer = r.lastAnswer
            }
            if t.added == nil {
                t.note = view == nil ? noViewTimesNote : view?.hasTimes == false ? olderOwnerTimesNote : noTimeNote
            }
            return t
        }
        var unrecorded = RowTime()
        unrecorded.note = unrecordedRouteNote
        let tun = session.tundev
        let kernel = inputs.kernel
        let record = inputs.record
        let mode = record?.mode ?? session.mode
        let listPath: UserRouteRow.Path = mode == .include ? .vpn : .direct
        func present(_ dest: String, _ path: UserRouteRow.Path, scoped: Bool = false) -> Bool? {
            kernel.map { k in
                k.contains { $0.destination == dest && $0.isScoped == scoped && ($0.netif == tun) == (path == .vpn) }
            }
        }
        var rows: [UserRouteRow] = []
        // One row per kernel route: a destination on the same path that two sources
        // asked for (a list network equal to a server include, two host names sharing
        // an address) lists both owners.
        var index: [String: Int] = [:]
        var owners: [String: [String]] = [:]
        func add(_ dest: String, _ path: UserRouteRow.Path, _ owner: String, present p: Bool? = nil,
                 detail: String? = nil, time: RowTime) {
            let key = dest + "|" + path.rawValue
            if let i = index[key] {
                // The first owner with a time gives Added; Last answer is the latest.
                if rows[i].added == nil, time.added != nil {
                    rows[i].added = time.added
                    rows[i].addedSource = time.source
                    rows[i].addedNote = nil
                }
                if let a = time.lastAnswer, a > rows[i].lastAnswer ?? .distantPast { rows[i].lastAnswer = a }
                if time.isDomain { rows[i].isDomain = true }
                guard !(owners[key] ?? []).contains(owner) else { return }
                owners[key, default: []].append(owner)
                if rows[i].ownerDetail != nil || detail != nil {
                    rows[i].ownerDetail = (rows[i].ownerDetail ?? rows[i].owner) + "\n" + (detail ?? owner)
                }
                rows[i].owner += ", " + owner
                return
            }
            index[key] = rows.count
            owners[key] = [owner]
            rows.append(.init(destination: dest, path: path, owner: owner, present: p ?? present(dest, path),
                              ownerDetail: detail, added: time.added, addedSource: time.source,
                              addedNote: time.added == nil ? time.note : nil, isDomain: time.isDomain,
                              lastAnswer: time.lastAnswer))
        }
        // Each list entry as the user wrote it, by what it normalises to.
        let list = mode == .include ? profile.lanAccess.includeRoutes : profile.lanAccess.manualExceptionRoutes
        var written: [String: String] = [:]
        for raw in list {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            switch SplitTunnelRules.parse(raw) {
            case .success(.cidr(let c)): if written["cidr " + c] == nil { written["cidr " + c] = text }
            case .success(.domain(let d, _)): if written["domain " + d] == nil { written["domain " + d] = text }
            case .failure: break
            }
        }

        let hostRoutes = mode == .exclude ? (record?.hostRoutes ?? [:]) : [:]
        let hostSet = Set(hostRoutes.values.joined())
        for r in record?.routes ?? [] where !hostSet.contains(r) {
            add(r, listPath, written["cidr " + r] ?? "Your list", time: owned(r, domain: false))
        }
        for name in hostRoutes.keys.sorted() {
            for r in hostRoutes[name] ?? [] { add(r, .direct, name, time: owned(r, domain: false)) }
        }
        let serverApplied = (inputs.serverRoutes?.entries ?? []).filter {
            $0.status == .applied && $0.isValid && ($0.kind == .inc4 || $0.kind == .exc4)
        }
        let gateway = inputs.serverRoutes?.gateway.flatMap { SplitTunnelRules.ipv4Value($0) != nil ? $0 : nil }
        if let view = inputs.currentView {
            for r in view.routes where !r.domains.isEmpty && r.destination != "default" {
                for d in r.domains {
                    let names = r.names.filter { $0 != d && SplitTunnelRules.domainMatches($0, Set(r.domains)) == d }
                    let p = provenance(entry: written["domain " + d] ?? d, names: names)
                    add(r.destination, listPath, p.text, detail: p.detail, time: owned(r.destination, domain: true))
                }
            }
        } else if let kernel, !(record?.domains ?? []).isEmpty {
            var known = Set(record?.routes ?? [])
            known.formUnion(serverApplied.map { $0.range })
            known.formUnion(session.vpnDNS.map { $0 + "/32" })
            known.insert(session.tunAddr + "/32")
            if let gateway { known.insert(gateway + "/32") }
            for r in kernel where r.destination.hasSuffix("/32") && r.flags.contains("H") && r.flags.contains("S")
                && !r.isScoped && !known.contains(r.destination) {
                let onVPN = r.netif == tun
                guard mode == .include ? onVPN : (!onVPN && !r.netif.hasPrefix("utun") && !r.netif.hasPrefix("lo"))
                else { continue }
                var t = unrecorded
                t.isDomain = true
                t.note = noViewTimesNote
                add(r.destination, listPath, "Listed domain", present: true, time: t)
            }
        }
        for e in serverApplied { add(e.range, e.kind == .inc4 ? .vpn : .direct, "Server", time: started) }
        for d in session.vpnDNS {
            let dest = d + "/32"
            // Exclude mode sends everything through the VPN, so a DNS server usually
            // has no route of its own there; list it only when it has one.
            if mode == .include || present(dest, .vpn) == true { add(dest, .vpn, "VPN DNS", time: started) }
        }
        if let gateway { add(gateway + "/32", .direct, "VPN gateway", time: started) }
        if profile.lanAccess.autoAddLocalSubnet, let lan = localNetwork(kernel: kernel, tun: tun) {
            add(lan.destination, .direct, "Local network", present: true, time: unrecorded)
        }
        if session.proxyRoute {
            add("0.0.0.0/0", .vpn, mode == .include ? "Scoped default" : "Local proxy (scoped)",
                present: present("0.0.0.0/0", .vpn, scoped: true), time: started)
        }
        return rows
    }

    /// One source's times for a row, before rows merge.
    struct RowTime {
        var added: Date? = nil
        var source: UserRouteRow.TimeSource = .unrecorded
        var note: String? = nil
        var isDomain: Bool = false
        var lastAnswer: Date? = nil
    }

    static let noViewTimesNote = "Not recorded: the installed route owner doesn't share its routes. Update the "
        + "privileged helper in Settings ▸ General to see when routes were added."
    static let olderOwnerTimesNote = "Not recorded: the installed route owner doesn't record times. Update the "
        + "privileged helper in Settings ▸ General to see when routes were added."
    static let noTimeNote = "Not recorded: the route owner has no time for this route."
    static let unrecordedRouteNote = "Not recorded: this route is in the routing table but not in the route "
        + "owner's records."
    static let noSessionStartNote = "Not recorded: the session's server routes file, which has the session "
        + "start, couldn't be read."

    /// Added and Last answer as the table shows them: today's as HH:mm:ss, older ones
    /// with the date ("Dec 28 23:13:47", short enough for the column), and with the year
    /// when it isn't this year ("Dec 28 2025 23:13:47"); "—" for none.
    static func timeText(_ d: Date?, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let d else { return "—" }
        let format: String
        if calendar.isDate(d, inSameDayAs: now) {
            format = "HH:mm:ss"
        } else if calendar.component(.year, from: d) != calendar.component(.year, from: now) {
            format = "MMM d yyyy HH:mm:ss"
        } else {
            format = "MMM d HH:mm:ss"
        }
        return DateFormatterCache.shared.formatter(
            "fixed|\(format)|\(calendar.identifier)|\(calendar.timeZone.identifier)") {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            f.dateFormat = format
            return f
        }.string(from: d)
    }
    /// The full date and time, for the tooltips.
    static func fullTime(_ d: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        DateFormatterCache.shared.formatter("full|\(locale.identifier)|\(timeZone.identifier)") {
            let f = DateFormatter()
            f.locale = locale
            f.timeZone = timeZone
            f.dateStyle = .full
            f.timeStyle = .long
            return f
        }.string(from: d)
    }
    static func addedTooltip(_ r: UserRouteRow, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let d = r.added else { return r.addedNote ?? "Not recorded." }
        let why: String
        switch r.addedSource {
        case .firstAnswer: why = "When the first DNS answer for this address was routed."
        case .installed: why = "When the route owner installed this route."
        case .adopted: why = "When the route owner, after a restart, took this route over. When it was first "
            + "added wasn't recorded."
        case .sessionStart: why = "The session start: the VPN set this route up when it connected."
        case .unrecorded: why = ""
        }
        return fullTime(d, locale: locale, timeZone: timeZone) + (why.isEmpty ? "" : "\n" + why)
    }

    static func lastAnswerTooltip(_ r: UserRouteRow, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard r.isDomain else { return "Only a listed domain's routes are confirmed by DNS answers." }
        if let d = r.lastAnswer {
            return fullTime(d, locale: locale, timeZone: timeZone)
                + "\nThe last DNS answer that confirmed this address for a listed domain."
        }
        if r.added == nil, let note = r.addedNote { return note }
        return "No DNS answer has confirmed this address since the route owner started. It keeps this time "
            + "in memory, so it starts again after a restart."
    }

    /// The Routes tab sorted by a column, stable: equal rows keep the model's order.
    /// Rows without a time sort last either way.
    static func sorted(_ rows: [UserRouteRow], by key: RouteSortKey, ascending: Bool) -> [UserRouteRow] {
        func time(_ r: UserRouteRow) -> Date? { key == .added ? r.added : r.lastAnswer }
        return rows.enumerated().sorted { a, b in
            let order: ComparisonResult
            switch key {
            case .owner:
                order = a.element.owner.localizedStandardCompare(b.element.owner)
            case .added, .lastAnswer:
                switch (time(a.element), time(b.element)) {
                case let (x?, y?): order = x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
                case (nil, nil): order = .orderedSame
                case (_?, nil): return true
                case (nil, _?): return false
                }
            }
            if order == .orderedSame { return a.offset < b.offset }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }.map(\.element)
    }

    /// A domain route's owner: the list entry, and the first name looked up under it
    /// with a count of the rest; the tooltip lists them all. A name equal to the entry
    /// says nothing more and is left out.
    static func provenance(entry: String, names: [String]) -> (text: String, detail: String?) {
        let shown = names.filter { $0 != entry }
        guard let first = shown.first else { return (entry, nil) }
        let more = shown.count > 1 ? ", +\(shown.count - 1) more" : ""
        return ("\(entry) (\(first)\(more))", "\(entry), looked up as " + shown.joined(separator: ", "))
    }

    /// The Routes tab sorted by its Owner column, stable: rows with the same owner keep
    /// the model's order.
    static func sortedByOwner(_ rows: [UserRouteRow], ascending: Bool) -> [UserRouteRow] {
        sorted(rows, by: .owner, ascending: ascending)
    }

    /// The physical interface's on-link subnet: the unscoped default route's
    /// interface, and its link# route that isn't link-local or multicast.
    static func localNetwork(kernel: [KernelRoute]?, tun: String) -> KernelRoute? {
        guard let kernel,
              let phys = kernel.first(where: { $0.destination == "0.0.0.0/0" && !$0.isScoped && $0.netif != tun })?.netif
        else { return nil }
        let linkLocal = IPv4Net("169.254.0.0/16")!, multicast = IPv4Net("224.0.0.0/4")!
        return kernel.first { r in
            guard r.netif == phys, !r.isScoped, r.gateway.hasPrefix("link#"), let n = IPv4Net(r.destination),
                  (1...30).contains(n.len) else { return false }
            return !linkLocal.overlaps(n) && !multicast.overlaps(n)
        }
    }

    // ── Server Routes tab (was the Server Routes sheet) ──

    static func direction(_ k: ServerRoutesReport.Kind) -> String {
        switch k {
        case .inc4, .inc6: return UserRouteRow.Path.vpn.rawValue
        case .exc4, .exc6: return UserRouteRow.Path.direct.rawValue
        }
    }

    static func applied(_ s: ServerRoutesReport.Status) -> String {
        switch s {
        case .applied: return "Yes"
        case .droppedIncludeMode: return "No — Include mode"
        case .overriddenByList: return "No — overridden by your list"
        }
    }

    static func range(_ e: ServerRoutesReport.Entry) -> String {
        e.isValid ? e.range : "(invalid)"
    }

    /// The two summary lines above the table.
    static func summary(_ r: ServerRoutesReport, host: String?) -> (String, String) {
        let count = { (k: ServerRoutesReport.Kind) in r.entries.filter { $0.kind == k }.count }
        let inc4 = count(.inc4), exc4 = count(.exc4), v6 = count(.inc6) + count(.exc6)
        let time = DateFormatter.localizedString(
            from: Date(timeIntervalSince1970: TimeInterval(r.session.epoch)), dateStyle: .none, timeStyle: .short)
        let who = host ?? r.gateway.flatMap { $0 == "invalid" ? nil : $0 } ?? "the server"
        var first = "Pushed by \(who) at \(time) · \(inc4 > 0 ? "split include" : "full tunnel")"
            + " · \(exc4) IPv4 exclude\(exc4 == 1 ? "" : "s"), \(inc4) include\(inc4 == 1 ? "" : "s")"
        if v6 > 0 { first += ", \(v6) IPv6" }
        let dns = r.dns.isEmpty ? "none" : r.dns.joined(separator: ", ")
        let domains = r.domains.isEmpty ? "none" : r.domains.joined(separator: ", ")
        let mode = r.session.mode == .include ? "Include" : "Exclude"
        let second = "DNS \(dns) · domain\(r.domains.count > 1 ? "s" : "") \(domains)"
            + " · this session: \(mode) mode"
        return (first, second)
    }

    /// Tab-separated, header first, for pasting into a spreadsheet or a ticket.
    static func copyText(_ r: ServerRoutesReport) -> String {
        (["Direction\tRange\tApplied"] + r.entries.map {
            "\(direction($0.kind))\t\(range($0))\t\(applied($0.status))"
        }).joined(separator: "\n") + "\n"
    }
}

// ── Overview stats ───────────────────────────────────────────────────────────
/// The tunnel interface's byte counters. The utun is created for each connection, so
/// they count this session only.
struct TunnelTraffic: Equatable {
    var bytesIn: UInt64
    var bytesOut: UInt64
}
enum TunnelCounters {
    /// The 64-bit counters (NET_RT_IFLIST2's if_data64; getifaddrs' if_data wraps at
    /// 4 GB). Readable without root. nil when the interface is gone.
    static func read(_ name: String) -> TunnelTraffic? {
        let index = if_nametoindex(name)
        guard index != 0 else { return nil }
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return nil }
        len += 4096  // interfaces can appear between the two calls
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return nil }
        return buf.withUnsafeBytes { raw -> TunnelTraffic? in
            var off = 0
            while off + MemoryLayout<if_msghdr>.size <= len {
                let hdr = raw.loadUnaligned(fromByteOffset: off, as: if_msghdr.self)
                guard hdr.ifm_msglen > 0 else { break }
                if Int32(hdr.ifm_type) == RTM_IFINFO2, UInt32(hdr.ifm_index) == index,
                   off + MemoryLayout<if_msghdr2>.size <= len {
                    let m = raw.loadUnaligned(fromByteOffset: off, as: if_msghdr2.self)
                    return TunnelTraffic(bytesIn: m.ifm_data.ifi_ibytes, bytesOut: m.ifm_data.ifi_obytes)
                }
                off += Int(hdr.ifm_msglen)
            }
            return nil
        }
    }
}
/// Totals plus the speed since the previous sample. The Status window samples every
/// 2 s while it is open; a gap longer than `maxGap` (the window was closed) restarts
/// the speed instead of showing an average over the gap.
final class TunnelTrafficMeter {
    struct Reading: Equatable {
        var total: TunnelTraffic
        /// Bytes per second, in and out; nil until two samples are close enough.
        var rate: (in: Double, out: Double)?
        static func == (a: Reading, b: Reading) -> Bool {
            a.total == b.total && a.rate?.in == b.rate?.in && a.rate?.out == b.rate?.out
        }
    }
    var read: (String) -> TunnelTraffic? = TunnelCounters.read
    static let minGap: TimeInterval = 1
    static let maxGap: TimeInterval = 10
    private var last: (dev: String, at: Date, total: TunnelTraffic)?
    private var rate: (in: Double, out: Double)?
    func sample(_ dev: String, now: Date = Date()) -> Reading? {
        guard let t = read(dev) else { last = nil; rate = nil; return nil }
        if let l = last, l.dev == dev, t.bytesIn >= l.total.bytesIn, t.bytesOut >= l.total.bytesOut,
           now.timeIntervalSince(l.at) <= Self.maxGap {
            let dt = now.timeIntervalSince(l.at)
            if dt >= Self.minGap {
                rate = (Double(t.bytesIn - l.total.bytesIn) / dt, Double(t.bytesOut - l.total.bytesOut) / dt)
                last = (dev, now, t)
            }
        } else {
            last = (dev, now, t)
            rate = nil
        }
        return Reading(total: t, rate: rate)
    }
}
extension StatusModel {
    /// "45s", "12m 5s", "1h 23m", "2d 3h".
    static func durationText(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        let (d, h, m, sec) = (s / 86400, s / 3600 % 24, s / 60 % 60, s % 60)
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m \(sec)s" }
        return "\(sec)s"
    }
    /// "0 bytes", not ByteCountFormatter's default "Zero KB".
    static func bytesText(_ n: UInt64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: Int64(clamping: n))
    }
    /// "↓ 26.1 MB (120 KB/s) · ↑ 4.3 MB (8 KB/s)"; without a speed yet, the totals only.
    static func trafficText(_ r: TunnelTrafficMeter.Reading) -> String {
        func side(_ arrow: String, _ total: UInt64, _ rate: Double?) -> String {
            "\(arrow) \(bytesText(total))" + (rate.map { " (\(bytesText(UInt64($0.rounded())))/s)" } ?? "")
        }
        return side("↓", r.total.bytesIn, r.rate?.in) + " · " + side("↑", r.total.bytesOut, r.rate?.out)
    }
    /// The Routes tab's rows counted by where they come from:
    /// "126 routes: 4 from your list, 18 for 3 of 5 domains, 100 from the server, 4 other · 2 missing".
    /// nil without rows.
    static func routeCountsText(_ rows: [UserRouteRow], profile: Profile, inputs: RoutingLiveInputs?) -> String? {
        guard !rows.isEmpty else { return nil }
        let other: Set<String> = ["VPN DNS", "VPN gateway", "Local network", "Scoped default", "Local proxy (scoped)"]
        var list = 0, domain = 0, server = 0, rest = 0
        for r in rows {
            let first = r.owner.components(separatedBy: ", ").first ?? r.owner
            if r.isDomain { domain += 1 }
            else if first == "Server" { server += 1 }
            else if other.contains(first) { rest += 1 }
            else { list += 1 }
        }
        let mode = inputs?.record?.mode ?? inputs?.session?.mode ?? profile.lanAccess.splitMode
        let entries = mode == .include ? profile.lanAccess.includeRoutes : profile.lanAccess.manualExceptionRoutes
        var listed: [String] = []
        for e in entries {
            if case .success(.domain(let d, _)) = SplitTunnelRules.parse(e), !listed.contains(d) { listed.append(d) }
        }
        var parts: [String] = []
        if list > 0 { parts.append("\(list) from your list") }
        if domain > 0 || !listed.isEmpty {
            if let view = inputs?.currentView, !listed.isEmpty {
                let answered = Set(view.routes.flatMap(\.domains))
                let resolved = listed.filter { answered.contains($0) }.count
                parts.append("\(domain) for \(resolved) of \(RoutingStatus.plural(listed.count, "domain"))")
            } else {
                parts.append("\(domain) for listed domains")
            }
        }
        if server > 0 { parts.append("\(server) from the server") }
        if rest > 0 { parts.append("\(rest) other") }
        let missing = rows.filter { $0.present == false }.count
        return RoutingStatus.plural(rows.count, "route") + ": " + parts.joined(separator: ", ")
            + (missing > 0 ? " · \(missing) missing" : "")
    }
    /// The Overview's stats rows: Connected for (from the session start in the server
    /// routes file), Traffic and Routes. Only those with a value.
    static func statsRows(sessionStart: Date?, traffic: TunnelTrafficMeter.Reading?, routes: String?,
                          now: Date = Date()) -> [StatusRow] {
        var rows: [StatusRow] = []
        if let sessionStart { rows.append(.init(label: "Connected for", value: durationText(now.timeIntervalSince(sessionStart)))) }
        if let traffic { rows.append(.init(label: "Traffic", value: trafficText(traffic))) }
        if let routes { rows.append(.init(label: "Routes", value: routes)) }
        return rows
    }
}
