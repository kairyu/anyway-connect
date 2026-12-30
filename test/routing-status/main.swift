import Foundation
// Entry point of the routing-status harness; test/test-routing-status.sh compiles it with
// the Foundation-only sources into /tmp/anyway-scratch/a. Literal fixtures only: no
// netstat, no /var/run, no ConfigStore. The ack loader reads a scratch file under
// /tmp/anyway-scratch/routing-status owned by this user.
var passed = 0
var failed = 0
func check(_ cond: Bool, _ name: String) {
    if cond { print("  PASS: \(name)"); passed += 1 } else { print("  FAIL: \(name)"); failed += 1 }
}
func eq<T: Equatable>(_ got: T, _ want: T, _ name: String) {
    check(got == want, got == want ? name : "\(name) (got \(got), want \(want))")
}

// ── netstat ──
print("== KernelRoutes.parse ==")
let netstat = """
Routing tables

Internet:
Destination        Gateway            Flags               Netif Expire
default            10.0.1.1           UGScg                 en0
default            link#30            UCSIg              utun10
10.0.1/24          link#15            UCSc                  en0      !
10.0.1.1/32        link#15            UCS                   en0      !
10.0.1.1           24:2d:6c:b0:87:94  UHLWIir               en0   1198
10.0.1.51          10.0.1.1           UGHS                  en0
10.0.0/8           link#30            UCS                utun10
13.35.202.15       link#30            UHS                utun10
13.213.232.254     10.0.1.1           UGHS                  en0
140.82.112.4       link#30            UHS                utun10
169.254            link#15            UCS                   en0      !
127                127.0.0.1          UCS                   lo0
224.0.0/4          link#15            UmCS                  en0      !
fe80::%lo0/64      fe80::1%lo0        UcI                   lo0

Internet6:
Destination        Gateway            Flags               Netif Expire
default            fe80::%utun0       UGcIg               utun0
::1                ::1                UHL                   lo0
"""
let k = KernelRoutes.parse(netstat)
let dests = k.map { $0.destination }
eq(k.first?.destination, "0.0.0.0/0", "default reads as 0.0.0.0/0")
eq(k.first?.netif, "en0", "the first default is en0's")
check(k.contains { $0.destination == "0.0.0.0/0" && $0.netif == "utun10" && $0.isScoped }, "a scoped default is kept and flagged scoped")
check(dests.contains("10.0.1.0/24"), "10.0.1/24 is padded to 10.0.1.0/24")
check(dests.contains("10.0.1.1/32"), "10.0.1.1/32 kept")
eq(dests.filter { $0 == "10.0.1.1/32" }.count, 1, "the ARP (L) entry for 10.0.1.1 is skipped")
check(k.contains { $0.destination == "13.35.202.15/32" && $0.netif == "utun10" && $0.flags == "UHS" }, "a UHS utun host route is a /32")
check(k.contains { $0.destination == "13.213.232.254/32" && $0.netif == "en0" && $0.gateway == "10.0.1.1" }, "a UGHS en0 host route is a /32")
check(dests.contains("169.254.0.0/16"), "classful 169.254 is a /16")
check(dests.contains("127.0.0.0/8"), "classful 127 is a /8")
check(dests.contains("224.0.0.0/4"), "224.0.0/4 padded")
check(dests.contains("10.0.0.0/8"), "10.0.0/8 padded")
check(!dests.contains { $0.contains(":") || $0.contains("%") }, "no IPv6 or scoped names")
eq(k.count, 12, "12 IPv4 routes")
eq(KernelRoutes.parse("").count, 0, "empty output: no routes")
eq(KernelRoutes.parse("Internet:\n300.1.1.1  10.0.1.1 UGHS en0\n1.2.3.4/40 x UGS en0\nfoo bar\n").count, 0, "malformed rows are skipped")
eq(KernelRoutes.lookup(SplitTunnelRules.ipv4Value("10.9.9.9")!, in: k)?.netif, "utun10", "lookup: 10.9.9.9 goes by 10/8 on utun10")
eq(KernelRoutes.lookup(SplitTunnelRules.ipv4Value("10.0.1.7")!, in: k)?.destination, "10.0.1.0/24", "lookup: the longest prefix wins")
eq(KernelRoutes.lookup(SplitTunnelRules.ipv4Value("8.8.8.8")!, in: k)?.netif, "en0", "lookup: the scoped default is ignored")
check(IPv4Net("10.0.0.0/8")!.contains(IPv4Net("10.1.0.0/16")!), "10/8 contains 10.1/16")
check(!IPv4Net("10.1.0.0/16")!.contains(IPv4Net("10.0.0.0/8")!), "10.1/16 doesn't contain 10/8")
check(IPv4Net("10.1.0.0/16")!.overlaps(IPv4Net("10.0.0.0/8")!), "they overlap")
check(!IPv4Net("10.0.0.0/8")!.overlaps(IPv4Net("11.0.0.0/8")!), "10/8 and 11/8 don't")
check(IPv4Net("1.2.3.4/33") == nil && IPv4Net("1.2.3/8") == nil, "IPv4Net rejects bad text")

// ── ack ──
print("== RouteOwnerAck ==")
let ackOK = "anyway-ack 1\ntoken 179836614869461\nstatus ok\ndns running\nproxy_route 0\nroutes 32 0\n"
eq(RouteOwnerAck.parse(ackOK), RouteOwnerAck(status: .ok, dns: .running, proxyRoute: false, held: 32, failed: 0), "an ok ack")
eq(RouteOwnerAck.parse("anyway-ack 1\ntoken 1\nstatus refused\ndns off\nproxy_route 1\nroutes 0 0\n")?.status, .refused, "a refused ack")
check(RouteOwnerAck.parse("anyway-ack 1\ntoken 1\nstatus refused\ndns off\nproxy_route 1\nroutes 0 0\n")?.proxyRoute == true, "proxy_route 1")
eq(RouteOwnerAck.parse("anyway-ack 1\ntoken 1\nstatus ok\ndns failed\nproxy_route 0\nroutes 3 2")?.failed, 2, "failed count, no final newline")
for (bad, why) in [("anyway-ack 2\ntoken 1\nstatus ok\ndns off\nproxy_route 0\nroutes 0 0\n", "wrong version"),
                   ("anyway-ack 1\ntoken 1\nstatus ok\ndns off\nproxy_route 0\n", "missing routes"),
                   ("anyway-ack 1\ntoken 1\nstatus fine\ndns off\nproxy_route 0\nroutes 0 0\n", "unknown status"),
                   ("anyway-ack 1\ntoken 1\nstatus ok\nstatus ok\ndns off\nproxy_route 0\nroutes 0 0\n", "duplicate key"),
                   ("anyway-ack 1\ntoken x\nstatus ok\ndns off\nproxy_route 0\nroutes 0 0\n", "bad token"),
                   ("anyway-ack 1\ntoken 1\nstatus ok\ndns off\nproxy_route 0\nroutes 1\n", "routes with one count"),
                   ("anyway-ack 1\ntoken 1\nstatus ok\ndns off\nproxy_route 2\nroutes 0 0\n", "bad proxy_route"),
                   ("anyway-ack 1\ntoken 1\nstatus  ok\ndns off\nproxy_route 0\nroutes 0 0\n", "double space"),
                   ("", "empty")] {
    check(RouteOwnerAck.parse(bad) == nil, "malformed ack refused: \(why)")
}
let ackDir = "/tmp/anyway-scratch/routing-status"
try? FileManager.default.removeItem(atPath: ackDir)
mkdir(ackDir, 0o700)
FileManager.default.createFile(atPath: ackDir + "/dnsroute.ack", contents: Data(ackOK.utf8), attributes: [.posixPermissions: 0o644])
eq(RouteOwnerAck.load(dir: ackDir, owner: getuid())?.held, 32, "load reads a file owned by the expected owner")
check(RouteOwnerAck.load(dir: ackDir, owner: 0) == nil, "load refuses a file not owned by root")
chmod(ackDir + "/dnsroute.ack", 0o666)
check(RouteOwnerAck.load(dir: ackDir, owner: getuid()) == nil, "load refuses a world-writable file")
check(RouteOwnerAck.load(dir: ackDir + "/none", owner: getuid()) == nil, "no file: nil")
try? FileManager.default.removeItem(atPath: ackDir)

// ── pre-route log ──
print("== PreRouteLog ==")
let log = """
[2026-12-27 19:09:04] [anyway-dns] pre-route example.org: 2 addresses from 2 of 2 servers, 2 routes added
[2026-12-27 19:09:04] [anyway-dns] pre-route github.com: 0 addresses from 0 of 2 servers, 0 routes added
[2026-12-27 19:09:04] [anyway-dns] pre-route (connect): 2 domains, 2 routes added in 40 ms
[2026-12-27 19:09:05] [anyway] connected
[2026-12-27 19:12:00] [anyway-dns] pre-route github.com: 1 addresses from 2 of 2 servers, 1 routes added
[2026-12-27 19:12:01] [anyway-dns] pre-route corp.example: 0 addresses from 2 of 2 servers, 0 routes added
[2026-12-27 19:12:01] [anyway-dns] pre-route BAD_NAME: 3 addresses from 2 of 2 servers, 3 routes added
"""
let counts = PreRouteLog.addressCounts(log)
eq(counts["example.org"], 2, "example.org: 2 addresses")
eq(counts["github.com"], 1, "the last occurrence wins")
eq(counts["corp.example"], 0, "0 addresses is kept")
eq(counts.count, 3, "the summary line and a bad name are skipped")
eq(PreRouteLog.addressCounts("").count, 0, "empty log")

// ── fixtures for the per-entry statuses ──
let pid: Int32 = 4242
func session(_ mode: SplitMode, owner: Bool? = true, dns: DNSRouteState = .running, proxy: Bool = false) -> SplitSession {
    SplitSession(vpnpid: pid, tundev: "utun10", tunAddr: "10.200.0.5", mode: mode, vpnDNS: ["10.0.0.53"],
                 tunnelIPv6: false, dnsroute: dns, proxyRoute: proxy, routeOwner: owner)
}
func report(_ mode: SplitMode, _ entries: [ServerRoutesReport.Entry]) -> ServerRoutesReport {
    ServerRoutesReport(session: .init(vpnpid: pid, tundev: "utun10", mode: mode, epoch: 1_790_000_000),
                       gateway: "13.213.232.254", dns: ["10.0.0.53"], domains: ["corp.example"], entries: entries)
}
func outcome(_ s: MCPLiveStatus.State, _ m: String = "msg", retry: Bool = false) -> MCPLiveStatus.Outcome {
    MCPLiveStatus.Outcome(seq: 1, state: s, message: m, willRetry: retry, profileID: "p1")
}
let incRecord = LiveSplit.Record(profileID: "p1", mode: .include, hostRoutes: [:],
                                 routes: ["10.0.0.0/8", "140.82.112.0/24"], domains: ["github.com", "corp.example"],
                                 localProxy: false, routeOwner: true)
let incKernel = KernelRoutes.parse(netstat + "\n") + KernelRoutes.parse("Internet:\n140.82.112/24 link#15 UGSc en0\n")
var inc = RoutingLiveInputs(record: incRecord, session: session(.include),
                            serverRoutes: report(.include, [.init(kind: .inc4, range: "10.1.0.0/16", status: .applied)]),
                            ack: RouteOwnerAck.parse(ackOK), kernel: incKernel,
                            preRoute: ["github.com": 1, "corp.example": 0], ownerAlive: true)
let incList = ["github.com", "corp.example", "10.0.0.0/8", "140.82.112.0/24", "new.example", "bad*name", "intra.example"]
func statuses(_ list: [String], _ mode: SplitMode, _ live: MCPLiveStatus.Outcome, _ inputs: RoutingLiveInputs?,
              resolver: [String] = [], support: Bool = true, profileID: String? = nil) -> [EntryStatus] {
    RoutingStatus.entryStatuses(list: list, mode: mode, live: live, inputs: inputs, resolverFiles: resolver,
                                supportCurrent: support, profileID: profileID)
}
var seenKinds: [SplitMode: Set<EntryStatus.Kind>] = [.include: [], .exclude: []]
func note(_ mode: SplitMode, _ s: [EntryStatus]) { seenKinds[mode]!.formUnion(s.map { $0.kind }) }

print("== Include mode ==")
var s = statuses(incList, .include, outcome(.upToDate), inc, resolver: ["intra.example", ".hidden"])
note(.include, s)
eq(s[0].kind, .active, "github.com in the record: active")
check(s[0].detail.hasPrefix("Active: routed through the VPN as it is looked up. The lookup when it was applied found 1 address.")
      && s[0].detail.hasSuffix(LiveSplit.openConnectionsHint), "domain active text with the count and the hint (\(s[0].detail))")
eq(s[0].routes, 1, "domain routes = the pre-route count")
// No routes.view (an older forwarder): the name itself had no address, which says
// nothing about the names under it, so it isn't "not routed yet".
eq(s[1].kind, .active, "corp.example, 0 addresses, no view: active, not 'not routed'")
eq(s[1].detail, "Active: routed through the VPN as it is looked up. corp.example itself had no address when it was "
   + "applied; names under it are routed as they are looked up. " + LiveSplit.openConnectionsHint, "no view, 0 addresses: text")
