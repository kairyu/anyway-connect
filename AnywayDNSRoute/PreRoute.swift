import Foundation
// ── Pre-routing listed domains before their first query ──────────────────────
//
// A browser that looked up a name before it was listed holds the address the
// physical DNS gave it (Chrome keeps its own host cache for about a minute, and
// reuses open connections longer). In Include mode that address can differ from
// what the VPN DNS answers, so routing only the forwarder's answers leaves the
// browser's cached address going direct. So for each newly added domain on a live
// update, and for every listed domain at connect, the owner looks up the domain's
// own name on both the VPN DNS and the physical DNS and routes the union, as owner
// `domain:<name>`, before the update is acknowledged.
//
// The routes go through RouteOwner.install, the reply path's own entry point, so
// every rule of that path holds: the domain guards (never the VPN gateway, a VPN DNS
// server, the tunnel or the local subnet, which stays on-link), IPv4 only, the
// domain-route cap, record before install, and Include into the tunnel or Exclude
// out the physical gateway. Answers are read the way the forwarder reads them: a
// CNAME chain is flattened and its final A records are routed, exactly those.
//
// Only A is asked. No route is ever made from an AAAA record (domainGuard refuses
// anything but IPv4, and the forwarder routes no AAAA answer), and in Include mode
// without tunnel IPv6 the forwarder answers AAAA for a listed name with no data, so
// an AAAA lookup here could add nothing.
//
// Bounded: all lookups run in parallel (at most `maxParallel` at a time) within
// `budget` seconds, each with its own `perServer` deadline. A lookup that times out
// or fails is only logged; whatever answered is routed.
//
// The route commands that follow are bounded too: no new address is installed once
// `installBudget` seconds have gone since the lookups ended, so a long list stays
// inside the wrapper's wait for the ack (5 s at connect). An address left over is
// counted and logged, and is routed at its first query, as before pre-routing.
//
// At connect the VPN DNS cannot answer yet. The wrapper runs as openconnect's
// vpnc-script, and openconnect waits for the script (fork, then waitpid) before its
// main loop carries a single packet through the tunnel; the script in turn waits for
// this owner's ack. So a lookup over the tunnel before the ack always times out (live:
// `4 addresses from 1 of 2 servers`, the routed addresses all physical-DNS answers,
// `3 lookups unanswered` after 1121 ms). The lookups that got no reply are asked
// again after the ack (`retry`), when the script has returned and the tunnel carries
// traffic.
final class PreRouter {
    static let budget = 2.0
    static let perServer = 1.0
    static let maxParallel = 16
    /// How long installs may go on after the lookups; later addresses wait for their
    /// first query.
    static let installBudget = 1.5
    /// The waits before each retry of the lookups that got no reply, after the
    /// connect ack: at 1 s, 3 s and 7 s.
    static let retryDelays: [Double] = [1.0, 2.0, 4.0]
    /// Per-domain lines; beyond this only the summary line.
    static let perDomainLogLimit = 20
    /// One domain asked of one server.
    struct Lookup: Equatable {
        let domain: String
        let server: UpstreamServer
    }
    struct Result: Equatable {
        /// The union of the addresses answered, by domain, in server order.
        var addresses: [String: [String]] = [:]
        /// Routes this run added (not already present, not skipped).
        var added = 0
        /// Lookups that gave no usable answer, by timeout, error or rcode.
        var unanswered = 0
        /// Lookups not started before the budget ran out.
        var notStarted = 0
        /// Addresses answered but not installed: the install budget ran out.
        var notInstalled = 0
        /// The lookups worth asking again: no reply (a timeout, an error, SERVFAIL or
        /// REFUSED), or not finished within the budget. NOERROR and NXDOMAIN are final.
        var noReply: [Lookup] = []
    }
    /// What one lookup gave: a final answer (possibly no address), or nothing.
    enum Outcome: Equatable {
        case answer([String])
        case noReply
    }
    private let transport: UpstreamTransport
    private let owner: RouteOwner
    private let budget: Double
    private let perServer: Double
    private let maxParallel: Int
    private let installBudget: Double
    init(transport: UpstreamTransport, owner: RouteOwner, budget: Double = PreRouter.budget,
         perServer: Double = PreRouter.perServer, maxParallel: Int = PreRouter.maxParallel,
         installBudget: Double = PreRouter.installBudget) {
        self.transport = transport
        self.owner = owner
        self.budget = budget
        self.perServer = perServer
        self.maxParallel = maxParallel
        self.installBudget = installBudget
    }
    /// The A records a reply holds for `name`, as the forwarder would route them: a
    /// CNAME chain flattened to its final records, otherwise the name's own A records.
    /// Empty for anything but NOERROR.
    static func addresses(in data: Data, query: DNSQuery) -> [String] {
        guard let h = DNSWire.header([UInt8](data)),
              let r = DNSWire.parseResponse(data, expectID: h.id, expectQuestion: query.question),
              r.rcode == DNSRcode.noError else { return [] }
        let name = query.question.name
        if !DNSWire.cnameChain(in: r, for: name).cnames.isEmpty {
            return DNSWire.flattened(r, for: query).records.map { $0.rdata.map { String($0) }.joined(separator: ".") }
        }
        return DNSWire.aRecords(in: r, for: name)
    }
    /// A reply as a lookup outcome: NOERROR and NXDOMAIN are answers, anything else
    /// (SERVFAIL, REFUSED, a reply that doesn't parse) is no reply.
    static func outcome(of data: Data, query: DNSQuery) -> Outcome {
        guard let h = DNSWire.header([UInt8](data)),
              let r = DNSWire.parseResponse(data, expectID: h.id, expectQuestion: query.question),
              r.rcode == DNSRcode.noError || r.rcode == DNSRcode.nxDomain else { return .noReply }
        return .answer(addresses(in: data, query: query))
    }
    /// Looks up every domain on every server and installs the union per domain.
    /// Returns once the routes are in place, at most about `budget` plus
    /// `installBudget` seconds.
    @discardableResult
    func run(domains: [String], config: DNSRouteConfig, physicalDNS: [String], why: String) -> Result {
        let vpn = config.vpnDNS.map { UpstreamServer(address: $0, interface: config.tundev) }
        let phys = physicalDNS.map { UpstreamServer(address: $0, interface: config.physIF) }
        let servers = UpstreamPolicy.order(mode: config.mode, vpn: vpn, phys: phys)
        let names = domains.filter { SplitTunnelRules.isValidNormalizedDomain($0) }
        guard !names.isEmpty else { return Result() }
        guard !servers.isEmpty else {
            dnsLog("pre-route (\(why)): no DNS server to ask; \(names.count) domains wait for their first query")
            return Result()
        }
        var lookups: [Lookup] = []
        for name in names { for s in servers { lookups.append(Lookup(domain: name, server: s)) } }
        let start = DispatchTime.now()
        let (outcomes, started) = lookup(lookups)
        var result = install(lookups, outcomes, why: why, start: start)
        result.notStarted = lookups.count - started
        logSummary(result, domains: names.count, why: why, start: start)
        return result
    }
    /// Asks `pending` again after `delays.first` seconds, installs what answers, and
    /// goes on with what still got no reply and the remaining delays, until nothing is
    /// left to ask. The lookups run on `schedule`'s queue. The installs run in
    /// `commit`, where `listed` gives the domains listed now, or nil once disconnect
    /// has begun: the owner runs both on its main queue, so a domain a reload removed
    /// in between is dropped rather than routed again.
    func retry(_ pending: [Lookup], why: String, delays: [Double] = PreRouter.retryDelays, attempt: Int = 1,
               schedule: @escaping (_ delay: Double, _ block: @escaping () -> Void) -> Void,
               commit: @escaping (_ block: @escaping () -> Void) -> Void,
               listed: @escaping () -> [String]?) {
        guard !pending.isEmpty, let delay = delays.first else { return }
        schedule(delay) { [self] in
            let start = DispatchTime.now()
            let (outcomes, started) = lookup(pending)
            commit { [self] in
                guard let names = listed() else { return }
                let keep = pending.indices.filter { names.contains(pending[$0].domain) }
                guard !keep.isEmpty else { return }
                let label = "\(why) retry \(attempt)"
                var r = install(keep.map { pending[$0] }, keep.map { outcomes[$0] }, why: label, start: start)
                r.notStarted = keep.filter { $0 >= started }.count
                logSummary(r, domains: Set(keep.map { pending[$0].domain }).count, why: label, start: start)
                retry(r.noReply, why: why, delays: Array(delays.dropFirst()), attempt: attempt + 1,
                      schedule: schedule, commit: commit, listed: listed)
            }
        }
    }
    /// Runs `lookups` in parallel within the budget. An outcome is nil when its lookup
    /// was not started, or not finished, in time; `started` counts those started.
    private func lookup(_ lookups: [Lookup]) -> (outcomes: [Outcome?], started: Int) {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var next = 0
            var closed = false
            var outcomes: [Outcome?]
            init(_ n: Int) { outcomes = Array(repeating: nil, count: n) }
        }
        guard !lookups.isEmpty else { return ([], 0) }
        let box = Box(lookups.count)
        let end = DispatchTime.now() + budget
        let group = DispatchGroup()
        let transport = self.transport
        let perServer = self.perServer
        for _ in 0..<min(maxParallel, lookups.count) {
            group.enter()
            let t = Thread {
                defer { group.leave() }
                while true {
                    box.lock.lock()
                    let now = DispatchTime.now()
                    guard !box.closed, box.next < lookups.count, now < end else { box.lock.unlock(); return }
                    let i = box.next
                    box.next += 1
                    box.lock.unlock()
                    var got = Outcome.noReply
                    if let raw = DNSWire.buildQuery(name: lookups[i].domain, type: DNSType.a,
                                                    id: UInt16.random(in: 0...UInt16.max)),
                       case .ok(let q) = DNSWire.parseQuery(raw) {
                        let deadline = min(now + perServer, end)
                        if case .reply(let data) = transport.exchange(raw, server: lookups[i].server, tcp: false,
                                                                      deadline: deadline) {
                            got = Self.outcome(of: data, query: q)
                        }
                    }
                    box.lock.lock()
                    if !box.closed { box.outcomes[i] = got }
                    box.lock.unlock()
                }
            }
            t.start()
        }
        // A transport keeps its own deadlines; this only guards against one that doesn't.
        _ = group.wait(timeout: end + 0.25)
        box.lock.lock()
        box.closed = true
        let outcomes = box.outcomes
        let started = box.next
        box.lock.unlock()
        return (outcomes, started)
    }
    /// Installs the union of each domain's answers, in the order the domains first
    /// appear, until the install budget runs out, and logs one line per domain.
    private func install(_ lookups: [Lookup], _ outcomes: [Outcome?], why: String, start: DispatchTime) -> Result {
        var result = Result()
        var order: [String] = []
        for l in lookups where !order.contains(l.domain) { order.append(l.domain) }
        let deadline = DispatchTime.now() + installBudget
        var logged = 0
        for name in order {
            var union: [String] = []
            var total = 0, asked = 0, answered = 0
            for (i, l) in lookups.enumerated() where l.domain == name {
                total += 1
                guard let o = outcomes[i] else { result.noReply.append(l); continue }
                asked += 1
                guard case .answer(let a) = o else { result.unanswered += 1; result.noReply.append(l); continue }
                if a.isEmpty { result.unanswered += 1; continue }
                answered += 1
                for ip in a where !union.contains(ip) { union.append(ip) }
            }
            result.addresses[name] = union
            var added = 0, late = 0
            for ip in union {
                guard DispatchTime.now() < deadline else { late += 1; continue }
                if owner.install([ip], owner: name, name: name)[ip] == .added { added += 1 }
            }
            result.added += added
            result.notInstalled += late
            if logged < Self.perDomainLogLimit {
                logged += 1
                dnsLog("pre-route \(name): \(union.count) addresses from \(answered) of \(total) servers, "
                       + "\(added) routes added" + (asked < total ? ", \(total - asked) not asked in time" : "")
                       + (late > 0 ? ", \(late) not routed in time" : ""))
            }
        }
        return result
    }
    private func logSummary(_ r: Result, domains: Int, why: String, start: DispatchTime) {
        let ms = Int((Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6).rounded())
        dnsLog("pre-route (\(why)): \(domains) domains, \(r.added) routes added in \(ms) ms"
               + (r.unanswered > 0 ? ", \(r.unanswered) lookups unanswered" : "")
               + (r.notStarted > 0 ? ", \(r.notStarted) not started within \(budget) s" : "")
               + (r.notInstalled > 0 ? ", \(r.notInstalled) addresses left to their first query (install limit \(installBudget) s)" : ""))
    }
}
