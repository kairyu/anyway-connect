import Foundation
// ── RouteOwner: the single writer of the session's routes ────────────────────
//
// Every route of a session that isn't vpnc-script's is added and deleted here: the
// user's static entries, the LAN kept on-link, the Local VPN proxy's scoped default
// and the listed domains' answers. One process, one ledger, one serial queue, so
// there is no second writer whose withdrawal could delete a route this one still
// needs. Three rules hold:
//
//  * Record before install. The ledger (routes.ledger) names every route before its
//    add runs: a reconcile writes its intent (what is there plus everything it is
//    about to add) before the first add, and the DNS reply path appends one line and
//    fsyncs it before its add. A failed write means no add. So the ledger is always a
//    superset of what is installed, and shutdown, or the next start's sweep after a
//    crash, can find every route.
//  * Never delete a route it didn't add. "File exists" on the reply path means
//    someone else owns that route: it is answered as present, recorded nowhere and
//    never deleted. On-link entries are recorded (so ownership survives a restart) but
//    never deleted by anyone: the LAN route is the system's own.
//  * One entry per destination, carrying all its owners. Handing a destination from
//    a listed domain to the static list, or back, changes its owners and runs no
//    command.
//
// All work runs on one private serial queue and every public method blocks on it
// (queue.sync). The query handler relies on that: install() returns only once every
// route is in place or has failed, so the reply that follows can't race its own
// route. requestStop() is the exception: it only sets a flag, from any thread, which
// the running reconcile checks between route commands.
//
// One piece of work runs on that queue after its reconcile has returned: re-pointing
// the domain-only pairs after a gateway change. Near the 2000-entry domain cap that is
// thousands of route spawns, and an install() waiting behind all of them would hold
// every listed name's reply for over a minute. So the reconcile re-points the static,
// LAN and proxy entries itself and leaves the domain-only pairs to small batches
// (repointBatch entries each) queued one after another; an install() waits for at
// most the batch in progress. An answer for an address still waiting is re-pointed
// first, inside that install(), so its route still precedes its reply. Each such
// pair costs the cheap reply-path add (scoped twin, then plain, no drain) after the
// recorded delete: 4 spawns instead of 6.
final class RouteOwner {
    struct ReconcileResult: Equatable {
        enum Status: Equatable { case ok, stopping, closed }
        var status: Status
        /// Entries in the ledger afterwards.
        var installed: Int = 0
        /// Adds, re-adds and changes that failed in this reconcile. Retried by the next.
        var failed: Int = 0
        /// The utun's scoped default (the proxy's, or Include mode's egress) is in place.
        var proxyRoute: Bool = false
        var skipped: [SkippedRoute] = []
    }

    private let queue = DispatchQueue(label: "me.kairyu.anywayconnect.dnsroute.owner")
    private let stopLock = NSLock()
    private var stopFlag = false
    private var ctx: RouteContext
    private let session: LedgerSession
    private let executor: RouteExecutor
    private let ledgerPath: String
    private let domainCap: Int
    /// In install order, so shutdown can walk it backwards. A destination appears more
    /// than once only while an adopted stale variant waits for the next reconcile.
    private var entries: [LedgerEntry] = []
    /// Domain entries this session has confirmed in the table. Cleared by a reassert, so
    /// the next answer for such an address runs the cheap add again.
    private var verified: Set<String> = []
    /// Answers whose route was already in the table and isn't ours. Forgotten on every
    /// reconcile: the route that made them present may be gone by then.
    private var foreign: Set<String> = []
    private var skipLogged: Set<String> = []
    private var capLogged = false
    private var addedCount = 0
    private var closed = false
    /// Ledger lines appended since the last full rewrite. Once they reach the larger of
    /// compactAfter and the entry count, the next append rewrites the ledger instead, so
    /// the file stays within about twice the entries.
    private var appendedLines = 0
    private let compactAfter: Int
    /// Domain-only pairs still to be re-pointed after a gateway change: the new variant
    /// by destination, and the order they are taken in. The entry keeps its old variant
    /// (and is recorded with it) until its turn.
    private var repoint: [String: LedgerEntry] = [:]
    private var repointOrder: [String] = []
    private var repointNext = 0
    /// Bumped by every reconcile and by shutdown: a batch queued for an older one does
    /// nothing.
    private var repointGeneration = 0
    private var repointDone = 0
    private var repointFailed = 0
    /// routes.view (RouteView), or nil for none (most tests).
    private let viewPath: String?
    /// The names whose answers produced each domain destination, oldest first, at most
    /// RouteView.namesPerRoute: only for the view, never in the ledger, so a restart
    /// forgets them. Entries that leave the ledger are pruned when the view is written.
    private var names: [String: [String]] = [:]
    /// The reply path changed what the view shows; written once viewDelay has passed.
    private var viewDirty = false
    private var viewScheduled = false
    /// When each destination was first installed (Status ▸ Routes' Added), recorded in
    /// the ledger's `added` lines so a restarted owner keeps it. A destination the
    /// adopted ledger has no time for gets the adopt time, marked adopted.
    private var added: [String: RouteAdded] = [:]
    /// The last DNS answer that confirmed each domain destination (Last answer), in
    /// whole seconds. In memory and the view only: writing the ledger per query would
    /// cost an fsync per answer.
    private var answered: [String: Int] = [:]
    /// Seconds since 1970; a seam for the tests.
    private let clock: () -> Int
    private var lastViewWrite: DispatchTime?
    private var viewWriteCount = 0

