import Foundation

// ── What a connect sends to the privileged side for split tunnelling ─────────
//
// Pure, with an injectable resolver, so test/split-tunnel can check it without a
// network or a VPNRunner. Compiled into the app and the harness only, never into a
// root binary: the root side re-validates whatever arrives from here.
//
// The Include-mode gate on outdated privileged files is not here. VPNRunner.connect
// checks it before authentication, so the user isn't sent through SSO for a connect
// that would be refused.

struct SplitPayload: Equatable {
    var mode: SplitMode
    /// Numeric IPv4 CIDRs, deduplicated, in list order.
    var routes: [String]
    /// Normalised domains for the forwarder, deduplicated, in list order.
    var domains: [String]
    var localProxy: Bool
    /// Log lines, without the "[anyway]" prefix.
    var notes: [String]
    /// Exclude mode: each plain host name that resolved, with the /32s it got. A live
    /// update reuses these rather than looking the name up again (LiveSplit).
    var hostRoutes: [String: [String]] = [:]
}

enum SplitPayloadBuilder {
    /// - Parameters:
    ///   - supportCurrent: whether the installed privileged files can route domains
    ///     (PrivilegedInstaller.splitTunnelSupportCurrent()).
    ///   - resolve: host name to IPv4 addresses. Only called for plain (non-wildcard)
    ///     domains in Exclude mode.
    static func build(profile: Profile, supportCurrent: Bool,
                      resolve: (String) -> [String]) -> SplitPayload {
        assemble(profile: profile, sendDomains: supportCurrent) { name in
            // Today's connect-time lookup, kept so every route an existing config
            // gets today it still gets. Same notes as expandExceptionRoutes.
            let addrs = resolve(name)
            if addrs.isEmpty { return ([], "could not resolve '\(name)' — skipped") }
            return (addrs.map { "\($0)/32" }, "resolved \(name) -> \(addrs.joined(separator: ", "))")
        }
    }

    /// The payload for a live update of a running session: the same parsing, order,
    /// dedup and caps as build(), so an unchanged list gives the payload connect sent.
    ///
    /// Nothing is resolved. A plain host name in Exclude mode keeps the /32s it got at
    /// connect (`hostRoutes`, from the session's LiveSplit.Record) for as long as it is
    /// listed, and loses them when it is removed: looking it up again on every edit
    /// would move CDN /32s that open connections are using. One added while connected
    /// has no snapshot; it goes out as a domain, so the route owner pre-routes its own
    /// name once when it is added (PreRoute.swift) and then routes it by name through
    /// the forwarder.
    ///
    /// Domains are always sent. A live update needs current privileged files anyway,
    /// and those route domains.
    static func buildLive(profile: Profile, hostRoutes: [String: [String]]) -> SplitPayload {
        assemble(profile: profile, sendDomains: true) { name in (hostRoutes[name] ?? [], nil) }
    }

    /// `hostRoute` gives a plain Exclude-mode host name its /32s and an optional note.
    private static func assemble(profile: Profile, sendDomains: Bool,
                                 hostRoute: (String) -> (routes: [String], note: String?)) -> SplitPayload {
        let lan = profile.lanAccess
        let mode = lan.splitMode
        let list = mode == .exclude ? lan.manualExceptionRoutes : lan.includeRoutes
        var routes: [String] = []
        var domains: [String] = []
        var notes: [String] = []
        var hostRoutes: [String: [String]] = [:]
        var leftOutDomains = false
        for raw in list {
            let entry: SplitEntry
            switch SplitTunnelRules.parse(raw) {
            case .success(let e): entry = e
            case .failure:
                // A hand-edited config used to fail the whole tunnel at the helper on one
                // bad entry. Settings never stores one, so this only turns "fails" into
                // "connects without that entry".
                notes.append("skipped invalid entry '\(raw)'")
                continue
            }
            switch (mode, entry) {
            case (_, .cidr(let c)):
                routes.append(c)
            case (.include, .domain(let name, _)):
                // Nothing is resolved ahead of connect: the physical DNS gives the
                // wrong answers for internal names.
                domains.append(name)
            case (.exclude, .domain(let name, let wildcard)):
                if sendDomains {
                    domains.append(name)
                } else {
                    leftOutDomains = true
                }
                if !wildcard {
                    let got = hostRoute(name)
                    if let note = got.note { notes.append(note) }
                    if !got.routes.isEmpty {
                        routes.append(contentsOf: got.routes)
                        hostRoutes[name] = got.routes
                    }
                }
            }
        }
        if leftOutDomains {
            notes.append("domain routing needs updated privileged files; using connect-time lookups only")
        }
        routes = dedupe(routes)
        domains = dedupe(domains)
        if routes.count > SplitTunnelRules.maxEntriesPerList {
            notes.append("\(routes.count) routes exceed the limit of \(SplitTunnelRules.maxEntriesPerList); using the first \(SplitTunnelRules.maxEntriesPerList)")
            routes = Array(routes.prefix(SplitTunnelRules.maxEntriesPerList))
        }
        if domains.count > SplitTunnelRules.maxDomains {
            notes.append("\(domains.count) domains exceed the limit of \(SplitTunnelRules.maxDomains); using the first \(SplitTunnelRules.maxDomains)")
            domains = Array(domains.prefix(SplitTunnelRules.maxDomains))
        }
        return SplitPayload(mode: mode, routes: routes, domains: domains,
                            localProxy: lan.localProxy.enabled, notes: notes, hostRoutes: hostRoutes)
    }
    private static func dedupe(_ xs: [String]) -> [String] {
        var seen = Set<String>()
        return xs.filter { seen.insert($0).inserted }
    }
}

