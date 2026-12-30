import Foundation
// ── Flushing the system DNS cache after a domain is added ────────────────────
//
// Publishing the supplemental resolver entry does not reliably flush mDNSResponder's
// cache. An answer it already held for a name that has just been listed (from the
// physical DNS, unrouted) kept being served until its TTL ran out: in the live run
// the first query for a newly added github.com reached the forwarder 32 s and once
// 2 min 16 s after the owner logged `serving 1 domains`. So the owner flushes
// explicitly, once at connect after publishing the entry and after every live update
// that adds a domain.
//
// Exactly two fixed commands, spawned with ProcessRouteExecutor's posix_spawn (an
// argument vector, no shell, a fixed environment, nothing interpolated):
//
//   /usr/bin/killall -HUP mDNSResponder
//   /usr/bin/dscacheutil -flushcache
//
// This is Apple's documented cache flush. `launchctl kill SIGHUP
// system/com.apple.mDNSResponder.reloaded` was tried first and fails even as root:
// launchd answers "Not privileged to signal service." for this Apple system service
// (seen live on 2026-12-27). `system/com.apple.mDNSResponder` fails with
// `Could not find service`. killall's -HUP matches the process name exactly.
//
// SIGHUP makes mDNSResponder flush its cache; it does not restart it. No other
// signal is ever sent, and the argument vectors are constants. A plain `killall`
// without -HUP would terminate mDNSResponder; the harness asserts the vector.
//
// Rate limited, so a burst of edits flushes once: a request waits `settle` seconds
// for others to join it and never runs within `minInterval` of the previous flush. A
// request made while one is waiting joins it. A failed command is logged on the
// flush's one line and never fails the update that asked for it.
final class DNSCacheFlusher {
    struct Command: Equatable {
        let path: String
        let args: [String]
    }

    /// The only commands this file runs.
    static let commands: [Command] = [
        Command(path: "/usr/bin/killall", args: ["-HUP", "mDNSResponder"]),
        Command(path: "/usr/bin/dscacheutil", args: ["-flushcache"]),
    ]
    static let settle = 0.5
    static let minInterval = 5.0

    typealias Run = (_ command: Command) -> (status: Int32, stderr: String)
    typealias Schedule = (_ delay: Double, _ block: @escaping () -> Void) -> Void

    private let lock = NSLock()
    private var pending = false
    private var pendingReasons: [String] = []
    private var last: Double?
    private let run: Run
    private let schedule: Schedule
    private let now: () -> Double
    private let settle: Double
    private let minInterval: Double

    /// Defaults are production: the real spawn, on a private serial queue, on the
    /// monotonic clock. The harness passes a recording `run` and a manual `schedule`.
    init(run: @escaping Run = { c in ProcessRouteExecutor(path: c.path).run(c.args) },
         schedule: Schedule? = nil,
         now: @escaping () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 },
         settle: Double = DNSCacheFlusher.settle, minInterval: Double = DNSCacheFlusher.minInterval) {
        self.run = run
        let q = DispatchQueue(label: "me.kairyu.anywayconnect.dnsroute.flush")
        self.schedule = schedule ?? { delay, block in q.asyncAfter(deadline: .now() + delay, execute: block) }
        self.now = now
        self.settle = settle
        self.minInterval = minInterval
    }

    /// Asks for one flush. True when this request scheduled it, false when it joined
    /// one already waiting.
    @discardableResult
    func request(_ reason: String) -> Bool {
        lock.lock()
        if !pendingReasons.contains(reason) { pendingReasons.append(reason) }
        if pending { lock.unlock(); return false }
        pending = true
        let t = now()
        let earliest = last.map { $0 + minInterval } ?? t
        let delay = max(settle, earliest - t)
        lock.unlock()
        schedule(delay) { [self] in fire() }
        return true
    }

    private func fire() {
        lock.lock()
        pending = false
        last = now()
        let reasons = pendingReasons
        pendingReasons = []
        lock.unlock()
        var parts: [String] = []
        var ok = true
        for c in Self.commands {
            let r = run(c)
            let name = ([c.path.split(separator: "/").last.map(String.init) ?? c.path] + c.args).joined(separator: " ")
            if r.status == 0 {
                parts.append("\(name): ok")
            } else {
                ok = false
                parts.append("\(name): \(RouteRules.reason(r))")
            }
        }
        let why = reasons.joined(separator: ", ")
        dnsLog("\(ok ? "flushed the system DNS cache" : "DNS cache flush FAILED, carrying on") (\(why)): "
               + parts.joined(separator: "; "))
    }
}
