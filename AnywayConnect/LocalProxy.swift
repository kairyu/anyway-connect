import Darwin
import Foundation
import SystemConfiguration

// ── Local VPN proxy ──────────────────────────────────────────────────────────
//
// An opt-in SOCKS5 proxy on 127.0.0.1 that applies the profile's proxy rules
// (ProxyRuleSet) to every CONNECT. SOCKS5 only: a SOCKS4 client gets SOCKS4's
// refusal, anything else (an HTTP GET included) is closed without an answer.
//
// It runs in the app process and needs no privilege. Every outgoing socket, TCP and
// DNS alike, is pinned to an interface with IP_BOUND_IF before it connects:
//
// - Proxy: the utun, so the connection can only leave through the tunnel. In Include
//   mode the route owner holds a scoped default route on the utun for the whole
//   session (see route-wrapper.sh, SCOPED_WANTED, and RouteLedger.desired), which is
//   what makes a bound socket reach destinations outside the Include list; live check
//   4 showed an unscoped table alone gives ENETUNREACH. When the tunnel is down, or
//   the device has gone, the client gets "network unreachable" and the connection is
//   never retried unbound: failing closed is the whole point.
// - Direct: the physical interface of the network service that has a router
//   (PhysicalNetwork). configd gives every such service a default route: unscoped
//   while it is primary (Include mode, or no VPN), scoped (flag I) under a full
//   tunnel's default, because vpnc-script marks the utun service OverridePrimary and
//   the physical service keeps its Router (live check 4 used an en0-bound proxy in
//   Exclude mode). Names are looked up on that service's DNS servers, over the same
//   interface. With no such service, or no route on it, the client gets "network
//   unreachable": a Direct connection is never sent unbound, so it can't end up in
//   the VPN. Loopback destinations are bound to lo0.
//
// Threads, not the main queue: one accept thread, and per session one thread for
// the handshake plus one for the second relay direction, all with blocking I/O.
// Status changes reach the main queue through onStatusChange.
//
// Foundation, Darwin and SystemConfiguration only, no AppKit, so
// test/test-split-tunnel.sh can compile it into the harness and exercise the parsers
// and a loopback listener.

/// The SOCKS5 wire format (RFC 1928), as pure functions over bytes.
enum SOCKS5 {
    enum Reply: UInt8 {
        case succeeded = 0x00
        case generalFailure = 0x01
        case networkUnreachable = 0x03
        case hostUnreachable = 0x04
        case connectionRefused = 0x05
        case timedOut = 0x06
        case commandNotSupported = 0x07
        case addressTypeNotSupported = 0x08
    }

    enum Address: Equatable {
        case ipv4(String)
        case domain(String)
    }

    struct Request: Equatable {
        var address: Address
        var port: UInt16
    }

    enum Greeting: Equatable {
        case incomplete
        /// "No authentication" was offered; `consumed` bytes belong to the greeting.
        case accepted(consumed: Int)
        /// Only methods we don't do: answer 0xFF and close.
        case noAcceptableMethod
        case invalid
    }

    enum RequestParse: Equatable {
        case incomplete
        case ok(Request, consumed: Int)
        /// Answer with this code and close.
        case refused(Reply)
    }

    /// VER NMETHODS METHODS...
    static func parseGreeting(_ b: [UInt8]) -> Greeting {
        guard let ver = b.first else { return .incomplete }
        guard ver == 5 else { return .invalid }
        guard b.count >= 2 else { return .incomplete }
        let n = Int(b[1])
        guard b.count >= 2 + n else { return .incomplete }
        return b[2..<(2 + n)].contains(0x00) ? .accepted(consumed: 2 + n) : .noAcceptableMethod
    }