check(s[1].routes == nil, "no view, 0 addresses: no route count")
eq(s[2].kind, .serverOverlap, "10/8 overlaps the server's applied 10.1/16")
eq(s[2].detail, "Active. The server also routes 10.1.0.0/16 through the VPN.", "server overlap text (Include)")
eq(s[3].kind, .failed, "140.82.112/24 applied but on en0")
eq(s[3].detail, "Applied, but the system routes 140.82.112.0/24 via en0, not the VPN.", "wrong path text")
eq(s[4].kind, .needsReconnect, "an entry missing from the record while up to date: needs reconnect")
eq(s[4].detail, RoutingStatus.notAppliedText, "needs reconnect text without a reason")
eq(s[5].kind, .invalid, "bad*name: invalid")
eq(s[5].detail, "Not a valid entry: A wildcard is only allowed at the start, as in *.example.com. It is skipped at connect.", "invalid text")
eq(s[6].kind, .warning, "intra.example covered by /etc/resolver/intra.example")
eq(s[6].detail, "intra.example is handled by /etc/resolver/intra.example, so it isn't routed by name.", "resolver text")
// A resolver file under the domain also takes it.
eq(statuses(["corp.example"], .include, outcome(.upToDate), inc, resolver: ["eng.corp.example"])[0].detail,
   "corp.example is handled by /etc/resolver/eng.corp.example, so it isn't routed by name.", "a resolver file under the domain")
eq(statuses(["corp.example"], .include, outcome(.upToDate), inc, resolver: ["xcorp.example"])[0].kind, .active,
   "a file named xcorp.example doesn't match corp.example")
// Not connected: only invalid and warning show.
s = statuses(incList, .include, outcome(.notConnected), nil, resolver: ["intra.example"])
note(.include, s)
eq(s.map { $0.kind }, [.none, .none, .none, .none, .none, .invalid, .warning], "disconnected: only invalid and the resolver warning")
eq(s[0].detail, "", "none has no detail")
s = statuses(incList, .include, outcome(.otherProfile), inc)
eq(Set(s.map { $0.kind }), [.none, .invalid], "another profile's session: nothing but invalid")
s = statuses(["github.com"], .include, outcome(.pending), inc, profileID: "p2")
eq(s[0].kind, .none, "pending, but the record is another profile's: none")
// Route owner down fails every valid row; invalid still wins.
var down = inc
down.session = session(.include, owner: false)
s = statuses(incList, .include, outcome(.upToDate), down)
eq(s.map { $0.kind }, [.failed, .failed, .failed, .failed, .failed, .invalid, .failed], "route_owner down fails every row but the invalid one")
eq(s[0].detail, RoutingStatus.ownerDownText, "owner down text")
// DNS failed: domains routed by name fail; networks don't.
var dnsBad = inc
dnsBad.session = session(.include, dns: .failed)
s = statuses(["github.com", "10.0.0.0/8"], .include, outcome(.upToDate), dnsBad)
eq(s.map { $0.kind }, [.failed, .serverOverlap], "dnsroute failed: the domain fails, the network doesn't")
eq(s[0].detail, "Domain routing isn't running.", "domain routing down text")
var lost = inc
lost.ownerAlive = false
eq(statuses(["github.com"], .include, outcome(.upToDate), lost)[0].kind, .failed, "an owner lost mid-session fails the domains")
var ackDNSFailed = inc
ackDNSFailed.ack = RouteOwnerAck(status: .ok, dns: .failed, proxyRoute: false, held: 1, failed: 0)
eq(statuses(["github.com"], .include, outcome(.upToDate), ackDNSFailed)[0].kind, .failed, "the ack's dns failed also fails a domain")
// Refused: unapplied entries fail with the message; applied ones keep their status.
s = statuses(["new.example", "github.com"], .include, outcome(.refused, "Couldn't apply the change.", retry: true), inc)
eq(s[0].kind, .failed, "refused and not applied: failed")
eq(s[0].detail, "Couldn't apply the change. Retrying in 5 s.", "refused text with the retry")
eq(s[1].kind, .active, "refused, but already applied: still active")
eq(statuses(["new.example"], .include, outcome(.refused, "No."), inc)[0].detail, "No.", "no retry: no retry text")
// Needs reconnect: the live message is the reason.
s = statuses(["new.example", "github.com"], .include, outcome(.needsReconnect, LiveSplit.noTransportText), inc)
eq(s[0].kind, .needsReconnect, "needs_reconnect and not applied")
eq(s[0].detail, RoutingStatus.notAppliedText + " " + LiveSplit.noTransportText, "needs reconnect text with the reason")
eq(s[1].kind, .active, "needs_reconnect, but applied: active")
// A mode switch: the record is the other mode's, so nothing in this list is applied.
var exRecordInputs = inc
exRecordInputs.record = LiveSplit.Record(profileID: "p1", mode: .exclude, hostRoutes: [:], routes: ["10.0.0.0/8"],
                                         domains: [], localProxy: false, routeOwner: true)
s = statuses(["10.0.0.0/8"], .include, outcome(.needsReconnect, LiveSplit.modeSwitchText(session: .exclude, selected: .include)), exRecordInputs)
eq(s[0].kind, .needsReconnect, "a mode switch: the selected mode's entries need a reconnect")
// Pending: only entries whose applied-ness differs.
s = statuses(["new.example", "github.com", "corp.example"], .include, outcome(.pending), inc)
note(.include, s)
eq(s.map { $0.kind }, [.pending, .active, .active], "pending only for the entry not yet applied")
eq(s[0].detail, "Being applied to the connected VPN…", "pending text")
// No record (a session from before live updates).
var noRecord = inc
noRecord.record = nil
eq(statuses(["github.com"], .include, outcome(.upToDate), noRecord)[0].kind, .none, "no record and up to date: nothing known, none")
eq(statuses(["github.com"], .include, outcome(.needsReconnect, LiveSplit.noRecordText), noRecord)[0].kind, .needsReconnect,
   "no record: the notice shows on every row")
eq(statuses(["github.com"], .include, outcome(.pending), nil)[0].kind, .pending, "connecting (no inputs yet): pending")
// While a connect runs, liveView says pending for every profile: only the one being
// connected keeps it, with the connecting text.
let connecting = RoutingStatus.connectingView(outcome(.pending, "busy"), connectingProfileID: "p1", profileID: "p1")
eq(connecting.state, .pending, "connecting: the profile being connected stays pending")
eq(connecting.message, RoutingStatus.connectingText, "connecting: its message is the connecting text")
s = statuses(["github.com", "10.0.0.0/8"], .include, connecting, nil)
eq(s.map { $0.kind }, [.pending, .pending], "connecting: every row of that profile pending")
eq(s[0].detail, "Connecting; applied when the VPN is up.", "connecting: the rows' text")
let elsewhere = RoutingStatus.connectingView(outcome(.pending, "busy"), connectingProfileID: "p1", profileID: "p2")
eq(elsewhere.state, .notConnected, "connecting: another profile reads as not connected")
eq(statuses(["github.com", "bad*name"], .include, elsewhere, nil).map { $0.kind }, [.none, .invalid],
   "connecting: another profile's rows show nothing but invalid")
eq(RoutingStatus.connectingView(outcome(.pending, "busy"), connectingProfileID: nil, profileID: "p1").state, .notConnected,
   "connecting with no profile known: not connected")
for st in [MCPLiveStatus.State.notConnected, .applied, .upToDate, .needsReconnect, .refused, .otherProfile] {
    eq(RoutingStatus.connectingView(outcome(st), connectingProfileID: "p2", profileID: "p1"), outcome(st),
       "connectingView passes \(st.rawValue) through")
}
// No kernel table: networks aren't judged against it.
var noKernel = inc
noKernel.kernel = nil
eq(statuses(["140.82.112.0/24"], .include, outcome(.upToDate), noKernel)[0].kind, .active, "no table: an applied network is active")
// Active network, no server overlap.
var noServer = inc
noServer.serverRoutes = nil
s = statuses(["10.0.0.0/8"], .include, outcome(.applied), noServer)
eq(s[0].kind, .active, "10/8 on utun10 without server routes: active")
eq(s[0].detail, "Active: 1 route through the VPN.", "static active text (Include)")
eq(s[0].routes, 1, "a network is one route")
// A domain without a pre-route line: no count sentence.
var noLog = inc
noLog.preRoute = [:]
s = statuses(["github.com"], .include, outcome(.upToDate), noLog)
eq(s[0].detail, "Active: routed through the VPN as it is looked up. " + LiveSplit.openConnectionsHint, "no pre-route line: no count")
check(s[0].routes == nil, "and no route count")
// Not routed needs DNS running and the owner up.
var dnsOff = inc
dnsOff.ack = RouteOwnerAck(status: .ok, dns: .off, proxyRoute: false, held: 1, failed: 0)
eq(statuses(["corp.example"], .include, outcome(.upToDate), dnsOff)[0].kind, .active, "DNS off: 0 addresses isn't reported as not routed")

print("== Exclude mode ==")
let exNetstat = """
Internet:
Destination        Gateway            Flags               Netif Expire
default            link#30            UCSg               utun10
default            10.0.1.1           UGScIg                en0
10.0.1/24          link#15            UCSc                  en0      !
13.213.232.254     10.0.1.1           UGHS                  en0
192.168.50/24      10.0.1.1           UGSc                  en0
203.0.113.7        10.0.1.1           UGHS                  en0
93.184.216.34      10.0.1.1           UGHS                  en0
104.16.1.1         10.0.1.1           UGHS                  en0
104.16.1.2         10.0.1.1           UGHS                  en0
10.200.0.5         127.0.0.1          UHS                   lo0
"""
let exRecord = LiveSplit.Record(profileID: "p1", mode: .exclude, hostRoutes: ["example.org": ["93.184.216.34/32"]],
                                routes: ["192.168.50.0/24", "203.0.113.7/32", "172.16.0.0/12", "93.184.216.34/32"],
                                domains: ["example.org", "cdn.example"], localProxy: false, routeOwner: true)
var ex = RoutingLiveInputs(record: exRecord, session: session(.exclude),
                           serverRoutes: report(.exclude, [.init(kind: .inc4, range: "192.168.50.128/25", status: .overriddenByList),
                                                           .init(kind: .inc4, range: "10.10.0.0/16", status: .applied),
                                                           .init(kind: .exc4, range: "198.51.100.0/24", status: .applied)]),
                           ack: RouteOwnerAck.parse(ackOK), kernel: KernelRoutes.parse(exNetstat),
                           preRoute: ["cdn.example": 3, "example.org": 1, "zero.example": 0], ownerAlive: true)
let exList = ["192.168.50.0/24", "203.0.113.7", "example.org", "*.cdn.example", "172.16.0.0/12", "new.example", "1.2.3.4/40", "corp.example"]
s = statuses(exList, .exclude, outcome(.upToDate), ex, resolver: ["corp.example"])
note(.exclude, s)
eq(s[0].kind, .serverOverlap, "192.168.50/24 overrides the server's 192.168.50.128/25")
eq(s[0].detail, "Active. Overrides the server's route 192.168.50.128/25.", "server overlap text (Exclude)")
eq(s[1].kind, .active, "203.0.113.7 direct on en0: active")
eq(s[1].detail, "Active: 1 route direct.", "static active text (Exclude)")
eq(s[2].kind, .active, "example.org: a host name with connect-time routes")
eq(s[2].detail, "Active: 1 route from the connect-time lookup.", "host-name text")
eq(s[2].routes, 1, "the host-name count from hostRoutes")
eq(s[3].kind, .active, "*.cdn.example routed by name")
check(s[3].detail.hasPrefix("Active: routed direct as it is looked up. The lookup when it was applied found 3 addresses."), "domain text (Exclude)")
eq(s[4].kind, .failed, "172.16/12 in the record, missing from the kernel")
eq(s[4].detail, "Applied, but the system routes 172.16.0.0/12 via utun10, not your network.", "wrong path text (Exclude)")
eq(s[5].kind, .needsReconnect, "new.example not in the record")
eq(s[6].kind, .invalid, "1.2.3.4/40 invalid")
eq(s[7].kind, .warning, "corp.example resolver warning")
// Exclude host name with two addresses: plural.
var ex2 = ex
ex2.record?.hostRoutes = ["example.org": ["104.16.1.1/32", "104.16.1.2/32"]]
eq(statuses(["example.org"], .exclude, outcome(.upToDate), ex2)[0].detail, "Active: 2 routes from the connect-time lookup.", "plural host routes")
// Exclude-mode notRouted, pending, failed, needsReconnect.
var ex3 = ex
ex3.record?.domains.append("zero.example")
s = statuses(["zero.example", "new.example"], .exclude, outcome(.pending), ex3)
note(.exclude, s)
eq(s.map { $0.kind }, [.active, .pending], "Exclude, no view: 0 addresses is active; pending")
s = statuses(["new.example"], .exclude, outcome(.needsReconnect, LiveSplit.needsUpdateText), ex)
eq(s[0].kind, .needsReconnect, "Exclude: needs reconnect")
var exDown = ex
exDown.session = session(.exclude, owner: false)
s = statuses(exList, .exclude, outcome(.upToDate), exDown, resolver: ["corp.example"])
note(.exclude, s)
eq(s.filter { $0.kind == .failed }.count, 6, "Exclude: owner down fails every valid, non-resolver row")
// A host name keeps its routes even while domain routing is down.
var exDNS = ex
exDNS.session = session(.exclude, dns: .failed)
eq(statuses(["example.org", "*.cdn.example"], .exclude, outcome(.upToDate), exDNS).map { $0.kind }, [.active, .failed],
   "DNS failed: the host name keeps its connect-time routes, the wildcard fails")
