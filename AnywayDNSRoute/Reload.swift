import Foundation
// ── SIGHUP: what a reloaded config may change, and in which order ────────────
//
// The wrapper rewrites dnsroute.conf and sends SIGHUP on a reconnect (the physical
// pair may have moved) and on a live list update (the routes, the LAN flag, the
// proxy or the domains changed). Mode, tundev and vpnpid name the session itself: a
// change there means the config belongs to another session, so the reload is refused
// and the old config kept. Everything else is taken.
//
// The order matters for a domain change. The handler learns the new list first, then
// the DNS service follows it: it starts (listeners and the supplemental entry) when
// the first domain appears, republishes on a change, and is removed with the last
// domain. The handler must already match the new list when the entry changes, or a
// question the change sends here for a newly listed name would be answered unrouted.
// Then the route owner reconciles. For a reload that adds domains, two more steps
// follow, both before the ack (PreRoute.swift, DNSCacheFlush.swift): the added
// domains' own names are looked up on the VPN and the physical DNS and their
// addresses routed, and a system DNS cache flush is requested. Publishing the
// supplemental key does not reliably flush mDNSResponder's cache: an answer it held
// for a newly listed name was served for up to 2 min in the live run, unrouted.
//
// The reconcile is the whole of the route work. There is one ledger, keyed by
// destination, so a destination handed from a removed domain to the static list (or
// back) only changes its owners and runs no command; the routes of a removed domain
// that nothing else owns are deleted; a moved physical pair re-points every gateway
// route; and a reconnect reasserts the static routes, which a Wi-Fi toggle can drop
// from the kernel. Removing the last domain is an ordinary reload: the owner keeps
// running and keeps every route the list still names. Only disconnect (SIGTERM) ends
// it.
//
// Lives outside main.swift so the harness can drive it with a recording executor and a
// fake DNS service; it never touches the dynamic store or a socket itself.
enum ReloadPlan {
    /// The session fields that differ, in a fixed order. Empty means the reload may go on.
    static func refusals(old: DNSRouteConfig, new: DNSRouteConfig) -> [String] {
        var out: [String] = []
        if new.mode != old.mode { out.append("mode") }
        if new.tundev != old.tundev { out.append("tundev") }
        if new.vpnpid != old.vpnpid { out.append("vpnpid") }
        return out
    }

    /// Domains in `new` and not in `old`, in `new`'s order, and the reverse, in `old`'s.
    static func domainChange(old: DNSRouteConfig, new: DNSRouteConfig) -> (added: [String], removed: [String]) {
        let before = Set(old.domains), after = Set(new.domains)
        return (new.domains.filter { !before.contains($0) }, old.domains.filter { !after.contains($0) })
    }
}

/// Disconnect has begun: update.abort says `disconnect`. The wrapper writes it before
/// it TERMs the owner and keeps it until the next connect, so an update that stalled
/// past its own checks and reaches its start (or HUP) after the TERM still meets it
/// here. A conf written for an update is then refused before the owner touches any
/// route, the ledger, the pid file or the ack: no new owner can start, and a running
/// one doesn't take the conf. Connect and reconnect confs are never refused here
/// (connect clears the marker, and a reconnect can't follow a disconnect).
enum StartGate {
    static func refusal(reason: DNSRouteConfig.Reason, abortText: String?) -> String? {
        guard reason == .update, let abortText,
              abortText.trimmingCharacters(in: .whitespacesAndNewlines) == "disconnect" else { return nil }
        return "a live update after disconnect has begun"
    }
}

/// The DNS service for the listed domains: not running (no domains), serving, or
/// listed domains that could not be served (bind or publish failed). A failure never
/// stops route ownership.
enum DNSState: String {
    case off, running, failed
}

/// dnsroute.ack, the owner's answer to one dnsroute.conf. Written twice per conf: first
/// `accepted` once the conf has been read, then the final status. Strict grammar, one
/// key per line, read by the wrapper's wait_ack:
///
///   anyway-ack 1
///   token <digits>
///   status accepted|ok|refused|stopping
///   dns off|running|failed
///   proxy_route 0|1
///   routes <installed count> <failed count>
struct AckState: Equatable {
    enum Status: String {
        /// The conf was read; the work is still to come.
        case accepted
        /// Reconciled (individual routes may still have failed; see `failed`).
        case ok
        /// The conf belongs to another session; nothing was applied.
        case refused
        /// Disconnect has begun; the reconcile stopped or never ran.
        case stopping
    }