    /// First 100 routes are logged one per line; after that a running count every 100,
    /// so a CDN-heavy domain can't flood openconnect.log.
    static let perRouteLogLimit = 100
    /// Ownership-only hand-overs named one per line per reconcile; the rest are counted.
    static let ownerLogLimit = 20
    /// Domain-only pairs re-pointed per queued block: 8 × 4 spawns × 8.9 ms ≈ 0.3 s, the
    /// longest an install() waits for one.
    static let repointBatch = 8
    static let defaultLedgerPath = "/var/run/anyway-connect/routes.ledger"
    /// Replies that change the view are written together after this long, off the reply
    /// path: a page load's burst of answers costs one write.
    static let viewDelay: TimeInterval = 0.5
    /// A delayed view write waits until at least this long after the previous write, so
    /// busy DNS (each answer moves a Last answer time) rewrites the file at most once a
    /// second. Reconcile and adopt still write at once.
    static let viewMinInterval: TimeInterval = 1.0

    init(ctx: RouteContext, session: LedgerSession, executor: RouteExecutor, ledgerPath: String,
         domainCap: Int = 2000, compactAfter: Int = 256, viewPath: String? = nil,
         clock: @escaping () -> Int = { Int(Date().timeIntervalSince1970) }) {
        self.ctx = ctx
        self.clock = clock
        self.viewPath = viewPath
        self.session = session
        self.executor = executor
        self.ledgerPath = ledgerPath
        self.domainCap = domainCap
        self.compactAfter = compactAfter
    }

    // ── Stop flag ────────────────────────────────────────────────────────────

    /// From any thread (the SIGTERM handler): the running reconcile stops before its
    /// next route command, and nothing new is installed. shutdown() still runs fully.
    func requestStop() {
        stopLock.lock(); stopFlag = true; stopLock.unlock()
    }

    private var stopRequested: Bool {
        stopLock.lock(); defer { stopLock.unlock() }
        return stopFlag
    }

    private var rules: RouteRules {
        RouteRules(run: executor, stopRequested: { [unowned self] in self.stopRequested })
    }

    /// The entries as recorded, in ledger order.
    var ledgerEntries: [LedgerEntry] { queue.sync { entries } }

    /// Domain-only pairs still waiting to be re-pointed in the background.
    var pendingRepoints: Int { queue.sync { repoint.count } }

    /// A change the background re-point takes: a domain-only pair moving to another
    /// gateway or interface. Static, LAN and proxy entries keep the full add with its
    /// drains, inside the reconcile.
    static func isBackgroundRepoint(old: LedgerEntry, new: LedgerEntry) -> Bool {
        old.form == .pair && new.form == .pair && old.isDomainOnly && new.isDomainOnly && old.dest == new.dest
    }

    // ── Adopt ────────────────────────────────────────────────────────────────

    /// A restart inside the same session: every entry of the ledger is taken as
    /// installed, with its owners, and no command runs. Stale variants stay listed for
    /// the first reconcile to remove.
    func adopt(_ ledger: ParsedLedger) {
        queue.sync {
            guard !closed else { return }
            entries = ledger.entries + ledger.stale
            verified = Set(entries.filter(\.isDomainOnly).map(\.dest))
            let now = clock()
            added = [:]
            answered = [:]
            var unknown = 0
            for e in entries where added[e.dest] == nil {
                if let a = ledger.added[e.dest] {
                    added[e.dest] = a
                } else {
                    added[e.dest] = RouteAdded(at: now, adopted: true)
                    unknown += 1
                }
            }
            dnsLog("adopted \(entries.count) routes from \(ledgerPath)"
                   + (unknown > 0 ? "; \(unknown) without a recorded time" : ""))
            writeView()
        }
    }

    // ── Reconcile ────────────────────────────────────────────────────────────

