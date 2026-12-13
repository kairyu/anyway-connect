import Foundation

// ── Public IP ────────────────────────────────────────────────────────────────
// The address the internet sees, shown in the menu. Looked up from Cloudflare's
// trace endpoint, which is addressed by IP so it still answers when DNS is the
// thing that is broken. Strictly informational: nothing in the app acts on it.
//
// What it reports is the source address of traffic *to Cloudflare*. With split
// routing that is not necessarily the address every destination sees — anything
// routed around the tunnel goes out directly and may show another one.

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

/// Decides when to look the address up, and what the menu row says.
///
/// Main thread only. The rules, each of which exists for a reason:
///
/// - Never while the setting is off. Every path into a request goes through
///   `start()`, which checks it first.
/// - Never on the status poll. A lookup happens after a connect or disconnect the
///   app performed, when the menu opens on a result over a minute old, when the
///   setting is switched on, and when the user picks "Refresh status". That is all.
/// - At most one request in flight. A lookup asked for while one is running is
///   remembered and started when it finishes, not run alongside it.
/// - A result that belongs to a superseded network is thrown away. Every network
///   change bumps `generation`, and a result only lands if its generation is still
///   current — so the menu cannot show the address from before a connect.
final class PublicIPMonitor {
    typealias Fetcher = (@escaping (PublicIPInfo?) -> Void) -> Void

    /// How old a result may be before opening the menu looks again.
    static let maxAge: TimeInterval = 60

    private let isEnabled: () -> Bool
    private let fetcher: Fetcher
    private let now: () -> Date
    /// Called on the main thread after a lookup lands.
    var onChange: (() -> Void)?

    private(set) var info: PublicIPInfo?
    private(set) var failed = false
    private(set) var inFlight = false
    private var finishedAt: Date?
    private var generation = 0
    private var inFlightGeneration = 0
    private var pending = false
    private var lastEnabled: Bool

    init(isEnabled: @escaping () -> Bool,
         fetcher: @escaping Fetcher = { PublicIPLookup.fetch(completion: $0) },
         now: @escaping () -> Date = Date.init) {
        self.isEnabled = isEnabled
        self.fetcher = fetcher
        self.now = now
        self.lastEnabled = isEnabled()
    }

    /// Whether the menu should carry the row at all.
    var isShown: Bool { isEnabled() }

    var title: String {
        if let info {
            return "Public IP: \(info.ip)" + (info.country.map { " (\($0))" } ?? "")
        }
        return failed ? "Public IP: unavailable" : "Public IP: checking…"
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
        info = nil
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

    private func finish(_ result: PublicIPInfo?, generation gen: Int) {
        inFlight = false
        if gen == generation {
            info = result
            failed = result == nil
            finishedAt = now()
        }
        if pending {
            pending = false
            start()
        }
        onChange?()
    }
}
