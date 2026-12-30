import Foundation
// ── anyway-dnsroute: the session's route owner and DNS forwarder ─────────────
//
// Started only by scripts/route-wrapper.sh (as root, `env -i`, stdin /dev/null,
// stderr on openconnect.log), for every session of a protocol-1 wrapper, from connect
// to disconnect, with or without listed domains. It takes no arguments and reads no
// environment: everything comes from the root-owned 0600
// /var/run/anyway-connect/dnsroute.conf, so the root process can't be steered by
// whoever starts it.
//
// It is the only writer of the session's user-list routes: the static entries, the
// LAN kept on-link, the Local VPN proxy's scoped default and the listed domains'
// answers, all in one ledger (routes.ledger, RouteOwner.swift). The wrapper hands it
// the whole desired list in dnsroute.conf and a SIGHUP (or a start), and the owner
// answers in dnsroute.ack with the conf's token: `accepted` once it has read the conf,
// then the final status. SIGTERM means disconnect: every route in the ledger is
// deleted and the process exits.
//
// While domains are listed it also answers them on 127.0.0.1 (a supplemental resolver
// entry sends them here), forwards to the VPN or the physical DNS, and installs a host
// route for every answer before the reply: into the tunnel in Include mode, out the
// physical gateway in Exclude mode. A DNS service that can't bind or publish is
// reported as `dns failed`; it never stops route ownership. At connect, and for the
// domains a live update adds, it also looks up each domain's own name on both DNS
// sets and routes the answers before the ack (PreRoute.swift), and it flushes the
// system DNS cache once the entry is published (DNSCacheFlush.swift): publishing the
// entry alone does not reliably flush it.
//
// A start with no conf is a sweep: the routes a dead owner recorded are deleted and
// the process exits 6. The wrapper uses that at connect (a ledger or an owner left
// from an earlier session) and at disconnect when the owner is already gone.
//
// Exit status: 0 clean exit, 2 bad config (after the sweep), 5 cleanup watchdog,
// 6 no session (no conf): swept, 7 an update's conf after disconnect began (StartGate):
// nothing touched. 3 and 4 (cannot bind, cannot publish) are no longer exits; they are
// `dns failed` in the ack.

let stateDir = "/var/run/anyway-connect"
let confPath = stateDir + "/dnsroute.conf"
let legacyStatePath = stateDir + "/dnsroute.state"
let ledgerPath = stateDir + "/routes.ledger"
let pidPath = stateDir + "/dnsroute.pid"
let readyPath = stateDir + "/dnsroute.ready"
let ackPath = stateDir + "/dnsroute.ack"
let viewPath = stateDir + "/" + RouteView.file
let abortPath = stateDir + "/update.abort"

// 1. Out of openconnect's process group, so a ^C or a group signal aimed at it
//    doesn't skip our cleanup; the vpnpid watcher below follows openconnect instead.
setsid()
signal(SIGPIPE, SIG_IGN)
// The dispositions are set to ignore so the dispatch sources are the only handlers.
// The wrapper starts us from a non-interactive sh, which already ignores SIGINT.
for s in [SIGHUP, SIGTERM, SIGINT] { signal(s, SIG_IGN) }

func readSmallFile(_ path: String) -> String? {
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var buf = [UInt8](repeating: 0, count: 64)
    let n = read(fd, &buf, buf.count)
    guard n > 0 else { return nil }
    return String(decoding: buf[0..<n], as: UTF8.self)
}

/// tmp + rename, so the wrapper never reads half a pid or half an ack. The whole text
/// is written, however long (an ack is about 90 bytes).
func writeSmallFile(_ path: String, _ text: String) -> Bool {
    let tmp = path + ".tmp"
    unlink(tmp)
    let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
    guard fd >= 0 else { return false }
    let bytes = Array(text.utf8)
    var off = 0
    while off < bytes.count {
        let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + off, bytes.count - off) }
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { break }
        off += n
    }
    close(fd)
    guard off == bytes.count, rename(tmp, path) == 0 else { unlink(tmp); return false }
    return true
}

func processName(_ pid: Int32) -> String {
    var buf = [CChar](repeating: 0, count: 64)
    guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return "" }
    return String(cString: buf)
}

// 1b. An update's conf once disconnect has begun: refused before anything else, so
//     the old owner's shutdown isn't cut short by step 2 and nothing is written.
if let early = try? DNSRouteConfig.load(path: confPath),
   let why = StartGate.refusal(reason: early.reason, abortText: readSmallFile(abortPath)) {
    dnsLog("not starting: \(why)")
    exit(7)
}

// 2. Single instance: end an older owner (only if it really is one, never a process
//    that reused a stale pid). Its own shutdown deletes its routes; whatever it can't
//    finish stays in the ledger for the sweep below.
if let text = readSmallFile(pidPath),
   let old = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
   (2...99999).contains(old), old != getpid(), kill(old, 0) == 0,
   processName(old) == "anyway-dnsroute" {
    dnsLog("ending the previous route owner (pid \(old))")
    kill(old, SIGTERM)
    var waited = 0
    while kill(old, 0) == 0 && waited < 40 { usleep(50_000); waited += 1 }
    if kill(old, 0) == 0 {
        dnsLog("previous route owner (pid \(old)) still running after 2s; killing it")
        kill(old, SIGKILL)
        usleep(100_000)
    }
}
let executor = ProcessRouteExecutor()