    /// VER CMD RSV ATYP DST.ADDR DST.PORT. CONNECT only; IPv4 and domain names only,
    /// because the tunnel carries no IPv6 this proxy could use.
    static func parseRequest(_ b: [UInt8]) -> RequestParse {
        if let ver = b.first, ver != 5 { return .refused(.generalFailure) }
        guard b.count >= 4 else { return .incomplete }
        guard b[2] == 0 else { return .refused(.generalFailure) }
        guard b[1] == 0x01 else { return .refused(.commandNotSupported) }
        switch b[3] {
        case 0x01:
            guard b.count >= 10 else { return .incomplete }
            let ip = b[4..<8].map(String.init).joined(separator: ".")
            return .ok(Request(address: .ipv4(ip), port: UInt16(b[8]) << 8 | UInt16(b[9])), consumed: 10)
        case 0x03:
            guard b.count >= 5 else { return .incomplete }
            let len = Int(b[4])
            // A zero-length name can't be looked up; anything outside printable-range
            // ASCII (NUL included) never names a host and must not reach getaddrinfo.
            guard len >= 1 else { return .refused(.generalFailure) }
            guard b.count >= 5 + len + 2 else { return .incomplete }
            let name = b[5..<(5 + len)]
            guard name.allSatisfy({ $0 > 0x20 && $0 < 0x7f }) else { return .refused(.generalFailure) }
            let port = UInt16(b[5 + len]) << 8 | UInt16(b[6 + len])
            return .ok(Request(address: .domain(String(decoding: name, as: UTF8.self)), port: port),
                       consumed: 7 + len)
        default:
            // 0x04 is IPv6; anything else is unknown. Either way 0x08.
            return .refused(.addressTypeNotSupported)
        }
    }

    /// VER REP RSV ATYP BND.ADDR BND.PORT, always with an IPv4 address (0.0.0.0:0
    /// when there is nothing to report).
    static func reply(code: Reply, bound: (ip: String, port: UInt16)? = nil) -> [UInt8] {
        var addr: [UInt8] = [0, 0, 0, 0]
        var port: UInt16 = 0
        if let bound, let v = SplitTunnelRules.ipv4Value(bound.ip) {
            addr = [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
            port = bound.port
        }
        return [0x05, code.rawValue, 0x00, 0x01] + addr + [UInt8(port >> 8), UInt8(port & 0xff)]
    }
}

final class LocalVPNProxy {
    enum Status: Equatable {
        case off
        case listening(port: Int)
        /// The bind failed (EADDRINUSE, or EACCES). The proxy stays off until the
        /// port or the switch changes; it never moves to another port by itself,
        /// because tools are configured against the number.
        case portInUse(port: Int)
    }

    /// What a connection is bound to: the utun's index, and the session it came from.
    struct Tunnel {
        let index: UInt32
        let session: SplitSession
    }

    /// Where a Direct connection goes out.
    struct DirectEgress: Equatable {
        var interface: String
        var index: UInt32
        /// The service's own DNS servers, IPv4, without the VPN's.
        var dns: [String]
    }

    static let maxSessions = 256
    private static let greetingTimeoutMs = 10_000
    private static let connectTimeoutMs: Int32 = 10_000
    private static let dnsTimeoutMs = 1_500
    private static let socketBuffer: Int32 = 1 << 20

    let sessionDir: String
    let sessionOwner: uid_t

    /// Called on the main queue after the status changes.
    var onStatusChange: ((Status) -> Void)?
    /// One line per connection decided, at most (ProxyLogLimiter), on a session thread.
    var onLog: ((String) -> Void)?
    /// The physical way out for Direct, looked up per connection, with the tunnel when
    /// it is up. The test seam: the harness points it at lo0 or at nothing.
    var physical: (Tunnel?) -> DirectEgress? = { PhysicalNetwork.current(excludingDNS: $0?.session.vpnDNS ?? []) }
    /// Replaces currentTunnel() for each connection when set: the harness's stand-in
    /// for a utun. Set both seams before start().
    var tunnel: (() -> Tunnel?)?

    private let lock = NSLock()
    private var _status: Status = .off
    private var _rules = ProxyRuleSet.allProxy
    private var logLimiter = ProxyLogLimiter()
    private var wakeFD: Int32 = -1
    private var acceptDone: DispatchSemaphore?
    private var sessions = 0
    private var sessionCache: (key: [Int], session: SplitSession?)?

    /// The session file's directory and owner are the test seam: the harness points
    /// them at a directory it owns, or at one with no session at all.
    init(sessionDir: String = "/var/run/anyway-connect", sessionOwner: uid_t = 0) {
        self.sessionDir = sessionDir
        self.sessionOwner = sessionOwner
    }

