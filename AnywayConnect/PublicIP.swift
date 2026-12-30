import Foundation
import Network

// ── Public IP ────────────────────────────────────────────────────────────────
// The address the internet sees, shown in the menu. Looked up from Cloudflare's
// trace endpoint, which is addressed by IP so it still answers when DNS is the
// thing that is broken. Strictly informational: nothing in the app acts on it.
//
// One request reports the source address of traffic *to Cloudflare*. With split
// routing two destinations can see two addresses, so then both are asked for, each
// from a connection bound to its interface (PublicIPPlan): the physical one for
// traffic that bypasses the VPN, the utun for the VPN's egress. A bound socket is
// routed with that interface's scoped table, so it needs a route there that covers
// 1.1.1.1 (live-checks.md, check 4). The physical interface always has its default
// (scoped, flag I, under a full tunnel's). The utun has one in Exclude mode, and in
// Include mode the route owner holds a scoped default on it for the whole session
// (owner `egress`, whether or not the Local VPN proxy is on). Whenever netstat shows a
// utun route covering 1.1.1.1, the VPN's address is asked for; when it shows none (a
// session started by older support files, or the owner couldn't add it) it isn't,
// and the menu says so.

/// The address as Cloudflare saw it, and the country it placed it in.
struct PublicIPInfo: Equatable {
    let ip: String
    /// ISO 3166 alpha-2, or nil when the response had none we could trust.
    let country: String?
}

enum PublicIPLookup {
    static let traceURL = URL(string: "https://1.1.1.1/cdn-cgi/trace")!
    static let timeout: TimeInterval = 5
    /// The real body is ~250 bytes. Anything far beyond that is not the trace
    /// page, and there is no reason to keep reading it.
    static let maxBytes = 4096

    /// Pull `ip=` and `loc=` out of a trace body; every other line is ignored.
    ///
    /// The ip must be a syntactically valid IPv4 or IPv6 address or the whole
    /// response is rejected, since it is the only thing shown. A loc that is not
    /// two uppercase letters is dropped rather than failing the lookup.
    static func parse(_ data: Data) -> PublicIPInfo? {
        guard data.count <= maxBytes, let text = String(data: data, encoding: .utf8) else { return nil }
        var ip: String?
        var loc: String?
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("ip=") { ip = String(line.dropFirst(3)) }
            else if line.hasPrefix("loc=") { loc = String(line.dropFirst(4)) }
        }
        guard let ip, isValidIPAddress(ip) else { return nil }
        return PublicIPInfo(ip: ip, country: loc.flatMap { isValidCountry($0) ? $0 : nil })
    }

    static func isValidIPAddress(_ s: String) -> Bool {
        // Address characters only, before inet_pton sees it. macOS's inet_pton
        // accepts a zone suffix ("fe80::1%en0"), which is never a public address,
        // and withCString stops at a NUL, so "1.2.3.4\0junk" would otherwise pass
        // with the junk still in the string we display.
        guard !s.isEmpty, s.unicodeScalars.allSatisfy({
            ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0)
                || $0 == ":" || $0 == "."
        }) else { return false }
        var v4 = in_addr()
        var v6 = in6_addr()
        return s.withCString { inet_pton(AF_INET, $0, &v4) == 1 || inet_pton(AF_INET6, $0, &v6) == 1 }
    }

    static func isValidCountry(_ s: String) -> Bool {
        s.unicodeScalars.count == 2 && s.unicodeScalars.allSatisfy { $0.value >= 65 && $0.value <= 90 }
    }

    /// One request. `completion` is called exactly once, on a background queue,
    /// with nil for any failure: transport error, timeout, non-200, an oversized
    /// body, or a body that does not parse.
    static func fetch(url: URL = traceURL, timeout: TimeInterval = timeout,
                      completion: @escaping (PublicIPInfo?) -> Void) {
        // Ephemeral, with cookies and caching explicitly off as well: this request
        // should leave nothing behind and carry nothing from a previous one.
        // Certificate validation is left at the default.
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        let capped = CappedFetch(limit: maxBytes) { data, failure in
            if let failure {
                // The reason only. The body is never logged.
                NSLog("AnywayConnect: public IP lookup failed: \(failure)")
                completion(nil)
                return
            }
            guard let info = data.flatMap(parse) else {
                NSLog("AnywayConnect: public IP lookup failed: unrecognised response")
                completion(nil)
                return
            }
            completion(info)
        }
        let session = URLSession(configuration: cfg, delegate: capped, delegateQueue: nil)
        session.dataTask(with: url).resume()
        // The session holds its delegate until invalidated; this lets it go once
        // the single task has finished.
        session.finishTasksAndInvalidate()
    }
}