    /// Make the table match `input` in `ctx`: removes (newest first), the intent
    /// ledger, changes (old variant deleted, new one added), adds, then with `reassert`
    /// the unchanged non-domain entries are applied again (a Wi-Fi toggle back to the
    /// same gateway can drop static routes) and the domain entries lose their verified
    /// mark. Ownership-only differences run no command; each is logged by destination.
    /// A failed add stays out of the ledger and is tried again by the next reconcile.
    /// Domain-only pairs that change gateway are queued for the background re-point
    /// instead (see the top of this file), and any re-point an earlier reconcile left
    /// is dropped: this one's plan includes it again.
    func reconcile(ctx newCtx: RouteContext, input: RouteInput, reassert: Bool) -> ReconcileResult {
        queue.sync {
            guard !closed else { return ReconcileResult(status: .closed) }
            ctx = newCtx
            foreign = []
            skipLogged = []
            cancelRepoint()
            let heldBefore = Set(entries.map(\.dest))
            let want = RouteLedger.desired(ctx: ctx, input: input, current: entries)
            let plan = RouteLedger.plan(current: entries, want: want.entries)
            let background = plan.changes.filter { Self.isBackgroundRepoint(old: $0.old, new: $0.new) }
            let changes = plan.changes.filter { !Self.isBackgroundRepoint(old: $0.old, new: $0.new) }
            let r = rules
            var failed = 0
            var stopped = stopRequested
            var removed = 0
            // The intent couldn't be written: nothing may be added.
            var unrecorded = false

            // Removes, newest first. An on-link entry only leaves the ledger.
            for e in plan.removes.reversed() {
                if stopRequested { stopped = true; break }
                delete(e, r)
                if stopRequested { stopped = true; break }
                if let i = entries.lastIndex(where: { $0 == e }) { entries.remove(at: i) }
                if e.form != .onlink { removed += 1 }
                verified.remove(e.dest)
            }

            // The intent: what is there now, plus every new variant and every add. A
            // background re-point records its own new variant just before its add.
            if !stopped && !(changes.isEmpty && plan.adds.isEmpty) {
                let intent = entries + changes.map(\.new) + plan.adds
                if !writeLedger(intent) {
                    dnsLog("cannot record \(changes.count + plan.adds.count) routes; not adding them")
                    failed += changes.count + plan.adds.count
                    unrecorded = true
                }
            }

            // Ownership first: a keep never runs a command unless reasserted. A hand-over
            // (a listed domain's address added to the static list, or the reverse) is
            // only this, so it is named here: nothing else in the log would show it.
            var handed = 0
            for (old, new) in plan.keeps {
                if let i = entries.firstIndex(where: { $0 == old }) { entries[i].owners = new.owners }
                if old.owners != new.owners {
                    handed += 1
                    if handed <= Self.ownerLogLimit {
                        dnsLog("\(new.dest): owners \(RouteLedger.ownersText(old.owners)) -> "
                               + "\(RouteLedger.ownersText(new.owners)), no route command")
                    }
                }
            }
            if handed > Self.ownerLogLimit {
                dnsLog("\(handed - Self.ownerLogLimit) more ownership changes, no route command")
            }
            // A pair waiting for the background re-point takes its new owners now.
            for (old, new) in background {
                if let i = entries.firstIndex(where: { $0 == old }) { entries[i].owners = new.owners }
            }

            var changed = 0
            if !stopped && !unrecorded {
                for (old, new) in changes {
                    if stopRequested { stopped = true; break }
                    delete(old, r)
                    if stopRequested { stopped = true; break }
                    guard let i = entries.firstIndex(where: { $0 == old }) else { continue }
                    verified.remove(old.dest)
                    let (added, failure) = add(new, r)
                    if failure && !stopRequested { failed += 1 }
                    if let added {
                        entries[i] = added
                        if added.isDomainOnly { verified.insert(added.dest) }
                        changed += 1
                    } else {
                        entries.remove(at: i)
                    }
                }
            }

            if !stopped && !unrecorded {
                for new in plan.adds {
                    if stopRequested { stopped = true; break }
                    let (got, failure) = add(new, r)
                    if failure && !stopRequested { failed += 1 }
                    if let got {
                        entries.append(got)
                        if got.isDomainOnly { verified.insert(got.dest) }
                        // A stale variant re-added keeps the time it was first installed.
                        if !heldBefore.contains(got.dest) || added[got.dest] == nil {
                            added[got.dest] = RouteAdded(at: clock(), adopted: false)
                        }
                    }
                }
            }

            if reassert && !stopped {
                for (_, new) in plan.keeps {
                    if stopRequested { stopped = true; break }
                    guard let i = entries.firstIndex(where: { $0.dest == new.dest && $0.sameVariant(new) }) else { continue }
                    if entries[i].isDomainOnly {
                        verified.remove(entries[i].dest)
                        continue
                    }
                    let (again, failure) = reapply(entries[i], r)
                    if failure && !stopRequested { failed += 1 }
                    if let again { entries[i] = again } else { entries.remove(at: i) }
                }
            }
            stopped = stopped || stopRequested

            if !writeLedger(entries) { dnsLog("cannot rewrite \(ledgerPath)") }
            writeView()
            if removed + changed > 0 || failed > 0 {
                dnsLog("reconcile: \(removed) removed, \(changed) re-pointed, \(failed) failed, \(entries.count) routes held")
            }
            if stopped {
                dnsLog("reconcile stopped part-way; \(entries.count) routes recorded")
            } else if !background.isEmpty {
                for (_, new) in background {
                    repoint[new.dest] = new
                    repointOrder.append(new.dest)
                }
                dnsLog("re-pointing \(background.count) domain routes in the background")
                scheduleRepoint()
            }
            return ReconcileResult(status: stopped ? .stopping : .ok, installed: entries.count, failed: failed,
                                   proxyRoute: entries.contains { $0.form == .scopedDefault },
                                   skipped: want.skipped)
        }
    }