// Outdated support files in Exclude: a host name resolved at connect is active, a wildcard needs reconnect.
var exOld = ex
exOld.record?.domains = []
s = statuses(["example.org", "*.cdn.example"], .exclude, outcome(.needsReconnect, LiveSplit.needsUpdateText), exOld, support: false)
eq(s.map { $0.kind }, [.active, .needsReconnect], "outdated files: host name active, wildcard not applied")
// The resolver warning shows while disconnected in both modes.
s = statuses(["corp.example", "example.org"], .exclude, outcome(.notConnected), nil, resolver: ["corp.example"])
note(.exclude, s)
eq(s.map { $0.kind }, [.warning, .none], "Exclude: resolver warning while disconnected, nothing else")

// ── routes.view: what the route owner holds per listed domain ──
print("== RouteViewReport ==")
// The user's Include list: the apex honda-sdv.com has no A record (pre-route 0), but
// portal.honda-sdv.com's answers were routed; artifact.sdvdpg.com was CNAME-flattened.
let viewText = """
anyway-routes 1
session 4242 utun10 include
route 10.0.0.53/32 static -
route 13.35.202.15/32 domain:honda-sdv.com portal.honda-sdv.com
route 13.35.202.16/32 domain:honda-sdv.com portal.honda-sdv.com,api.honda-sdv.com
route 13.35.238.3/32 domain:sdvdpg.com artifact.sdvdpg.com
route 140.82.112.4/32 static,domain:github.com github.com
route 52.219.150.206/32 domain:amazonaws.com,domain:s3.amazonaws.com x.s3.amazonaws.com,s3.amazonaws.com
route default egress,proxy -
"""
let view = RouteViewReport.parse(viewText)
check(view != nil, "a view parses")
eq(view?.vpnpid, 4242, "its session pid")
eq(view?.tundev, "utun10", "its tunnel")
eq(view?.routes.count, 7, "every route line")
eq(view?.badLines, 0, "no bad lines")
eq(view?.routes[4], RouteViewReport.Route(destination: "140.82.112.4/32", domains: ["github.com"], isStatic: true,
                                          names: ["github.com"]), "a route owned by the list and a domain")
eq(view?.routes[6].domains, [], "the scoped default: no domain")
eq(view?.held(by: "honda-sdv.com").routes.count, 2, "honda-sdv.com holds two routes")
eq(view?.held(by: "honda-sdv.com").names, ["portal.honda-sdv.com", "api.honda-sdv.com"], "and the names behind them, once each")
eq(view?.held(by: "s3.amazonaws.com").names, ["x.s3.amazonaws.com", "s3.amazonaws.com"],
   "a name goes to the longest listed domain it falls under")
eq(view?.held(by: "amazonaws.com").names, [], "so amazonaws.com has none of them")
eq(view?.held(by: "amazonaws.com").routes.count, 1, "but still holds the shared route")
eq(view?.held(by: "nothing.example").routes.count, 0, "an unlisted domain holds nothing")
eq(RouteViewReport.parse("anyway-routes 1\nsession 4242 utun10 include\nroute 1.2.3.4/32 domain:Bad_Name -\n"
                         + "route 1.2.3.5 static -\nroute 1.2.3.6/32 static bad_name!\nroute 1.2.3.7/32 static -")?.badLines, 3,
   "bad lines (an invalid owner, a bare address, an invalid name) are skipped and counted")
for (bad, why) in [("anyway-routes 2\nsession 1 utun1 include\n", "another version"),
                   ("anyway-routes 1\nsession 0 utun1 include\n", "pid 0"),
                   ("anyway-routes 1\nsession 1 en0 include\n", "not a utun"),
                   ("anyway-routes 1\nsession 1 utun1 both\n", "unknown mode"),
                   ("anyway-routes 1\n", "no session"), ("", "empty")] {
    check(RouteViewReport.parse(bad) == nil, "view refused: \(why)")
}
let viewDir = "/tmp/anyway-scratch/routing-status"
try? FileManager.default.removeItem(atPath: viewDir)
mkdir(viewDir, 0o700)
FileManager.default.createFile(atPath: viewDir + "/routes.view", contents: Data(viewText.utf8), attributes: [.posixPermissions: 0o644])
eq(RouteViewReport.load(dir: viewDir, owner: getuid())?.routes.count, 7, "load reads the file of the expected owner")
check(RouteViewReport.load(dir: viewDir, owner: 0) == nil, "load refuses a file not owned by root")
chmod(viewDir + "/routes.view", 0o646)
check(RouteViewReport.load(dir: viewDir, owner: getuid()) == nil, "load refuses a world-writable view")
try? FileManager.default.removeItem(atPath: viewDir)

print("== Domain status from routes.view ==")
let userList = ["*.honda-sdv.com", "*.sdvdpg.com", "s3.ap-northeast-1.amazonaws.com", "github.com", "zero.example"]
let userRecord = LiveSplit.Record(profileID: "p1", mode: .include, hostRoutes: [:], routes: [],
                                  domains: ["honda-sdv.com", "sdvdpg.com", "s3.ap-northeast-1.amazonaws.com", "github.com",
                                            "zero.example"], localProxy: false, routeOwner: true)
var withView = inc
withView.record = userRecord
withView.preRoute = ["honda-sdv.com": 0, "sdvdpg.com": 0, "github.com": 1, "zero.example": 0]
withView.view = view
s = statuses(userList, .include, outcome(.upToDate), withView)
note(.include, s)
eq(s.map { $0.kind }, [.active, .active, .notRouted, .active, .notRouted],
   "with a view: an entry is active once a route is held for it, whatever its apex's lookup found")
eq(s[0].routes, 2, "*.honda-sdv.com: the two routes its subdomains' answers produced")
eq(s[0].detail, "Active: 2 routes through the VPN from portal.honda-sdv.com and api.honda-sdv.com. Other names under "
   + "honda-sdv.com are routed as they are looked up. " + LiveSplit.openConnectionsHint, "the count and the names in the tooltip")
eq(s[1].routes, 1, "*.sdvdpg.com: the CNAME-flattened artifact.sdvdpg.com's route")
check(s[1].detail.hasPrefix("Active: 1 route through the VPN from artifact.sdvdpg.com."), "the flattened name is named (\(s[1].detail))")
eq(s[2].detail, "No answer for s3.ap-northeast-1.amazonaws.com or a name under it has been routed yet; it is routed when "
   + "something looks it up.", "not routed yet, only when nothing under the domain holds a route")
eq(s[2].routes, 0, "not routed: 0 routes")
// The three spellings of one domain read the same.
for spelling in ["honda-sdv.com", "*.honda-sdv.com", ".honda-sdv.com"] {
    let one = statuses([spelling], .include, outcome(.upToDate), withView)[0]
    eq(one.kind, .active, "\(spelling): active from its subdomains' routes")
    eq(one.routes, 2, "\(spelling): 2 routes")
}
// A route whose answers came before a restart has no names: the count alone.
var noNames = withView
noNames.view = RouteViewReport.parse("anyway-routes 1\nsession 4242 utun10 include\nroute 13.35.202.15/32 domain:honda-sdv.com -\n")
eq(statuses(["*.honda-sdv.com"], .include, outcome(.upToDate), noNames)[0].detail,
   "Active: 1 route through the VPN. Other names under honda-sdv.com are routed as they are looked up. "
   + LiveSplit.openConnectionsHint, "no names known: the count only")
// Many names: three, then how many more.
var many = withView
many.view = RouteViewReport.parse("anyway-routes 1\nsession 4242 utun10 include\nroute 13.35.202.15/32 domain:honda-sdv.com "
    + "a.honda-sdv.com,b.honda-sdv.com,c.honda-sdv.com,d.honda-sdv.com,e.honda-sdv.com\n")
check(statuses(["*.honda-sdv.com"], .include, outcome(.upToDate), many)[0].detail
      .hasPrefix("Active: 1 route through the VPN from a.honda-sdv.com, b.honda-sdv.com, c.honda-sdv.com and 2 more."),
      "five names: three and 2 more")
eq(RoutingStatus.someNames(["a.x", "b.x"]), "a.x and b.x", "two names")
eq(RoutingStatus.someNames(["a.x"]), "a.x", "one name")
// Another session's view (left by an owner that crashed) is ignored.
var stale = withView
stale.view = RouteViewReport.parse(viewText.replacingOccurrences(of: "session 4242", with: "session 4343"))
eq(statuses(["*.honda-sdv.com"], .include, outcome(.upToDate), stale)[0].detail,
   "Active: routed through the VPN as it is looked up. honda-sdv.com itself had no address when it was applied; "
   + "names under it are routed as they are looked up. " + LiveSplit.openConnectionsHint, "another session's view: the fallback")
// Nothing held while domain routing is off: not "not routed yet".
var viewDNSOff = withView
viewDNSOff.ack = RouteOwnerAck(status: .ok, dns: .off, proxyRoute: false, held: 1, failed: 0)
eq(statuses(["zero.example"], .include, outcome(.upToDate), viewDNSOff)[0].kind, .active, "DNS off: nothing held isn't 'not routed yet'")
// Exclude mode reads the same view.
var exView = ex
exView.record?.domains.append("zero.example")
exView.view = RouteViewReport.parse("anyway-routes 1\nsession 4242 utun10 exclude\nroute 104.16.1.1/32 domain:cdn.example "
    + "img.cdn.example\nroute 104.16.1.2/32 domain:cdn.example img.cdn.example\n")
s = statuses(["*.cdn.example", "zero.example"], .exclude, outcome(.upToDate), exView)
note(.exclude, s)
eq(s.map { $0.kind }, [.active, .notRouted], "Exclude with a view: active and not routed yet")
check(s[0].detail.hasPrefix("Active: 2 routes direct from img.cdn.example."), "Exclude: the direct count and the name")

for m in [SplitMode.include, .exclude] {
    let missing = Set(EntryStatus.Kind.allCases).subtracting(seenKinds[m]!)
    check(missing.isEmpty, "\(m) mode covers every kind (missing \(missing.map { $0.rawValue }.sorted()))")
}

print("== splitLineNotice ==")
let n = { (m: SplitMode, l: [String], sc: Bool, o: MCPLiveStatus.Outcome) in
    RoutingStatus.splitLineNotice(mode: m, list: l, supportCurrent: sc, live: o)
}
eq(n(.include, [], false, outcome(.notConnected)), "Include mode needs updated privileged files. Click Update in Settings ▸ General.", "Include and outdated files")
eq(n(.include, [], false, outcome(.needsReconnect, "x")), RoutingStatus.includeNeedsUpdateText, "outdated files beat the live notice")
eq(n(.exclude, ["example.org"], false, outcome(.notConnected)),
   "Domain routing needs updated privileged files; host names are only looked up at connect time.", "Exclude with a domain and outdated files")
eq(n(.exclude, ["10.0.0.0/8", "bad*"], false, outcome(.notConnected)), nil, "Exclude without a domain: nothing")
let ms = LiveSplit.modeSwitchText(session: .exclude, selected: .include)
eq(n(.include, ["github.com"], true, outcome(.needsReconnect, ms)), ms, "needs_reconnect: its message (mode switch)")
eq(n(.exclude, [], true, outcome(.needsReconnect, LiveSplit.noRecordText)), LiveSplit.noRecordText, "needs_reconnect: no record")
for st in [MCPLiveStatus.State.notConnected, .pending, .applied, .upToDate, .otherProfile] {
    eq(n(.include, ["github.com"], true, outcome(st)), nil, "nothing to say for \(st.rawValue)")
}
// A refused update is on the badge too: a refused removal or proxy toggle leaves every
// remaining row applied, so no row would show it.
let refusedText = "Couldn't apply the change to the running VPN: the route owner didn't confirm. It takes effect when you reconnect."
eq(n(.include, ["github.com"], true, outcome(.refused, refusedText)), refusedText, "refused: its message")
eq(n(.exclude, ["10.0.0.0/8"], true, outcome(.refused, refusedText, retry: true)), refusedText + " Retrying in 5 s.",
   "refused and retried: the retry text")
eq(n(.include, [], false, outcome(.refused, refusedText)), RoutingStatus.includeNeedsUpdateText, "outdated files beat a refusal")
// The case that was silent: a removal refused, every remaining row still applied.
s = statuses(["github.com", "corp.example"], .include, outcome(.refused, refusedText), inc)
eq(s.map { $0.kind }, [.active, .active], "refused removal: the remaining rows keep their status")
eq(n(.include, ["github.com", "corp.example"], true, outcome(.refused, refusedText)), refusedText,
   "refused removal: the badge says so")