func sweep() {
    RouteOwner.sweep(ledgerPath: ledgerPath, legacyStatePath: legacyStatePath, executor: executor)
    unlink(viewPath)
}

// 3. Config. No conf at all is the wrapper asking for a sweep; a conf that doesn't
//    load (a dead vpnpid among them) leaves nothing to own either.
var st = stat()
if lstat(confPath, &st) != 0 && errno == ENOENT {
    dnsLog("no \(confPath): sweeping the routes of an earlier session")
    sweep()
    exit(6)
}
var config: DNSRouteConfig
do {
    config = try DNSRouteConfig.load(path: confPath)
} catch {
    dnsLog("bad config: \(error)")
    sweep()
    exit(2)
}

// 4. The ledger. The same session (an owner restarted after a crash, or after the
//    wrapper's start on a reconnect) is adopted without a route command; anything else
//    is swept before the first route of this session exists.
var adoptable: ParsedLedger?
if let ledger = RouteOwner.readLedger(path: ledgerPath), ledger.session == config.session {
    adoptable = ledger
} else {
    sweep()
}
let owner = RouteOwner(ctx: config.context, session: config.session, executor: executor, ledgerPath: ledgerPath,
                       viewPath: viewPath)
if let adoptable { owner.adopt(adoptable) }

final class PhysicalDNSBox: @unchecked Sendable {
    private let lock = NSLock()
    private var servers: [String] = []
    var value: [String] {
        get { lock.lock(); defer { lock.unlock() }; return servers }
        set { lock.lock(); servers = newValue; lock.unlock() }
    }
}
let physDNS = PhysicalDNSBox()
let handler = QueryHandler(config: config, transport: BSDUpstreamTransport(), owner: owner,
                           physicalDNS: { physDNS.value })

func discoverPhysicalDNS(_ c: DNSRouteConfig) {
    let found = PhysicalDNS.discover(physIF: c.physIF, excluding: c.vpnDNS)
    physDNS.value = found
    if found.isEmpty {
        dnsLog("no physical DNS found on \(c.physIF); only the VPN DNS will be asked")
    } else {
        dnsLog("physical DNS on \(c.physIF): \(found.joined(separator: " "))")
    }
}

/// The loopback listeners and the supplemental resolver entry, only while domains are
/// listed. Main queue only.
final class DNSService {
    private let handler: QueryHandler
    private let supplemental = SupplementalDNS()
    private var listeners: Listeners?

    init(handler: QueryHandler) { self.handler = handler }

    /// Started for the first domains, republished on a change, removed for none.
    /// publish() replaces our existing key (Add refuses it, so Remove and
    /// AddTemporaryValue again). Setting the key does not reliably flush
    /// mDNSResponder's cache, so an answer it held for a newly listed name can still be
    /// served unrouted: the caller requests an explicit flush (DNSCacheFlusher) after a
    /// connect or an update that adds domains.
    func apply(_ domains: [String]) -> DNSState {
        if domains.isEmpty {
            stop()
            return .off
        }
        if listeners == nil {
            let l = Listeners(handler: handler)
            do {
                try l.start()
            } catch {
                dnsLog("cannot listen: \(error); listed domains are not routed")
                return .failed
            }
            listeners = l
        }
        guard let supplemental, let port = listeners?.port,
              supplemental.publish(domains: domains, port: port) else {
            dnsLog("cannot publish \(SupplementalDNS.key): \(SupplementalDNS.lastError())")
            listeners?.close()
            listeners = nil
            return .failed
        }
        dnsLog("serving \(domains.count) domains on 127.0.0.1:\(port) (mode \(config.mode.rawValue))")
        return .running
    }

    func stop() {
        guard let l = listeners else { return }
        supplemental?.remove()
        l.close()
        listeners = nil
        dnsLog("DNS forwarding stopped: no listed domains")
    }
}
let dnsService = DNSService(handler: handler)
let preRouter = PreRouter(transport: BSDUpstreamTransport(), owner: owner)
let flusher = DNSCacheFlusher()

func writeAck(_ ack: AckState, token: String) {
    if !writeSmallFile(ackPath, ack.text(token: token)) { dnsLog("cannot write \(ackPath)") }
}

// 7. Cleanup, from SIGTERM, SIGINT or openconnect exiting.
var cleaningUp = false
func cleanup(_ why: String) {
    guard !cleaningUp else { return }
    cleaningUp = true
    owner.requestStop()
    dnsLog("stopping: \(why)")
    // A stall (a wedged route command) must not keep a root process alive; the ledger
    // stays for the next start's sweep.
    DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
        dnsLog("cleanup did not finish in 60s; leaving \(ledgerPath) for the next start")
        exit(5)
    }
    dnsService.stop()
    owner.shutdown()
    unlink(pidPath)
    unlink(readyPath)
    unlink(ackPath)
    exit(0)
}