    /// Adds `e` with the ported rule for its form. The entry as installed, or nil when
    /// nothing of it was added; `failed` when an add failed (a pair whose plain form
    /// failed may still be installed with its scoped twin). A route that was already
    /// there and isn't ours is nil without a failure.
    private func add(_ e: LedgerEntry, _ r: RouteRules) -> (entry: LedgerEntry?, failed: Bool) {
        var out = e
        switch e.form {
        case .pair:
            let (forms, ok) = r.addRoute(e.dest, gw: e.via ?? "", iface: e.iface)
            if ok { noteAdded(e.dest, via: "\(e.via ?? "-") (\(e.iface))") } else if !stopRequested {
                dnsLog("FAILED to keep \(e.dest) via \(e.via ?? "-") (\(e.iface))")
            }
            guard !forms.isEmpty else { return (nil, true) }
            out.forms = forms
            return (out, !ok)
        case .onlink:
            guard r.addOnlink(e.dest, iface: e.iface) else {
                if !stopRequested { dnsLog("FAILED to keep \(e.dest) on-link via \(e.iface)") }
                return (nil, true)
            }
            noteAdded(e.dest, via: "on-link \(e.iface)")
        case .tunnel:
            switch r.addTunnel(e.dest, tundev: e.iface) {
            case .added:
                noteAdded(e.dest, via: e.iface)
            case .exists:
                // Someone else's route for this destination: not recorded, so never deleted.
                dnsLog("\(e.dest) is already routed; leaving it alone")
                return (nil, false)
            case .failed(let why):
                if !stopRequested { dnsLog("FAILED route \(e.dest) -interface \(e.iface): \(why)") }
                return (nil, true)
            }
        case .scopedDefault:
            guard r.addScopedDefault(tundev: e.iface) else {
                if !stopRequested { dnsLog("FAILED scoped default on \(e.iface) for \(Self.scopedDefaultFor(e))") }
                return (nil, true)
            }
            dnsLog("scoped default on \(e.iface) for \(Self.scopedDefaultFor(e))")
        }
        return (out, false)
    }

    /// Who the scoped default is for, in the log: "the local proxy", "bound sockets
    /// (Include mode)" or both.
    static func scopedDefaultFor(_ e: LedgerEntry) -> String {
        var who: [String] = []
        if e.owners.contains(.proxy) { who.append("the local proxy") }
        if e.owners.contains(.egress) { who.append("bound sockets (Include mode)") }
        return who.isEmpty ? "the local proxy" : who.joined(separator: " and ")
    }
    /// The reassert of an unchanged non-domain entry. A tunnel add finding "File
    /// exists" is our own route still in place.
    private func reapply(_ e: LedgerEntry, _ r: RouteRules) -> (entry: LedgerEntry?, failed: Bool) {
        if e.form == .tunnel {
            switch r.addTunnel(e.dest, tundev: e.iface) {
            case .added, .exists: return (e, false)
            case .failed(let why):
                if !stopRequested { dnsLog("FAILED route \(e.dest) -interface \(e.iface): \(why)") }
                // Kept: the route may well still be there, and the ledger stays a superset.
                return (e, true)
            }
        }
        return add(e, r)
    }

    /// The recorded forms only; on-link never.
    private func delete(_ e: LedgerEntry, _ r: RouteRules) {
        Self.delete(e, r)
    }

    private static func delete(_ e: LedgerEntry, _ r: RouteRules) {
        switch e.form {
        case .pair: r.delRoute(e.dest, gw: e.via ?? "", iface: e.iface, forms: e.forms)
        case .tunnel: r.delTunnel(e.dest, tundev: e.iface)
        case .scopedDefault: r.delScopedDefault(tundev: e.iface)
        case .onlink: break
        }
    }

    // ── The DNS reply path ───────────────────────────────────────────────────

    /// `owner` is the listed domain the answer matched, `name` the name that was looked
    /// up (for routes.view only). A destination already held gains the owner with no
    /// command, whoever owns it (the static list included); a new one is recorded, then
    /// added: Include into the tunnel, Exclude as the pair (scoped twin, then plain, no
    /// drain, for reply latency).
    func install(_ ips: [String], owner: String?, name: String? = nil) -> [String: InstallResult] {
        queue.sync {
            var out: [String: InstallResult] = [:]
            let before = entries.count
            var changed = false
            for ip in ips where out[ip] == nil {
                let dest = ip + "/32"
                let owners = entries.first { $0.dest == dest }?.owners
                let r = installOne(ip, owner: owner)
                out[ip] = r
                let held = entries.contains { $0.dest == dest }
                if entries.first(where: { $0.dest == dest })?.owners != owners { changed = true }
                if let name = name.flatMap(RouteView.normalisedName), held, noteName(name, for: dest) { changed = true }
                // The answer confirmed a route we hold for a listed domain: Last answer.
                if held, r == .added || r == .present {
                    let now = clock()
                    if answered[dest] != now {
                        answered[dest] = now
                        changed = true
                    }
                }
            }
            if changed || entries.count != before { scheduleView() }
            return out
        }
    }

