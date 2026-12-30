import Foundation
// ── Upstream DNS: who is asked, how, and what the client gets back ───────────
//
// The forwarder is a stub in front of two sets of servers: the VPN's DNS (reached
// through the tunnel) and the physical network's DNS (reached through phys_if). Every
// socket is pinned to its interface with IP_BOUND_IF, so a VPN DNS query can never
// leak out the physical path in Include mode, and a physical query can never be
// captured by the tunnel's default route in Exclude mode.
//
// The policy that turns the attempts into one reply is pure and tested on its own.
// Its one hard rule: the system never receives REFUSED. mDNSResponder treats REFUSED
// from a supplemental resolver as final for the name and stops asking anyone else, so
// one VPN server refusing a public name would break that name system-wide. Every
// reply this file produces has rcode 0, 2 or 3, or is an upstream's rcode-0/3 reply.
struct UpstreamServer: Equatable {
    var address: String
    var interface: String
}

enum UpstreamOutcome {
    case reply(Data)
    case timeout
    case error(Int32)
}

protocol UpstreamTransport {
    /// One attempt. `msg` is the client's query with the client's ID; the transport
    /// sends it with a fresh ID and returns only a reply that matches that ID and
    /// echoes the question.
    func exchange(_ msg: Data, server: UpstreamServer, tcp: Bool, deadline: DispatchTime) -> UpstreamOutcome
}

/// The reply for the client, and the upstream response it came from (nil when it was
/// synthesised).
struct UpstreamAnswer {
    var data: Data
    var response: DNSResponse?
    /// True when it came from an acceptable reply, the only kind routes are taken from.
    var acceptable: Bool
}

enum UpstreamPolicy {
    static let udpAttempt = 1.5
    static let tcpAttempt = 3.0
    static let queryBudget = 4.5

    /// Include: the VPN DNS first, the list being what the VPN resolves. Exclude: the
    /// physical DNS first, the list being what leaves the tunnel.
    static func order(mode: SplitMode, vpn: [UpstreamServer], phys: [UpstreamServer]) -> [UpstreamServer] {
        mode == .include ? vpn + phys : phys + vpn
    }

    /// NOERROR with an answer of the asked type. SERVFAIL, REFUSED, NXDOMAIN, and
    /// NOERROR with no such answer (a CNAME alone counts as empty) move on to the next
    /// server. A truncated NOERROR reply is accepted as-is: the client sees TC and
    /// retries over TCP, which is forwarded over TCP.
    static func isAcceptable(_ reply: DNSResponse, qtype: UInt16) -> Bool {
        reply.rcode == DNSRcode.noError && (reply.truncated || reply.hasAnswer(ofType: qtype))
    }

    /// The first acceptable reply; else the first NXDOMAIN; else the first NOERROR
    /// without data; else a synthesised SERVFAIL. The client's ID is put back. A
    /// reply that doesn't parse counts as nothing at all.
    static func finalAnswer(attempts: [UpstreamOutcome], query: DNSQuery) -> UpstreamAnswer {
        var firstNX: (Data, DNSResponse)?
        var firstNoData: (Data, DNSResponse)?
        for a in attempts {
            guard case .reply(let data) = a, let h = DNSWire.header([UInt8](data)),
                  let r = DNSWire.parseResponse(data, expectID: h.id, expectQuestion: query.question) else { continue }
            if isAcceptable(r, qtype: query.question.type) {
                return UpstreamAnswer(data: DNSWire.withID(data, query.header.id), response: r, acceptable: true)
            }
            if r.rcode == DNSRcode.nxDomain, firstNX == nil { firstNX = (data, r) }
            if r.rcode == DNSRcode.noError, firstNoData == nil { firstNoData = (data, r) }
        }
        if let (d, r) = firstNX ?? firstNoData {
            return UpstreamAnswer(data: DNSWire.withID(d, query.header.id), response: r, acceptable: false)
        }
        return UpstreamAnswer(data: DNSWire.servFail(for: query), response: nil, acceptable: false)
    }

    /// Asks `servers` in order until one gives an acceptable reply or the 4.5 s budget
    /// runs out. Each attempt gets 1.5 s (UDP) or 3 s (TCP), cut to what is left.
    static func run(_ raw: Data, query: DNSQuery, servers: [UpstreamServer], tcp: Bool,
                    transport: UpstreamTransport,
                    now: () -> DispatchTime = { .now() }) -> (answer: UpstreamAnswer, attempts: [UpstreamOutcome]) {
        let end = now() + queryBudget
        var attempts: [UpstreamOutcome] = []
        for s in servers {
            let start = now()
            guard start < end else { break }
            let deadline = min(start + (tcp ? tcpAttempt : udpAttempt), end)
            let outcome = transport.exchange(raw, server: s, tcp: tcp, deadline: deadline)
            attempts.append(outcome)
            if case .reply(let data) = outcome, let h = DNSWire.header([UInt8](data)),
               let r = DNSWire.parseResponse(data, expectID: h.id, expectQuestion: query.question),
               isAcceptable(r, qtype: query.question.type) {
                break
            }
        }
        return (finalAnswer(attempts: attempts, query: query), attempts)
    }
}