/// Reads a response body up to a byte limit and abandons it past that, rather
/// than downloading whatever the server sends and checking afterwards.
private final class CappedFetch: NSObject, URLSessionDataDelegate {
    private let limit: Int
    private var body = Data()
    private var failure: String?
    private var completion: ((Data?, String?) -> Void)?

    init(limit: Int, completion: @escaping (Data?, String?) -> Void) {
        self.limit = limit
        self.completion = completion
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            failure = "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"
            completionHandler(.cancel)
            return
        }
        // -1 means the length was not declared; the running count below covers it.
        if http.expectedContentLength > Int64(limit) {
            failure = "response larger than \(limit) bytes"
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        body.append(data)
        if body.count > limit {
            failure = "response larger than \(limit) bytes"
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let done = completion
        completion = nil
        if let failure { done?(nil, failure) }
        else if let error { done?(nil, error.localizedDescription) }
        else { done?(body, nil) }
    }
}

// ── Both addresses with split routing ────────────────────────────────────────

/// Which way a request to 1.1.1.1 goes.
enum PublicIPPath: String, Equatable {
    case direct
    case vpn
}

/// How one lookup reaches Cloudflare.
enum PublicIPRoute: Hashable {
    /// Wherever the routing table sends it: today's single request.
    case system
    /// From a socket bound to this interface.
    case bound(String)
}

/// What to ask for, from the session and the kernel's routing table. Pure.
enum PublicIPPlan: Equatable {
    /// Not connected, or a full tunnel with no list of the user's: one request.
    case single
    /// One request per side. A nil interface is a side with no route to ask over;
    /// `system` is the side an unbound request takes, whose address is the one the
    /// single-address readers (MCP's public_ip) keep getting.
    case split(direct: String?, vpn: String?, system: PublicIPPath)

    /// 1.1.1.1, the trace endpoint's address.
    static let target: UInt32 = 0x0101_0101

    /// - Parameters:
    ///   - session: the live session (ServerRoutes.loadSession), nil when not connected.
    ///   - record: the session's live record: what list it applied.
    ///   - kernel: `netstat -rn -f inet`; nil when it couldn't be read, which keeps
    ///     today's single request.
    static func make(session: SplitSession?, record: LiveSplit.Record?, kernel: [KernelRoute]?) -> PublicIPPlan {
        guard let session, let kernel else { return .single }
        let tun = session.tundev
        // Exclude mode with nothing listed is the full tunnel: one address. Without a
        // record the list isn't known, and the single request stays.
        if session.mode == .exclude {
            guard let record, !(record.routes.isEmpty && record.domains.isEmpty) else { return .single }
        }
        let system: PublicIPPath = KernelRoutes.lookup(target, in: kernel)?.netif == tun ? .vpn : .direct
        // Scoped or not: a socket bound to the utun can use either.
        let vpnRoute = kernel.contains { $0.netif == tun && (IPv4Net($0.destination)?.contains(target) ?? false) }
        // The physical default: unscoped in Include mode, scoped (flag I) under a full
        // tunnel's default. Never another utun.
        let defaults = kernel.filter { $0.destination == "0.0.0.0/0" && $0.netif != tun && !$0.netif.hasPrefix("utun")
            && $0.netif != "lo0" }
        let physical = (defaults.first { !$0.isScoped } ?? defaults.first)?.netif
        return .split(direct: physical, vpn: vpnRoute ? tun : nil, system: system)
    }

    /// The route each side is asked over: its interface, or the unbound request when
    /// that side is where 1.1.1.1 goes anyway; nil when it can't be asked.
    func route(_ side: PublicIPPath) -> PublicIPRoute? {
        guard case .split(let direct, let vpn, let system) = self else { return side == .direct ? .system : nil }
        let name = side == .direct ? direct : vpn
        if let name { return .bound(name) }
        return system == side ? .system : nil
    }
}

/// What the last lookup found.
struct PublicIPReading: Equatable {
    enum Side: Equatable {
        case known(PublicIPInfo)
        /// The request failed.
        case unavailable
        /// No route to ask over (PublicIPPlan.route returned nil).
        case notMeasured
    }
    /// What an unbound request sees: the one address with a single plan, the side
    /// 1.1.1.1 is routed to with a split one. nil when that failed.
    var system: PublicIPInfo?
    /// Both sides with split routing; nil with one address.
    var direct: Side?
    var vpn: Side?