    /// Whether `name` was new for `dest`.
    private func noteName(_ name: String, for dest: String) -> Bool {
        var list = names[dest] ?? []
        guard !list.contains(name), list.count < RouteView.namesPerRoute else { return false }
        list.append(name)
        names[dest] = list
        return true
    }

    /// The names, for tests.
    var lookedUpNames: [String: [String]] { queue.sync { names } }

    private func installOne(_ ip: String, owner: String?) -> InstallResult {
        if closed || stopRequested { return .skipped("shutting down") }
        guard let owner, SplitTunnelRules.isValidNormalizedDomain(owner) else { return .skipped("no listed domain") }
        let tag = RouteOwnerTag.domain(owner)
        if let reason = RouteRules.domainGuard(ip, ctx: ctx) {
            if skipLogged.insert(ip).inserted { dnsLog("not routing \(ip): \(reason)") }
            return .skipped(reason)
        }
        let dest = ip + "/32"
        // Still on the old gateway: re-pointed now, before the reply, not in its batch.
        if let new = repoint.removeValue(forKey: dest) { repointOne(new) }
        if let i = entries.firstIndex(where: { $0.dest == dest }) {
            if entries[i].owners.insert(tag).inserted, !appendLedger(entries[i]) {
                dnsLog("cannot record \(owner) as an owner of \(dest)")
            }
            if !entries[i].isDomainOnly || verified.contains(dest) { return .present }
            return reinstall(i)
        }
        if foreign.contains(dest) { return .present }
        if entries.filter(\.isDomainOnly).count >= domainCap {
            if !capLogged {
                capLogged = true
                dnsLog("route cap \(domainCap) reached; further answers are not routed")
            }
            return .skipped("cap")
        }
        let entry: LedgerEntry
        switch ctx.mode {
        case .include:
            entry = LedgerEntry(dest: dest, form: .tunnel, via: nil, iface: ctx.tundev, forms: [], owners: [tag])
        case .exclude:
            guard let gw = ctx.physGW else { return .skipped("no physical gateway") }
            entry = LedgerEntry(dest: dest, form: .pair, via: gw, iface: ctx.physIF, forms: .both, owners: [tag])
        }
        entries.append(entry)
        // Added: when the first answer for it is routed. Recorded with the entry.
        let first = RouteAdded(at: clock(), adopted: false)
        added[dest] = first
        guard appendLedger(entry, added: first) else {
            entries.removeLast()
            added.removeValue(forKey: dest)
            return .failed("ledger append failed")
        }
        return addAnswer(entries.count - 1, have: [], fresh: true)
    }

    /// A domain entry not verified this session: a partial pair, or one whose mark a
    /// reassert cleared. Every form is tried again; "File exists" on a form we hold is
    /// our own route.
    private func reinstall(_ i: Int) -> InstallResult {
        let have = entries[i].forms
        if entries[i].form == .pair && have != .both {
            entries[i].forms = .both
            guard appendLedger(entries[i]) else {
                entries[i].forms = have
                return .failed("ledger append failed")
            }
        }
        return addAnswer(i, have: have, fresh: false)
    }

    /// Runs the add for the recorded entry at `i`. `have` is what of it was already
    /// ours; `fresh` means this install recorded it just now.
    private func addAnswer(_ i: Int, have: PairForms, fresh: Bool) -> InstallResult {
        let e = entries[i]
        let r = rules
        switch e.form {
        case .tunnel:
            switch r.addTunnel(e.dest, tundev: e.iface) {
            case .added:
                verified.insert(e.dest)
                noteAdded(e.dest, via: e.iface)
                return .added
            case .exists:
                if fresh {
                    // Not ours: out of the ledger, never deleted.
                    entries.remove(at: i)
                    foreign.insert(e.dest)
                    writeLedger(entries)
                } else {
                    // Ours, still in place.
                    verified.insert(e.dest)
                }
                return .present
            case .failed(let why):
                if fresh {
                    entries.remove(at: i)
                    writeLedger(entries)
                }
                dnsLog("FAILED route \(e.dest) -interface \(e.iface): \(why)")
                return .failed(why)
            }
        case .pair:
            let gw = e.via ?? ""
            let (got, failure) = r.addDomainPair(String(e.dest.dropLast(3)), gw: gw, iface: e.iface)
            let forms = have.union(got)
            if forms.isEmpty {
                entries.remove(at: i)
                if failure == nil { foreign.insert(e.dest) }
            } else {
                entries[i].forms = forms
            }
            // Rewritten to what is really there when that is less than was recorded.
            if forms != .both { writeLedger(entries) }
            if let failure {
                dnsLog("FAILED route \(e.dest) via \(gw) (\(e.iface)): \(failure)")
                return .failed(failure)
            }
            if !forms.isEmpty { verified.insert(e.dest) }
            if !got.subtracting(have).isEmpty {
                noteAdded(e.dest, via: "\(gw) (\(e.iface))")
                return .added
            }
            return .present
        case .onlink, .scopedDefault:
            return .present
        }
    }