    var status: Status { locked { _status } }

    /// The rules each CONNECT is decided by, a snapshot of the active profile's
    /// (AppDelegate.syncProxy). Replacing it takes effect on the next connection;
    /// connections already relaying keep the way they were given. Until the app sets
    /// it, everything goes through the VPN.
    var rules: ProxyRuleSet {
        get { locked { _rules } }
        set { locked { _rules = newValue } }
    }

    // ── Listener ─────────────────────────────────────────────────────────────

    /// Listen on 127.0.0.1:port. Already listening there: nothing. Listening
    /// elsewhere: restarted on the new port.
    func start(port: Int) {
        if status == .listening(port: port) { return }
        stopListener()
        guard (1024...65535).contains(port) else { setStatus(.portInUse(port: port)); return }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { setStatus(.portInUse(port: port)); return }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port)).bigEndian
        addr.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 128) == 0 else {
            let e = errno
            close(fd)
            if status != .portInUse(port: port) {
                NSLog("AnywayConnect: local proxy can't listen on 127.0.0.1:\(port): \(String(cString: strerror(e)))")
            }
            setStatus(.portInUse(port: port))
            return
        }
        // Non-blocking so an accept() after poll() can't hang on a client that has
        // already gone. Accepted sockets inherit it and are switched back.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        // A socket pair rather than a pipe, so the wake-up write can't raise SIGPIPE
        // if the accept loop has already exited on its own.
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            close(fd)
            setStatus(.portInUse(port: port))
            return
        }
        Self.noSigPipe(pair[0])
        Self.noSigPipe(pair[1])
        let done = DispatchSemaphore(value: 0)
        locked {
            wakeFD = pair[1]
            acceptDone = done
        }
        let wakeRead = pair[0]
        let thread = Thread { [self] in
            acceptLoop(fd, wake: wakeRead)
            done.signal()
        }
        thread.name = "LocalVPNProxy.accept"
        thread.start()
        setStatus(.listening(port: port))
    }

    /// Close the listener. Sessions already relaying carry on until they end.
    func stop() {
        stopListener()
        setStatus(.off)
    }

    private func stopListener() {
        let (wake, done) = locked { () -> (Int32, DispatchSemaphore?) in
            let w = wakeFD, d = acceptDone
            wakeFD = -1
            acceptDone = nil
            return (w, d)
        }
        guard wake >= 0 else { return }
        var b: UInt8 = 1
        _ = write(wake, &b, 1)
        // The accept loop closes the listening socket before it signals, so the
        // port is free again when this returns; a restart on the same port depends
        // on that.
        _ = done?.wait(timeout: .now() + 2)
        close(wake)
    }

    private func acceptLoop(_ fd: Int32, wake: Int32) {
        defer {
            close(fd)
            close(wake)
        }
        while true {
            var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: wake, events: Int16(POLLIN), revents: 0)]
            let r = poll(&fds, 2, -1)
            if r < 0 {
                if errno == EINTR { continue }
                NSLog("AnywayConnect: local proxy poll failed: \(String(cString: strerror(errno)))")
                return
            }
            if fds[1].revents != 0 { return }
            if fds[0].revents & Int16(POLLERR | POLLNVAL) != 0 { return }
            guard fds[0].revents & Int16(POLLIN) != 0 else { continue }
            let c = accept(fd, nil, nil)
            guard c >= 0 else { continue }
            _ = fcntl(c, F_SETFL, fcntl(c, F_GETFL) & ~O_NONBLOCK)
            Self.noSigPipe(c)
            guard reserveSession() else {
                close(c)
                continue
            }
            Thread.detachNewThread { [self] in
                serve(c)
                close(c)
                releaseSession()
            }
        }
    }

    private func reserveSession() -> Bool {
        locked {
            guard sessions < Self.maxSessions else { return false }
            sessions += 1
            return true
        }
    }

    private func releaseSession() { locked { sessions -= 1 } }

    private func setStatus(_ s: Status) {
        let changed = locked { () -> Bool in
            guard _status != s else { return false }
            _status = s
            return true
        }
        guard changed else { return }
        DispatchQueue.main.async { [weak self] in self?.onStatusChange?(s) }
    }

    // ── Tunnel binding ───────────────────────────────────────────────────────

    /// The tunnel to bind to, or nil when the VPN is down. Looked up per
    /// connection, so a reconnect (same index, new address) needs no restart.
    func currentTunnel() -> Tunnel? {
        guard let s = loadSession() else { return nil }
        if kill(s.vpnpid, 0) != 0 && errno != EPERM { return nil }
        let index = if_nametoindex(s.tundev)
        guard index != 0, Self.interface(s.tundev, has: s.tunAddr) else { return nil }
        return Tunnel(index: index, session: s)
    }

    var isVPNUp: Bool { currentTunnel() != nil }

    /// ServerRoutes.loadSession does the safety checks (O_NOFOLLOW, regular file,
    /// owner, mode, size); this only skips re-reading a file that hasn't changed.
    private func loadSession() -> SplitSession? {
        var st = stat()
        guard lstat(sessionDir + "/" + ServerRoutes.sessionFile, &st) == 0 else {
            locked { sessionCache = nil }
            return nil
        }
        let key = [Int(st.st_ino), st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec, Int(st.st_size)]
        if let c = locked({ sessionCache }), c.key == key { return c.session }
        let s = ServerRoutes.loadSession(dir: sessionDir, expectedOwner: sessionOwner)
        locked { sessionCache = (key, s) }
        return s
    }

    private static func interface(_ name: String, has address: String) -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(list) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = p {
            defer { p = ifa.pointee.ifa_next }
            guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
                  String(cString: ifa.pointee.ifa_name) == name else { continue }
            let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { dotted($0.pointee.sin_addr) }
            if ip == address { return true }
        }
        return false
    }

    // ── Sessions ─────────────────────────────────────────────────────────────

    private func serve(_ c: Int32) {
        let deadline = Self.deadline(ms: Self.greetingTimeoutMs)
        guard let first = Self.readSome(c, until: deadline), let byte = first.first else { return }
        switch byte {
        case 0x05:
            socks(c, first, deadline: deadline)
        case 0x04:
            // SOCKS4: "request rejected or failed".
            _ = Self.writeAll(c, [0x00, 0x5B])
        default:
            return
        }
    }

    private func socks(_ c: Int32, _ initial: [UInt8], deadline: UInt64) {
        var buf = initial
        greeting: while true {
            switch SOCKS5.parseGreeting(buf) {
            case .incomplete:
                guard let more = Self.readSome(c, until: deadline) else { return }
                buf += more
            case .invalid:
                return
            case .noAcceptableMethod:
                _ = Self.writeAll(c, [0x05, 0xFF])
                return
            case .accepted(let n):
                buf = Array(buf[n...])
                break greeting
            }
        }
        guard Self.writeAll(c, [0x05, 0x00]) else { return }

        var request: SOCKS5.Request
        request: while true {
            switch SOCKS5.parseRequest(buf) {
            case .incomplete:
                guard let more = Self.readSome(c, until: deadline) else { return }
                buf += more
            case .refused(let code):
                _ = Self.writeAll(c, SOCKS5.reply(code: code))
                return
            case .ok(let r, let n):
                request = r
                buf = Array(buf[n...])
                break request
            }
        }

        let host: String
        switch request.address {
        case .ipv4(let a): host = a
        case .domain(let n): host = n
        }
        let decision = rules.decide(host)
        let tunnel = self.tunnel.map { $0() } ?? currentTunnel()
        let target: (ip: in_addr, index: UInt32)
        switch decision.action {
        case .proxy:
            log(host, "VPN", decision, note: tunnel?.session.tundev ?? "VPN down, refused")
            guard let tunnel else {
                _ = Self.writeAll(c, SOCKS5.reply(code: .networkUnreachable))
                return
            }
            switch Self.resolve(host, { name in Self.lookup(name, tunnel: tunnel) }) {
            case .found(let a): target = (a, tunnel.index)
            case .failed(let code):
                _ = Self.writeAll(c, SOCKS5.reply(code: code))
                return
            }
        case .direct:
            // Loopback never leaves the Mac, so it needs no physical network: localhost
            // and 127.x go to lo0 even with no router anywhere.
            if let a = Self.loopbackTarget(host) {
                log(host, "Direct", decision, note: "lo0")
                target = (a, if_nametoindex("lo0"))
                break
            }
            guard let egress = physical(tunnel) else {
                log(host, "Direct", decision, note: "no physical network")
                _ = Self.writeAll(c, SOCKS5.reply(code: .networkUnreachable))
                return
            }
            switch Self.resolve(host, { name in Self.lookupDirect(name, egress: egress, tunnel: tunnel) }) {
            case .found(let a):
                // A name that resolves to loopback: lo0, as a socket bound to en0 can't reach it.
                let loop = Self.isLoopback(a)
                log(host, "Direct", decision, note: loop ? "lo0" : egress.interface)
                target = (a, loop ? if_nametoindex("lo0") : egress.index)
            case .failed(let code):
                log(host, "Direct", decision, note: egress.interface)
                _ = Self.writeAll(c, SOCKS5.reply(code: code))
                return
            }
        }
        let ip = target.ip

        let remote: Int32
        switch Self.connectBound(ip, port: request.port, index: target.index) {
        case .failure(let code):
            _ = Self.writeAll(c, SOCKS5.reply(code: code))
            return
        case .success(let fd):
            remote = fd
        }
        defer { close(remote) }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(remote, $0, &len) }
        }
        let bound = named == 0 ? (ip: Self.dotted(local.sin_addr), port: UInt16(bigEndian: local.sin_port)) : nil
        guard Self.writeAll(c, SOCKS5.reply(code: .succeeded, bound: bound)) else { return }
        // A client may send data before it has read the reply; keep it.
        if !buf.isEmpty, !Self.writeAll(remote, buf) { return }
        Self.setBuffers(c)
        relay(c, remote)
    }

    // ── Outgoing connections ─────────────────────────────────────────────────

    private enum Connect {
        case success(Int32)
        case failure(SOCKS5.Reply)
    }

    private static func connectBound(_ ip: in_addr, port: UInt16, index: UInt32) -> Connect {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return .failure(.generalFailure) }
        // Before anything else: an unbound socket must never connect.
        guard bindToInterface(fd, index) else {
            let e = errno
            close(fd)
            return .failure(replyCode(for: e))
        }
        noSigPipe(fd)
        setBuffers(fd)
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var sa = sockaddr_in()
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = port.bigEndian
        sa.sin_addr = ip
        let r = withUnsafePointer(to: &sa) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if r != 0 {
            let e = errno
            guard e == EINPROGRESS else {
                close(fd)
                return .failure(replyCode(for: e))
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var n: Int32
            repeat { n = poll(&pfd, 1, connectTimeoutMs) } while n < 0 && errno == EINTR
            guard n > 0 else {
                close(fd)
                return .failure(n == 0 ? .timedOut : .generalFailure)
            }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
            guard soErr == 0 else {
                close(fd)
                return .failure(replyCode(for: soErr))
            }
        }
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        return .success(fd)
    }

    /// ENXIO: the utun is gone. ENETUNREACH/ENETDOWN: nothing on it reaches there.
    /// Both read as the VPN being down.
    private static func replyCode(for e: Int32) -> SOCKS5.Reply {
        switch e {
        case ECONNREFUSED: return .connectionRefused
        case ETIMEDOUT: return .timedOut
        case ENXIO, ENETUNREACH, ENETDOWN: return .networkUnreachable
        case EHOSTUNREACH, EHOSTDOWN: return .hostUnreachable
        default: return .generalFailure
        }
    }

    private static func bindToInterface(_ fd: Int32, _ index: UInt32) -> Bool {
        var idx = index
        return setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size)) == 0
    }

    // ── Name lookups (socks5h) ───────────────────────────────────────────────

    private enum Lookup {
        case found(in_addr)
        /// The interface the lookup was bound to is gone.
        case vpnDown
        case notFound
    }

    private enum Resolved {
        case found(in_addr)
        case failed(SOCKS5.Reply)
    }

    /// An address as sent, or a name looked up with `lookup`.
    private static func resolve(_ host: String, _ lookup: (String) -> Lookup) -> Resolved {
        if let a = inAddr(host) { return .found(a) }
        switch lookup(host) {
        case .found(let a): return .found(a)
        case .vpnDown: return .failed(.networkUnreachable)
        case .notFound: return .failed(.hostUnreachable)
        }
    }

    /// The VPN's DNS servers first, over a UDP socket bound to the utun. Then the
    /// system resolver: kept by the user's choice in live check 4, and the
    /// connection that follows is still bound to the utun.
    private static func lookup(_ name: String, tunnel: Tunnel) -> Lookup {
        for server in tunnel.session.vpnDNS {
            switch queryA(name, server: server, index: tunnel.index) {
            case .found(let a): return .found(a)
            case .vpnDown: return .vpnDown
            case .notFound: continue
            }
        }
        return systemLookup(name)
    }

    /// Direct: the physical service's DNS servers, over a UDP socket bound to its
    /// interface, never the VPN's. The system resolver only when it isn't the VPN's
    /// (the VPN is down, or Include mode, where the physical service keeps it), and
    /// for a name without a dot, which needs its search domains.
    private static func lookupDirect(_ name: String, egress: DirectEgress, tunnel: Tunnel?) -> Lookup {
        if !name.contains(".") {
            for server in egress.dns {
                switch queryA(name, server: server, index: egress.index) {
                case .found(let a): return .found(a)
                case .vpnDown: return .vpnDown
                case .notFound: continue
                }
            }
        }
        guard directMaySystemResolve(name, tunnelMode: tunnel?.session.mode) else { return .notFound }
        return systemLookup(name)
    }

    /// Whether a Direct lookup may fall back to the system resolver: a name without a dot
    /// (it needs the search domains); with the VPN down; or in Include mode, where the
    /// physical service keeps the system resolver. Not in Exclude mode with the VPN up,
    /// where the system resolver is the VPN's, and a Direct name must not be looked up there.
    static func directMaySystemResolve(_ name: String, tunnelMode: SplitMode?) -> Bool {
        !name.contains(".") || tunnelMode == nil || tunnelMode == .include
    }

    /// localhost, or an address in 127.0.0.0/8 as sent: where a Direct connection goes to
    /// lo0 without asking for a physical network.
    static func loopbackTarget(_ host: String) -> in_addr? {
        if host == "localhost" { return inAddr("127.0.0.1") }
        guard let a = inAddr(host), isLoopback(a) else { return nil }
        return a
    }

    private static func systemLookup(_ name: String) -> Lookup {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &res) == 0, let first = res else { return .notFound }
        defer { freeaddrinfo(res) }
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let ai = p {
            if ai.pointee.ai_family == AF_INET, let sa = ai.pointee.ai_addr {
                let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                return .found(a)
            }
            p = ai.pointee.ai_next
        }
        return .notFound
    }

    private static func queryA(_ name: String, server: String, index: UInt32) -> Lookup {
        let id = UInt16.random(in: 0...UInt16.max)
        guard let query = DNSWire.buildQuery(name: name, type: DNSType.a, id: id),
              case .ok(let parsed) = DNSWire.parseQuery(query),
              let dst = inAddr(server) else { return .notFound }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return .notFound }
        defer { close(fd) }
        guard bindToInterface(fd, index) else { return errno == ENXIO ? .vpnDown : .notFound }
        noSigPipe(fd)
        var sa = sockaddr_in()
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = UInt16(53).bigEndian
        sa.sin_addr = dst
        let connected = withUnsafePointer(to: &sa) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return errno == ENXIO ? .vpnDown : .notFound }
        let sent = query.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        guard sent == query.count else { return .notFound }
        let deadline = Self.deadline(ms: dnsTimeoutMs)
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let wait = remainingMs(deadline)
            guard wait > 0 else { return .notFound }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let n = poll(&pfd, 1, wait)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return .notFound }
            let got = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            // A refused port shows up here as ECONNREFUSED on a connected UDP socket.
            guard got > 0 else { return .notFound }
            // Anything that doesn't match the ID and question is stale or spoofed:
            // keep waiting for the real answer within the same deadline.
            guard let resp = DNSWire.parseResponse(Data(buf[0..<got]), expectID: id,
                                                   expectQuestion: parsed.question) else { continue }
            guard resp.rcode == DNSRcode.noError,
                  let ip = DNSWire.aRecords(in: resp, for: name).first,
                  let a = inAddr(ip) else { return .notFound }
            return .found(a)
        }
    }

    // ── Relay ────────────────────────────────────────────────────────────────

    /// Both directions with blocking I/O, one on this thread and one on another. EOF
    /// is passed on as a half-close; an error tears both sides down, which also
    /// unblocks the other direction. No idle timeout: ssh sessions are long-lived.
    private func relay(_ client: Int32, _ remote: Int32) {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            Self.pump(from: remote, to: client)
            done.signal()
        }
        Self.pump(from: client, to: remote)
        done.wait()
    }

    private static func pump(from src: Int32, to dst: Int32) {
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buf.withUnsafeMutableBytes { read(src, $0.baseAddress, $0.count) }
            if n == 0 {
                shutdown(dst, SHUT_WR)
                return
            }
            if n < 0 {
                if errno == EINTR { continue }
                shutdown(src, SHUT_RDWR)
                shutdown(dst, SHUT_RDWR)
                return
            }
            guard writeAll(dst, buf, count: n) else {
                shutdown(src, SHUT_RDWR)
                shutdown(dst, SHUT_RDWR)
                return
            }
        }
    }

    // ── Small helpers ────────────────────────────────────────────────────────

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func noSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func setBuffers(_ fd: Int32) {
        var size = socketBuffer
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func deadline(ms: Int) -> UInt64 {
        DispatchTime.now().uptimeNanoseconds + UInt64(ms) * 1_000_000
    }

    private static func remainingMs(_ deadline: UInt64) -> Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline > now else { return 0 }
        return Int32(min((deadline - now) / 1_000_000 + 1, UInt64(Int32.max)))
    }

    /// Up to 4 KiB once something arrives before the deadline; nil on timeout, EOF
    /// or error.
    private static func readSome(_ fd: Int32, until deadline: UInt64) -> [UInt8]? {
        while true {
            let wait = remainingMs(deadline)
            guard wait > 0 else { return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let n = poll(&pfd, 1, wait)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            var buf = [UInt8](repeating: 0, count: 4096)
            let got = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { return nil }
            return Array(buf[0..<got])
        }
    }

    @discardableResult
    private static func writeAll(_ fd: Int32, _ bytes: [UInt8], count: Int? = nil) -> Bool {
        let total = count ?? bytes.count
        var off = 0
        while off < total {
            let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + off, total - off) }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            off += n
        }
        return true
    }

    private static func inAddr(_ s: String) -> in_addr? {
        guard let v = SplitTunnelRules.ipv4Value(s) else { return nil }
        return in_addr(s_addr: in_addr_t(v).bigEndian)
    }

    private static func dotted(_ a: in_addr) -> String {
        SplitTunnelRules.dotted(UInt32(bigEndian: a.s_addr))
    }

    private static func isLoopback(_ a: in_addr) -> Bool {
        UInt32(bigEndian: a.s_addr) >> 24 == 127
    }

    /// "[anyway-proxy] <host> → VPN (rule 2)", through the limiter.
    private func log(_ host: String, _ way: String, _ d: ProxyDecision, note: String? = nil) {
        guard let onLog else { return }
        let detail = [d.reasonText, note].compactMap { $0 }.joined(separator: ", ")
        let line = "[anyway-proxy] \(host) → \(way) (\(detail))"
        let now = DispatchTime.now().uptimeNanoseconds / 1_000_000_000
        guard let out = locked({ logLimiter.admit(line, now: now) }) else { return }
        onLog(out)
    }
}