// 6. SIGTERM and SIGINT on their own queue, so they reach the owner while the main
//    queue is still inside a reconcile: requestStop() makes it stop before its next
//    route command, and cleanup runs on main as soon as the reconcile has returned.
let stopQueue = DispatchQueue(label: "me.kairyu.anywayconnect.dnsroute.stop")
var sources: [DispatchSourceProtocol] = []
for (sig, name) in [(SIGTERM, "SIGTERM"), (SIGINT, "SIGINT")] {
    let s = DispatchSource.makeSignalSource(signal: sig, queue: stopQueue)
    s.setEventHandler {
        owner.requestStop()
        DispatchQueue.main.async { cleanup(name) }
    }
    s.resume()
    sources.append(s)
}

// 5. pid, accepted, the first reconcile, the DNS service, the final ack, then ready.
let myPID = getpid()
if !writeSmallFile(pidPath, "\(myPID)\n") { dnsLog("cannot write \(pidPath)") }
writeAck(AckState(status: .accepted, dns: .off), token: config.token)
let first = owner.reconcile(ctx: config.context, input: config.input, reassert: config.reason == .reconnect)
var dnsState = DNSState.off
var connectRetry: [PreRouter.Lookup] = []
if !config.domains.isEmpty {
    discoverPhysicalDNS(config)
    dnsState = dnsService.apply(config.domains)
    if first.status == .ok {
        // The VPN DNS can't answer until the ack lets openconnect's script return
        // (PreRoute.swift): what got no reply is asked again after the ack.
        connectRetry = preRouter.run(domains: config.domains, config: config, physicalDNS: physDNS.value,
                                     why: "connect").noReply
    }
    if dnsState == .running { flusher.request("connect") }
}
var firstAck = AckState.final(first, dns: dnsState)
if !config.domains.isEmpty && first.status == .ok {
    let held = owner.ledgerEntries
    firstAck.installed = held.count
    firstAck.proxyRoute = held.contains { $0.form == .scopedDefault }
}
writeAck(firstAck, token: config.token)
if !writeSmallFile(readyPath, "\(myPID)\n") { dnsLog("cannot write \(readyPath)") }
dnsLog("route owner running (\(config.reason.rawValue), mode \(config.mode.rawValue)): \(first.installed) routes held, \(first.failed) failed, DNS \(dnsState.rawValue)")
// The lookups over the tunnel that connect could not get answered, once the script
// has returned. Lookups on their own queue; installs on main, where `config` is.
let retryQueue = DispatchQueue(label: "me.kairyu.anywayconnect.dnsroute.preroute")
preRouter.retry(connectRetry, why: config.reason.rawValue,
                schedule: { delay, block in retryQueue.asyncAfter(deadline: .now() + delay, execute: block) },
                commit: { DispatchQueue.main.async(execute: $0) },
                listed: { cleaningUp ? nil : config.domains })

// 8. SIGHUP: the wrapper rewrote the config, on a reconnect (the physical pair may
//    have moved) or on a live list update. Reload.swift decides what may change and
//    applies it. A conf that doesn't load gets no ack, so the wrapper reports that
//    the owner didn't confirm the change.
let reloader = Reloader(handler: handler, owner: owner, dnsState: dnsState, dns: { dnsService.apply($0) },
                        preRoute: { added, fresh in
                            // The physical DNS as it is now; the reload may follow a network change.
                            discoverPhysicalDNS(fresh)
                            preRouter.run(domains: added, config: fresh, physicalDNS: physDNS.value, why: "update")
                        },
                        flush: { flusher.request($0) })

func reload() {
    guard !cleaningUp else { return }
    let fresh: DNSRouteConfig
    do {
        fresh = try DNSRouteConfig.load(path: confPath)
    } catch {
        dnsLog("reload refused: bad config: \(error); keeping the old config")
        return
    }
    if let why = StartGate.refusal(reason: fresh.reason, abortText: readSmallFile(abortPath)) {
        dnsLog("reload refused: \(why)")
        return
    }
    let held = owner.ledgerEntries
    writeAck(AckState(status: .accepted, dns: reloader.dnsState,
                      proxyRoute: held.contains { $0.form == .scopedDefault }, installed: held.count),
             token: fresh.token)
    let (now, ack) = reloader.apply(old: config, fresh: fresh)
    config = now
    if !config.domains.isEmpty { discoverPhysicalDNS(config) }
    writeAck(ack, token: fresh.token)
}

let hup = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
hup.setEventHandler { reload() }
hup.resume()
sources.append(hup)

// 9. openconnect exiting by any route (SIGTERM escalation, crash) cleans up too,
//    which covers a disconnect where the wrapper never runs.
let vpnWatch = DispatchSource.makeProcessSource(identifier: pid_t(config.vpnpid), eventMask: .exit, queue: .main)
vpnWatch.setEventHandler { cleanup("openconnect (pid \(config.vpnpid)) exited") }
vpnWatch.resume()
// It may have gone between the config check and the watch.
if kill(config.vpnpid, 0) != 0 && errno == ESRCH {
    DispatchQueue.main.async { cleanup("openconnect (pid \(config.vpnpid)) is gone") }
}

dispatchMain()