    // ── Background re-point ──────────────────────────────────────────────────

    private func cancelRepoint() {
        repointGeneration += 1
        repoint = [:]
        repointOrder = []
        repointNext = 0
        repointDone = 0
        repointFailed = 0
    }

    /// One batch, queued behind whatever is waiting on the queue now: a pending
    /// install() runs before it.
    private func scheduleRepoint() {
        let generation = repointGeneration
        queue.async { [weak self] in self?.runRepointBatch(generation) }
    }

    private func runRepointBatch(_ generation: Int) {
        guard generation == repointGeneration, !closed else { return }
        var n = 0
        while n < Self.repointBatch, repointNext < repointOrder.count {
            if stopRequested { return }
            let dest = repointOrder[repointNext]
            repointNext += 1
            guard let new = repoint.removeValue(forKey: dest) else { continue }
            repointOne(new)
            n += 1
        }
        if repointNext < repointOrder.count {
            scheduleRepoint()
            return
        }
        // Done: one rewrite drops the old variants' lines and the appends.
        if !writeLedger(entries) { dnsLog("cannot rewrite \(ledgerPath)") }
        dnsLog("re-pointed \(repointDone) domain routes in the background, \(repointFailed) failed, \(entries.count) routes held")
        repointOrder = []
        repointNext = 0
    }

    /// Moves the domain-only pair for `new.dest` to `new`'s gateway and interface: the
    /// new variant is recorded (appended, fsync'ed), the recorded forms of the old one
    /// deleted, then the reply path's pair add runs. A stop between the delete and the
    /// add leaves the old variant listed, so shutdown still deletes whatever of it is
    /// left. Nothing happens unless the entry is still the domain-only pair it was.
    private func repointOne(_ new: LedgerEntry) {
        guard let i = entries.firstIndex(where: { $0.dest == new.dest }),
              Self.isBackgroundRepoint(old: entries[i], new: new), !entries[i].sameVariant(new) else { return }
        let old = entries[i]
        let gw = new.via ?? ""
        var next = new
        next.owners = old.owners
        guard appendLedger(next) else {
            repointFailed += 1
            dnsLog("cannot record \(new.dest) via \(gw) (\(new.iface)); left on \(old.via ?? "-")")
            return
        }
        let r = rules
        delete(old, r)
        if stopRequested { return }
        verified.remove(old.dest)
        let (got, failure) = r.addDomainPair(String(new.dest.dropLast(3)), gw: gw, iface: new.iface)
        if got.isEmpty {
            entries.remove(at: i)
            if failure == nil { foreign.insert(new.dest) }
        } else {
            next.forms = got
            entries[i] = next
            verified.insert(new.dest)
        }
        if got != .both { writeLedger(entries) }
        if let failure {
            repointFailed += 1
            if !stopRequested { dnsLog("FAILED to re-point \(new.dest) via \(gw) (\(new.iface)): \(failure)") }
        } else {
            repointDone += 1
        }
    }

    private func noteAdded(_ dest: String, via: String) {
        addedCount += 1
        if addedCount <= Self.perRouteLogLimit {
            dnsLog("route \(dest) via \(via)")
        } else if addedCount % 100 == 0 {
            dnsLog("\(addedCount) routes added this session")
        }
    }

    // ── Shutdown and sweep ───────────────────────────────────────────────────

    /// Disconnect: every ledger entry, newest first (on-link never), then the ledger.
    /// Ignores requestStop(): this is what the stop was for. Everything is refused from
    /// here on, and the ledger is never written again.
    func shutdown() {
        queue.sync {
            guard !closed else { return }
            closed = true
            cancelRepoint()
            let r = RouteRules(run: executor)
            var n = 0
            for e in entries.reversed() where e.form != .onlink {
                Self.delete(e, r)
                n += 1
            }
            if n > 0 { dnsLog("removed \(n) routes") }
            entries = []
            added = [:]
            answered = [:]
            unlink(ledgerPath)
            if let viewPath { unlink(viewPath) }
        }
    }

    /// At start, when the ledger is from another session (or there is no session): the
    /// routes a dead owner recorded but never deleted, exactly as recorded, newest
    /// first, stale variants too; then the legacy dnsroute.state an older forwarder may
    /// have left. Both files are removed.
    static func sweep(ledgerPath: String, legacyStatePath: String, executor: RouteExecutor) {
        let r = RouteRules(run: executor)
        if let ledger = readLedger(path: ledgerPath) {
            var n = 0
            for e in (ledger.entries + ledger.stale).reversed() where e.form != .onlink {
                delete(e, r)
                n += 1
            }
            if n > 0 { dnsLog("sweep: removed \(n) routes left by an earlier owner") }
        }
        unlink(ledgerPath)
        LegacyRouteState.sweep(statePath: legacyStatePath, executor: executor)
    }