    var status: Status
    var dns: DNSState
    var proxyRoute: Bool = false
    var installed: Int = 0
    var failed: Int = 0

    static let header = "anyway-ack 1"

    func text(token: String) -> String {
        "\(Self.header)\ntoken \(token)\nstatus \(status.rawValue)\ndns \(dns.rawValue)\n"
            + "proxy_route \(proxyRoute ? 1 : 0)\nroutes \(installed) \(failed)\n"
    }

    /// The final ack for a reconcile's result.
    static func final(_ r: RouteOwner.ReconcileResult, dns: DNSState) -> AckState {
        AckState(status: r.status == .ok ? .ok : .stopping, dns: dns, proxyRoute: r.proxyRoute,
                 installed: r.installed, failed: r.failed)
    }
}

final class Reloader {
    private let handler: QueryHandler
    private let owner: RouteOwner
    /// Brings the DNS service in line with a domain list: starts it for the first
    /// domains, republishes on a change, removes it for none. Returns its state.
    private let dns: ([String]) -> DNSState
    /// Routes the added domains' own names (PreRouter.run) before the ack.
    private let preRoute: (_ added: [String], _ config: DNSRouteConfig) -> Void
    /// Asks for one system DNS cache flush (DNSCacheFlusher.request).
    private let flush: (_ reason: String) -> Void
    /// The DNS service as the last start or reload left it.
    private(set) var dnsState: DNSState

    init(handler: QueryHandler, owner: RouteOwner, dnsState: DNSState, dns: @escaping ([String]) -> DNSState,
         preRoute: @escaping (_ added: [String], _ config: DNSRouteConfig) -> Void = { _, _ in },
         flush: @escaping (_ reason: String) -> Void = { _ in }) {
        self.handler = handler
        self.owner = owner
        self.dnsState = dnsState
        self.dns = dns
        self.preRoute = preRoute
        self.flush = flush
    }

    /// Applies `fresh` on top of `old` and returns the config now in force (`old` when
    /// the reload is refused, `fresh` otherwise) and the final ack.
    func apply(old: DNSRouteConfig, fresh: DNSRouteConfig) -> (config: DNSRouteConfig, ack: AckState) {
        let refused = ReloadPlan.refusals(old: old, new: fresh)
        if !refused.isEmpty {
            dnsLog("reload refused: \(refused.joined(separator: ", ")) changed; keeping the old config")
            let held = owner.ledgerEntries
            return (old, AckState(status: .refused, dns: dnsState,
                                  proxyRoute: held.contains { $0.form == .scopedDefault }, installed: held.count))
        }
        handler.update(config: fresh)
        let change = ReloadPlan.domainChange(old: old, new: fresh)
        let listChanged = !change.added.isEmpty || !change.removed.isEmpty
        // A service that failed is tried again on every reload, so the wrapper's retry
        // of an exit 15 has something to retry.
        if listChanged || dnsState == .failed {
            dnsState = dns(fresh.domains)
            if dnsState == .failed {
                dnsLog("WARNING: DNS forwarding for the listed domains failed; their names are not routed")
            }
        }
        var r = owner.reconcile(ctx: fresh.context, input: fresh.input, reassert: fresh.reason == .reconnect)
        // A stopped reconcile means disconnect has begun: nothing more is added.
        if !change.added.isEmpty && r.status == .ok {
            preRoute(change.added, fresh)
            if dnsState == .running { flush("update: +\(change.added.count) domains") }
            let held = owner.ledgerEntries
            r.installed = held.count
            r.proxyRoute = held.contains { $0.form == .scopedDefault }
        }
        if listChanged {
            dnsLog("reloaded (\(fresh.reason.rawValue)): domains +\(change.added.count) -\(change.removed.count), \(r.installed) routes held")
        } else {
            dnsLog("reloaded (\(fresh.reason.rawValue)): \(r.installed) routes held")
        }
        return (fresh, AckState.final(r, dns: dnsState))
    }
}