    var isSplit: Bool { direct != nil && vpn != nil }

    static let vpnNotMeasuredText = "The VPN's address isn't checked: 1.1.1.1 goes direct and the VPN has no "
        + "route a request could take. In Include mode, reconnecting adds one."
    static let directNotMeasuredText = "The direct address isn't checked: no network interface besides the VPN "
        + "has a default route."

    static func text(_ info: PublicIPInfo) -> String {
        info.ip + (info.country.map { " (\($0))" } ?? "")
    }

    /// One side's menu row: "Direct IP: 203.0.113.7 (JP)", "VPN IP: not checked".
    static func menuLine(_ side: Side, _ path: PublicIPPath) -> String {
        let name = path == .vpn ? "VPN IP: " : "Direct IP: "
        switch side {
        case .known(let i): return name + text(i)
        case .unavailable: return name + "unavailable"
        case .notMeasured: return name + "not checked"
        }
    }

    /// The Status window's value for one side: one line, the long reason being the
    /// menu row's tooltip and MCP's `reason`.
    static func statusValue(_ side: Side, _ path: PublicIPPath) -> String {
        switch side {
        case .known(let i): return text(i)
        case .unavailable: return "Unavailable"
        case .notMeasured:
            return path == .vpn ? "Not checked: no route through the VPN to 1.1.1.1"
                                : "Not checked: no network besides the VPN has a default route"
        }
    }

    /// Why a side wasn't checked, in full.
    static func notMeasuredReason(_ path: PublicIPPath) -> String {
        path == .vpn ? vpnNotMeasuredText : directNotMeasuredText
    }

    /// Ask for whatever `plan` says, concurrently, and hand back one reading.
    /// `fetch` is called once per side that can be asked; `completion` once.
    static func lookup(plan: PublicIPPlan,
                       fetch: @escaping (PublicIPRoute, @escaping (PublicIPInfo?) -> Void) -> Void,
                       completion: @escaping (PublicIPReading) -> Void) {
        guard case .split(_, _, let system) = plan else {
            fetch(.system) { completion(PublicIPReading(system: $0)) }
            return
        }
        let lock = NSLock()
        let group = DispatchGroup()
        var got: [PublicIPPath: Side] = [:]
        for side in [PublicIPPath.direct, .vpn] {
            guard let route = plan.route(side) else { got[side] = .notMeasured; continue }
            group.enter()
            fetch(route) { info in
                lock.lock()
                got[side] = info.map { .known($0) } ?? .unavailable
                lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .global(qos: .utility)) {
            lock.lock()
            let direct = got[.direct] ?? .unavailable, vpn = got[.vpn] ?? .unavailable
            lock.unlock()
            var sys: PublicIPInfo?
            if case .known(let i) = (system == .vpn ? vpn : direct) { sys = i }
            completion(PublicIPReading(system: sys, direct: direct, vpn: vpn))
        }
    }
}

extension PublicIPLookup {
    /// One request over either route: URLSession when unbound, as before, and a
    /// Network.framework connection pinned to the interface when bound.
    static func fetch(route: PublicIPRoute, completion: @escaping (PublicIPInfo?) -> Void) {
        switch route {
        case .system: fetch(completion: completion)
        case .bound(let name): fetchBound(interface: name, completion: completion)
        }
    }