/// At most one line per connection, and fewer when they come fast: the same line is
/// written once per `repeatSeconds`, and no more than `perMinute` lines a minute. The
/// next line written says how many were left out.
struct ProxyLogLimiter {
    static let repeatSeconds: UInt64 = 60
    static let perMinute = 30
    private var lastSeen: [String: UInt64] = [:]
    private var windowStart: UInt64 = 0
    private var inWindow = 0
    private(set) var skipped = 0

    /// The line to write, or nil to leave it out. `now` in seconds, any epoch.
    mutating func admit(_ line: String, now: UInt64) -> String? {
        if now >= windowStart + 60 {
            windowStart = now
            inWindow = 0
            lastSeen = lastSeen.filter { now < $0.value + Self.repeatSeconds }
        }
        if let t = lastSeen[line], now < t + Self.repeatSeconds {
            skipped += 1
            return nil
        }
        guard inWindow < Self.perMinute else {
            skipped += 1
            return nil
        }
        inWindow += 1
        lastSeen[line] = now
        guard skipped > 0 else { return line }
        defer { skipped = 0 }
        return line + " (\(skipped) more not logged)"
    }
}

/// The physical network a Direct connection uses: the service with a router that the
/// system would use without the VPN. Read from the dynamic store per connection, so a
/// network change needs nothing.
enum PhysicalNetwork {
    struct Service: Equatable {
        var id: String
        var interface: String
        /// configd keeps a default route on every service with a router: unscoped for
        /// the primary one, scoped (flag I) for the rest. Without one, a socket bound
        /// to the interface has no route out.
        var hasRouter: Bool
        var dns: [String]
    }