// ── Live updates of a running session ────────────────────────────────────────
//
// What the app sends when the session's profile is edited while connected, and the
// texts Settings ▸ Profiles ▸ Routing shows when it sends nothing. The record only
// shapes what the app asks for: the route wrapper diffs every update against its own
// root-owned split.state, so a stale or edited record can't make it withdraw
// something it didn't install.
enum LiveSplit {
    /// ~/.config/anyway-connect/state/split-live.json, written by VPNRunner at launch
    /// and removed wherever the endpoint file is.
    struct Record: Codable, Equatable {
        var profileID: String
        var mode: SplitMode
        /// Connect-time lookups of plain host names (SplitPayload.hostRoutes).
        var hostRoutes: [String: [String]]
        /// What was last applied: at launch, then after every successful update.
        var routes: [String]
        var domains: [String]
        var localProxy: Bool
        /// Whether the session started with current privileged files, whose wrapper
        /// keeps the route owner (anyway-dnsroute) running for the whole session. Only
        /// then is a missing owner a loss the app repairs with a forced resend. Absent
        /// (nil) in records written before the route owner existed.
        var routeOwner: Bool? = nil
        /// Local network: Always direct as the session started with it. The wrapper
        /// applies it at connect only (an update keeps split.state's value), so a
        /// change while connected takes effect when you reconnect. nil in records
        /// written before this was kept.
        var localNetwork: Bool? = nil

        /// A regular file (not a symlink) of at most maxRecordBytes that decodes, or nil.
        static func load(path: String) -> Record? {
            guard let a = try? FileManager.default.attributesOfItem(atPath: path),
                  a[.type] as? FileAttributeType == .typeRegular,
                  let size = (a[.size] as? NSNumber)?.intValue, size <= maxRecordBytes,
                  let data = FileManager.default.contents(atPath: path) else { return nil }
            return try? JSONDecoder().decode(Record.self, from: data)
        }