// ── BSD sockets ──────────────────────────────────────────────────────────────

/// One socket per attempt, bound to the server's interface. UDP is connected, so the
/// kernel only delivers datagrams from the server's address, and an ICMP port
/// unreachable surfaces as ECONNREFUSED instead of a 1.5 s wait.
final class BSDUpstreamTransport: UpstreamTransport {
    func exchange(_ msg: Data, server: UpstreamServer, tcp: Bool, deadline: DispatchTime) -> UpstreamOutcome {
        guard case .ok(let q) = DNSWire.parseQuery(msg) else { return .error(EINVAL) }
        // Looked up per query: the tunnel and the physical interface can be recreated
        // with a new index across a reconnect.
        var ifIndex = if_nametoindex(server.interface)
        guard ifIndex != 0 else { return .error(ENXIO) }
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = in_port_t(53).bigEndian
        guard inet_pton(AF_INET, server.address, &sin.sin_addr) == 1 else { return .error(EINVAL) }

        let fd = socket(AF_INET, tcp ? SOCK_STREAM : SOCK_DGRAM, 0)
        guard fd >= 0 else { return .error(errno) }
        defer { close(fd) }
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return .error(errno)
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let id = UInt16.random(in: 0...UInt16.max)
        let out = DNSWire.withID(msg, id)
        let rc = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            guard tcp, errno == EINPROGRESS else { return .error(errno) }
            guard Self.wait(fd, POLLOUT, deadline) else { return .timeout }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 { return .error(err) }
        }
        func matches(_ d: Data) -> Bool {
            DNSWire.parseResponse(d, expectID: id, expectQuestion: q.question) != nil
        }
        if tcp {
            var framed = Data([UInt8(out.count >> 8), UInt8(out.count & 0xff)])
            framed.append(out)
            guard Self.writeAll(fd, framed, deadline) else { return .error(errno == 0 ? EPIPE : errno) }
            // Keep reading until a matching reply or the deadline: a mismatch is ignored.
            while true {
                guard let lenBytes = Self.readExactly(fd, 2, deadline) else { return .timeout }
                let n = Int(lenBytes[0]) << 8 | Int(lenBytes[1])
                guard n > 0, let body = Self.readExactly(fd, n, deadline) else { return .timeout }
                if matches(Data(body)) { return .reply(Data(body)) }
            }
        }
        let sent = out.withUnsafeBytes { send(fd, $0.baseAddress!, $0.count, 0) }
        guard sent == out.count else { return .error(errno) }
        var buf = [UInt8](repeating: 0, count: 65535)
        while true {
            guard Self.wait(fd, POLLIN, deadline) else { return .timeout }
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress!, $0.count, 0) }
            if n < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                return .error(errno)
            }
            let d = Data(buf[0..<n])
            if matches(d) { return .reply(d) }
        }
    }

    /// poll() until `events` or the deadline. False on timeout or a poll error.
    static func wait(_ fd: Int32, _ events: Int32, _ deadline: DispatchTime) -> Bool {
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return false }
            let ms = Int32(min((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1, 60_000))
            var p = pollfd(fd: fd, events: Int16(events), revents: 0)
            let r = poll(&p, 1, ms)
            if r > 0 { return true }
            if r < 0 && errno != EINTR { return false }
        }
    }

    static func readExactly(_ fd: Int32, _ count: Int, _ deadline: DispatchTime) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
            if n > 0 { got += n; continue }
            if n == 0 { return nil }
            guard errno == EAGAIN || errno == EINTR, wait(fd, POLLIN, deadline) else { return nil }
        }
        return buf
    }

    static func writeAll(_ fd: Int32, _ data: Data, _ deadline: DispatchTime) -> Bool {
        let bytes = [UInt8](data)
        var off = 0
        while off < bytes.count {
            let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + off, bytes.count - off) }
            if n > 0 { off += n; continue }
            guard n < 0, errno == EAGAIN || errno == EINTR, wait(fd, POLLOUT, deadline) else { return false }
        }
        return true
    }
}