    /// Tunnels and loopback are never the physical way out.
    static func isPhysicalCandidate(_ name: String) -> Bool {
        !["utun", "ipsec", "ppp", "lo", "gif", "stf"].contains { name.hasPrefix($0) } && !name.isEmpty
    }

    /// The primary service when it is physical (Include mode, no VPN); under a full
    /// tunnel, where the utun is primary, the first physical service with a router in
    /// the service order. Its DNS without the VPN's, at most three.
    static func choose(primaryInterface: String?, serviceOrder: [String], services: [Service],
                       excludingDNS vpnDNS: [String]) -> (interface: String, dns: [String])? {
        let usable = services.filter { $0.hasRouter && isPhysicalCandidate($0.interface) }
        let rank = { (s: Service) -> Int in serviceOrder.firstIndex(of: s.id) ?? Int.max }
        let pick = usable.first { $0.interface == primaryInterface }
            ?? usable.sorted { (rank($0), $0.id) < (rank($1), $1.id) }.first
        guard let pick else { return nil }
        var dns: [String] = []
        for d in pick.dns where SplitTunnelRules.ipv4Value(d) != nil && !vpnDNS.contains(d) && !dns.contains(d) {
            dns.append(d)
            if dns.count == 3 { break }
        }
        return (pick.interface, dns)
    }