        /// Written to a 0600 temporary file and renamed over `path`, so a reader sees
        /// the old record or the new one, never half of either.
        @discardableResult
        func save(path: String) -> Bool {
            guard let data = try? JSONEncoder().encode(self) else { return false }
            let tmp = path + ".tmp"
            unlink(tmp)
            let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return false }
            let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            close(fd)
            guard written == data.count, rename(tmp, path) == 0 else {
                unlink(tmp)
                return false
            }
            return true
        }
    }

    static let maxRecordBytes = 1 << 20

    static let noRecordText =
        "This session started before live updates; changes take effect when you reconnect."
    static let needsUpdateText =
        "Changes take effect when you reconnect. Click Update in Settings ▸ General to apply them live."
    static let noTransportText =
        "Changes take effect when you reconnect: live updates need the privileged daemon or the root helper."
    static let appliedText = "✓ Applied to the connected VPN."
    /// Added after appliedText when the update added a domain. The route owner routes
    /// the domain's addresses and flushes the system DNS cache, but a connection the
    /// browser already has open keeps its path, and Chrome keeps its own host cache.
    static let openConnectionsHint = "Connections already open keep their current path. If a site still "
        + "goes direct, reload the page. In Chrome, also use Flush socket pools in "
        + "chrome://net-internals/#sockets and Clear host cache in chrome://net-internals/#dns."
    /// The note for an update that worked: with the hint only when it added a domain.
    static func appliedText(addedDomain: Bool) -> String {
        addedDomain ? appliedText + " " + openConnectionsHint : appliedText
    }
    /// Either form of the applied note, which stays while nothing has changed since.
    static func isAppliedText(_ text: String) -> Bool {
        text == appliedText || text == appliedText(addedDomain: true)
    }
    /// Whether `payload` lists a domain the last applied list (`record`) didn't.
    static func addsDomain(_ payload: SplitPayload, record: Record?) -> Bool {
        let before = Set(record?.domains ?? [])
        return payload.domains.contains { !before.contains($0) }
    }
    /// The notice for a Local network: Always direct change while connected.
    static func localNetworkText(on: Bool) -> String {
        "Local network: Always direct was turned \(on ? "on" : "off") after connecting; "
            + "it takes effect when you reconnect."
    }
    /// The Local network notice for `profile` against the session's record, or nil
    /// when the record doesn't say or nothing changed.
    static func localNetworkNotice(record: Record?, profile: Profile?) -> String? {
        guard let was = record?.localNetwork, let profile, record?.profileID == profile.id,
              profile.lanAccess.autoAddLocalSubnet != was else { return nil }
        return localNetworkText(on: profile.lanAccess.autoAddLocalSubnet)
    }
    static func modeSwitchText(session: SplitMode, selected: SplitMode) -> String {
        "Connected in \(modeName(session)) mode. Switching to \(modeName(selected)) takes effect when you reconnect."
    }
    static func failedText(_ message: String) -> String {
        // The gate refusals are whole sentences ending in "." ("… Click Update in
        // Settings ▸ General."), the exit texts are fragments; one full stop either way.
        var m = message
        while m.hasSuffix(".") { m.removeLast() }
        return "⚠ Couldn't apply the change to the running VPN: \(m). It takes effect when you reconnect."
    }
    /// The sudo helper's status for `update-split`. It execs the wrapper, so 0 and
    /// 10-17 are the wrapper's own (LiveSplitExit). Anything else is the helper's
    /// die() (exit 2, the same refusals the daemon replies with) or sudo's, and their
    /// reason is only in what this run appended to the log; take the last such line
    /// so the Routing tab says what the daemon would have said.
    static func helperText(status: Int32, appendedLog: String) -> String {
        if status == 0 || (10...17).contains(status) { return LiveSplitExit.text(status: status) }
        let helperPrefix = "anyway-root-helper: "
        for line in appendedLog.split(whereSeparator: { $0.isNewline }).reversed() {
            if line.hasPrefix(helperPrefix) { return String(line.dropFirst(helperPrefix.count)) }
            if line.hasPrefix("sudo: ") { return String(line) }
        }
        return LiveSplitExit.text(status: status)
    }
    /// Whether one more try a few seconds later can succeed: the session was
    /// reconnecting or ending (10 while update.abort exists, 14 when it began
    /// mid-update), another update held the lock (12) or the route owner didn't
    /// confirm in time (17; the wrapper restarts a dead owner on the next try).
    /// openconnect's own reconnect, after a network change, re-applies split.state
    /// rather than the profile, so without a retry such an edit would wait for the
    /// user's next connect. Matched
    /// on the text because the daemon replies with it, and the helper path maps its
    /// status to the same words.
    static let retryDelay: TimeInterval = 5
    static func worthRetrying(_ message: String) -> Bool {
        [10, 12, 14, 17].contains { LiveSplitExit.text(status: $0) == message }
    }
    private static func modeName(_ m: SplitMode) -> String {
        m == .exclude ? "Exclude" : "Include"
    }

    /// What one evaluation found, in the terms of the MCP routing tools' live_update.
    /// Settings ▸ Profiles ▸ Routing shows the note made from the same decision.
    struct Outcome: Equatable {
        /// The raw values are MCPLiveStatus.State's.
        enum State: String, CaseIterable {
            case applied
            case upToDate = "up_to_date"
            case needsReconnect = "needs_reconnect"
            case refused
        }
        var state: State
        var message: String
        var willRetry: Bool
        /// The connected session's profile, when known.
        var profileID: String?
    }

    static let upToDateText = "The connected VPN already has these settings."
    static let noSessionText = "The running session has no live-update information; changes take effect when you reconnect."
    static let noProfileText = "The connected session's profile no longer exists; changes take effect when you reconnect."

    /// - Parameters:
    ///   - result: the privileged side's answer when `decision` was `.apply`.
    ///   - hasSession, hasProfile: what `decide` was given.
    ///   - localNetwork: localNetworkNotice for the session's profile. A list change sent
    ///     together with a Local network change is applied, but Local network still
    ///     waits for a reconnect, so the applied message says so too.
    ///
    /// An evaluation that sends nothing is `up_to_date`, even right after one that
    /// applied. The Routing note keeps its "Applied" text in that case, but an MCP
    /// write's reply is read as the result of that write, and a write that changed
    /// nothing on the tunnel (the other mode's list, say) applied nothing.
    static func outcome(_ decision: Decision, result: (ok: Bool, message: String)?, addedDomain: Bool,
                        retry: Bool, profileID: String?,
                        hasSession: Bool, hasProfile: Bool, localNetwork: String? = nil) -> Outcome {
        switch decision {
        case .none:
            if !hasSession { return Outcome(state: .needsReconnect, message: noSessionText, willRetry: false, profileID: profileID) }
            if !hasProfile { return Outcome(state: .needsReconnect, message: noProfileText, willRetry: false, profileID: profileID) }
            return Outcome(state: .upToDate, message: upToDateText, willRetry: false, profileID: profileID)
        case .notice(let text):
            return Outcome(state: .needsReconnect, message: text, willRetry: false, profileID: profileID)
        case .apply:
            guard let result, result.ok else {
                var text = failedText(result?.message ?? "no answer")
                if text.hasPrefix("⚠ ") { text.removeFirst(2) }
                return Outcome(state: .refused, message: text, willRetry: retry, profileID: profileID)
            }
            var text = appliedText(addedDomain: addedDomain).replacingOccurrences(of: "✓ ", with: "")
            if let localNetwork { text += " " + localNetwork }
            return Outcome(state: .applied, message: text, willRetry: false, profileID: profileID)
        }
    }

    enum Decision: Equatable {
        /// Nothing to send and nothing to say.
        case none
        case apply(SplitPayload)
        /// Why the change isn't sent; shown with a "⚠".
        case notice(String)
    }

    /// - Parameters:
    ///   - record: the session's record; nil when the session was started by a build
    ///     that didn't write one.
    ///   - sessionMode: the mode in the wrapper's session file; nil when no session.
    ///   - profile: the session's profile as saved now; nil when it was deleted.
    ///   - supportCurrent: PrivilegedInstaller.splitTunnelSupportCurrent().
    ///   - transportLive: the daemon or the sudo-granted helper is usable.
    ///   - force: send the list even when it equals what was last applied. The app
    ///     forces one update after the route owner went away mid-session: the wrapper
    ///     hands every update over and starts an owner that isn't running, which then
    ///     re-adopts the routes from its ledger.
    static func decide(record: Record?, sessionMode: SplitMode?, profile: Profile?,
                       supportCurrent: Bool, transportLive: Bool,
                       force: Bool = false) -> Decision {
        guard let sessionMode else { return .none }
        guard let record else { return .notice(noRecordText) }
        guard let profile else { return .none }
        let selected = profile.lanAccess.splitMode
        if selected != sessionMode {
            return .notice(modeSwitchText(session: sessionMode, selected: selected))
        }
        if !supportCurrent { return .notice(needsUpdateText) }
        if !transportLive { return .notice(noTransportText) }
        let live = SplitPayloadBuilder.buildLive(profile: profile, hostRoutes: record.hostRoutes)
        if !force && live.routes == record.routes && live.domains == record.domains
            && live.localProxy == record.localProxy {
            // Nothing to send, but Local network can't be sent live: say so rather
            // than report the VPN as up to date.
            if let text = localNetworkNotice(record: record, profile: profile) { return .notice(text) }
            return .none
        }
        return .apply(live)
    }
}

