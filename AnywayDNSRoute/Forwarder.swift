import Foundation
// ── Request handling and the loopback listeners ──────────────────────────────
//
// mDNSResponder sends queries for the listed domains here (the supplemental entry in
// SupplementalDNS.swift points them at 127.0.0.1). For each one the handler picks the
// upstreams for the mode, forwards the client's bytes, and, for a listed name, puts
// a host route in place for every A record of the chosen answer BEFORE the reply goes
// back. The application connects as soon as it has the address, so a route that
// arrived a moment after the reply would lose the first SYN to the wrong path.
//
// A listed name's reply never carries a CNAME. mDNSResponder follows a CNAME by
// asking again for the target's own name, and picks the resolver for that question
// by the target: a CDN name like e1234.a.akamaiedge.net matches no supplemental
// domain, so it goes to the primary resolver, which hands out other addresses that
// were never routed. A cached CNAME also answers questions of every type, so a
// CNAME-only AAAA reply would make the next A lookup skip the forwarder entirely.
// So the chain is flattened: the final A/AAAA records are returned as records of the
// listed name, with the shortest TTL on the chain, and exactly those are routed.
final class QueryHandler {
    private let lock = NSLock()
    private var config: DNSRouteConfig
    private var domainSet: Set<String>
    private let transport: UpstreamTransport
    private let owner: RouteOwner
    private let physicalDNS: () -> [String]

    // Failure logging: upstream failures are counted and summarised every 100; a name
    // and type with no usable answer, or whose answer was rebuilt, is logged at most
    // once a minute.
    private var upstreamFailures = 0
    private var lastNoAnswerLog: [String: DispatchTime] = [:]

    init(config: DNSRouteConfig, transport: UpstreamTransport, owner: RouteOwner,
         physicalDNS: @escaping () -> [String]) {
        self.config = config
        self.domainSet = Set(config.domains)
        self.transport = transport
        self.owner = owner
        self.physicalDNS = physicalDNS
    }

    /// After a SIGHUP reload. Mode and tundev never change (Reloader refuses that);
    /// the domain list may, when the list is edited during the session. The new set
    /// takes effect before the resolver entry is republished and the cache is flushed,
    /// so the first query either sends here is already matched against it.
    func update(config c: DNSRouteConfig) {
        lock.lock(); config = c; domainSet = Set(c.domains); lock.unlock()
    }