    // ── Ledger file ──────────────────────────────────────────────────────────

    /// The ledger, or nil when there is none or it is refused. Not through a symlink, a
    /// regular file owned by this process's user (root in production), at most 1 MiB.
    /// A refused file (wrong type, owner, size, header or version) is logged and
    /// removed, so it can't block the next start.
    static func readLedger(path: String) -> ParsedLedger? {
        guard let text = readOwnFile(path, cap: RouteLedger.maxBytes, what: "ledger") else { return nil }
        guard let parsed = RouteLedger.parse(text) else {
            dnsLog("refusing \(path): unknown header, version or session, or too many lines")
            unlink(path)
            return nil
        }
        if parsed.badLines > 0 { dnsLog("ignoring \(parsed.badLines) bad lines in \(path)") }
        return parsed
    }

    /// One line, fsync'ed, and `added`'s line with it for a new entry. When the ledger
    /// doesn't exist yet, or enough lines were appended since the last rewrite
    /// (compaction), the whole file is written instead: the entries plus `e` when it
    /// isn't one of them (a re-point's new variant), so the file always starts with its
    /// header and still names `e` before its add.
    @discardableResult
    private func appendLedger(_ e: LedgerEntry, added first: RouteAdded? = nil) -> Bool {
        var full: [LedgerEntry] { entries.contains(e) ? entries : entries + [e] }
        if appendedLines >= max(compactAfter, entries.count) { return writeLedger(full) }
        let fd = open(ledgerPath, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return writeLedger(full) }
        guard fd >= 0 else {
            dnsLog("cannot record a route in \(ledgerPath): \(String(cString: strerror(errno)))")
            return false
        }
        defer { close(fd) }
        var text = RouteLedger.line(e) + "\n"
        if let first { text += RouteLedger.addedLine(e.dest, first) + "\n" }
        let ok = Self.writeAll(fd, Data(text.utf8)) && fsync(fd) == 0
        if ok { appendedLines += first == nil ? 1 : 2 } else {
            dnsLog("cannot record a route in \(ledgerPath): \(String(cString: strerror(errno)))")
        }
        return ok
    }

    /// A temporary file next to the ledger, fsync, rename over it. 0600, never through
    /// a symlink.
    @discardableResult
    private func writeLedger(_ list: [LedgerEntry]) -> Bool {
        let tmp = ledgerPath + ".tmp"
        unlink(tmp)
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            dnsLog("cannot write \(ledgerPath): \(String(cString: strerror(errno)))")
            return false
        }
        let ok = Self.writeAll(fd, Data(RouteLedger.encode(session: session, entries: list, added: added).utf8))
            && fsync(fd) == 0
        close(fd)
        guard ok, rename(tmp, ledgerPath) == 0 else {
            dnsLog("cannot write \(ledgerPath): \(String(cString: strerror(errno)))")
            unlink(tmp)
            return false
        }
        appendedLines = 0
        return true
    }

    // ── View file ────────────────────────────────────────────────────────────

    /// On the queue: a write viewDelay from now, and no sooner than viewMinInterval
    /// after the last write, unless one is already waiting. Everything that changes in
    /// between goes out in that one write.
    private func scheduleView() {
        guard viewPath != nil else { return }
        viewDirty = true
        guard !viewScheduled else { return }
        viewScheduled = true
        queue.asyncAfter(deadline: .now() + Self.viewWait(sinceLastWrite: lastViewWrite.map {
            Double(DispatchTime.now().uptimeNanoseconds - $0.uptimeNanoseconds) / 1e9
        })) { [weak self] in
            guard let self else { return }
            self.viewScheduled = false
            if self.viewDirty { self.writeView() }
        }
    }

    /// How long a delayed view write waits: viewDelay, stretched so it lands at least
    /// viewMinInterval after the previous write (nil: none yet).
    static func viewWait(sinceLastWrite: TimeInterval?) -> TimeInterval {
        guard let since = sinceLastWrite else { return viewDelay }
        return max(viewDelay, viewMinInterval - since)
    }

    /// Views written so far, for the tests of the rate limit.
    var viewWrites: Int { queue.sync { viewWriteCount } }

    /// Added and Last answer by destination, for the tests.
    var routeTimes: (added: [String: RouteAdded], answered: [String: Int]) { queue.sync { (added, answered) } }

    /// routes.view now, from the entries as they stand. A temporary file, then rename;
    /// 0644, never through a symlink. No fsync: it is a view, rebuilt by the next write.
    private func writeView() {
        // Pruned with or without a view, so a destination that left and comes back
        // later starts with fresh times.
        let held = Set(entries.map(\.dest))
        added = added.filter { held.contains($0.key) }
        answered = answered.filter { held.contains($0.key) }
        guard let viewPath, !closed else { return }
        viewDirty = false
        names = names.filter { held.contains($0.key) }
        let tmp = viewPath + ".tmp"
        unlink(tmp)
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            dnsLog("cannot write \(viewPath): \(String(cString: strerror(errno)))")
            return
        }
        fchmod(fd, 0o644)
        let ok = Self.writeAll(fd, Data(RouteView.encode(session: session, entries: entries, names: names,
                                                         added: added, answered: answered).utf8))
        close(fd)
        guard ok, rename(tmp, viewPath) == 0 else {
            dnsLog("cannot write \(viewPath): \(String(cString: strerror(errno)))")
            unlink(tmp)
            return
        }
        lastViewWrite = .now()
        viewWriteCount += 1
    }

    fileprivate static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { p in
            var off = 0
            while off < p.count {
                let n = write(fd, p.baseAddress! + off, p.count - off)
                if n < 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
    }

    /// O_NOFOLLOW | O_NONBLOCK (a FIFO planted at the path can't hang the open), then
    /// fstat on the descriptor: a regular file of this process's user, at most `cap`.
    /// Anything else is logged and removed.
    fileprivate static func readOwnFile(_ path: String, cap: Int, what: String) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno != ENOENT {
                dnsLog("sweep: cannot open \(path): \(String(cString: strerror(errno)))")
                unlink(path)
            }
            return nil
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == geteuid(),
              st.st_size >= 0, st.st_size <= off_t(cap) else {
            dnsLog("refusing \(path) (not a regular \(what) file of ours, or too large)")
            unlink(path)
            return nil
        }
        var buf = [UInt8](repeating: 0, count: Int(st.st_size))
        var total = 0
        while total < buf.count {
            let n = buf.withUnsafeMutableBytes { p in read(fd, p.baseAddress! + total, p.count - total) }
            if n <= 0 { break }
            total += n
        }
        guard let text = String(bytes: buf[0..<total], encoding: .utf8) else {
            dnsLog("refusing \(path): not UTF-8")
            unlink(path)
            return nil
        }
        return text
    }
}