// ── When the app evaluates a live update ─────────────────────────────────────
//
// The timing rules for live updates, kept apart from AppDelegate so the harness can
// drive them with a fake clock. AppDelegate supplies a Timer-backed `schedule` and
// an `evaluate` that reads the record and the session, decides and sends; this class
// only says when.
//
// - A saved change is evaluated `debounce` after the last one, so a burst of edits
//   sends one update.
// - A completed connect is evaluated once: `ready` (connected and not busy) going
//   from false to true. The poll can see the tunnel up while the connect is still
//   busy, and an evaluation then bows out, so the edge waits for busy to clear too.
// - One evaluation at a time. A change or trigger during one is evaluated once more
//   after it, whatever number arrived.
// - An evaluation that reports `retry` (LiveSplit.worthRetrying) gets one more try
//   after `retryDelay`, only while still ready; a fresh change resets that allowance.
// - A route owner lost mid-session gets one forced evaluation (the same list sent
//   even though nothing changed, which makes the wrapper start the owner again). It
//   is not repeated until the owner has been seen running again, so a crash loop is
//   not chased with an update every poll.
// - A disconnect cancels whatever was waiting.
//
// Main thread only, including `evaluate`'s `done`.
final class LiveSplitScheduler {
    private var lastSession: Int32?
    typealias Schedule = (_ delay: TimeInterval, _ block: @escaping () -> Void) -> (() -> Void)
    typealias Evaluate = (_ force: Bool, _ done: @escaping (_ retry: Bool) -> Void) -> Void