    /// The reply for one query, or nil to drop it.
    func handle(_ query: Data, tcp: Bool) -> Data? {
        let q: DNSQuery
        switch DNSWire.parseQuery(query) {
        case .unreadable: return nil
        case .malformed(let id): return DNSWire.formErr(id: id)
        case .ok(let parsed): q = parsed
        }
        // One acquisition, so a query never pairs one reload's config with another's list.
        lock.lock()
        let cfg = config
        let domains = domainSet
        lock.unlock()
        let name = q.question.name
        // DDR: no encrypted-DNS upgrade of 127.0.0.1. DNS-SD browsing under a listed
        // domain has nothing to find here. Both NOERROR with no data, never REFUSED.
        if name == "_dns.resolver.arpa" || name.split(separator: ".").contains("_dns-sd") {
            return DNSWire.noData(for: q)
        }
        // The matched listed domain owns the routes, so removing it withdraws them
        // (unless another owner, such as the static list, still holds the address).
        let matched = SplitTunnelRules.domainMatches(name, domains)
        let listed = matched != nil
        // Include without tunnel IPv6: an AAAA answer would leave directly over IPv6,
        // and an HTTPS record's address hints bypass the routes.
        if listed, cfg.mode == .include, !cfg.tunnelIPv6,
           q.question.type == DNSType.aaaa || q.question.type == DNSType.https {
            return DNSWire.noData(for: q)
        }
        let vpn = cfg.vpnDNS.map { UpstreamServer(address: $0, interface: cfg.tundev) }
        let phys = physicalDNS().map { UpstreamServer(address: $0, interface: cfg.physIF) }
        let servers = UpstreamPolicy.order(mode: cfg.mode, vpn: vpn, phys: phys)
        let (answer, attempts) = UpstreamPolicy.run(query, query: q, servers: servers, tcp: tcp, transport: transport)
        var reply = answer.data
        var routes: [String] = []
        var flattenedCNAMEs = 0
        var note: String?
        // Unlisted names, synthesised SERVFAIL and truncated replies pass unchanged (a
        // TC reply makes the client retry over TCP, and that reply is shaped).
        if listed, let r = answer.response {
            let chain = DNSWire.cnameChain(in: r, for: name)
            if r.truncated {
                if answer.acceptable { routes = DNSWire.aRecords(in: r, for: name) }
            } else if q.question.type == DNSType.https {
                // An HTTPS record is only meaningful at its owner and TargetName, and its
                // ipv4hint addresses are connected to directly. Pass it only when it
                // points at the listed name itself, and route its hints; otherwise
                // answer empty, and the client falls back to A/AAAA.
                let records = r.answers.filter { $0.type == DNSType.https && $0.rclass == 1 && $0.name == name }
                let infos = records.map { DNSWire.parseSVCB($0.rdata) }
                let why: String? = !chain.cnames.isEmpty ? "CNAME"
                    : records.isEmpty ? "owner"
                    : infos.contains { $0 == nil } ? "unparseable"
                    : infos.contains { $0!.priority == 0 } ? "AliasMode"
                    : infos.contains { !$0!.targetIsRoot } ? "TargetName" : nil
                if answer.acceptable, why == nil {
                    for ip in infos.flatMap({ $0!.ipv4Hints }) where !routes.contains(ip) { routes.append(ip) }
                    if !routes.isEmpty { note = "routing \(routes.count) ipv4hint addresses" }
                } else if answer.acceptable || !chain.cnames.isEmpty {
                    let f = DNSWire.flattened(r, for: q)
                    reply = f.data
                    flattenedCNAMEs = f.cnames
                    if answer.acceptable { note = "not passed (\(why ?? "?")); answering no data" }
                }
            } else if !chain.cnames.isEmpty {
                let f = DNSWire.flattened(r, for: q)
                reply = f.data
                flattenedCNAMEs = f.cnames
                if q.question.type == DNSType.a {
                    routes = f.records.map { $0.rdata.map { String($0) }.joined(separator: ".") }
                }
                if answer.acceptable {
                    let ttl = f.records.map(\.ttl).min().map { ", ttl \($0)" } ?? ""
                    note = "flattened \(f.cnames) CNAMEs to \(f.records.count) records\(ttl)"
                }
            } else if answer.acceptable {
                routes = DNSWire.aRecords(in: r, for: name)
            }
        }
        noteFailures(attempts, servers: servers, name: name, type: q.question.type, answer: answer,
                     reply: reply, flattened: flattenedCNAMEs, note: note)
        // Synchronous: the reply waits for its routes. The route owner records each one
        // before its add, under the matched listed domain, so removing that domain (or
        // handing the address to the static list) is an owner change on one entry.
        if !routes.isEmpty { _ = owner.install(routes, owner: matched, name: name) }
        return reply
    }

    private func noteFailures(_ attempts: [UpstreamOutcome], servers: [UpstreamServer], name: String,
                              type: UInt16, answer: UpstreamAnswer, reply: Data, flattened: Int, note: String?) {
        var last: String?
        var failures = 0
        for (i, a) in attempts.enumerated() {
            switch a {
            case .timeout: failures += 1; last = "timeout from \(servers[i].address) on \(servers[i].interface)"
            case .error(let e):
                failures += 1
                last = "\(String(cString: strerror(e))) from \(servers[i].address) on \(servers[i].interface)"
            case .reply: break
            }
        }
        lock.lock()
        defer { lock.unlock() }
        if failures > 0 {
            let before = upstreamFailures
            upstreamFailures += failures
            if upstreamFailures / 100 > before / 100, let last {
                dnsLog("\(upstreamFailures) upstream failures so far (latest: \(last))")
            }
        }
        let typeName = DNSType.name(type)
        // Separate keys, so a no-answer line and an answer line don't suppress each other.
        func due(_ key: String) -> Bool {
            let now = DispatchTime.now()
            if let t = lastNoAnswerLog[key], now < t + 60 { return false }
            if lastNoAnswerLog.count > 1000 { lastNoAnswerLog.removeAll() }
            lastNoAnswerLog[key] = now
            return true
        }
        if !answer.acceptable, due("none \(name) \(typeName)") {
            let rcode = DNSWire.header([UInt8](reply))?.rcode ?? DNSRcode.servFail
            let what = rcode == DNSRcode.nxDomain ? "NXDOMAIN" : rcode == DNSRcode.noError ? "no data" : "SERVFAIL"
            let suffix = flattened > 0 ? " (flattened \(flattened) CNAMEs)" : ""
            dnsLog("no usable answer for \(name) \(typeName) from \(attempts.count) of \(servers.count) servers; answering \(what)\(suffix)")
        }
        if let note, due("answer \(name) \(typeName)") {
            dnsLog("answer for \(name) \(typeName): \(note)")
        }
    }
}