print("== StatusModel.summary ==")
eq(StatusModel.summary(connection: nil, profileName: "Corp", inputs: inc, localProxy: nil),
   [StatusRow(label: "Connection", value: "Not connected.")], "not connected: one row")
var rows = StatusModel.summary(connection: "Connected to gw.corp.example", profileName: "Corp", inputs: inc, localProxy: nil)
eq(rows.map { $0.label }, ["Connection", "Profile", "Tunnel", "VPN DNS", "Routing"], "connected rows")
eq(rows[2].value, "utun10 · 10.200.0.5", "tunnel row")
eq(rows[3].value, "10.0.0.53", "VPN DNS row")
eq(rows[4].value, "Include mode · route owner running · domain routing on · 32 routes held", "routing row")
var proxied = inc
proxied.session = session(.include, owner: false, dns: .off, proxy: true)
proxied.ack = RouteOwnerAck(status: .ok, dns: .off, proxyRoute: true, held: 3, failed: 1)
rows = StatusModel.summary(connection: "Connected", profileName: nil, inputs: proxied, localProxy: "Listening on 127.0.0.1:8118")
eq(rows.map { $0.label }, ["Connection", "Tunnel", "VPN DNS", "Routing", "Local proxy"], "no profile name; a proxy row")
eq(rows[3].value, "Include mode · route owner didn't start · 3 routes held, 1 failed", "routing row with failures")
eq(rows[4].value, "Listening on 127.0.0.1:8118 · scoped default route through the VPN", "proxy row")
// Include mode holds the scoped default with the proxy off: no Local proxy row then.
rows = StatusModel.summary(connection: "Connected", profileName: nil, inputs: proxied, localProxy: nil)
check(!rows.contains { $0.label == "Local proxy" }, "Include's scoped default with the proxy off: no Local proxy row")
rows = StatusModel.summary(connection: "Connected", profileName: "", inputs: nil, localProxy: nil)
eq(rows.map { $0.label }, ["Connection"], "connected without inputs: only the connection row")

print("== StatusModel.userRoutes ==")
let incProfile = try! JSONDecoder().decode(Profile.self, from: Data("""
{"id":"p1","name":"Corp","lanAccess":{"splitMode":"include","autoAddLocalSubnet":true,
 "includeRoutes":["github.com","corp.example","10.0.0.0/8","140.82.112.0/24"]}}
""".utf8))
var u = StatusModel.userRoutes(profile: incProfile, inputs: inc)
func row(_ d: String, _ o: String) -> UserRouteRow? { u.first { $0.destination == d && $0.owner == o } }
let sessionStart = Date(timeIntervalSince1970: 1_790_000_000)
eq(row("10.0.0.0/8", "10.0.0.0/8"), UserRouteRow(destination: "10.0.0.0/8", path: .vpn, owner: "10.0.0.0/8", present: true,
                                                addedNote: StatusModel.noViewTimesNote),
   "static on the VPN, present, owned by its entry (no view: Added not recorded, and why)")
eq(row("140.82.112.0/24", "140.82.112.0/24")?.present, false, "static on the wrong path: not present")
eq(u.filter { $0.owner == "Listed domain" }.map { $0.destination }, ["13.35.202.15/32", "140.82.112.4/32"],
   "listed-domain /32s: utun host routes not otherwise known")
eq(row("10.1.0.0/16", "Server")?.path, .vpn, "the server's applied include")
eq(row("10.0.0.53/32", "VPN DNS")?.present, false, "VPN DNS /32 listed in Include mode, missing from the table")
eq(row("13.213.232.254/32", "VPN gateway"), UserRouteRow(destination: "13.213.232.254/32", path: .direct, owner: "VPN gateway",
                                                         present: true, added: sessionStart, addedSource: .sessionStart),
   "the VPN gateway, direct, added at the session start")
eq(row("10.0.1.0/24", "Local network")?.path, .direct, "the LAN row with Always direct")
eq(u.first?.owner, "10.0.0.0/8", "the list's routes come first")
check(!u.contains { $0.owner == "Local proxy (scoped)" }, "no proxy row without proxy_route")
// One kernel route asked for twice is one row with both owners.
var sameAsServer = inc
sameAsServer.serverRoutes = report(.include, [.init(kind: .inc4, range: "10.0.0.0/8", status: .applied)])
u = StatusModel.userRoutes(profile: incProfile, inputs: sameAsServer)
eq(u.filter { $0.destination == "10.0.0.0/8" },
   [UserRouteRow(destination: "10.0.0.0/8", path: .vpn, owner: "10.0.0.0/8, Server", present: true,
                 added: sessionStart, addedSource: .sessionStart)],
   "a list network equal to a server include: one row, both owners, the server's session start")
// Declared before its first use: a top-level global read before its line runs is
// uninitialised memory.
let exProfile = try! JSONDecoder().decode(Profile.self, from: Data("""
{"id":"p1","name":"Office","lanAccess":{"splitMode":"exclude","manualExceptionRoutes":["192.168.50.0/24"]}}
""".utf8))
var sharedHost = ex
sharedHost.record?.hostRoutes = ["a.example": ["93.184.216.34/32"], "b.example": ["93.184.216.34/32"]]
let shared = StatusModel.userRoutes(profile: exProfile, inputs: sharedHost).filter { $0.destination == "93.184.216.34/32" }
eq(shared.map { $0.owner }, ["a.example, b.example"], "two host names on one address: one row, both names")
var incNoLAN = incProfile
incNoLAN.lanAccess.autoAddLocalSubnet = false
u = StatusModel.userRoutes(profile: incNoLAN, inputs: inc)
check(!u.contains { $0.owner == "Local network" }, "no LAN row without Always direct")
var withProxy = inc
withProxy.session = session(.include, proxy: true)
u = StatusModel.userRoutes(profile: incNoLAN, inputs: withProxy)
eq(u.last, UserRouteRow(destination: "0.0.0.0/0", path: .vpn, owner: "Scoped default", present: true,
                        added: sessionStart, addedSource: .sessionStart),
   "Include's scoped default, present (held with or without the proxy), added at the session start")
var exWithProxy = ex
exWithProxy.session = session(.exclude, proxy: true)
eq(StatusModel.userRoutes(profile: exProfile, inputs: exWithProxy).last?.owner, "Local proxy (scoped)",
   "Exclude: the scoped default is the Local proxy's")
u = StatusModel.userRoutes(profile: exProfile, inputs: ex)
eq(u.prefix(3).map { $0.destination }, ["192.168.50.0/24", "203.0.113.7/32", "172.16.0.0/12"],
   "Exclude statics, minus the host-name /32")
eq(u.prefix(3).map { $0.owner }, ["192.168.50.0/24", "Your list", "Your list"],
   "a static is owned by its entry; one the profile no longer lists by \"Your list\"")
eq(u.prefix(3).map { $0.present }, [true, true, false], "their presence")
eq(row("93.184.216.34/32", "example.org")?.path, .direct, "the host name's connect-time /32, owned by its name")
eq(u.filter { $0.owner == "Listed domain" }.map { $0.destination }, ["104.16.1.1/32", "104.16.1.2/32"],
   "Exclude listed-domain /32s: direct host routes not otherwise known (gateway and tun address left out)")
eq(row("10.10.0.0/16", "Server")?.path, .vpn, "Exclude: server include row")
eq(row("198.51.100.0/24", "Server")?.path, .direct, "Exclude: server exclude row")
check(row("192.168.50.128/25", "Server") == nil, "an overridden server route isn't a route in place")
check(row("10.0.0.53/32", "VPN DNS") == nil, "Exclude: the VPN DNS has no route of its own here, so no row")
check(!u.contains { $0.owner == "Local network" }, "Exclude: no LAN row without Always direct")
var exNoKernel = ex
exNoKernel.kernel = nil
u = StatusModel.userRoutes(profile: exProfile, inputs: exNoKernel)
check(u.allSatisfy { $0.present == nil }, "no table: presence unknown")
check(!u.contains { $0.owner == "Listed domain" }, "no table: no listed-domain rows")
eq(StatusModel.userRoutes(profile: exProfile, inputs: nil), [], "no inputs: no rows")
var noSession = ex
noSession.session = nil
eq(StatusModel.userRoutes(profile: exProfile, inputs: noSession), [], "no session: no rows")

// Provenance from routes.view.
let userProfile = try! JSONDecoder().decode(Profile.self, from: Data("""
{"id":"p1","name":"Corp","lanAccess":{"splitMode":"include",
 "includeRoutes":["*.honda-sdv.com","*.sdvdpg.com","GitHub.com","s3.amazonaws.com","amazonaws.com","10.0.0.53"]}}
""".utf8))
var provInputs = withView
provInputs.record?.routes = ["10.0.0.53/32"]
u = StatusModel.userRoutes(profile: userProfile, inputs: provInputs)
eq(u.first { $0.destination == "13.35.202.15/32" },
   UserRouteRow(destination: "13.35.202.15/32", path: .vpn, owner: "*.honda-sdv.com (portal.honda-sdv.com)", present: true,
                ownerDetail: "*.honda-sdv.com, looked up as portal.honda-sdv.com",
                addedNote: StatusModel.olderOwnerTimesNote, isDomain: true),
   "a domain route: the entry as written and the name looked up (a view without times: why Added is empty)")
eq(u.first { $0.destination == "13.35.202.16/32" }?.owner, "*.honda-sdv.com (portal.honda-sdv.com, +1 more)",
   "two names: the first and a count")
eq(u.first { $0.destination == "13.35.202.16/32" }?.ownerDetail,
   "*.honda-sdv.com, looked up as portal.honda-sdv.com, api.honda-sdv.com", "the tooltip lists them all")
eq(u.first { $0.destination == "13.35.238.3/32" }?.owner, "*.sdvdpg.com (artifact.sdvdpg.com)", "the CNAME-flattened name")
eq(u.first { $0.destination == "140.82.112.4/32" }?.owner, "GitHub.com", "a name equal to the entry isn't repeated")
eq(u.first { $0.destination == "140.82.112.4/32" }?.ownerDetail, nil, "and needs no tooltip")
eq(u.first { $0.destination == "52.219.150.206/32" }?.owner,
   "amazonaws.com, s3.amazonaws.com (x.s3.amazonaws.com)", "two listed domains on one address: both, each with its names")
eq(u.first { $0.destination == "52.219.150.206/32" }?.ownerDetail,
   "amazonaws.com\ns3.amazonaws.com, looked up as x.s3.amazonaws.com", "the tooltip has one line per owner")
eq(u.filter { $0.destination == "10.0.0.53/32" }.map { $0.owner }, ["10.0.0.53, VPN DNS"],
   "a static entry shows its text, merged with the VPN DNS row")
check(!u.contains { $0.owner == "Listed domain" }, "with a view no route is a bare 'Listed domain'")
check(!u.contains { $0.destination == "default" }, "the view's scoped default isn't a domain row")
eq(u.first { $0.destination == "13.35.202.15/32" }?.present, true, "presence still from the kernel table")
var staleView = provInputs
staleView.view = stale.view
check(StatusModel.userRoutes(profile: userProfile, inputs: staleView).contains { $0.owner == "Listed domain" },
      "another session's view: the kernel fallback")
eq(StatusModel.provenance(entry: "*.x.com", names: []).text, "*.x.com", "no names: the entry")
check(StatusModel.provenance(entry: "*.x.com", names: []).detail == nil, "no names: no tooltip")
// Sorting by owner.
let unsorted = [UserRouteRow(destination: "1", path: .vpn, owner: "b", present: true),
                UserRouteRow(destination: "2", path: .vpn, owner: "a", present: true),
                UserRouteRow(destination: "3", path: .vpn, owner: "b", present: true),
                UserRouteRow(destination: "4", path: .vpn, owner: "Server", present: true)]
eq(StatusModel.sortedByOwner(unsorted, ascending: true).map { $0.destination }, ["2", "1", "3", "4"],
   "by owner ascending, case-insensitive, stable")
eq(StatusModel.sortedByOwner(unsorted, ascending: false).map { $0.destination }, ["4", "1", "3", "2"],
   "descending, still stable within an owner")

print("== Route times (Added, Last answer) ==")
// routes.view: an older forwarder's has no time lines; a newer one's adds them, and an
// app that predates them reads its route lines unchanged.
let oldTimesView = RouteViewReport.parse("anyway-routes 1\nsession 4242 utun10 include\n"
    + "route 13.35.202.15/32 domain:honda-sdv.com portal.honda-sdv.com\n")
check(oldTimesView?.hasTimes == false && oldTimesView?.routes.count == 1 && oldTimesView?.routes[0].added == nil
      && oldTimesView?.routes[0].lastAnswer == nil && oldTimesView?.badLines == 0, "an older forwarder's view: routes, no times")