    private let debounce: TimeInterval
    private let retryDelay: TimeInterval
    private let schedule: Schedule
    private let evaluate: Evaluate

    /// Cancels the waiting evaluation, if any.
    private var cancelWaiting: (() -> Void)?
    /// Whether the waiting evaluation is a forced one.
    private var waitingForce = false
    private var inFlight = false
    /// Something asked for an evaluation while one was running.
    private var pending = false
    private var pendingForce = false
    private var retriesLeft = 0
    /// `ready` at the last refreshed(), for the connect-complete edge.
    private var ready = false
    /// The current loss of the route owner already got its forced evaluation.
    private var ownerLossHandled = false

    init(debounce: TimeInterval = 1.0, retryDelay: TimeInterval = LiveSplit.retryDelay,
         schedule: @escaping Schedule, evaluate: @escaping Evaluate) {
        self.debounce = debounce
        self.retryDelay = retryDelay
        self.schedule = schedule
        self.evaluate = evaluate
    }

    /// A saved config change: restart the debounce and give the result its one retry.
    func listChanged() {
        retriesLeft = 1
        arm(after: debounce, force: false)
    }

    /// The status poll's view.
    /// - Parameters:
    ///   - ready: connected and not busy.
    ///   - disconnected: the tunnel is down; cancels a waiting evaluation.
    ///   - ownerLost: the session started with a route owner and it isn't running.
    ///   - session: the session file's vpnpid, nil until the wrapper has written it.
    ///     The app reads as connected as soon as openconnect runs, but the wrapper
    ///     writes the session file only after its connect work (the DNS forwarder's
    ///     pre-route, seconds in Include mode). An evaluation before that finds no
    ///     session and reads as "needs reconnect", so the file appearing (or naming a
    ///     new tunnel) evaluates again.
    func refreshed(ready: Bool, disconnected: Bool, ownerLost: Bool, session: Int32? = nil) {
        let becameReady = ready && !self.ready
        self.ready = ready
        let sessionAppeared = ready && session != nil && session != lastSession
        lastSession = disconnected ? nil : session
        if disconnected {
            // Nothing is left to update; an evaluation already running finishes alone.
            cancel()
            pending = false
            pendingForce = false
        }
        if becameReady || sessionAppeared {
            retriesLeft = 1
            arm(after: debounce, force: false)
        }
        if !ownerLost {
            ownerLossHandled = false
        } else if ready && !ownerLossHandled {
            ownerLossHandled = true
            retriesLeft = 1
            arm(after: debounce, force: true)
        }
    }

    /// (Re)start the wait. A forced evaluation stays forced when a plain trigger
    /// restarts its wait: the restart must not drop the owner's resend.
    private func arm(after delay: TimeInterval, force: Bool) {
        let forced = force || waitingForce
        cancelWaiting?()
        waitingForce = forced
        cancelWaiting = schedule(delay) { [weak self] in self?.fire() }
    }

    private func cancel() {
        cancelWaiting?()
        cancelWaiting = nil
        waitingForce = false
    }

    private func fire() {
        cancelWaiting = nil
        let force = waitingForce
        waitingForce = false
        run(force: force)
    }

    private func run(force: Bool) {
        if inFlight {
            pending = true
            pendingForce = pendingForce || force
            return
        }
        inFlight = true
        evaluate(force) { [weak self] retry in self?.finished(retry: retry, force: force) }
    }

    private func finished(retry: Bool, force: Bool) {
        inFlight = false
        if pending {
            let again = pendingForce
            pending = false
            pendingForce = false
            retriesLeft = 1
            arm(after: debounce, force: again)
        } else if retry, retriesLeft > 0, ready {
            // The record is unchanged after a failure, so the retry sends the same
            // payload again; a forced one stays forced or it would find nothing to send.
            retriesLeft -= 1
            arm(after: retryDelay, force: force)
        }
    }
}