// ── Listeners ────────────────────────────────────────────────────────────────

/// UDP and TCP on 127.0.0.1 only, never INADDR_ANY: the forwarder is root and must
/// not be reachable from the network. Port 53, or 53530 when 53 is taken (published
/// with ServerPort).
final class Listeners {
    struct BindError: Error, CustomStringConvertible {
        let port: UInt16
        let what: String
        let code: Int32
        var description: String { "\(what) on 127.0.0.1:\(port): \(String(cString: strerror(code)))" }
    }

    static let maxInFlight = 64
    static let maxConnections = 16
    static let idleSeconds = 10.0
    static let maxDatagram = 4096

    private(set) var port: UInt16 = 0
    private let handler: QueryHandler
    private let ports: [UInt16]
    private var udpFD: Int32 = -1
    private var tcpFD: Int32 = -1
    private var udpSource: DispatchSourceRead?
    private var tcpSource: DispatchSourceRead?
    private let ioQueue = DispatchQueue(label: "me.kairyu.anywayconnect.dnsroute.io")
    private let workQueue = DispatchQueue(label: "me.kairyu.anywayconnect.dnsroute.work", attributes: .concurrent)
    private let lock = NSLock()
    private var inFlight = 0
    private var connections: Set<Int32> = []
    private var closed = false

    /// `ports` is for the harness; production always uses 53 then 53530.
    init(handler: QueryHandler, ports: [UInt16] = [53, 53530]) {
        self.handler = handler
        self.ports = ports
    }

    func start() throws {
        var lastError: BindError?
        for p in ports {
            switch Self.bindPair(p) {
            case .success(let (u, t)):
                udpFD = u; tcpFD = t; port = p
                startSources()
                return
            case .failure(let e):
                lastError = e
                // Only "in use" moves on to the fallback port; anything else is final.
                if e.code != EADDRINUSE { throw e }
            }
        }
        throw lastError ?? BindError(port: 0, what: "bind", code: EINVAL)
    }