let tz = 1_790_000_100
func at(_ s: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(s)) }
let timedText = """
anyway-routes 1
session 4242 utun10 include
route 10.0.0.53/32 static -
time 10.0.0.53/32 \(tz) recorded -
route 13.35.202.15/32 domain:honda-sdv.com portal.honda-sdv.com
time 13.35.202.15/32 \(tz + 60) recorded \(tz + 300)
route 13.35.202.16/32 domain:honda-sdv.com api.honda-sdv.com
time 13.35.202.16/32 \(tz + 90) adopted -
route 140.82.112.9/32 domain:github.com -
route default proxy,egress -
time default \(tz) recorded -
time 9.9.9.9/32 \(tz) recorded -
time 13.35.202.15/32 x recorded -
time 13.35.202.15/32 1 maybe -
time 13.35.202.15/32 - recorded -
time 13.35.202.15/32 1 recorded

"""
let timed = RouteViewReport.parse(timedText)
check(timed?.hasTimes == true && timed?.routes.count == 5, "a newer view: five routes, with times")
eq(timed?.badLines, 4, "bad time lines are counted and skipped; a time for an unlisted route is ignored")
func vr(_ d: String) -> RouteViewReport.Route? { timed?.routes.first { $0.destination == d } }
check(vr("10.0.0.53/32")?.added == at(tz) && vr("10.0.0.53/32")?.addedAdopted == false
      && vr("10.0.0.53/32")?.lastAnswer == nil, "a static route: its install time, no answer")
check(vr("13.35.202.15/32")?.added == at(tz + 60) && vr("13.35.202.15/32")?.lastAnswer == at(tz + 300),
      "a domain route: added and last answer (a bad line doesn't overwrite them)")
check(vr("13.35.202.16/32")?.addedAdopted == true && vr("13.35.202.16/32")?.lastAnswer == nil, "an adopted route")
check(vr("140.82.112.9/32")?.added == nil, "a route without a time line")
let routeLines = timedText.split(separator: "\n").filter { $0.hasPrefix("route ") }
check(routeLines.allSatisfy { $0.split(separator: " ").count == 4 }, "the route lines keep their four fields for an older app")
let withoutTimes = timedText.split(separator: "\n").filter { !$0.hasPrefix("time ") }.joined(separator: "\n")
eq(RouteViewReport.parse(withoutTimes)?.routes.map(\.destination), timed?.routes.map(\.destination),
   "the same routes with the time lines gone (what an older app reads)")
// The time source per row kind.
var timedInputs = withView
timedInputs.record?.routes = ["10.0.0.53/32"]
timedInputs.view = timed
timedInputs.session = session(.include, proxy: true)
u = StatusModel.userRoutes(profile: userProfile, inputs: timedInputs)
func urow(_ d: String) -> UserRouteRow? { u.first { $0.destination == d } }
check(urow("10.0.0.53/32")?.added == at(tz) && urow("10.0.0.53/32")?.addedSource == .installed
      && urow("10.0.0.53/32")?.isDomain == false && urow("10.0.0.53/32")?.lastAnswer == nil,
      "a static entry: installed, its time kept when merged with the VPN DNS row; no Last answer")
check(urow("13.35.202.15/32")?.added == at(tz + 60) && urow("13.35.202.15/32")?.addedSource == .firstAnswer
      && urow("13.35.202.15/32")?.isDomain == true && urow("13.35.202.15/32")?.lastAnswer == at(tz + 300),
      "a domain route: the first routed answer, and the last answer")
check(urow("13.35.202.16/32")?.addedSource == .adopted && urow("13.35.202.16/32")?.added == at(tz + 90),
      "a route adopted after an owner restart without a recorded time: the adopt time")
check(urow("140.82.112.9/32")?.added == nil && urow("140.82.112.9/32")?.addedNote == StatusModel.noTimeNote,
      "a domain route the owner has no time for: — and why")
check(u.filter { $0.owner == "Server" }.allSatisfy { $0.added == sessionStart && $0.addedSource == .sessionStart
                                                      && !$0.isDomain && $0.lastAnswer == nil }
      && u.contains { $0.owner == "Server" }, "server routes: the session start, no Last answer")
check(urow("0.0.0.0/0")?.added == sessionStart && urow("0.0.0.0/0")?.addedSource == .sessionStart,
      "the scoped default: the session start, not the owner's time")
u = StatusModel.userRoutes(profile: incProfile, inputs: inc)
check(u.first { $0.owner == "Local network" }.map { $0.added == nil && $0.addedNote == StatusModel.unrecordedRouteNote } == true,
      "the local network, the system's own route: —")
check(u.filter { $0.owner == "Listed domain" }.allSatisfy { $0.added == nil && $0.isDomain
                                                             && $0.addedNote == StatusModel.noViewTimesNote },
      "without a view, the unrecorded kernel routes: —, and Update is named")
var noServerFile = inc
noServerFile.serverRoutes = nil
u = StatusModel.userRoutes(profile: incProfile, inputs: noServerFile)
check(u.first { $0.owner == "VPN DNS" }.map { $0.added == nil && $0.addedNote == StatusModel.noSessionStartNote } == true,
      "no server-routes file: the session start is unknown")
// Display: today's as HH:mm:ss, older with the date, the tooltip in full.
var utc = Calendar(identifier: .gregorian)
utc.timeZone = TimeZone(identifier: "UTC")!
eq(StatusModel.timeText(at(tz), now: at(tz + 1000), calendar: utc), "14:15:00", "today: HH:mm:ss")
eq(StatusModel.timeText(at(tz - 3 * 86400), now: at(tz), calendar: utc), "Sep 18 14:15:00", "an older day: with the date")
eq(StatusModel.timeText(at(tz - 3600 * 15), now: at(tz), calendar: utc), "Sep 20 23:15:00", "yesterday evening: with the date")
eq(StatusModel.timeText(nil), "—", "none: —")
eq(StatusModel.timeText(at(tz - 400 * 86400), now: at(tz), calendar: utc), "Aug 17 2025 14:15:00",
   "another year: with the year")
eq(StatusModel.timeText(at(tz), now: at(tz + 120 * 86400), calendar: utc), "Sep 21 2026 14:15:00",
   "last year, a few months ago: with the year")
var newYear = DateComponents(); newYear.year = 2027; newYear.month = 1; newYear.day = 1; newYear.hour = 0; newYear.minute = 5
let nyNow = utc.date(from: newYear)!
eq(StatusModel.timeText(nyNow.addingTimeInterval(-600), now: nyNow, calendar: utc), "Dec 31 2026 23:55:00",
   "across New Year: the year shows")
eq(StatusModel.timeText(nyNow.addingTimeInterval(-360), now: nyNow, calendar: utc), "Dec 31 2026 23:59:00",
   "a minute before New Year: the year shows")
// The formatter cache: one formatter per format, not one per call.
_ = StatusModel.timeText(at(tz), now: at(tz + 1), calendar: utc)
_ = StatusModel.timeText(at(tz - 3 * 86400), now: at(tz), calendar: utc)
_ = StatusModel.timeText(at(tz - 400 * 86400), now: at(tz), calendar: utc)
_ = StatusModel.fullTime(at(tz), locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)
let cached = DateFormatterCache.shared.count
for i in 0..<200 {
    _ = StatusModel.timeText(at(tz - i * 3600), now: at(tz), calendar: utc)
    _ = StatusModel.fullTime(at(tz + i), locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)
}
eq(DateFormatterCache.shared.count, cached, "200 more cells reuse the cached formatters (\(cached))")
let f1 = DateFormatterCache.shared.formatter("test|k") { DateFormatter() }
let f2 = DateFormatterCache.shared.formatter("test|k") { DateFormatter() }
check(f1 === f2, "the same key returns the same formatter")
var tokyo = Calendar(identifier: .gregorian); tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
eq(StatusModel.timeText(at(tz - 3 * 86400), now: at(tz), calendar: tokyo), "Sep 18 23:15:00",
   "another time zone gets its own formatter, not the UTC one")
let en = Locale(identifier: "en_US"), gmt = TimeZone(identifier: "UTC")!
let full = StatusModel.fullTime(at(tz), locale: en, timeZone: gmt)
check(full.contains("September 21, 2026") && full.contains("2:15:00") && full.contains("Monday"), "the tooltip's full date and time (\(full))")
let rowFor = { (src: UserRouteRow.TimeSource) in
    UserRouteRow(destination: "1.2.3.4/32", path: .vpn, owner: "x", present: true, added: at(tz), addedSource: src,
                 isDomain: src == .firstAnswer, lastAnswer: src == .firstAnswer ? at(tz + 5) : nil)
}
check(StatusModel.addedTooltip(rowFor(.firstAnswer), locale: en, timeZone: gmt) == full
      + "\nWhen the first DNS answer for this address was routed.", "Added tooltip: a domain route")
check(StatusModel.addedTooltip(rowFor(.installed), locale: en, timeZone: gmt).hasSuffix("installed this route."),
      "Added tooltip: a static entry")
check(StatusModel.addedTooltip(rowFor(.adopted), locale: en, timeZone: gmt).hasSuffix("When it was first added wasn't recorded."),
      "Added tooltip: adopted, and that the original time wasn't recorded")
check(StatusModel.addedTooltip(rowFor(.sessionStart), locale: en, timeZone: gmt).contains("The session start"),
      "Added tooltip: the session start")
eq(StatusModel.addedTooltip(UserRouteRow(destination: "x", path: .vpn, owner: "x", present: nil, addedNote: "why")), "why",
   "Added tooltip: unrecorded gives the reason")
check(StatusModel.lastAnswerTooltip(rowFor(.firstAnswer), locale: en, timeZone: gmt).hasPrefix(
      StatusModel.fullTime(at(tz + 5), locale: en, timeZone: gmt)), "Last answer tooltip: the full time")
eq(StatusModel.lastAnswerTooltip(rowFor(.installed)), "Only a listed domain's routes are confirmed by DNS answers.",
   "Last answer tooltip: not a domain route")
var unanswered = rowFor(.adopted)
unanswered.isDomain = true
check(StatusModel.lastAnswerTooltip(unanswered).contains("since the route owner started"), "Last answer tooltip: none yet")
// Sorting by Added and Last answer: by time, stable, rows without one last.
func trow(_ d: String, _ a: Int?, _ l: Int?) -> UserRouteRow {
    UserRouteRow(destination: d, path: .vpn, owner: "o", present: true, added: a.map(at), isDomain: true, lastAnswer: l.map(at))
}
let byTime = [trow("1", 20, nil), trow("2", nil, 5), trow("3", 10, 30), trow("4", 10, 30)]
eq(StatusModel.sorted(byTime, by: .added, ascending: true).map(\.destination), ["3", "4", "1", "2"], "Added ascending, stable, none last")
eq(StatusModel.sorted(byTime, by: .added, ascending: false).map(\.destination), ["1", "3", "4", "2"], "Added descending, none still last")
eq(StatusModel.sorted(byTime, by: .lastAnswer, ascending: true).map(\.destination), ["2", "3", "4", "1"], "Last answer ascending")
eq(StatusModel.sorted(byTime, by: .lastAnswer, ascending: false).map(\.destination), ["3", "4", "2", "1"], "Last answer descending")
eq(StatusModel.sorted(unsorted, by: .owner, ascending: true), StatusModel.sortedByOwner(unsorted, ascending: true), "Owner unchanged")
// get_routing's rows.
let mr = MCPSessionRoute(trow("5.6.7.8/32", 10, 30))
eq(mr, MCPSessionRoute(destination: "5.6.7.8/32", path: "vpn", owner: "o", state: "in_place", added: at(10),
                       addedSource: "unrecorded", lastAnswer: at(30)), "a row for get_routing")
eq(MCPSessionRoute(UserRouteRow(destination: "x", path: .direct, owner: "o", present: nil)).state, "unknown",
   "no routing table: state unknown")
eq(MCPSessionRoute(rowFor(.sessionStart)).addedSource, "session_start", "the source as its wire name")
print("== Server routes ==")
let sr = report(.include, [.init(kind: .inc4, range: "10.0.0.0/8", status: .applied),
                           .init(kind: .exc4, range: "203.0.113.0/24", status: .droppedIncludeMode),
                           .init(kind: .inc4, range: "invalid", status: .overriddenByList),
                           .init(kind: .inc6, range: "fd00::/64", status: .applied)])
eq(StatusModel.direction(.inc4), "VPN", "include direction: VPN")
eq(StatusModel.direction(.exc6), "Direct", "exclude direction: Direct")
eq(StatusModel.applied(.overriddenByList), "No — overridden by your list", "applied text")
eq(StatusModel.copyText(sr), "Direction\tRange\tApplied\nVPN\t10.0.0.0/8\tYes\nDirect\t203.0.113.0/24\tNo — Include mode\n"
   + "VPN\t(invalid)\tNo — overridden by your list\nVPN\tfd00::/64\tYes\n", "copy text")
let (l1, l2) = StatusModel.summary(sr, host: nil)
check(l1.hasPrefix("Pushed by 13.213.232.254 at ") && l1.hasSuffix(" · split include · 1 IPv4 exclude, 2 includes, 1 IPv6"), "summary line 1 (\(l1))")
eq(l2, "DNS 10.0.0.53 · domain corp.example · this session: Include mode", "summary line 2")
check(StatusModel.summary(sr, host: "gw.corp.example").0.hasPrefix("Pushed by gw.corp.example at "), "the host name wins over the gateway")
var empty = report(.exclude, [])
empty.gateway = "invalid"
empty.dns = []
empty.domains = []
let (e1, e2) = StatusModel.summary(empty, host: nil)
check(e1.hasPrefix("Pushed by the server at ") && e1.hasSuffix(" · full tunnel · 0 IPv4 excludes, 0 includes"), "empty summary line 1 (\(e1))")
eq(e2, "DNS none · domain none · this session: Exclude mode", "empty summary line 2")
eq(StatusModel.copyText(empty), "Direction\tRange\tApplied\n", "empty copy text: the header only")