    /// The trace over HTTPS from a connection that may only use `interface`
    /// (NWParameters.requiredInterface, the Network.framework form of IP_BOUND_IF).
    /// TLS is validated as the URLSession request is: the default trust evaluation for
    /// 1.1.1.1. A connection that has no route on the interface fails at once rather
    /// than waiting. `completion` is called exactly once, on a background queue.
    static func fetchBound(interface name: String, timeout: TimeInterval = timeout,
                           completion: @escaping (PublicIPInfo?) -> Void) {
        // An interface name from netstat; anything else is not one.
        guard !name.isEmpty, name.count <= 15, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              let iface = IPv4Address("1.1.1.1%" + name)?.interface else {
            NSLog("AnywayConnect: public IP lookup failed: no interface \(name)")
            completion(nil)
            return
        }
        let params = NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options())
        params.requiredInterface = iface
        let conn = NWConnection(host: "1.1.1.1", port: 443, using: params)
        let queue = DispatchQueue(label: "com.kairyu.anywayconnect.public-ip.\(name)")
        var done = false
        var data = Data()
        // Headers plus the capped body.
        let cap = maxBytes + 4096
        func finish(_ info: PublicIPInfo?, _ failure: String?) {
            guard !done else { return }
            done = true
            conn.cancel()
            if let failure { NSLog("AnywayConnect: public IP lookup over \(name) failed: \(failure)") }
            completion(info)
        }
        func receive() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { chunk, _, complete, error in
                if let chunk { data.append(chunk) }
                if data.count > cap { return finish(nil, "response larger than \(cap) bytes") }
                if complete || error != nil {
                    guard let body = httpBody(data) else { return finish(nil, error.map { "\($0)" } ?? "unrecognised response") }
                    guard let info = parse(body) else { return finish(nil, "unrecognised response") }
                    return finish(info, nil)
                }
                receive()
            }
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let req = "GET /cdn-cgi/trace HTTP/1.1\r\nHost: 1.1.1.1\r\nAccept: */*\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(req.utf8), completion: .contentProcessed { error in
                    if let error { finish(nil, "\(error)") }
                })
                receive()
            case .waiting(let error):
                // No route on the interface, or it is down: a wait would only time out.
                finish(nil, "\(error)")
            case .failed(let error):
                finish(nil, "\(error)")
            default:
                break
            }
        }
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) { finish(nil, "timed out") }
    }

    /// The body of a complete HTTP/1.x 200 response, or nil. Chunked responses are
    /// not expected from this endpoint and are refused; a Content-Length cuts the body.
    static func httpBody(_ data: Data) -> Data? {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[data.startIndex..<sep.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let status = lines.first, status.hasPrefix("HTTP/1.1 200") || status.hasPrefix("HTTP/1.0 200") else {
            return nil
        }
        var body = data[sep.upperBound...]
        for line in lines.dropFirst() {
            let l = line.lowercased()
            if l.hasPrefix("transfer-encoding:") && l.contains("chunked") { return nil }
            if l.hasPrefix("content-length:") {
                guard let n = Int(l.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)),
                      n >= 0, n <= body.count else { return nil }
                body = body.prefix(n)
            }
        }
        return Data(body)
    }
}

/// Decides when to look the address up, and what the menu row says.
///
/// Main thread only. The rules, each of which exists for a reason:
///
/// - Never while the setting is off. Every path into a request goes through
///   `start()`, which checks it first.
/// - Never on the status poll. A lookup happens after a connect or disconnect the
///   app performed, when the menu opens on a result over a minute old, when the
///   setting is switched on, and when the user picks "Refresh status". That is all.
/// - At most one lookup in flight. A lookup asked for while one is running is
///   remembered and started when it finishes, not run alongside it. With split
///   routing a lookup is the two requests of one PublicIPPlan, asked together.
/// - A result that belongs to a superseded network is thrown away. Every network
///   change bumps `generation`, and a result only lands if its generation is still
///   current — so the menu cannot show the address from before a connect.
final class PublicIPMonitor {
    typealias Fetcher = (@escaping (PublicIPReading) -> Void) -> Void

    /// How old a result may be before opening the menu looks again.
    static let maxAge: TimeInterval = 60

    private let isEnabled: () -> Bool
    private let fetcher: Fetcher
    private let now: () -> Date
    /// Called on the main thread after a lookup lands.
    var onChange: (() -> Void)?

    /// The last lookup's result; nil before one lands, and after the network changed.
    private(set) var reading: PublicIPReading?
    /// The single address, or the one an unbound request sees with split routing.
    var info: PublicIPInfo? { reading?.system }
    private(set) var failed = false
    private(set) var inFlight = false
    private var finishedAt: Date?
    private var generation = 0
    private var inFlightGeneration = 0
    private var pending = false
    private var lastEnabled: Bool