    /// Both sockets or neither.
    private static func bindPair(_ port: UInt16) -> Result<(Int32, Int32), BindError> {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian   // 127.0.0.1
        func bindTo(_ fd: Int32) -> Int32 {
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        let u = socket(AF_INET, SOCK_DGRAM, 0)
        guard u >= 0 else { return .failure(BindError(port: port, what: "UDP socket", code: errno)) }
        guard bindTo(u) == 0 else {
            let e = errno; Darwin.close(u)
            return .failure(BindError(port: port, what: "UDP bind", code: e))
        }
        let t = socket(AF_INET, SOCK_STREAM, 0)
        guard t >= 0 else {
            let e = errno; Darwin.close(u)
            return .failure(BindError(port: port, what: "TCP socket", code: e))
        }
        // TCP only: lets a restart rebind while old connections sit in TIME_WAIT. On UDP
        // it would let a second socket share the port.
        var one: Int32 = 1
        _ = setsockopt(t, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        guard bindTo(t) == 0, listen(t, Int32(maxConnections)) == 0 else {
            let e = errno; Darwin.close(u); Darwin.close(t)
            return .failure(BindError(port: port, what: "TCP bind", code: e))
        }
        for fd in [u, t] {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        return .success((u, t))
    }

    private func startSources() {
        let u = DispatchSource.makeReadSource(fileDescriptor: udpFD, queue: ioQueue)
        let ufd = udpFD
        u.setEventHandler { [weak self] in self?.readDatagrams() }
        u.setCancelHandler { Darwin.close(ufd) }
        udpSource = u
        u.resume()
        let t = DispatchSource.makeReadSource(fileDescriptor: tcpFD, queue: ioQueue)
        let tfd = tcpFD
        t.setEventHandler { [weak self] in self?.acceptConnections() }
        t.setCancelHandler { Darwin.close(tfd) }
        tcpSource = t
        t.resume()
    }

    /// Stops listening and cuts open TCP connections. Queries already being answered
    /// finish, but their routes are refused once the route owner is stopping or shut
    /// down.
    func close() {
        lock.lock()
        closed = true
        let conns = connections
        lock.unlock()
        udpSource?.cancel()
        tcpSource?.cancel()
        udpSource = nil
        tcpSource = nil
        for fd in conns { shutdown(fd, SHUT_RDWR) }
    }

    private func takeSlot() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed, inFlight < Self.maxInFlight else { return false }
        inFlight += 1
        return true
    }

    private func releaseSlot() {
        lock.lock(); inFlight -= 1; lock.unlock()
    }

    private func readDatagrams() {
        var buf = [UInt8](repeating: 0, count: Self.maxDatagram)
        while true {
            var from = sockaddr_storage()
            var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = buf.withUnsafeMutableBytes { b in
                withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(udpFD, b.baseAddress!, b.count, 0, $0, &fromLen)
                    }
                }
            }
            guard n > 0 else { return }   // EAGAIN: drained
            // Over the limit the datagram is dropped; the client retries.
            guard takeSlot() else { continue }
            let msg = Data(buf[0..<n])
            let fd = udpFD
            workQueue.async { [self] in
                defer { releaseSlot() }
                guard let reply = handler.handle(msg, tcp: false) else { return }
                var to = from
                _ = reply.withUnsafeBytes { r in
                    withUnsafePointer(to: &to) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, r.baseAddress!, r.count, 0, $0, fromLen)
                        }
                    }
                }
            }
        }
    }

    private func acceptConnections() {
        while true {
            let c = accept(tcpFD, nil, nil)
            guard c >= 0 else { return }
            lock.lock()
            let full = closed || connections.count >= Self.maxConnections || inFlight >= Self.maxInFlight
            if !full { connections.insert(c) }
            lock.unlock()
            if full { Darwin.close(c); continue }
            var one: Int32 = 1
            _ = setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(c, F_SETFL, fcntl(c, F_GETFL) | O_NONBLOCK)
            _ = fcntl(c, F_SETFD, FD_CLOEXEC)
            // A thread per connection (at most 16), so idle connections never hold the
            // worker queue's threads that UDP queries need.
            let t = Thread { [self] in serve(c) }
            t.start()
        }
    }

    /// 2-byte length-prefixed messages, answered one at a time, until the client
    /// closes, 10 s pass with nothing to read, or the listeners close.
    private func serve(_ fd: Int32) {
        defer {
            lock.lock(); connections.remove(fd); lock.unlock()
            Darwin.close(fd)
        }
        while true {
            let idle = DispatchTime.now() + Self.idleSeconds
            guard let len = BSDUpstreamTransport.readExactly(fd, 2, idle) else { return }
            let n = Int(len[0]) << 8 | Int(len[1])
            guard n >= DNSWire.headerSize,
                  let body = BSDUpstreamTransport.readExactly(fd, n, DispatchTime.now() + Self.idleSeconds) else { return }
            // Over the in-flight limit: close, the client reconnects.
            guard takeSlot() else { return }
            let reply = handler.handle(Data(body), tcp: true)
            releaseSlot()
            guard let reply else { return }
            var framed = Data([UInt8(reply.count >> 8), UInt8(reply.count & 0xff)])
            framed.append(reply)
            guard BSDUpstreamTransport.writeAll(fd, framed, DispatchTime.now() + Self.idleSeconds) else { return }
        }
    }
}