// ── Settings UI round 2 ──
print("== splitLineBadge ==")
let badge = { (m: SplitMode, l: [String], sc: Bool, o: MCPLiveStatus.Outcome, lan: String?) in
    RoutingStatus.splitLineBadge(mode: m, list: l, supportCurrent: sc, live: o, localNetwork: lan)
}
eq(badge(.include, [], false, outcome(.notConnected), nil)?.title, "Update required", "outdated files: Update required")
eq(badge(.include, [], false, outcome(.notConnected), nil)?.kind, .update, "outdated files: the update kind")
eq(badge(.include, ["github.com"], true, outcome(.needsReconnect, ms), nil)?.title, "Reconnect required",
   "mode switch: Reconnect required")
eq(badge(.include, ["github.com"], true, outcome(.refused, refusedText), nil)?.title, "Not applied", "refused: Not applied")
eq(badge(.include, ["github.com"], true, outcome(.refused, refusedText, retry: true), nil)?.detail,
   refusedText + " Retrying in 5 s.", "refused and retried: the reason in the tooltip")
eq(badge(.include, ["github.com"], true, outcome(.upToDate), nil), nil, "up to date: no badge")
let lanOn = LiveSplit.localNetworkText(on: true)
eq(lanOn, "Local network: Always direct was turned on after connecting; it takes effect when you reconnect.",
   "the Local network text")
eq(badge(.include, ["github.com"], true, outcome(.upToDate), lanOn), SplitLineNotice(kind: .reconnect, detail: lanOn),
   "Local network changed, lists up to date: Reconnect required with its reason")
eq(badge(.exclude, [], true, outcome(.applied), lanOn)?.title, "Reconnect required",
   "Local network changed and another change applied: still Reconnect required")
eq(badge(.include, ["github.com"], true, outcome(.needsReconnect, lanOn), lanOn)?.detail, lanOn,
   "the live notice and the Local network one are the same text: said once")
eq(badge(.include, ["github.com"], true, outcome(.refused, refusedText), lanOn),
   SplitLineNotice(kind: .notApplied, detail: refusedText + "\n\n" + lanOn), "refused and Local network: both, refused first")
eq(badge(.include, ["github.com"], true, outcome(.needsReconnect, ms), lanOn)?.detail, ms + "\n\n" + lanOn,
   "mode switch and Local network: both")
eq(badge(.include, [], false, outcome(.upToDate), lanOn)?.detail, RoutingStatus.includeNeedsUpdateText,
   "outdated files are said alone")
eq(RoutingStatus.splitLineNotice(mode: .include, list: [], supportCurrent: true, live: outcome(.upToDate),
                                 localNetwork: lanOn), lanOn, "splitLineNotice carries the Local network text")
for k in [SplitLineNotice.Kind.update, .notApplied, .reconnect] {
    check(!SplitLineNotice(kind: k, detail: "x").title.isEmpty && SplitLineNotice(kind: k, detail: "x").title.count <= 18,
          "\(k.rawValue): a short title")
}
print("== Local network: Always direct needs a reconnect ==")
let lanProfile = try! JSONDecoder().decode(Profile.self, from: Data("""
{"id":"p1","name":"Corp","lanAccess":{"splitMode":"include","autoAddLocalSubnet":true,
 "includeRoutes":["github.com","corp.example","10.0.0.0/8","140.82.112.0/24"]}}
""".utf8))
var lanRecord = incRecord
eq(LiveSplit.localNetworkNotice(record: lanRecord, profile: lanProfile), nil, "a record without the value: nothing said")
lanRecord.localNetwork = false
eq(LiveSplit.localNetworkNotice(record: lanRecord, profile: lanProfile), lanOn, "turned on since connecting: the notice")
lanRecord.localNetwork = true
eq(LiveSplit.localNetworkNotice(record: lanRecord, profile: lanProfile), nil, "unchanged: nothing")
var lanOff = lanProfile
lanOff.lanAccess.autoAddLocalSubnet = false
eq(LiveSplit.localNetworkNotice(record: lanRecord, profile: lanOff), LiveSplit.localNetworkText(on: false),
   "turned off since connecting: the off text")
var otherLan = lanOff
otherLan.id = "p2"
eq(LiveSplit.localNetworkNotice(record: lanRecord, profile: otherLan), nil, "another profile's record: nothing")
// decide: the lists are what was applied, so nothing would be sent; Always direct
// can't be, so the evaluation says reconnect rather than up to date.
let lanRec2 = LiveSplit.Record(profileID: "p1", mode: .include, hostRoutes: [:],
                               routes: ["10.0.0.0/8", "140.82.112.0/24"], domains: ["github.com", "corp.example"],
                               localProxy: false, routeOwner: true, localNetwork: false)
eq(LiveSplit.decide(record: lanRec2, sessionMode: .include, profile: lanProfile, supportCurrent: true, transportLive: true),
   .notice(lanOn), "decide: only Always direct changed -> the reconnect notice")
var lanRec3 = lanRec2
lanRec3.localNetwork = true
eq(LiveSplit.decide(record: lanRec3, sessionMode: .include, profile: lanProfile, supportCurrent: true, transportLive: true),
   .none, "decide: nothing changed -> nothing")
var lanRec4 = lanRec2
lanRec4.routes = ["10.0.0.0/8"]
if case .apply = LiveSplit.decide(record: lanRec4, sessionMode: .include, profile: lanProfile, supportCurrent: true,
                                  transportLive: true) {
    check(true, "decide: a list change with Always direct changed is still sent")
} else { check(false, "decide: a list change with Always direct changed is still sent") }
// Sent together: applied, and the message still says Local network waits for a
// reconnect, so MCP's live_update carries it as the Settings badge does.
let combined = LiveSplit.decide(record: lanRec4, sessionMode: .include, profile: lanProfile, supportCurrent: true,
                                transportLive: true)
let combinedOutcome = LiveSplit.outcome(combined, result: (true, ""), addedDomain: false, retry: false, profileID: "p1",
                                        hasSession: true, hasProfile: true,
                                        localNetwork: LiveSplit.localNetworkNotice(record: lanRec4, profile: lanProfile))
eq(combinedOutcome.state, .applied, "list + Always direct saved together: applied")
eq(combinedOutcome.message, "Applied to the connected VPN. " + lanOn, "and the message adds the Local network notice")
let combinedLive = MCPRoutingTools.liveObject(MCPLiveStatus.Outcome(seq: 1, state: .applied, message: combinedOutcome.message,
                                                                    willRetry: false, profileID: "p1"))
check((combinedLive["message"] as? String)?.hasSuffix(lanOn) == true, "MCP live_update's message carries it")
eq(LiveSplit.outcome(combined, result: (true, ""), addedDomain: false, retry: false, profileID: "p1",
                     hasSession: true, hasProfile: true).message, "Applied to the connected VPN.",
   "without a Local network change: the applied message as before")
eq(LiveSplit.outcome(.notice(lanOn), result: nil, addedDomain: false, retry: false, profileID: "p1",
                     hasSession: true, hasProfile: true).state, .needsReconnect, "the outcome: needs_reconnect")
var recNil = lanRec2
recNil.localNetwork = nil
eq(LiveSplit.decide(record: recNil, sessionMode: .include, profile: lanProfile, supportCurrent: true, transportLive: true),
   .none, "decide: an older record without the value -> nothing")
// The record round-trips the new key, and an old record without it still decodes.
let encoded = try! JSONEncoder().encode(lanRec2)
eq(try? JSONDecoder().decode(LiveSplit.Record.self, from: encoded), lanRec2, "the record round-trips localNetwork")
let oldJSON = #"{"profileID":"p1","mode":"include","hostRoutes":{},"routes":[],"domains":[],"localProxy":false}"#
eq((try? JSONDecoder().decode(LiveSplit.Record.self, from: Data(oldJSON.utf8)))?.localNetwork, .some(nil),
   "an older record decodes with localNetwork nil")
print("== disconnectingView ==")
eq(RoutingStatus.disconnectingView(outcome(.pending, "busy")).state, .notConnected, "disconnecting: pending reads as not connected")
eq(RoutingStatus.disconnectingView(outcome(.pending, "busy")).message, "", "and says nothing")
eq(RoutingStatus.disconnectingView(outcome(.refused, "x")), outcome(.refused, "x"), "other states pass through")
let discStatuses = statuses(["github.com", "10.0.0.0/8"], .include, RoutingStatus.disconnectingView(outcome(.pending, "busy")), inc)
eq(discStatuses.map { $0.kind }, [.none, .none], "disconnecting: no clock on the rows")
print("== Removing while connected ==")
func live(_ s: MCPLiveStatus.State, seq: Int, _ m: String = "msg", retry: Bool = false, pid: String? = "p1") -> MCPLiveStatus.Outcome {
    MCPLiveStatus.Outcome(seq: seq, state: s, message: m, willRetry: retry, profileID: pid)
}
let waits = { (e: String, m: SplitMode, o: MCPLiveStatus.Outcome, r: LiveSplit.Record?) in
    RoutingStatus.removalWaitsForUpdate(entry: e, mode: m, profileID: "p1", live: o, record: r)
}
check(waits("github.com", .include, live(.upToDate, seq: 3), incRecord), "an applied domain waits for the update")
check(waits("10.0.0.0/8", .include, live(.applied, seq: 3), incRecord), "an applied network waits")
check(waits("10.0.0.0/8", .include, live(.refused, seq: 3), incRecord), "after a refusal too")
check(waits("10.0.0.0/8", .include, live(.needsReconnect, seq: 3), incRecord),
      "with needs_reconnect too: the outcome says whether it went live")
check(!waits("new.example", .include, live(.upToDate, seq: 3), incRecord), "not applied: goes at once")
check(!waits("bad*name", .include, live(.upToDate, seq: 3), incRecord), "invalid: goes at once")
check(!waits("github.com", .include, live(.notConnected, seq: 3), incRecord), "not connected: goes at once")
check(!waits("github.com", .include, live(.otherProfile, seq: 3), incRecord), "another profile connected: goes at once")
check(!waits("github.com", .exclude, live(.upToDate, seq: 3), incRecord), "the other mode's list: goes at once")
check(!waits("github.com", .include, live(.upToDate, seq: 3), nil), "no record: goes at once")
var p2Record = incRecord
p2Record.profileID = "p2"
check(!waits("github.com", .include, live(.upToDate, seq: 3), p2Record), "another profile's record: goes at once")
check(waits("example.org", .exclude, live(.upToDate, seq: 3), exRecord), "an Exclude host name with connect-time routes waits")
let rem = PendingRemoval(entry: "github.com", index: 0, profileID: "p1", mode: .include, seq: 4)
let after = ["corp.example", "10.0.0.0/8", "140.82.112.0/24"]
let phase = { (o: MCPLiveStatus.Outcome, l: [String], r: LiveSplit.Record?) in
    RoutingStatus.removalPhase(rem, live: o, list: l, record: r)
}
eq(phase(live(.applied, seq: 3), after, incRecord), .removing, "an outcome older than the removal: still removing")
eq(phase(live(.pending, seq: 4), after, incRecord), .removing, "pending: removing")
eq(phase(live(.refused, seq: 4, refusedText, retry: true), after, incRecord), .removing, "refused and retried: still removing")
eq(phase(live(.applied, seq: 4), after, incRecord), .done, "applied: done")
eq(phase(live(.upToDate, seq: 5), after, incRecord), .done, "up to date: done")
var removedRecord = incRecord
removedRecord.domains = ["corp.example"]
eq(phase(live(.pending, seq: 6), after, removedRecord), .done, "the record no longer holds it: done, whatever is pending")
eq(phase(live(.refused, seq: 4, refusedText), after, incRecord),
   .failed(EntryStatus(kind: .failed, detail: "Still routed by the connected VPN. " + refusedText, routes: nil)),
   "refused: back with the failure")
if case .failed(let st) = phase(live(.needsReconnect, seq: 4, LiveSplit.noTransportText), after, incRecord) {
    eq(st.kind, .needsReconnect, "needs_reconnect: back as needing a reconnect")
    check(st.detail.hasPrefix("Still routed by the connected VPN until you reconnect.") && st.detail.hasSuffix(LiveSplit.noTransportText),
          "needs_reconnect: says it is still routed, and why (\(st.detail))")
} else { check(false, "needs_reconnect: back as needing a reconnect") }
eq(phase(live(.notConnected, seq: 4), after, incRecord), .done, "disconnected: done")
eq(phase(live(.otherProfile, seq: 4), after, incRecord), .done, "another profile connected: done")
eq(phase(live(.refused, seq: 4, refusedText), after + [" github.com"], incRecord), .done, "listed again: done")
var newSession = incRecord
newSession.mode = .exclude
eq(phase(live(.refused, seq: 4, refusedText), after, newSession), .done, "a session in the other mode: done")
eq(phase(live(.refused, seq: 4, refusedText), after, nil), .failed(EntryStatus(kind: .failed,
   detail: "Still routed by the connected VPN. " + refusedText, routes: nil)), "no record read yet: judged by the outcome")