    init(isEnabled: @escaping () -> Bool,
         fetcher: @escaping Fetcher = { done in
             PublicIPReading.lookup(plan: .single, fetch: PublicIPLookup.fetch(route:completion:), completion: done)
         },
         now: @escaping () -> Date = Date.init) {
        self.isEnabled = isEnabled
        self.fetcher = fetcher
        self.now = now
        self.lastEnabled = isEnabled()
    }

    /// Whether the menu should carry the row at all.
    var isShown: Bool { isEnabled() }

    /// The menu's rows: one ("Public IP: …") with one address, two ("Direct IP: …"
    /// and "VPN IP: …") with split routing, so the menu stays as narrow as before.
    var menuRows: [(title: String, toolTip: String?)] {
        if let r = reading, let d = r.direct, let v = r.vpn {
            return [(PublicIPReading.menuLine(d, .direct),
                     d == .notMeasured ? PublicIPReading.directNotMeasuredText : "What destinations that bypass the VPN see."),
                    (PublicIPReading.menuLine(v, .vpn),
                     v == .notMeasured ? PublicIPReading.vpnNotMeasuredText : "What destinations through the VPN see.")]
        }
        if let info {
            return [("Public IP: " + PublicIPReading.text(info), nil)]
        }
        return [(failed ? "Public IP: unavailable" : "Public IP: checking…", nil)]
    }

    /// The Status window's rows; none while the setting is off.
    var statusRows: [StatusRow] {
        guard isShown else { return [] }
        if let r = reading, let d = r.direct, let v = r.vpn {
            return [StatusRow(label: "Public IP (direct)", value: PublicIPReading.statusValue(d, .direct)),
                    StatusRow(label: "Public IP (VPN)", value: PublicIPReading.statusValue(v, .vpn))]
        }
        let value = info.map(PublicIPReading.text) ?? (failed ? "Unavailable" : "Checking…")
        return [StatusRow(label: "Public IP", value: value)]
    }

    /// A connect or disconnect has begun. Whatever is in flight now describes the
    /// network being left, so it must not land. The address already shown stays,
    /// because until the operation completes it is still the right one.
    func networkChanging() {
        generation += 1
        pending = false
    }

    /// A connect or disconnect has completed: forget the old address and look again.
    func networkChanged() {
        reset()
        start()
    }

    /// The tunnel changed without the app driving it — a drop seen by the status
    /// poll, say. The old address is wrong now, but the poll must never cause a
    /// request, so this only forgets; the next menu open does the lookup.
    func forget() {
        reset()
    }

    /// The menu is about to open. Look again only if there is no result, or the
    /// one there is has gone stale.
    func menuWillOpen() {
        if let t = finishedAt, now().timeIntervalSince(t) <= Self.maxAge { return }
        start()
    }

    /// The user picked "Refresh status": look again now, however recent the result.
    /// The only way to catch a network change the app did not drive (a Wi-Fi switch,
    /// a wake) inside `maxAge`. The address shown stays until the answer lands, and a
    /// lookup already running for the current network is left to finish rather than
    /// joined by a second. Only for the menu item, never for the status poll.
    func refreshRequested() {
        start()
    }

    /// Pick up a change to the setting. Returns true if it changed, so the caller
    /// knows to add or remove the menu row. Switching on looks the address up;
    /// switching off discards anything in flight.
    @discardableResult
    func syncSetting() -> Bool {
        let enabled = isEnabled()
        guard enabled != lastEnabled else { return false }
        lastEnabled = enabled
        reset()
        if enabled { start() }
        return true
    }

    private func reset() {
        generation += 1
        reading = nil
        failed = false
        finishedAt = nil
        pending = false
    }

    private func start() {
        guard isEnabled() else { return }
        if inFlight {
            // The running request belongs to an older network; queue a fresh one
            // behind it instead of starting a second.
            if inFlightGeneration != generation { pending = true }
            return
        }
        inFlight = true
        inFlightGeneration = generation
        let gen = generation
        fetcher { [weak self] result in
            DispatchQueue.main.async { self?.finish(result, generation: gen) }
        }
    }

    private func finish(_ result: PublicIPReading, generation gen: Int) {
        inFlight = false
        if gen == generation {
            reading = result
            failed = result.system == nil
            finishedAt = now()
        }
        if pending {
            pending = false
            start()
        }
        onChange?()
    }
}