    static func current(excludingDNS vpnDNS: [String]) -> LocalVPNProxy.DirectEgress? {
        guard let store = SCDynamicStoreCreate(nil, "AnywayConnect.proxy" as CFString, nil, nil) else { return nil }
        func dict(_ key: String) -> [String: Any]? { SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any] }
        let primary = dict("State:/Network/Global/IPv4")?["PrimaryInterface"] as? String
        let order = dict("Setup:/Network/Global/IPv4")?["ServiceOrder"] as? [String] ?? []
        let keys = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/[^/]+/IPv4" as CFString) as? [String] ?? []
        var services: [Service] = []
        for key in keys {
            let parts = key.split(separator: "/")
            guard parts.count == 5, let v = dict(key), let name = v["InterfaceName"] as? String else { continue }
            let id = String(parts[3])
            // Setup: holds manually configured DNS, which wins; State: what DHCP gave.
            let dns = (dict("Setup:/Network/Service/\(id)/DNS")?["ServerAddresses"] as? [String]).flatMap { $0.isEmpty ? nil : $0 }
                ?? dict("State:/Network/Service/\(id)/DNS")?["ServerAddresses"] as? [String] ?? []
            services.append(Service(id: id, interface: name, hasRouter: v["Router"] != nil, dns: dns))
        }
        guard let c = choose(primaryInterface: primary, serviceOrder: order, services: services,
                             excludingDNS: vpnDNS) else { return nil }
        let index = if_nametoindex(c.interface)
        guard index != 0 else { return nil }
        return LocalVPNProxy.DirectEgress(interface: c.interface, index: index, dns: c.dns)
    }
}

extension ProxyRuleSet {
    init(_ s: LocalProxySettings) {
        self.init(rules: s.rules, defaultAction: s.defaultAction)
    }
}