eq(RoutingStatus.removingText, "Removing from the connected VPN…", "the Removing… tooltip")
print("== Public IP plan ==")
let exSplitRecord = exRecord
var exEmpty = exRecord
exEmpty.routes = []
exEmpty.domains = []
exEmpty.hostRoutes = [:]
let fullTunnelKernel = KernelRoutes.parse("""
Internet:
default            link#30            UCSg               utun10
default            10.0.1.1           UGScIg                en0
10.0.1/24          link#15            UCS                   en0      !
""")
eq(PublicIPPlan.make(session: nil, record: nil, kernel: incKernel), .single, "not connected: one address")
eq(PublicIPPlan.make(session: session(.exclude), record: exEmpty, kernel: fullTunnelKernel), .single,
   "full tunnel with no list: one address")
eq(PublicIPPlan.make(session: session(.exclude), record: nil, kernel: fullTunnelKernel), .single,
   "Exclude without a record: one address, as before")
eq(PublicIPPlan.make(session: session(.include), record: incRecord, kernel: nil), .single, "no routing table: one address")
eq(PublicIPPlan.make(session: session(.exclude), record: exSplitRecord, kernel: fullTunnelKernel),
   .split(direct: "en0", vpn: "utun10", system: .vpn), "Exclude with a list: en0's scoped default and the utun, 1.1.1.1 via the VPN")
let incNoProxy = KernelRoutes.parse("""
Internet:
default            10.0.1.1           UGScg                 en0
10.0.0/8           link#30            UCS                utun10
140.82.112.4       link#30            UHS                utun10
""")
eq(PublicIPPlan.make(session: session(.include), record: incRecord, kernel: incNoProxy),
   .split(direct: "en0", vpn: nil, system: .direct), "Include without the proxy: no VPN route for 1.1.1.1")
eq(PublicIPPlan.make(session: session(.include), record: incRecord, kernel: incKernel),
   .split(direct: "en0", vpn: "utun10", system: .direct), "Include with the utun's scoped default: both")
// What the route owner now holds in Include mode with the proxy off: the scoped default
// on the utun next to en0's default. Both sides asked for, 1.1.1.1 still direct.
let incEgress = KernelRoutes.parse("""
Internet:
default            10.0.1.1           UGScg                 en0
default            link#30            UCSIg              utun10
10.0.0/8           link#30            UCS                utun10
""")
eq(PublicIPPlan.make(session: session(.include, proxy: false), record: incRecord, kernel: incEgress),
   .split(direct: "en0", vpn: "utun10", system: .direct), "Include, proxy off, scoped default held: both sides asked for")
eq(PublicIPPlan.make(session: session(.include, proxy: false), record: incRecord, kernel: incEgress).route(.vpn),
   .bound("utun10"), "Include, proxy off: the VPN side bound to the utun")
// Exclude with a list under a full tunnel: the direct side rides en0's scoped default
// (flag I), which macOS keeps once the utun service is primary; seen live as
// `default 10.0.1.1 UGScIg en0` beside `default … UGScg utunN`.
eq(PublicIPPlan.make(session: session(.exclude), record: exSplitRecord, kernel: fullTunnelKernel).route(.direct),
   .bound("en0"), "Exclude with a list: the direct side bound to en0 over its scoped default")
eq(PublicIPPlan.make(session: session(.exclude), record: exSplitRecord, kernel: fullTunnelKernel).route(.vpn),
   .bound("utun10"), "Exclude with a list: the VPN side bound to the utun")
let incCovering = incNoProxy + KernelRoutes.parse("Internet:\n1/8 link#30 UCS utun10\n")
eq(PublicIPPlan.make(session: session(.include), record: incRecord, kernel: incCovering),
   .split(direct: "en0", vpn: "utun10", system: .vpn), "Include with a listed network covering 1.1.1.1: both, via the VPN")
eq(PublicIPPlan.make(session: session(.include), record: nil, kernel: incNoProxy),
   .split(direct: "en0", vpn: nil, system: .direct), "Include needs no record: the mode is the split")
let noPhys = KernelRoutes.parse("Internet:\ndefault link#30 UCSg utun10\ndefault link#9 UCSIg utun3\n")
eq(PublicIPPlan.make(session: session(.exclude), record: exSplitRecord, kernel: noPhys),
   .split(direct: nil, vpn: "utun10", system: .vpn), "no physical default: the direct side has nothing to ask over")
let splitPlan = PublicIPPlan.split(direct: "en0", vpn: nil, system: .direct)
eq(splitPlan.route(.direct), .bound("en0"), "route: direct bound to en0")
eq(splitPlan.route(.vpn), nil, "route: the VPN side can't be asked")
eq(PublicIPPlan.split(direct: nil, vpn: "utun10", system: .direct).route(.direct), .system,
   "route: no physical interface, but 1.1.1.1 goes direct: the unbound request")
eq(PublicIPPlan.split(direct: nil, vpn: "utun10", system: .vpn).route(.direct), nil,
   "route: no physical interface and 1.1.1.1 via the VPN: nothing")
eq(PublicIPPlan.single.route(.direct), .system, "single: the unbound request")
print("== Public IP reading ==")
let jp = PublicIPInfo(ip: "219.104.140.147", country: "JP")
let us = PublicIPInfo(ip: "54.239.1.2", country: "US")
func runLookup(_ plan: PublicIPPlan, _ answers: [PublicIPRoute: PublicIPInfo?]) -> (PublicIPReading, [PublicIPRoute]) {
    let sem = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var asked: [PublicIPRoute] = []
    var out: PublicIPReading?
    PublicIPReading.lookup(plan: plan, fetch: { route, done in
        lock.lock(); asked.append(route); lock.unlock()
        DispatchQueue.global().async { done(answers[route] ?? nil) }
    }, completion: { out = $0; sem.signal() })
    sem.wait()
    return (out!, asked.sorted { "\($0)" < "\($1)" })
}
var (rd, asked) = runLookup(.single, [.system: jp])
eq(rd, PublicIPReading(system: jp), "single: one unbound request")
eq(asked, [.system], "single: asked once, unbound")
(rd, asked) = runLookup(.split(direct: "en0", vpn: "utun10", system: .vpn), [.bound("en0"): jp, .bound("utun10"): us])
eq(rd, PublicIPReading(system: us, direct: .known(jp), vpn: .known(us)), "split: both, system is the VPN side")
eq(asked, [.bound("en0"), .bound("utun10")], "split: one request per interface")
(rd, asked) = runLookup(.split(direct: "en0", vpn: nil, system: .direct), [.bound("en0"): jp])
eq(rd, PublicIPReading(system: jp, direct: .known(jp), vpn: .notMeasured), "Include without the proxy: VPN not checked")
eq(asked, [.bound("en0")], "and only the direct side is asked")
(rd, _) = runLookup(.split(direct: "en0", vpn: "utun10", system: .direct), [.bound("en0"): jp])
eq(rd, PublicIPReading(system: jp, direct: .known(jp), vpn: .unavailable), "a failed side: unavailable")
(rd, _) = runLookup(.split(direct: "en0", vpn: "utun10", system: .direct), [.bound("utun10"): us])
eq(rd.system, nil, "the system side failed: no single address")
eq(PublicIPReading.menuLine(.known(jp), .direct), "Direct IP: 219.104.140.147 (JP)", "menu line: direct")
eq(PublicIPReading.menuLine(.known(us), .vpn), "VPN IP: 54.239.1.2 (US)", "menu line: VPN")
eq(PublicIPReading.menuLine(.known(PublicIPInfo(ip: "54.239.1.2", country: nil)), .vpn), "VPN IP: 54.239.1.2", "menu line: no country")
eq(PublicIPReading.menuLine(.notMeasured, .vpn), "VPN IP: not checked", "menu line: not checked")
eq(PublicIPReading.menuLine(.unavailable, .direct), "Direct IP: unavailable", "menu line: unavailable")
print("== PublicIPMonitor ==")
var monEnabled = true
var nextReading = PublicIPReading(system: jp)
var fetches = 0
let mon = PublicIPMonitor(isEnabled: { monEnabled }, fetcher: { done in fetches += 1; done(nextReading) })
func settleMain() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
func titles() -> [String] { mon.menuRows.map { $0.title } }
func tips() -> [String?] { mon.menuRows.map { $0.toolTip } }
eq(titles(), ["Public IP: checking…"], "before a lookup: one row, checking")
mon.menuWillOpen(); settleMain()
eq(titles(), ["Public IP: 219.104.140.147 (JP)"], "one address: one row, as before")
eq(tips(), [nil], "one address: no tooltip")
eq(mon.statusRows, [StatusRow(label: "Public IP", value: "219.104.140.147 (JP)")], "Status window: one row")
nextReading = PublicIPReading(system: jp, direct: .known(jp), vpn: .known(us))
mon.networkChanged(); settleMain()
eq(titles(), ["Direct IP: 219.104.140.147 (JP)", "VPN IP: 54.239.1.2 (US)"], "split: two rows, direct then VPN")
check(titles().allSatisfy { $0.count <= "Public IP: 219.104.140.147 (JP)".count },
      "split: neither row is wider than the one-address row")
eq(mon.info, jp, "split: info is the system side, for the single readers")
check(!mon.failed, "split: not failed")
eq(mon.statusRows, [StatusRow(label: "Public IP (direct)", value: "219.104.140.147 (JP)"),
                    StatusRow(label: "Public IP (VPN)", value: "54.239.1.2 (US)")], "Status window: two rows")
eq(tips(), ["What destinations that bypass the VPN see.", "What destinations through the VPN see."],
   "split: each row's tooltip says what it is")
nextReading = PublicIPReading(system: jp, direct: .known(jp), vpn: .notMeasured)
mon.refreshRequested(); settleMain()
eq(titles(), ["Direct IP: 219.104.140.147 (JP)", "VPN IP: not checked"], "VPN not checked: said on its row")
eq(tips().last ?? nil, PublicIPReading.vpnNotMeasuredText, "and why, in that row's tooltip")
eq(mon.statusRows.last, StatusRow(label: "Public IP (VPN)",
                                  value: "Not checked: no route through the VPN to 1.1.1.1"),
   "and in the Status window, on one line")
eq(PublicIPReading.notMeasuredReason(.vpn), PublicIPReading.vpnNotMeasuredText, "the full reason, for MCP")
check(!PublicIPReading.vpnNotMeasuredText.contains("Local proxy"),
      "the reason no longer sends the user to Local proxy: Include mode holds the route itself")