// ── The old forwarder's dnsroute.state ───────────────────────────────────────
//
// RouteBook's state file (`v1 include IP - TUNDEV`, `v1 exclude IP GW IF
// [plain-only|scoped-only]`), still swept once at start so an upgrade after a crashed
// old forwarder leaves nothing behind. Strict line grammar; a bad line is logged and
// skipped, never interpreted.
enum LegacyRouteState {
    struct Line: Equatable {
        var ip: String
        var mode: SplitMode
        var gateway: String
        var interface: String
        var forms: PairForms
    }

    static func parseLine(_ s: String) -> Line? {
        let f = s.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 5, f[0] == "v1", PrivilegedValidation.isValidIPv4(f[2]) else { return nil }
        switch f[1] {
        case "include":
            guard f.count == 5, f[3] == "-", DNSRouteConfig.isUtun(f[4]) else { return nil }
            return Line(ip: f[2], mode: .include, gateway: "-", interface: f[4], forms: .plain)
        case "exclude":
            guard f.count <= 6, PrivilegedValidation.isValidIPv4(f[3]),
                  PrivilegedValidation.isValidInterface(f[4]),
                  !DNSRouteConfig.isTunnelInterface(f[4]) else { return nil }
            var forms = PairForms.both
            if f.count == 6 {
                switch f[5] {
                case "plain-only": forms = .plain
                case "scoped-only": forms = .scoped
                default: return nil
                }
            }
            return Line(ip: f[2], mode: .exclude, gateway: f[3], interface: f[4], forms: forms)
        default:
            return nil
        }
    }

    /// One delete per recorded form: plain first, then the scoped twin (del_route's order).
    static func deleteArgs(_ e: Line) -> [[String]] {
        switch e.mode {
        case .include: return [["-n", "delete", "-host", e.ip, "-interface", e.interface]]
        case .exclude:
            var out: [[String]] = []
            if e.forms.contains(.plain) { out.append(["-n", "delete", "-host", e.ip, e.gateway]) }
            if e.forms.contains(.scoped) { out.append(["-n", "delete", "-host", e.ip, "-ifscope", e.interface]) }
            return out
        }
    }

    static func sweep(statePath: String, executor: RouteExecutor) {
        guard let text = RouteOwner.readOwnFile(statePath, cap: 512 * 1024, what: "state") else { return }
        var n = 0
        for (i, raw) in text.split(separator: "\n").enumerated() {
            guard let e = parseLine(String(raw)) else {
                dnsLog("sweep: ignoring bad line \(i + 1) of \(statePath)")
                continue
            }
            for args in deleteArgs(e) { _ = executor.run(args) }
            n += 1
        }
        if n > 0 { dnsLog("sweep: removed \(n) routes left by an earlier forwarder") }
        unlink(statePath)
    }
}