nextReading = PublicIPReading(system: nil, direct: .unavailable, vpn: .known(us))
mon.refreshRequested(); settleMain()
check(mon.failed && mon.info == nil, "system side failed: failed, for MCP's public_ip")
eq(titles(), ["Direct IP: unavailable", "VPN IP: 54.239.1.2 (US)"], "a failed side: unavailable on its row")
nextReading = PublicIPReading(system: jp, direct: .notMeasured, vpn: .known(us))
mon.refreshRequested(); settleMain()
eq(titles(), ["Direct IP: not checked", "VPN IP: 54.239.1.2 (US)"], "direct not checked: said on its row")
eq(tips().first ?? nil, PublicIPReading.directNotMeasuredText, "and why, in that row's tooltip")
nextReading = PublicIPReading(system: nil)
mon.networkChanged(); settleMain()
eq(titles(), ["Public IP: unavailable"], "back to one address (disconnected), failed: one row")
let before = fetches
monEnabled = false
mon.syncSetting(); mon.refreshRequested(); mon.menuWillOpen(); settleMain()
eq(fetches, before, "setting off: no request, for either side")
eq(mon.statusRows, [], "setting off: no Status rows")
print("== HTTP body ==")
let traceBody = "fl=1\nh=1.1.1.1\nip=219.104.140.147\nts=1\nloc=JP\n"
let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(traceBody.utf8.count)\r\nConnection: close\r\n\r\n" + traceBody
eq(PublicIPLookup.httpBody(Data(resp.utf8)).flatMap(PublicIPLookup.parse), jp, "a 200 with Content-Length parses")
eq(PublicIPLookup.httpBody(Data((resp + "junk").utf8)).flatMap(PublicIPLookup.parse), jp, "bytes past Content-Length are cut")
eq(PublicIPLookup.httpBody(Data("HTTP/1.1 403 Forbidden\r\n\r\nip=1.2.3.4\n".utf8)), nil, "not 200: refused")
eq(PublicIPLookup.httpBody(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2b\r\n".utf8)), nil, "chunked: refused")
eq(PublicIPLookup.httpBody(Data("HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\nip=1.2.3.4\n".utf8)), nil, "truncated body: refused")
eq(PublicIPLookup.httpBody(Data("HTTP/1.1 200 OK\r\nno end".utf8)), nil, "no end of headers: refused")
let badName = DispatchSemaphore(value: 0)
var badResult: PublicIPInfo? = jp
PublicIPLookup.fetchBound(interface: "en0; rm") { badResult = $0; badName.signal() }
badName.wait()
eq(badResult, nil, "a bound fetch refuses a name that isn't an interface's, without a request")
print("== Privileged helper detail ==")
// The daemon, protocol v4 required.
func dd(_ st: HelperDetail.Daemon, stale: Bool = false, over: Bool = false) -> HelperDetail {
    HelperDetail.daemon(st, required: 4, overridden: over, filesStale: stale)
}
eq(dd(.current(version: 4)), HelperDetail(version: "v4", line: nil, tooltip: "Protocol: required v4 · installed v4", isWarning: false),
   "current: v4 on the row, no line, the protocol detail as tooltip")
eq(dd(.current(version: 4), stale: true),
   HelperDetail(version: nil, line: "Protocol: required v4 · installed v4 · support files changed",
                tooltip: "Protocol: required v4 · installed v4 · support files changed", isWarning: true),
   "current, support files changed: the line says why Update is offered (orange)")
eq(dd(.olderBuild(installed: 4)).line, "Protocol: required v4 · installed v4, older build", "older build: the line says so")
check(dd(.olderBuild(installed: 4)).isWarning && dd(.olderBuild(installed: 4)).version == nil, "older build: orange, no version on the row")
eq(dd(.olderVersion(installed: 3)).line, "Protocol: required v4 · installed v3, older version", "older version: both numbers")
eq(dd(.olderBuild(installed: 4), stale: true).line,
   "Protocol: required v4 · installed v4, older build · support files changed", "older build and files: both reasons")
eq(dd(.notInstalled), HelperDetail(version: nil, line: "Protocol: required v4 · installed none",
                                   tooltip: "Protocol: required v4 · installed none", isWarning: false),
   "not installed: required v4 · installed none (grey)")
eq(dd(.waitingForApproval).line, "Protocol: required v4 · installed unknown until approved", "awaiting approval")
eq(dd(.notResponding).line, "Protocol: required v4 · installed no reply from daemon", "not responding")
check(dd(.notResponding).isWarning, "not responding: orange")
eq(dd(.unavailable).line, "Protocol: required v4 · installed none (unsigned build)", "unavailable in this build")
eq(dd(.current(version: 4), over: true).line, "Protocol: required v4 (test override) · installed v4",
   "a test override: the line shows, marked")
check(dd(.current(version: 4), over: true).isWarning && dd(.notInstalled, over: true).isWarning, "a test override is orange")
for st in [HelperDetail.Daemon.notInstalled, .unavailable, .waitingForApproval, .olderVersion(installed: 3),
           .olderBuild(installed: 4), .notResponding] {
    let d = dd(st)
    check(d.line != nil && d.line == d.tooltip && d.version == nil, "\(st): a line when an action is needed, the same text as tooltip")
}
// The root helper.
eq(HelperDetail.rootHelper(.usable(filesStale: false)),
   HelperDetail(version: nil, line: nil, tooltip: "Support files match this build.", isWarning: false),
   "root helper, current: no line")
eq(HelperDetail.rootHelper(.usable(filesStale: true)).line, "Support files changed in this build. Update to apply them.",
   "root helper, files changed: the line")
check(HelperDetail.rootHelper(.usable(filesStale: true)).isWarning, "root helper, files changed: orange")
eq(HelperDetail.rootHelper(.ruleNotWorking).line, "The rule exists but `sudo -n` was refused. Repair reinstalls it.", "rule not working")
eq(HelperDetail.rootHelper(.noRule).line, "Repair adds a rule allowing only this helper, without a password.", "no sudo rule")
eq(HelperDetail.rootHelper(.notInstalled).line, "Installing asks for your password once, then never again.", "root helper not installed")
eq(HelperDetail.rootHelper(.unavailable).line, "This build has no bundled support files. Rebuild with build-app.sh.", "root helper unavailable")
// ── Local VPN proxy examples (LocalProxyClientConfig.swift) ──
print("== LocalProxyClientConfig ==")
eq(LocalProxyClient.allCases.map(\.rawValue), ["extension", "firefox", "shell", "git", "ssh", "curl"],
   "the tools, in pop-up order: browsers, then the command line")
eq(LocalProxyClient.defaultClient, .browserExtension, "default tool is the browser extension, the first entry")
eq(LocalProxyClient.allCases.map(\.title),
   ["ZeroOmega / SwitchyOmega", "Firefox (built-in)",
    "Shell environment", "Git", "SSH", "curl"], "titles")
eq(LocalProxyClient.allCases.filter(\.startsGroup), [.shell], "only Shell environment starts a new group")
eq(LocalProxyClient(saved: "chrome"), .browserExtension, "an earlier build's saved chrome maps to the extension")
eq(LocalProxyClient(saved: "ssh"), .ssh, "other saved choices are read as they are")
check(LocalProxyClient(saved: "no-such-tool") == nil, "an unknown saved choice reads as none")
check(LocalProxyClient(saved: "system") == nil, "the removed Safari and other apps entry reads as none (the default opens)")
eq(LocalProxyClient.shell.destination, "Run in Terminal, or add to ~/.zshrc", "shell destination")
eq(LocalProxyClient.git.destination, "Run in Terminal", "git destination")
eq(LocalProxyClient.ssh.destination, "Add the Host block to ~/.ssh/config, or run the last line in Terminal", "ssh destination")
eq(LocalProxyClient.curl.destination, "Run in Terminal", "curl destination")
eq(LocalProxyClient.browserExtension.destination, "Chrome, Edge or Firefox: in the extension's Options page",
   "extension destination names every browser it runs in")
eq(LocalProxyClient.firefox.destination, "In Firefox: Settings ▸ General ▸ Network Settings ▸ Settings…", "firefox destination")
eq(LocalProxyClientConfig.proxyURL(port: 11080), "socks5h://127.0.0.1:11080", "proxy URL is socks5h")
func lp(_ c: LocalProxyClient, _ port: Int = 24567) -> String { LocalProxyClientConfig.snippet(for: c, port: port) }
eq(lp(.shell), """
# curl, git and other libcurl tools read these, and fail while the proxy is off.
# Tools that ignore them go direct. Some read https_proxy but can't use socks5h://
# and fail (Python requests and pip without PySocks).
export ALL_PROXY=socks5h://127.0.0.1:24567
export https_proxy=socks5h://127.0.0.1:24567
export http_proxy=socks5h://127.0.0.1:24567
export no_proxy=localhost,127.0.0.1,::1
""", "shell snippet")
eq(lp(.git), """
# Every HTTPS remote:
git config --global http.proxy socks5h://127.0.0.1:24567
# Or only remotes on one host:
git config --global http.https://<host>/.proxy socks5h://127.0.0.1:24567
# SSH remotes (git@<host>:…) use the SSH example.
""", "git snippet")
eq(lp(.ssh), """
Host <host>
    ProxyCommand nc -X 5 -x 127.0.0.1:24567 %h %p

ssh -o ProxyCommand='nc -X 5 -x 127.0.0.1:24567 %h %p' <host>
""", "ssh snippet: a Host block and a one-off command")
eq(lp(.curl), """
curl --socks5-hostname 127.0.0.1:24567 https://<host>/
# or
curl -x socks5h://127.0.0.1:24567 https://<host>/
""", "curl snippet")
eq(lp(.browserExtension), """
1. New profile ▸ Proxy Profile.
2. Protocol SOCKS5, Server 127.0.0.1, Port 24567.
3. Apply changes, then choose the profile from the extension's icon.

The Proxy tab's rules decide what goes through the VPN.
""", "extension: one SOCKS5 Proxy Profile, the rules applied by the proxy")
eq(lp(.firefox), """
Manual proxy configuration:
  SOCKS Host 127.0.0.1, Port 24567, SOCKS v5
  ✓ Proxy DNS when using SOCKS v5

The Proxy tab's rules decide what goes through the VPN.
""", "firefox: manual SOCKS v5 with Proxy DNS")
for c in LocalProxyClient.allCases {
    let a = lp(c, 24567), b = lp(c, 1080)
    check(a.contains("24567") && !b.contains("24567") && b.contains("1080")
          && a.replacingOccurrences(of: "24567", with: "1080") == b, "\(c.rawValue): the port is substituted everywhere")
    check(!a.contains("11080"), "\(c.rawValue): no hard-coded default port")
    // Only <host> as a placeholder: no real host names.
    let words = a.components(separatedBy: CharacterSet(charactersIn: " \n'/:@=,"))
    let hostish = words.filter { $0.contains(".") && $0.range(of: "[a-z]\\.[a-z]", options: .regularExpression) != nil
        && !["~/.zshrc", "~/.ssh/config", "http.proxy", "http.https", "nc"].contains($0)
        && !$0.hasPrefix("http.") && $0 != ".ssh" && $0 != ".proxy" }
    check(hostish.isEmpty, "\(c.rawValue): no real host names (\(hostish))")
    check(!a.hasSuffix("\n") && !a.isEmpty, "\(c.rawValue): no trailing newline")
    check(!a.contains("PAC") && !a.contains("proxy.pac") && !a.contains("automatic proxy"), "\(c.rawValue): no PAC anywhere")
}
print("== Overview stats ==")
eq(StatusModel.durationText(45), "45s", "duration: seconds")
check(!StatusModel.bytesText(0).contains("Zero") && StatusModel.bytesText(0).hasPrefix("0 "),
      "bytes: zero is a number (\(StatusModel.bytesText(0)))")
eq(StatusModel.durationText(12 * 60 + 5), "12m 5s", "duration: minutes")
eq(StatusModel.durationText(3600 + 23 * 60 + 59), "1h 23m", "duration: hours")
eq(StatusModel.durationText(2 * 86400 + 3 * 3600 + 7), "2d 3h", "duration: days")
eq(StatusModel.durationText(-5), "0s", "duration: a clock step back shows 0s")
do {
    var counters = TunnelTraffic(bytesIn: 1_000_000, bytesOut: 2_000)
    let m = TunnelTrafficMeter()
    m.read = { $0 == "utun9" ? counters : nil }
    let t0 = Date(timeIntervalSince1970: 1000)
    let r0 = m.sample("utun9", now: t0)
    check(r0?.rate == nil && r0?.total == counters, "traffic: the first sample has totals, no speed")
    check(StatusModel.trafficText(r0!).hasPrefix("↓ ") && !StatusModel.trafficText(r0!).contains("/s"),
          "traffic: totals only before a speed (\(StatusModel.trafficText(r0!)))")
    counters = TunnelTraffic(bytesIn: 1_200_000, bytesOut: 6_000)
    check(m.sample("utun9", now: t0.addingTimeInterval(0.5))?.rate == nil, "traffic: under 1 s apart keeps the old speed")
    let r1 = m.sample("utun9", now: t0.addingTimeInterval(2))
    check(r1?.rate?.in == 100_000 && r1?.rate?.out == 2_000, "traffic: speed over the 2 s between samples")
    check(StatusModel.trafficText(r1!).contains("(100 KB/s)") && StatusModel.trafficText(r1!).contains("(2 KB/s)"),
          "traffic: speed shown per side (\(StatusModel.trafficText(r1!)))")
    counters = TunnelTraffic(bytesIn: 1_300_000, bytesOut: 7_000)
    check(m.sample("utun9", now: t0.addingTimeInterval(60))?.rate == nil, "traffic: after a long gap the speed restarts")
    counters = TunnelTraffic(bytesIn: 10, bytesOut: 10)
    check(m.sample("utun9", now: t0.addingTimeInterval(62))?.rate == nil, "traffic: counters going back (a new tunnel) restart")
    check(m.sample("utun8", now: t0.addingTimeInterval(64)) == nil, "traffic: no interface, no row")
    check(TunnelCounters.read("lo0") != nil, "traffic: lo0's counters read without root")
    check(TunnelCounters.read("nosuch0") == nil, "traffic: an unknown interface reads nil")
}
do {
    let text = StatusModel.routeCountsText(u, profile: incNoLAN, inputs: withProxy) ?? ""
    check(text.hasPrefix(RoutingStatus.plural(u.count, "route") + ": "), "routes: the total first (\(text))")
    let rows = StatusModel.statsRows(sessionStart: Date(timeIntervalSince1970: 0), traffic: nil, routes: text,
                                     now: Date(timeIntervalSince1970: 90))
    eq(rows.map(\.label), ["Connected for", "Routes"], "stats: only rows with a value")
    eq(rows.first?.value, "1m 30s", "stats: connected for, from the session start")
    eq(StatusModel.routeCountsText([], profile: incNoLAN, inputs: withProxy), nil, "routes: none, no row")
    var sample = [UserRouteRow(destination: "10.0.0.0/8", path: .vpn, owner: "10.0.0.0/8", present: true),
                  UserRouteRow(destination: "1.2.3.4/32", path: .vpn, owner: "Server", present: false),
                  UserRouteRow(destination: "1.2.3.5/32", path: .vpn, owner: "VPN DNS", present: true)]
    sample[0].owner = "10.0.0.0/8, Server"
    var prof = incNoLAN
    prof.lanAccess.splitMode = .include
    prof.lanAccess.includeRoutes = ["10.0.0.0/8"]
    eq(StatusModel.routeCountsText(sample, profile: prof, inputs: nil),
       "3 routes: 1 from your list, 1 from the server, 1 other · 1 missing", "routes: counted by first owner, missing noted")
}
print("== RESULT: \(passed) passed, \(failed) failed ==")
exit(failed == 0 ? 0 : 1)
