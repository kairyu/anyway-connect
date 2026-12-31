import Foundation

// Entry point of the split-tunnel harness; test/test-split-tunnel.sh compiles it with
// the Foundation-only sources into /tmp/anyway-scratch/a. Never instantiates the
// config store and never touches the live config, the network, or routes.

var passed = 0
var failed = 0

func check(_ cond: Bool, _ name: String) {
    if cond {
        print("  PASS: \(name)"); passed += 1
    } else {
        print("  FAIL: \(name)"); failed += 1
    }
}

func eq<T: Equatable>(_ got: T, _ want: T, _ name: String) {
    check(got == want, got == want ? name : "\(name) (got \(got), want \(want))")
}

let scratch = "/tmp/anyway-scratch"

// ── Entry parsing ────────────────────────────────────────────────────────────
print("== Entry parsing ==")
func parsed(_ s: String) -> SplitEntry? { try? SplitTunnelRules.parse(s).get() }
func parseError(_ s: String) -> SplitEntryError? {
    if case .failure(let e) = SplitTunnelRules.parse(s) { return e }
    return nil
}
eq(parseError(""), .empty, "empty -> .empty")
eq(parseError("   "), .empty, "whitespace only -> .empty")
eq(parseError("::1"), .ipv6, "'::1' -> .ipv6")
eq(parseError("fd00::/8"), .ipv6, "IPv6 CIDR -> .ipv6")
eq(parsed("10.0.0.5/24"), .cidr("10.0.0.0/24"), "'10.0.0.5/24' masked to 10.0.0.0/24")
eq(parsed("192.168.50.0/24"), .cidr("192.168.50.0/24"), "network CIDR unchanged")
eq(parsed("1.2.3.4"), .cidr("1.2.3.4/32"), "bare IPv4 -> /32")
eq(parsed(" 1.2.3.4 "), .cidr("1.2.3.4/32"), "whitespace trimmed")
eq(parsed("0.0.0.0/0"), .cidr("0.0.0.0/0"), "/0 accepted")
eq(parseError("10.0.0.0/33"), .badCIDR, "prefix 33 -> .badCIDR")
eq(parseError("10.0.0/8"), .badCIDR, "three-part address CIDR -> .badCIDR")
eq(parseError("256.0.0.0/8"), .badCIDR, "octet 256 -> .badCIDR")
eq(parseError("10.0.0.0/"), .badCIDR, "empty prefix -> .badCIDR")
eq(parseError("example.com/24"), .badCIDR, "name/len -> .badCIDR")
eq(parsed("Zoom.US"), .domain(name: "zoom.us", wildcardForm: false), "domain lowercased")
eq(parsed("corp.example."), .domain(name: "corp.example", wildcardForm: false), "one trailing dot stripped")
eq(parsed("*.corp.example"), .domain(name: "corp.example", wildcardForm: true), "'*.corp.example' -> wildcard form")
eq(parsed(".corp.example"), .domain(name: "corp.example", wildcardForm: true), "'.corp.example' -> wildcard form")
eq(parseError("*.x"), .badName, "'*.x' (one label) -> .badName")
eq(parseError(".x"), .badName, "'.x' (one label) -> .badName")
eq(parseError("x."), .badName, "'x.' (one label) -> .badName")
eq(parseError("a.*.x"), .badWildcard, "'a.*.x' -> .badWildcard")
eq(parseError("*"), .badWildcard, "'*' -> .badWildcard")
eq(parseError("**.corp.example"), .badWildcard, "'**.x' -> .badWildcard")
eq(parseError("bücher.example"), .nonASCII, "non-ASCII -> .nonASCII")
check(SplitEntryError.nonASCII.message.contains("xn--"), "nonASCII message asks for the xn-- form")
eq(parsed("xn--bcher-kva.example"), .domain(name: "xn--bcher-kva.example", wildcardForm: false), "punycode accepted")
eq(parseError(String(repeating: "a", count: 64) + ".example"), .tooLong, "64-character label rejected")
eq(parsed(String(repeating: "a", count: 63) + ".example"),
   .domain(name: String(repeating: "a", count: 63) + ".example", wildcardForm: false), "63-character label accepted")
eq(parseError(Array(repeating: String(repeating: "a", count: 60), count: 5).joined(separator: ".")),
   .tooLong, "name over 253 characters -> .tooLong")
eq(parseError("-a.example"), .badName, "leading hyphen -> .badName")
eq(parseError("a-.example"), .badName, "trailing hyphen -> .badName")
eq(parseError("a..example"), .badName, "empty label -> .badName")
eq(parseError("a_b.example"), .badName, "underscore -> .badName")
eq(parseError("a b.example"), .badName, "space inside -> .badName")
eq(parseError("localhost"), .badName, "single label -> .badName")
check(SplitTunnelRules.isValidNormalizedDomain("corp.example"), "isValidNormalizedDomain accepts a normalised name")
check(!SplitTunnelRules.isValidNormalizedDomain("Corp.example"), "isValidNormalizedDomain rejects uppercase")
check(!SplitTunnelRules.isValidNormalizedDomain("corp.example."), "isValidNormalizedDomain rejects a trailing dot")
check(!SplitTunnelRules.isValidNormalizedDomain(".corp.example"), "isValidNormalizedDomain rejects a leading dot")
check(!SplitTunnelRules.isValidNormalizedDomain("*.corp.example"), "isValidNormalizedDomain rejects a wildcard")
check(!SplitTunnelRules.isValidNormalizedDomain("example"), "isValidNormalizedDomain rejects one label")

// ── Domain matching ──────────────────────────────────────────────────────────
print("== Domain matching ==")
let listed: Set<String> = ["corp.example", "eu.corp.example", "zoom.us"]
eq(SplitTunnelRules.domainMatches("corp.example", listed), "corp.example", "apex matches")
eq(SplitTunnelRules.domainMatches("wiki.corp.example", listed), "corp.example", "subdomain matches")
eq(SplitTunnelRules.domainMatches("a.eu.corp.example", listed), "eu.corp.example", "longest suffix wins")
eq(SplitTunnelRules.domainMatches("xcorp.example", listed), nil, "'xcorp.example' does not match 'corp.example'")
eq(SplitTunnelRules.domainMatches("WIKI.Corp.Example.", listed), "corp.example", "case and trailing dot ignored")
eq(SplitTunnelRules.domainMatches("example", listed), nil, "parent of a listed domain does not match")
eq(SplitTunnelRules.domainMatches("", listed), nil, "empty name does not match")

// ── Proxy rules ──────────────────────────────────────────────────────────────
print("== Proxy rules ==")
eq(ProxyRules.maxRules, SplitTunnelRules.maxEntriesPerList, "maxRules equals the routing list limit")
eq(ProxyRules.problem(" corp.example "), nil, "problem: valid pattern (trimmed) -> nil")
eq(ProxyRules.problem("a*b.example"), .badWildcard, "problem: bad wildcard")
eq(ProxyRules.typed("  10.0.0.0/8 "), "10.0.0.0/8", "typed trims whitespace")
// ── Split arguments ──────────────────────────────────────────────────────────
// The root side's check for startTunnel and updateSplit, and the reply texts for
// the wrapper's reason=update exit codes.
print("== Split arguments ==")
func splitProblem(_ mode: String, _ routes: [String], _ domains: [String]) -> String? {
    SplitTunnelRules.splitArgumentProblem(mode: mode, routes: routes, domains: domains)
}
eq(splitProblem("exclude", ["10.0.0.0/8", "1.2.3.4/32"], ["corp.example"]), nil, "good Exclude arguments accepted")
eq(splitProblem("include", [], []), nil, "empty Include lists accepted")
eq(splitProblem("Include", [], []), "bad split mode", "mode is case-sensitive")
eq(splitProblem("", [], []), "bad split mode", "empty mode refused")
eq(splitProblem("exclude", ["10.0.0.0/33"], []), "bad route '10.0.0.0/33'", "prefix over 32 refused")
eq(splitProblem("exclude", ["corp.example"], []), "bad route 'corp.example'", "a name is not a route")
eq(splitProblem("include", [], ["bad..domain"]), "bad domain 'bad..domain'", "bad domain refused")
eq(splitProblem("include", [], ["Corp.Example"]), "bad domain 'Corp.Example'", "unnormalised domain refused")
eq(splitProblem("bogus", ["10.0.0.0/33"], ["bad..domain"]), "bad split mode", "mode checked first")
eq(splitProblem("exclude", ["10.0.0.0/33"], ["bad..domain"]), "bad route '10.0.0.0/33'", "routes checked before domains")
let routes512 = (0..<512).map { "10.\($0 / 256).\($0 % 256).0/24" }
eq(splitProblem("exclude", routes512, []), nil, "512 routes accepted")
eq(splitProblem("exclude", routes512 + ["10.9.0.0/16"], []), "too many routes", "513 routes refused")
eq(splitProblem("exclude", routes512 + ["bad"], []), "too many routes", "count checked before entries")
let domains256 = (0..<256).map { "d\($0).example" }
eq(splitProblem("include", [], domains256), nil, "256 domains accepted")
eq(splitProblem("include", [], domains256 + ["x.example"]), "too many domains", "257 domains refused")
eq(LiveSplitExit.text(status: 0), "applied", "exit 0 text")
eq(LiveSplitExit.text(status: 10), "no live session", "exit 10 text")
eq(LiveSplitExit.text(status: 11), "mode change needs a reconnect", "exit 11 text")
eq(LiveSplitExit.text(status: 12), "another update is running", "exit 12 text")
eq(LiveSplitExit.text(status: 13), "unsafe state directory", "exit 13 text")
eq(LiveSplitExit.text(status: 14), "interrupted", "exit 14 text")
eq(LiveSplitExit.text(status: 15), "domain routing isn't running", "exit 15 text")
eq(LiveSplitExit.text(status: 16), "no physical network path was found", "exit 16 text")
eq(LiveSplitExit.text(status: 1), "failed (status 1)", "exit 1 text")
eq(LiveSplitExit.text(status: 2), "failed (status 2)", "exit 2 (helper die) text")
// ── DNSWire ──────────────────────────────────────────────────────────────────
print("== DNSWire ==")
/// Joins byte fragments. Used instead of `+` chains: Swift 6.1 (Xcode 16.4, the macos-15
/// runner) gives up type-checking a long `+` chain that mixes [UInt8] calls with array
/// literals, since every literal and every `+` has many candidate types. The variadic
/// [UInt8] parameter fixes each fragment's type up front, so each one is checked alone.
func wire(_ parts: [UInt8]...) -> [UInt8] { parts.flatMap { $0 } }
func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
func name(_ s: String) -> [UInt8] {
    var b: [UInt8] = []
    for l in s.split(separator: ".") { b.append(UInt8(l.utf8.count)); b += Array(l.utf8) }
    return b + [0]
}
func hdr(id: Int, flags: Int, qd: Int = 1, an: Int = 0, ns: Int = 0, ar: Int = 0) -> [UInt8] {
    wire(be16(id), be16(flags), be16(qd), be16(an), be16(ns), be16(ar))
}
func rr(_ n: [UInt8], type: Int, rdata: [UInt8]) -> [UInt8] {
    wire(n, be16(type), be16(1), [0, 0, 0, 60], be16(rdata.count), rdata)
}
func queryOK(_ d: [UInt8]) -> DNSQuery? {
    if case .ok(let q) = DNSWire.parseQuery(Data(d)) { return q }
    return nil
}
func isMalformed(_ d: [UInt8], _ id: UInt16) -> Bool {
    if case .malformed(let got) = DNSWire.parseQuery(Data(d)) { return got == id }
    return false
}

let qExample = wire(hdr(id: 0x1234, flags: 0x0100), name("Example.com"), be16(1), be16(1))
let pq = queryOK(qExample)
check(pq != nil, "simple A query parses")
eq(pq?.question.name, "example.com", "query name lowercased")
eq(pq?.question.type, 1, "query type")
eq(pq?.hasOPT, false, "no OPT")

// Real-shaped A response, the answer name compressed to the question at offset 12.
let aResp = wire(hdr(id: 0x1234, flags: 0x8180, an: 1), name("example.com"), be16(1), be16(1),
    rr([0xc0, 0x0c], type: 1, rdata: [93, 184, 216, 34]))
let r1 = DNSWire.parseResponse(Data(aResp), expectID: 0x1234, expectQuestion: pq!.question)
check(r1 != nil, "A response with a compression pointer parses")
eq(r1.map { DNSWire.aRecords(in: $0, for: "example.com") }, ["93.184.216.34"], "A record extracted")
eq(r1?.hasAnswer(ofType: 1), true, "hasAnswer(A)")
eq(r1?.hasAnswer(ofType: 28), false, "hasAnswer(AAAA) false")
check(DNSWire.parseResponse(Data(aResp), expectID: 0x9999, expectQuestion: pq!.question) == nil, "wrong ID ignored")
var otherQ = pq!.question; otherQ.name = "other.com"
check(DNSWire.parseResponse(Data(aResp), expectID: 0x1234, expectQuestion: otherQ) == nil, "different echoed question ignored")
check(DNSWire.parseResponse(Data(aResp.prefix(aResp.count - 2)), expectID: 0x1234, expectQuestion: pq!.question) == nil,
      "truncated message rejected")
check(DNSWire.parseResponse(Data(qExample), expectID: 0x1234, expectQuestion: pq!.question) == nil, "a query is not a response")

// CNAME chain: www.corp.example -> edge.cdn.net -> 1.2.3.4, plus an unrelated A.
let qWWW = wire(hdr(id: 7, flags: 0x0100), name("www.corp.example"), be16(1), be16(1))
let qw = queryOK(qWWW)!
var cn = wire(hdr(id: 7, flags: 0x8180, an: 3), name("www.corp.example"), be16(1), be16(1))
let cnameRdataOffset = cn.count + 2 + 10
cn += rr([0xc0, 0x0c], type: 5, rdata: name("edge.cdn.net"))
cn += rr(be16(0xc000 | cnameRdataOffset), type: 1, rdata: [1, 2, 3, 4])
cn += rr(name("other.net"), type: 1, rdata: [9, 9, 9, 9])
let rc = DNSWire.parseResponse(Data(cn), expectID: 7, expectQuestion: qw.question)
check(rc != nil, "CNAME chain response parses")
eq(rc.map { DNSWire.aRecords(in: $0, for: "www.corp.example") }, ["1.2.3.4"], "CNAME followed, unrelated A ignored")
let cnOnly = wire(hdr(id: 7, flags: 0x8180, an: 1), name("www.corp.example"), be16(1), be16(1),
    rr([0xc0, 0x0c], type: 5, rdata: name("edge.cdn.net")))
let rco = DNSWire.parseResponse(Data(cnOnly), expectID: 7, expectQuestion: qw.question)
eq(rco?.hasAnswer(ofType: 1), false, "CNAME alone is not an A answer")
eq(rco.map { DNSWire.aRecords(in: $0, for: "www.corp.example") }, [], "CNAME alone gives no addresses")
let badLen = wire(hdr(id: 0x1234, flags: 0x8180, an: 1), name("example.com"), be16(1), be16(1),
    rr([0xc0, 0x0c], type: 1, rdata: [1, 2, 3, 4, 5]))
eq(DNSWire.parseResponse(Data(badLen), expectID: 0x1234, expectQuestion: pq!.question)
    .map { DNSWire.aRecords(in: $0, for: "example.com") }, [], "A with rdlength 5 ignored")

// Flattening: www.shop.example -> w.shop.example.edgekey.net -> e1.a.akamaiedge.net.
func rrT(_ n: String, type: Int, ttl: UInt32, rdata: [UInt8]) -> [UInt8] {
    wire(name(n), be16(type), be16(1), be16(Int(ttl >> 16)), be16(Int(ttl & 0xffff)), be16(rdata.count), rdata)
}
func chainMsg(_ q: String, qtype: Int, flags: Int = 0x8180, answers: [[UInt8]], ns: [[UInt8]] = []) -> [UInt8] {
    wire(hdr(id: 0x4141, flags: flags, an: answers.count, ns: ns.count), name(q), be16(qtype), be16(1),
         answers.flatMap { $0 }, ns.flatMap { $0 })
}
let shopSOA = rrT("akamaiedge.net", type: 6, ttl: 60, rdata: wire(name("ns.akamaiedge.net"), name("h.akamaiedge.net"), [UInt8](repeating: 0, count: 20)))
let shopChain: [[UInt8]] = [
    rrT("www.shop.example", type: 5, ttl: 288, rdata: name("w.shop.example.edgekey.net")),
    rrT("w.shop.example.edgekey.net", type: 5, ttl: 18205, rdata: name("e1.a.akamaiedge.net")),
]
func shopQ(_ type: Int) -> DNSQuery { queryOK(wire(hdr(id: 0x4141, flags: 0x0100), name("www.shop.example"), be16(type), be16(1)))! }
func shopResp(_ msg: [UInt8], _ q: DNSQuery) -> DNSResponse? {
    DNSWire.parseResponse(Data(msg), expectID: 0x4141, expectQuestion: q.question)
}
do {
    let q = shopQ(1)
    let answers = shopChain + [
        rrT("e1.a.akamaiedge.net", type: 1, ttl: 59, rdata: [23, 53, 3, 141]),
        rrT("e1.a.akamaiedge.net", type: 1, ttl: 600, rdata: [23, 53, 3, 149]),
        rrT("e1.a.akamaiedge.net", type: 1, ttl: 59, rdata: [23, 53, 3, 141]),
        rrT("other.net", type: 1, ttl: 30, rdata: [9, 9, 9, 9]),
        rrT("off.chain.example", type: 1, ttl: 30, rdata: [8, 8, 8, 8]),
    ]
    let r = shopResp(chainMsg("www.shop.example", qtype: 1, flags: 0x81a0, answers: answers), q)!
    eq(DNSWire.cnameChain(in: r, for: "www.shop.example").cnames.count, 2, "cnameChain: two CNAMEs")
    eq(DNSWire.cnameChain(in: r, for: "www.shop.example").names,
       ["www.shop.example", "w.shop.example.edgekey.net", "e1.a.akamaiedge.net"], "cnameChain: the names on the chain")
    let f = DNSWire.flattened(r, for: q)
    let pf = DNSWire.parseResponse(f.data, expectID: 0x4141, expectQuestion: q.question)
    check(pf != nil, "flattened: the reply parses and echoes the question")
    eq(pf?.header.ancount, 2, "flattened: two A records, duplicate and off-chain ones dropped")
    eq(pf?.answers.map(\.name), ["www.shop.example", "www.shop.example"], "flattened: owned by the query name")
    eq(pf?.answers.map(\.type), [1, 1], "flattened: type A")
    eq(pf?.answers.map(\.ttl), [59, 288], "flattened: TTL is the minimum over the record and the chain")
    eq(pf?.hasAnswer(ofType: 5), false, "flattened: no CNAME")
    eq(pf.map { DNSWire.aRecords(in: $0, for: "www.shop.example") }, ["23.53.3.141", "23.53.3.149"], "flattened: the addresses")
    eq(f.cnames, 2, "flattened: CNAME count")
    eq(f.records.map(\.rdata), [[23, 53, 3, 141], [23, 53, 3, 149]], "flattened: records written")
    eq(pf?.header.flags, 0x8180, "flattened: QR, RD echoed, RA; AA, TC and AD clear")
    eq([pf?.header.nscount, pf?.header.arcount], [0, 0], "flattened: no authority or additional records")
    eq(DNSWire.header([UInt8](f.data))?.id, 0x4141, "flattened: the client's ID")

    let ro = shopResp(chainMsg("www.shop.example", qtype: 28, answers: shopChain, ns: [shopSOA]), shopQ(28))!
    let fo = DNSWire.flattened(ro, for: shopQ(28))
    let ho = DNSWire.header([UInt8](fo.data))
    eq([ho?.rcode, ho?.ancount, ho?.nscount], [0, 0, 0], "flattened: CNAME-only NODATA -> NOERROR, empty, no SOA")
    let rnx = shopResp(chainMsg("www.shop.example", qtype: 1, flags: 0x8183, answers: shopChain, ns: [shopSOA]), q)!
    let hnx = DNSWire.header([UInt8](DNSWire.flattened(rnx, for: q).data))
    eq([hnx?.rcode, hnx?.ancount], [3, 0], "flattened: NXDOMAIN with a CNAME -> NXDOMAIN, empty")

    let many = shopChain + (0..<40).map { rrT("e1.a.akamaiedge.net", type: 1, ttl: 60, rdata: [23, 53, 4, UInt8($0)]) }
    let fm = DNSWire.flattened(shopResp(chainMsg("www.shop.example", qtype: 1, answers: many), q)!, for: q)
    check(fm.data.count <= 512, "flattened: 40 records stay within 512 bytes (\(fm.data.count))")
    eq(Int(DNSWire.header([UInt8](fm.data))?.ancount ?? 0), fm.records.count, "flattened: ancount matches the records written")
    eq(fm.records.count, 29, "flattened: as many records as fit")
    check(DNSWire.parseResponse(fm.data, expectID: 0x4141, expectQuestion: q.question) != nil, "flattened: the capped reply parses")

    let v6a: [UInt8] = wire([0x20, 0x01, 0x0d, 0xb8], [UInt8](repeating: 0, count: 11), [1])
    let v6b: [UInt8] = wire([0x20, 0x01, 0x0d, 0xb8], [UInt8](repeating: 0, count: 11), [2])
    let r6 = shopResp(chainMsg("www.shop.example", qtype: 28, answers: shopChain + [
        rrT("e1.a.akamaiedge.net", type: 28, ttl: 300, rdata: v6a),
        rrT("e1.a.akamaiedge.net", type: 1, ttl: 300, rdata: [1, 2, 3, 4]),
        rrT("e1.a.akamaiedge.net", type: 28, ttl: 300, rdata: v6b),
    ]), shopQ(28))!
    let p6 = DNSWire.parseResponse(DNSWire.flattened(r6, for: shopQ(28)).data, expectID: 0x4141, expectQuestion: shopQ(28).question)
    eq(p6?.answers.map(\.type), [28, 28], "flattened AAAA: AAAA records only")
    eq(p6?.answers.map(\.rdata), [v6a, v6b], "flattened AAAA: rdlength 16 kept")
    eq(p6?.answers.map(\.ttl), [288, 288], "flattened AAAA: chain minimum TTL")
}

// SVCB/HTTPS rdata.
do {
    let svc = wire(be16(1), [0], be16(1), be16(3), [2, 0x68, 0x32], be16(4), be16(8), [52, 40, 0, 1, 52, 40, 0, 2])
    eq(DNSWire.parseSVCB(svc), SVCBInfo(priority: 1, targetIsRoot: true, ipv4Hints: ["52.40.0.1", "52.40.0.2"]),
       "parseSVCB: ServiceMode '.', alpn and two ipv4hints")
    eq(DNSWire.parseSVCB(be16(0) + name("svc.example")), SVCBInfo(priority: 0, targetIsRoot: false, ipv4Hints: []),
       "parseSVCB: AliasMode with a target")
    eq(DNSWire.parseSVCB(be16(1) + name("svc.example")), SVCBInfo(priority: 1, targetIsRoot: false, ipv4Hints: []),
       "parseSVCB: ServiceMode with another TargetName")
    eq(DNSWire.parseSVCB(wire(be16(1), [0], be16(4), be16(8), [1, 2, 3, 4])), nil, "parseSVCB: value overruns the rdata")
    eq(DNSWire.parseSVCB(wire(be16(1), [0], be16(4), be16(5), [1, 2, 3, 4, 5])), nil, "parseSVCB: ipv4hint length 5")
    eq(DNSWire.parseSVCB(wire(be16(1), [0], be16(4), be16(0))), nil, "parseSVCB: empty ipv4hint")
    eq(DNSWire.parseSVCB(svc + [0]), nil, "parseSVCB: trailing byte")
    eq(DNSWire.parseSVCB(be16(1) + [0xc0, 0x0c]), nil, "parseSVCB: compression pointer in TargetName")
    eq(DNSWire.parseSVCB(be16(1) + [3, 0x61]), nil, "parseSVCB: label runs past the rdata")
    eq(DNSWire.parseSVCB([0, 1]), nil, "parseSVCB: no TargetName")
}
eq([1, 5, 28, 65, 99].map { DNSType.name(UInt16($0)) }, ["A", "CNAME", "AAAA", "HTTPS", "TYPE99"], "DNSType.name")

// Pointer abuse.
check(isMalformed(wire(hdr(id: 5, flags: 0), [0xc0, 0x0c], be16(1), be16(1)), 5), "pointer loop -> malformed (FORMERR)")
check(isMalformed(wire(hdr(id: 5, flags: 0), [0xc0, 0xff], be16(1), be16(1)), 5), "out-of-range pointer -> malformed")
let badPtrResp = wire(hdr(id: 0x1234, flags: 0x8180, an: 1), name("example.com"), be16(1), be16(1),
    rr([0xc1, 0x00], type: 1, rdata: [1, 2, 3, 4]))
check(DNSWire.parseResponse(Data(badPtrResp), expectID: 0x1234, expectQuestion: pq!.question) == nil,
      "out-of-range pointer in a response rejected")
// A chain of 33 pointers, each to the one before, ending at a real name.
var chain = wire(hdr(id: 0x1234, flags: 0x8180, an: 1), name("example.com"), be16(1), be16(1))
var prev = 12
var chainStart = 0
for _ in 0..<33 { chainStart = chain.count; chain += be16(0xc000 | prev); prev = chainStart }
let chainRR = chain.count
chain += wire(be16(0xc000 | prev), be16(1), be16(1), [0, 0, 0, 60], be16(4), [1, 1, 1, 1])
_ = chainRR
check(DNSWire.parseResponse(Data(chain), expectID: 0x1234, expectQuestion: pq!.question) == nil,
      "more than 32 pointer jumps rejected")
// 64-octet label: length byte 0x40 is not a valid label type.
check(isMalformed(wire(hdr(id: 6, flags: 0), [64], [UInt8](repeating: UInt8(ascii: "a"), count: 64), [0], be16(1), be16(1)), 6),
      "64-octet label -> malformed")
// A name over 255 octets (five 60-octet labels).
let longName = Array(repeating: String(repeating: "a", count: 60), count: 5).joined(separator: ".")
check(isMalformed(wire(hdr(id: 6, flags: 0), name(longName), be16(1), be16(1)), 6), "name over 255 octets -> malformed")
check(DNSWire.buildQuery(name: longName, type: 1, id: 1) == nil, "buildQuery refuses a name over 255 octets")
check(isMalformed(wire(hdr(id: 8, flags: 0, qd: 2), name("a.example"), be16(1), be16(1), name("b.example"), be16(1), be16(1)), 8),
      "QDCOUNT 2 -> malformed")
check(isMalformed(wire(hdr(id: 8, flags: 0x8000), name("a.example"), be16(1), be16(1)), 8), "QR=1 -> malformed")
check(isMalformed(wire(hdr(id: 8, flags: 0x2800), name("a.example"), be16(1), be16(1)), 8), "OPCODE 5 -> malformed")
check(isMalformed(hdr(id: 8, flags: 0) + name("a.example"), 8), "question cut short -> malformed")
if case .unreadable = DNSWire.parseQuery(Data([1, 2, 3])) { check(true, "short header -> unreadable (dropped)") }
else { check(false, "short header -> unreadable (dropped)") }
// Huge RR counts on a tiny message.
let liar = wire(hdr(id: 0x1234, flags: 0x8180, an: 0xffff), name("example.com"), be16(1), be16(1))
check(DNSWire.parseResponse(Data(liar), expectID: 0x1234, expectQuestion: pq!.question) == nil, "RR count beyond the message length rejected")

// EDNS OPT, DO bit set, survives an ID swap byte-for-byte.
let opt: [UInt8] = wire([0], be16(41), be16(4096), [0, 0, 0x80, 0], be16(0))
let qOPT = wire(hdr(id: 0x4242, flags: 0x0110, ar: 1), name("wiki.corp.example"), be16(1), be16(1), opt)
let po = queryOK(qOPT)
eq(po?.hasOPT, true, "query with one OPT parses")
let swapped = [UInt8](DNSWire.withID(Data(qOPT), 0xbeef))
eq(Array(swapped.prefix(2)), [0xbe, 0xef], "withID writes the new ID")
eq(Array(swapped.dropFirst(2)), Array(qOPT.dropFirst(2)), "withID leaves every other byte, OPT/DO/CD included")
let twoOPT = wire(hdr(id: 9, flags: 0, ar: 2), name("a.example"), be16(1), be16(1), opt, opt)
check(isMalformed(twoOPT, 9), "two ADDITIONAL records -> malformed")
let notOPT = wire(hdr(id: 9, flags: 0, ar: 1), name("a.example"), be16(1), be16(1), rr([0], type: 1, rdata: [1, 2, 3, 4]))
check(isMalformed(notOPT, 9), "non-OPT ADDITIONAL -> malformed")

// TC passes through.
let tcResp = wire(hdr(id: 0x1234, flags: 0x8380), name("example.com"), be16(1), be16(1))
let rt = DNSWire.parseResponse(Data(tcResp), expectID: 0x1234, expectQuestion: pq!.question)
eq(rt?.truncated, true, "TC bit visible on a parsed response")
eq(rt?.rcode, 0, "TC response rcode 0")

// Builders.
func replyHeader(_ d: Data) -> DNSHeader? { DNSWire.header([UInt8](d)) }
let nd = DNSWire.noData(for: pq!)
eq(replyHeader(nd)?.rcode, 0, "noData rcode 0")
eq(replyHeader(nd)?.id, 0x1234, "noData keeps the query ID")
eq(replyHeader(nd)?.isResponse, true, "noData has QR set")
check(DNSWire.parseResponse(nd, expectID: 0x1234, expectQuestion: pq!.question) != nil, "noData echoes the question")
eq(replyHeader(DNSWire.servFail(for: pq!))?.rcode, 2, "servFail rcode 2")
eq(replyHeader(DNSWire.nxDomain(for: pq!))?.rcode, 3, "nxDomain rcode 3")
let fe = DNSWire.formErr(id: 0x5151)
eq(replyHeader(fe)?.rcode, 1, "formErr rcode 1")
eq(replyHeader(fe)?.id, 0x5151, "formErr carries the ID")
eq(replyHeader(fe)?.qdcount, 0, "formErr has no question")
let built = DNSWire.buildQuery(name: "Wiki.Corp.Example.", type: 28, id: 77).flatMap { queryOK([UInt8]($0)) }
eq(built?.question.name, "wiki.corp.example", "buildQuery round-trips through parseQuery")
eq(built?.question.type, 28, "buildQuery type")
eq(built?.header.flags, 0x0100, "buildQuery sets RD")

// ── Config ───────────────────────────────────────────────────────────────────
print("== Config ==")
// The shape ee126bc writes: no splitMode, includeRoutes or localProxy.
let oldJSON = #"""
{
  "activeProfileID" : "P1",
  "general" : { "autoReconnect" : { "enabled" : false, "maxRetries" : 5, "retryDelaySeconds" : 5 },
                "externalBrowser" : "", "mcpEnabled" : false,
                "menubar" : { "showEndpointName" : true, "showPublicIP" : true },
                "openconnectPath" : "", "vpncScript" : "" },
  "profiles" : [ {
    "authgroup" : "Corp-VPN", "csdEnabled" : true, "csdWrapper" : "",
    "endpoints" : [ { "authgroup" : "", "favorite" : true, "host" : "vpn.example.com", "key" : "e1", "label" : "Main" } ],
    "id" : "P1",
    "lanAccess" : { "autoAddLocalSubnet" : true, "manualExceptionRoutes" : [ "192.168.50.0/24", "zoom.us" ] },
    "name" : "Work", "protocol" : "anyconnect"
  } ],
  "version" : 2
}
"""#
let oldCfg = try? JSONDecoder().decode(AppConfig.self, from: Data(oldJSON.utf8))
let oldLan = oldCfg?.profiles.first?.lanAccess
check(oldCfg != nil, "ee126bc-era config decodes")
eq(oldLan?.splitMode, .exclude, "missing splitMode -> .exclude")
eq(oldLan?.includeRoutes, [], "missing includeRoutes -> []")
eq(oldLan?.localProxy.enabled, false, "missing localProxy -> off")
eq(oldLan?.localProxy.port, 11080, "missing localProxy -> port 11080")
eq(oldLan?.manualExceptionRoutes, ["192.168.50.0/24", "zoom.us"], "Exclude list unchanged")
eq(oldLan?.autoAddLocalSubnet, true, "autoAddLocalSubnet unchanged")
func encodedLAN(_ cfg: AppConfig?) -> [String: Any]? {
    guard let cfg, let data = try? JSONEncoder().encode(cfg),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let profiles = obj["profiles"] as? [[String: Any]] else { return nil }
    return profiles.first?["lanAccess"] as? [String: Any]
}
let reLan = encodedLAN(oldCfg)
eq(reLan?["manualExceptionRoutes"] as? [String], ["192.168.50.0/24", "zoom.us"],
   "re-encoded with manualExceptionRoutes under the same key")
eq(reLan?["splitMode"] as? String, "exclude", "re-encoded splitMode defaults to exclude")

let newJSON = #"""
{ "version" : 2, "activeProfileID" : "P2", "profiles" : [ { "id" : "P2", "name" : "Inc",
  "lanAccess" : { "autoAddLocalSubnet" : false, "manualExceptionRoutes" : [ "10.9.0.0/16" ],
                  "splitMode" : "include", "includeRoutes" : [ "10.0.0.0/8", "*.corp.example" ],
                  "localProxy" : { "enabled" : true, "port" : 12080 } } } ] }
"""#
let newCfg = try? JSONDecoder().decode(AppConfig.self, from: Data(newJSON.utf8))
let round = (try? JSONEncoder().encode(newCfg!)).flatMap { try? JSONDecoder().decode(AppConfig.self, from: $0) }
let rl = round?.profiles.first?.lanAccess
eq(rl?.splitMode, .include, "round-trip splitMode")
eq(rl?.includeRoutes, ["10.0.0.0/8", "*.corp.example"], "round-trip includeRoutes")
eq(rl?.manualExceptionRoutes, ["10.9.0.0/16"], "round-trip Exclude list kept alongside")
eq(rl?.localProxy.enabled, true, "round-trip localProxy.enabled")
eq(rl?.localProxy.port, 12080, "round-trip localProxy.port")

func lanFrom(_ lanJSON: String) -> LANAccess? {
    try? JSONDecoder().decode(LANAccess.self, from: Data(lanJSON.utf8))
}
eq(lanFrom(#"{"splitMode":"sideways"}"#)?.splitMode, .exclude, "unknown splitMode -> .exclude, no throw")
eq(lanFrom(#"{"splitMode":3}"#)?.splitMode, .exclude, "non-string splitMode -> .exclude, no throw")
eq(lanFrom(#"{"localProxy":{"enabled":true,"port":80}}"#)?.localProxy.port, 11080, "port 80 -> 11080")
eq(lanFrom(#"{"localProxy":{"enabled":true,"port":70000}}"#)?.localProxy.port, 11080, "port 70000 -> 11080")
eq(lanFrom(#"{"localProxy":{"enabled":true,"port":80}}"#)?.localProxy.enabled, true, "bad port keeps enabled")

let v1JSON = #"""
{ "openconnectPath" : "/opt/homebrew/bin/openconnect", "csdWrapper" : "/x/csd-post.sh",
  "settings" : { "protocol" : "anyconnect", "authgroup" : "G",
                 "lanAccess" : { "autoAddLocalSubnet" : true, "manualExceptionRoutes" : [ "zoom.us" ] },
                 "favorites" : [ "e1" ] },
  "endpoints" : [ { "key" : "e1", "label" : "One", "host" : "vpn1.example.com" } ] }
"""#
let mig = ConfigStore.migrateV1(Data(v1JSON.utf8))
eq(mig?.profiles.count, 1, "v1 config migrates to one profile")
eq(mig?.profiles.first?.lanAccess.manualExceptionRoutes, ["zoom.us"], "v1 Exclude list migrated")
eq(mig?.profiles.first?.lanAccess.splitMode, .exclude, "v1 migrates as Exclude")
eq(mig?.profiles.first?.endpoints.first?.favorite, true, "v1 favourites migrated")
check(ConfigStore.migrateV1(Data(oldJSON.utf8)) == nil, "migrateV1 refuses a v2 file")

// ── Proxy rules migration ────────────────────────────────────────────────────
// Profiles saved before the Local VPN proxy had its own rules start them from the
// mode's list (lanAccess.localProxy.rulesVersion absent or < 1), once.
print("== Proxy rules migration ==")
func pr(_ p: String, _ a: ProxyAction) -> ProxyRule { ProxyRule(pattern: p, action: a) }
let migInc = lanFrom(#"{"splitMode":"include","includeRoutes":[" corp.example ","","10.0.0.0/8","a*b.example"],"manualExceptionRoutes":["zoom.us"],"localProxy":{"enabled":true,"port":12080}}"#)
eq(migInc?.localProxy.rules, [pr("corp.example", .proxy), pr("10.0.0.0/8", .proxy), pr("a*b.example", .proxy)],
   "include: each include entry -> Proxy, trimmed, blank skipped, invalid kept verbatim, order kept")
eq(migInc?.localProxy.defaultAction, .direct, "include: Default Direct")
eq(migInc?.localProxy.rulesVersion, 1, "include: rulesVersion 1 after migration")
eq(migInc?.localProxy.enabled, true, "include: enabled kept")
eq(migInc?.localProxy.port, 12080, "include: port kept")
let migExc = lanFrom(#"{"splitMode":"exclude","manualExceptionRoutes":["zoom.us","192.168.50.0/24"],"includeRoutes":["x.example"],"localProxy":{"enabled":true}}"#)
eq(migExc?.localProxy.rules, [pr("zoom.us", .direct), pr("192.168.50.0/24", .direct)],
   "exclude: each exception -> Direct")
eq(migExc?.localProxy.defaultAction, .proxy, "exclude: Default Proxy")
eq(migExc?.localProxy.rulesVersion, 1, "exclude: rulesVersion 1 after migration")
let migNoProxy = lanFrom(#"{"manualExceptionRoutes":["zoom.us"]}"#)
eq(migNoProxy?.localProxy.rules, [pr("zoom.us", .direct)], "no localProxy key, no splitMode: exclude rules")
eq(migNoProxy?.localProxy.defaultAction, .proxy, "no localProxy key: Default Proxy")
eq(migNoProxy?.localProxy.enabled, false, "no localProxy key: proxy off")
let migUnknownMode = lanFrom(#"{"splitMode":"sideways","manualExceptionRoutes":["zoom.us"],"includeRoutes":["x.example"]}"#)
eq(migUnknownMode?.localProxy.rules, [pr("zoom.us", .direct)], "unknown splitMode -> exclude rules")
eq(migUnknownMode?.localProxy.defaultAction, .proxy, "unknown splitMode -> Default Proxy")
let migNoLan = try? JSONDecoder().decode(Profile.self, from: Data(#"{"id":"X","name":"N"}"#.utf8))
eq(migNoLan?.lanAccess.localProxy.rules, [], "Profile without lanAccess: no rules")
eq(migNoLan?.lanAccess.localProxy.defaultAction, .proxy, "Profile without lanAccess: Default Proxy")
eq(migNoLan?.lanAccess.localProxy.rulesVersion, 1, "Profile without lanAccess: rulesVersion 1")
eq(LANAccess.legacyDefault.localProxy.defaultAction, .proxy, "legacyDefault: Default Proxy")
eq(mig?.profiles.first?.lanAccess.localProxy.rules, [pr("zoom.us", .direct)], "v1 (migrateV1): exception -> Direct")
eq(mig?.profiles.first?.lanAccess.localProxy.defaultAction, .proxy, "v1 (migrateV1): Default Proxy")
eq(mig?.profiles.first?.lanAccess.localProxy.rulesVersion, 1, "v1 (migrateV1): rulesVersion 1")
let migV1NoLan = ConfigStore.migrateV1(Data(#"{"endpoints":[{"key":"e","label":"E","host":"h.example"}]}"#.utf8))
eq(migV1NoLan?.profiles.first?.lanAccess.localProxy.rules, [], "v1 without lanAccess: no rules")
eq(migV1NoLan?.profiles.first?.lanAccess.localProxy.defaultAction, .proxy, "v1 without lanAccess: Default Proxy")
let keptV1 = lanFrom(#"{"splitMode":"include","includeRoutes":["a.example"],"localProxy":{"rulesVersion":1,"rules":[],"defaultAction":"proxy"}}"#)
eq(keptV1?.localProxy.rules, [], "rulesVersion 1 with [] kept as is (no migration)")
eq(keptV1?.localProxy.defaultAction, .proxy, "rulesVersion 1 defaultAction proxy kept")
let keptV2 = lanFrom(#"{"manualExceptionRoutes":["zoom.us"],"localProxy":{"rulesVersion":2,"rules":[{"pattern":"a.example","action":"direct"}],"defaultAction":"direct","future":true}}"#)
eq(keptV2?.localProxy.rules, [pr("a.example", .direct)], "rulesVersion 2 (newer app): rules kept")
eq(keptV2?.localProxy.defaultAction, .direct, "rulesVersion 2: Default kept")
eq(keptV2?.localProxy.rulesVersion, 2, "rulesVersion 2 kept")
let oddActions = lanFrom(#"{"localProxy":{"rulesVersion":1,"rules":[{"pattern":"a.example","action":"tunnel"},{"pattern":"b.example"},{"action":"direct"}]}}"#)
eq(oddActions?.localProxy.rules, [pr("a.example", .proxy), pr("b.example", .proxy), pr("", .direct)],
   "unknown or missing rule action -> proxy; missing pattern -> blank")
eq(oddActions?.localProxy.defaultAction, .direct, "rulesVersion 1 without defaultAction -> Direct")
eq(lanFrom(#"{"localProxy":{"rulesVersion":1,"defaultAction":"sideways"}}"#)?.localProxy.defaultAction, .proxy,
   "unknown defaultAction -> proxy")
eq(lanFrom(#"{"localProxy":{"rulesVersion":1,"defaultAction":7}}"#)?.localProxy.defaultAction, .direct,
   "non-string defaultAction -> no throw")
let badRules = lanFrom(#"{"localProxy":{"rulesVersion":1,"rules":"x","port":12080}}"#)
eq(badRules?.localProxy.rules, [], "rules of the wrong type -> [], no throw")
eq(badRules?.localProxy.port, 12080, "a bad rules field keeps the rest")
let manyJSON = "{\"manualExceptionRoutes\":[" + (0..<600).map { "\"h\($0).example\"" }.joined(separator: ",") + "]}"
let migMany = lanFrom(manyJSON)
eq(migMany?.localProxy.rules.count, 512, "600 entries cut to 512 rules")
eq(migMany?.localProxy.rules.last?.pattern, "h511.example", "the first 512 are kept, in order")
// Round trip: migrated once, then written with the version so it is never migrated again.
let rtCfg = (try? JSONEncoder().encode(oldCfg!)).flatMap { try? JSONDecoder().decode(AppConfig.self, from: $0) }
eq(rtCfg?.profiles.first?.lanAccess, oldLan, "old JSON -> encode -> decode gives the same lanAccess")
eq(oldLan?.localProxy.rules, [pr("192.168.50.0/24", .direct), pr("zoom.us", .direct)], "old Exclude profile's migrated rules")
let reProxy = reLan?["localProxy"] as? [String: Any]
eq(reProxy?["rulesVersion"] as? Int, 1, "encoded localProxy has rulesVersion 1")
eq(reProxy?["defaultAction"] as? String, "proxy", "encoded localProxy has defaultAction")
eq((reProxy?["rules"] as? [[String: Any]])?.compactMap { $0["pattern"] as? String }, ["192.168.50.0/24", "zoom.us"],
   "encoded localProxy has the rules")
eq((reProxy?["rules"] as? [[String: Any]])?.first?["action"] as? String, "direct", "encoded rule action")
var emptied = oldCfg!
emptied.profiles[0].lanAccess.localProxy.rules = []
let reEmptied = (try? JSONEncoder().encode(emptied)).flatMap { try? JSONDecoder().decode(AppConfig.self, from: $0) }
eq(reEmptied?.profiles.first?.lanAccess.localProxy.rules, [], "rules emptied after migration stay empty (no second migration)")
eq(reEmptied?.profiles.first?.lanAccess.manualExceptionRoutes, ["192.168.50.0/24", "zoom.us"], "the routing list is untouched")
let fresh = LANAccess()
check(fresh.localProxy.rules.isEmpty && fresh.localProxy.defaultAction == .direct && fresh.localProxy.rulesVersion == 1,
      "LANAccess(): no rules, Default Direct, rulesVersion 1")
check(Profile().lanAccess.localProxy == LocalProxySettings(), "Profile(): new-profile proxy defaults")
eq(rl?.localProxy.rules, [pr("10.0.0.0/8", .proxy), pr("*.corp.example", .proxy)], "newJSON: two migrated Proxy rules")
eq(rl?.localProxy.defaultAction, .direct, "newJSON: Default Direct")
// Equivalence: a migrated profile's rules decide as its mode's list did (Include: the
// list through the VPN; Exclude: the list direct), with names never resolved for a
// network and plain names always direct.
let eqHosts = ["corp.example", "wiki.corp.example", "xcorp.example", "zoom.us", "a.zoom.us", "example.com",
               "10.1.2.3", "11.0.0.1", "1.2.3.4", "1.2.3.5", "192.168.50.7", "192.168.51.1", "intranet", "localhost"]
let eqInc = lanFrom(#"{"splitMode":"include","includeRoutes":["10.0.0.0/8","*.corp.example","1.2.3.4","bad*.x"]}"#)!
let eqExc = lanFrom(#"{"splitMode":"exclude","manualExceptionRoutes":["192.168.50.0/24","zoom.us","1.2.3.4"]}"#)!
let wantIncVPN: Set = ["corp.example", "wiki.corp.example", "10.1.2.3", "1.2.3.4"]
let wantExcDirect: Set = ["zoom.us", "a.zoom.us", "1.2.3.4", "192.168.50.7", "intranet", "localhost"]
eq(eqHosts.map { ProxyRuleSet(eqInc.localProxy).decide($0).action },
   eqHosts.map { wantIncVPN.contains($0) ? .proxy : .direct }, "Include: the migrated rules decide as the Include list routed")
eq(eqHosts.map { ProxyRuleSet(eqExc.localProxy).decide($0).action },
   eqHosts.map { wantExcDirect.contains($0) ? .direct : .proxy }, "Exclude: the migrated rules decide as the Exclude list routed")
// ── Session and server-routes files ──────────────────────────────────────────
print("== ServerRoutes ==")
let sessionText = """
anyway-session 1
vpnpid 4242
tundev utun11
tun_addr 10.255.77.2
mode include
vpn_dns 172.17.192.154 172.17.193.64
tunnel_ipv6 0
dnsroute running
proxy_route 1

"""
let ps = ServerRoutes.parseSession(sessionText)
eq(ps, SplitSession(vpnpid: 4242, tundev: "utun11", tunAddr: "10.255.77.2", mode: .include,
                    vpnDNS: ["172.17.192.154", "172.17.193.64"], tunnelIPv6: false,
                    dnsroute: .running, proxyRoute: true), "session file parses")
check(ServerRoutes.parseSession(sessionText.replacingOccurrences(of: "anyway-session 1", with: "anyway-session 2")) == nil,
      "unknown session version rejected")
check(ServerRoutes.parseSession(sessionText.replacingOccurrences(of: "tundev utun11", with: "tundev en0")) == nil,
      "non-utun tundev rejected")
eq(ServerRoutes.parseSession(sessionText.replacingOccurrences(of: "tundev utun11", with: "tundev utun1234"))?.tundev,
   "utun1234", "four-digit utun accepted, as the wrapper writes it")
check(ServerRoutes.parseSession(sessionText.replacingOccurrences(of: "tundev utun11", with: "tundev utun12345")) == nil,
      "five-digit utun rejected")
check(ServerRoutes.parseSession(sessionText.replacingOccurrences(of: "mode include", with: "mode both")) == nil,
      "bad mode rejected")
check(ServerRoutes.parseSession(sessionText.replacingOccurrences(of: "proxy_route 1\n", with: "")) == nil,
      "missing key rejected")
check(ServerRoutes.parseSession(sessionText + "vpnpid 1\n") == nil, "duplicate key rejected")
check(ServerRoutes.parseSession(sessionText.replacingOccurrences(of: "vpn_dns 172.17.192.154", with: "vpn_dns 172.17.192.1543")) == nil,
      "bad DNS address rejected")
eq(ServerRoutes.parseSession(sessionText.replacingOccurrences(of: "vpn_dns 172.17.192.154 172.17.193.64", with: "vpn_dns"))?.vpnDNS,
   [], "empty vpn_dns accepted")
check(ServerRoutes.parseSession(sessionText + "future_key x y\n") != nil, "unknown key ignored")
let sessionBase = sessionText.trimmingCharacters(in: .newlines)
eq(ps?.routeOwner, nil, "route_owner: absent (an older wrapper) -> nil")
eq(ServerRoutes.parseSession(sessionBase + "\nroute_owner up\n")?.routeOwner, true, "route_owner up")
let downSession = ServerRoutes.parseSession(sessionBase.replacingOccurrences(of: "dnsroute running", with: "dnsroute off")
                                            + "\nroute_owner down\n")
eq(downSession?.routeOwner, false, "route_owner down")
eq(downSession?.dnsroute, .off, "route_owner down with no domains: dnsroute stays off, a state of its own")
for bad in ["route_owner", "route_owner 1", "route_owner up down", "route_owner Up"] {
    check(ServerRoutes.parseSession(sessionBase + "\n" + bad + "\n") == nil, "route_owner: '\(bad)' rejected")
}
check(ServerRoutes.parseSession(sessionBase + "\nroute_owner up\nroute_owner up\n") == nil, "route_owner: duplicate rejected")

let routesText = """
anyway-server-routes 1
session 4242 utun11 include 1700000000
gateway 13.215.245.246
dns 172.17.192.154
dns invalid
domain amazon.com
domain amazon.com
inc4 10.0.0.0/8 overridden-by-list
exc4 52.84.0.0/15 dropped-include-mode
exc4 invalid dropped-include-mode
inc6 fd00::/8 dropped-include-mode
exc6 2600:1f00::/24 applied
exc6 2600:1f00::/24 overridden-by-list
inc4 10.0.0.0/33 applied
bogus line here
domain Bad;Name

"""
let pr = ServerRoutes.parseServerRoutes(routesText)
check(pr != nil, "server-routes file parses")
eq(pr?.session, ServerRoutesReport.Session(vpnpid: 4242, tundev: "utun11", mode: .include, epoch: 1700000000), "session line")
eq(pr?.gateway, "13.215.245.246", "gateway")
eq(pr?.dns, ["172.17.192.154", "invalid"], "dns lines, 'invalid' kept")
eq(pr?.domains, ["amazon.com"], "domain lines, a domain pushed twice listed once")
eq(pr?.entries.count, 5, "five good entry lines")
eq(pr?.entries.first, ServerRoutesReport.Entry(kind: .inc4, range: "10.0.0.0/8", status: .overriddenByList), "first entry")
eq(pr?.entries[2].isValid, false, "'invalid' range kept as an invalid row")
eq(pr?.badLines, 4, "bad lines counted and skipped")
check(ServerRoutes.parseServerRoutes("anyway-server-routes 2\nsession 1 utun1 exclude 1\n") == nil, "unknown routes version rejected")
eq(ServerRoutes.parseServerRoutes("anyway-server-routes 1\nsession 1 utun1234 include 1\n")?.session.tundev, "utun1234",
   "four-digit utun in server-routes accepted")
check(ServerRoutes.parseServerRoutes("anyway-server-routes 1\ngateway 1.2.3.4\n") == nil, "missing session line rejected")

// The loaders against a fixture this user owns.
let fm = FileManager.default
let sessionPath = scratch + "/" + ServerRoutes.sessionFile
let routesPath = scratch + "/" + ServerRoutes.serverRoutesFile
try? fm.createDirectory(atPath: scratch, withIntermediateDirectories: true)
try? fm.removeItem(atPath: sessionPath)
try? fm.removeItem(atPath: routesPath)
fm.createFile(atPath: sessionPath, contents: Data(sessionText.utf8), attributes: [.posixPermissions: 0o644])
eq(ServerRoutes.loadSession(dir: scratch, expectedOwner: getuid()), ps, "loadSession reads an owned 0644 fixture")
check(ServerRoutes.loadSession(dir: scratch, expectedOwner: getuid() == 0 ? 1 : 0) == nil, "loadSession refuses another owner")
try? fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: sessionPath)
check(ServerRoutes.loadSession(dir: scratch, expectedOwner: getuid()) == nil, "loadSession refuses a world-writable file")
try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sessionPath)
try? fm.createSymbolicLink(atPath: routesPath, withDestinationPath: sessionPath)
check(ServerRoutes.loadServerRoutes(dir: scratch, expectedOwner: getuid()) == nil, "loader refuses a symlink")
try? fm.removeItem(atPath: routesPath)
fm.createFile(atPath: routesPath, contents: Data(routesText.utf8), attributes: [.posixPermissions: 0o644])
eq(ServerRoutes.loadServerRoutes(dir: scratch, expectedOwner: getuid())?.entries.count, 5, "loadServerRoutes reads a fixture")
fm.createFile(atPath: sessionPath, contents: Data(repeating: 0x41, count: ServerRoutes.maxSessionBytes + 1),
              attributes: [.posixPermissions: 0o644])
check(ServerRoutes.loadSession(dir: scratch, expectedOwner: getuid()) == nil, "loadSession refuses a file over 4 KiB")
check(ServerRoutes.loadSession(dir: scratch + "/missing", expectedOwner: getuid()) == nil, "missing file -> nil")
try? fm.removeItem(atPath: sessionPath)
try? fm.removeItem(atPath: routesPath)

// ── Connect payload ──────────────────────────────────────────────────────────
print("== SplitPayload ==")
let fakeDNS: [String: [String]] = ["zoom.us": ["3.7.35.1", "3.7.35.2"], "wiki.corp.example": ["10.1.1.1"]]
var resolved: [String] = []
let resolver: (String) -> [String] = { n in resolved.append(n); return fakeDNS[n] ?? [] }
var prof = Profile()
prof.lanAccess.manualExceptionRoutes = ["192.168.50.0/24", "zoom.us", "*.cdn.example", "nowhere.example",
                                        "bad..entry", "1.2.3.4", "192.168.50.7/24"]
prof.lanAccess.includeRoutes = ["10.0.0.0/8", "wiki.corp.example", "*.corp.example"]

resolved = []
let ex = SplitPayloadBuilder.build(profile: prof, supportCurrent: true, resolve: resolver)
eq(ex.mode, .exclude, "default mode is Exclude")
eq(ex.routes, ["192.168.50.0/24", "3.7.35.1/32", "3.7.35.2/32", "1.2.3.4/32"], "Exclude routes: CIDRs plus resolved /32s, deduped in order")
eq(ex.domains, ["zoom.us", "cdn.example", "nowhere.example"], "Exclude domains with current support")
eq(resolved, ["zoom.us", "nowhere.example"], "wildcard entry not resolved")
check(ex.notes.contains("skipped invalid entry 'bad..entry'"), "invalid entry skipped with a note")
check(ex.notes.contains("resolved zoom.us -> 3.7.35.1, 3.7.35.2"), "resolve note as today")
check(ex.notes.contains("could not resolve 'nowhere.example' — skipped"), "unresolvable note as today")
check(!ex.notes.contains { $0.hasPrefix("domain routing needs") }, "no outdated note with current support")
eq(ex.localProxy, false, "proxy off by default")

let exOld = SplitPayloadBuilder.build(profile: prof, supportCurrent: false, resolve: resolver)
eq(exOld.domains, [], "outdated support: no domains")
eq(exOld.routes, ex.routes, "outdated support: same routes as today")
check(exOld.notes.contains("domain routing needs updated privileged files; using connect-time lookups only"),
      "outdated support note")

var incProf = prof
incProf.lanAccess.splitMode = .include
incProf.lanAccess.localProxy.enabled = true
resolved = []
let inc = SplitPayloadBuilder.build(profile: incProf, supportCurrent: true, resolve: resolver)
eq(inc.mode, .include, "Include mode")
eq(inc.routes, ["10.0.0.0/8"], "Include routes from the Include list only")
eq(inc.domains, ["wiki.corp.example", "corp.example"], "Include domains, wildcard normalised")
eq(resolved, [], "Include resolves nothing before connect")
eq(inc.localProxy, true, "localProxy carried")

var big = Profile()
big.lanAccess.manualExceptionRoutes = (0..<600).map { "10.\($0 / 256).\($0 % 256).0/24" }
    + (0..<300).map { "*.d\($0).example" }
let bp = SplitPayloadBuilder.build(profile: big, supportCurrent: true, resolve: { _ in [] })
eq(bp.routes.count, 512, "routes cut to 512")
eq(bp.routes.first, "10.0.0.0/24", "cut keeps list order")
eq(bp.domains.count, 256, "domains cut to 256")
check(bp.notes.contains { $0.contains("limit of 512") } && bp.notes.contains { $0.contains("limit of 256") },
      "limit notes")

// ── Live updates ─────────────────────────────────────────────────────────────
print("== Live split ==")
eq(ex.hostRoutes, ["zoom.us": ["3.7.35.1/32", "3.7.35.2/32"]],
   "build(): hostRoutes holds resolved plain names only (not the wildcard, not the unresolvable one)")
eq(inc.hostRoutes, [:], "build(): Include mode has no hostRoutes")
let snapshot = ex.hostRoutes
// Unchanged list: the live payload is what connect sent.
let same = SplitPayloadBuilder.buildLive(profile: prof, hostRoutes: snapshot)
eq(same.routes, ex.routes, "buildLive: unchanged list -> connect's routes")
eq(same.domains, ex.domains, "buildLive: unchanged list -> connect's domains")
eq(same.hostRoutes, snapshot, "buildLive: snapshot of a still-listed host name kept")
// Remove zoom.us, add 1.1.1.1 and a new host name.
var edited = prof
edited.lanAccess.manualExceptionRoutes = ["192.168.50.0/24", "*.cdn.example", "1.2.3.4", "1.1.1.1", "new.example"]
let edLive = SplitPayloadBuilder.buildLive(profile: edited, hostRoutes: snapshot)
eq(edLive.routes, ["192.168.50.0/24", "1.2.3.4/32", "1.1.1.1/32"], "buildLive: removed host name's /32s dropped, new address added")
eq(edLive.domains, ["cdn.example", "new.example"], "buildLive: added host name sent as a domain only")
eq(edLive.hostRoutes, [:], "buildLive: no snapshot for a removed or new host name")
check(!edLive.notes.contains { $0.hasPrefix("resolved") || $0.hasPrefix("could not resolve") },
      "buildLive: no lookup notes")
// Re-adding a host name removed earlier brings its connect-time /32s back.
var readd = edited
readd.lanAccess.manualExceptionRoutes.append("zoom.us")
eq(SplitPayloadBuilder.buildLive(profile: readd, hostRoutes: snapshot).routes,
   ["192.168.50.0/24", "1.2.3.4/32", "1.1.1.1/32", "3.7.35.1/32", "3.7.35.2/32"],
   "buildLive: a re-added host name gets its snapshot back")
// Domains are sent even where build() would leave them out.
eq(SplitPayloadBuilder.buildLive(profile: prof, hostRoutes: [:]).domains, ex.domains,
   "buildLive: domains always sent (build() with outdated support leaves them out)")
let incLive = SplitPayloadBuilder.buildLive(profile: incProf, hostRoutes: snapshot)
eq(incLive.routes, inc.routes, "buildLive Include: routes as build()")
eq(incLive.domains, inc.domains, "buildLive Include: domains as build()")
eq(incLive.localProxy, true, "buildLive Include: proxy carried")
let bigLive = SplitPayloadBuilder.buildLive(profile: big, hostRoutes: [:])
eq(bigLive.routes.count, 512, "buildLive: routes cut to 512")
eq(bigLive.domains.count, 256, "buildLive: domains cut to 256")
// buildLive takes no resolver at all; a resolver handed to build() for the same
// profile is the only way a lookup can happen.
resolved = []
_ = SplitPayloadBuilder.buildLive(profile: edited, hostRoutes: snapshot)
eq(resolved, [], "buildLive: never resolves")

// decide()
prof.id = "p-live"
let record = LiveSplit.Record(profileID: prof.id, mode: .exclude, hostRoutes: snapshot,
                              routes: ex.routes, domains: ex.domains, localProxy: false)
func decideEx(_ p: Profile?, record r: LiveSplit.Record? = record, session: SplitMode? = .exclude,
              support: Bool = true, transport: Bool = true) -> LiveSplit.Decision {
    LiveSplit.decide(record: r, sessionMode: session, profile: p, supportCurrent: support, transportLive: transport)
}
eq(decideEx(prof, session: nil), .none, "decide: no session -> none")
eq(decideEx(prof, record: nil), .notice(LiveSplit.noRecordText), "decide: no record -> before-live-updates notice")
eq(LiveSplit.noRecordText, "This session started before live updates; changes take effect when you reconnect.",
   "no-record text")
eq(decideEx(nil), .none, "decide: profile deleted -> none")
eq(decideEx(incProf), .notice("Connected in Exclude mode. Switching to Include takes effect when you reconnect."),
   "decide: mode switch -> notice naming both modes")
eq(decideEx(prof, session: .include),
   .notice("Connected in Include mode. Switching to Exclude takes effect when you reconnect."),
   "decide: mode switch the other way")
eq(decideEx(edited, support: false), .notice(LiveSplit.needsUpdateText), "decide: outdated support -> notice")
eq(decideEx(edited, transport: false), .notice(LiveSplit.noTransportText), "decide: no privileged path -> notice")
eq(decideEx(prof), .none, "decide: unchanged payload -> none")
var editedID = edited
editedID.id = prof.id
eq(decideEx(editedID), .apply(SplitPayloadBuilder.buildLive(profile: editedID, hostRoutes: snapshot)),
   "decide: list edit -> apply the live payload")
var proxyOnly = prof
proxyOnly.lanAccess.localProxy.enabled = true
if case .apply(let p) = decideEx(proxyOnly) {
    eq(p.routes, ex.routes, "decide: proxy-only change keeps the routes")
    eq(p.localProxy, true, "decide: proxy-only change -> apply with proxy on")
} else {
    check(false, "decide: proxy-only change -> apply")
}
// Include list edits in an Include session.
let incRecord = LiveSplit.Record(profileID: prof.id, mode: .include, hostRoutes: [:],
                                 routes: inc.routes, domains: inc.domains, localProxy: true)
eq(decideEx(incProf, record: incRecord, session: .include), .none, "decide Include: unchanged -> none")
var incEdited = incProf
incEdited.lanAccess.includeRoutes = ["10.0.0.0/8", "172.16.0.0/12"]
if case .apply(let p) = decideEx(incEdited, record: incRecord, session: .include) {
    eq(p.routes, ["10.0.0.0/8", "172.16.0.0/12"], "decide Include: edited routes")
    eq(p.domains, [], "decide Include: removed domains")
} else {
    check(false, "decide Include: edit -> apply")
}
check(LiveSplit.failedText("no live session").hasPrefix("⚠ Couldn't apply the change to the running VPN: no live session."),
      "failed text")
eq(LiveSplit.failedText("live updates need updated support files. Click Update in Settings ▸ General."),
   "⚠ Couldn't apply the change to the running VPN: live updates need updated support files."
   + " Click Update in Settings ▸ General. It takes effect when you reconnect.",
   "failed text: a refusal sentence keeps one full stop")
// The applied note after an update that added a domain carries the open-connections
// hint; any other successful update gets the plain note.
do {
    let rec = LiveSplit.Record(profileID: "p", mode: .include, hostRoutes: [:], routes: ["10.0.0.0/8"],
                               domains: ["corp.example"], localProxy: false)
    func pl(_ routes: [String], _ domains: [String]) -> SplitPayload {
        SplitPayload(mode: .include, routes: routes, domains: domains, localProxy: false, notes: [])
    }
    check(LiveSplit.addsDomain(pl(["10.0.0.0/8"], ["corp.example", "github.com"]), record: rec),
          "hint: a domain added -> addsDomain")
    check(!LiveSplit.addsDomain(pl(["10.0.0.0/8"], []), record: rec), "hint: a domain removed -> no addsDomain")
    check(!LiveSplit.addsDomain(pl(["10.0.0.0/8", "52.1.0.0/16"], ["corp.example"]), record: rec),
          "hint: only a route added -> no addsDomain")
    check(!LiveSplit.addsDomain(pl(["10.0.0.0/8"], ["corp.example"]), record: rec),
          "hint: the same list (a forced resend) -> no addsDomain")
    check(LiveSplit.addsDomain(pl([], ["corp.example"]), record: nil), "hint: no record yet, a domain -> addsDomain")
    eq(LiveSplit.appliedText(addedDomain: false), "✓ Applied to the connected VPN.", "hint: not after other updates")
    eq(LiveSplit.appliedText(addedDomain: true),
       "✓ Applied to the connected VPN. Connections already open keep their current path. If a site still goes "
       + "direct, reload the page. In Chrome, also use Flush socket pools in chrome://net-internals/#sockets "
       + "and Clear host cache in chrome://net-internals/#dns.",
       "hint: the note after a domain add")
    check(LiveSplit.isAppliedText(LiveSplit.appliedText(addedDomain: true))
          && LiveSplit.isAppliedText(LiveSplit.appliedText), "hint: both forms count as applied (kept while unchanged)")
    check(!LiveSplit.isAppliedText(LiveSplit.failedText("x")), "hint: a failure is not an applied note")
}
// The sudo helper's status: the wrapper's codes as they are, a die() by its line.
let helperLog = "[anyway] live update: 1 routes, 0 domains, proxy off\n"
    + "anyway-root-helper: Live updates need updated support files. Click Update in Settings ▸ General.\n"
eq(LiveSplit.helperText(status: 2, appendedLog: helperLog),
   "Live updates need updated support files. Click Update in Settings ▸ General.",
   "helper text: die line without its prefix")
eq(LiveSplit.helperText(status: 1, appendedLog: "sudo: a password is required\n"),
   "sudo: a password is required", "helper text: sudo's own line")
eq(LiveSplit.helperText(status: 2, appendedLog: ""), "failed (status 2)", "helper text: no line")
eq(LiveSplit.helperText(status: 11, appendedLog: helperLog), "mode change needs a reconnect",
   "helper text: a wrapper code ignores the log")
eq(LiveSplit.helperText(status: 0, appendedLog: ""), "applied", "helper text: applied")
eq(LiveSplit.helperText(status: 15, appendedLog: helperLog), "domain routing isn't running",
   "helper text: exit 15 is the wrapper's")
eq(LiveSplit.helperText(status: 16, appendedLog: helperLog), "no physical network path was found",
   "helper text: exit 16 is the wrapper's")
eq(LiveSplitExit.text(status: 17), "the route owner didn't confirm the change", "exit 17 text")
eq(LiveSplit.helperText(status: 17, appendedLog: helperLog), "the route owner didn't confirm the change",
   "helper text: exit 17 is the wrapper's")
eq(LiveSplit.helperText(status: 18, appendedLog: ""), "failed (status 18)", "helper text: 18 is not a wrapper code")
for st: Int32 in [10, 12, 14, 17] {
    check(LiveSplit.worthRetrying(LiveSplitExit.text(status: st)), "retry: exit \(st) is worth one more try")
}
for st: Int32 in [0, 1, 2, 11, 13, 15, 16] {
    check(!LiveSplit.worthRetrying(LiveSplitExit.text(status: st)), "retry: exit \(st) is not")
}
check(!LiveSplit.worthRetrying("live updates need updated support files. Click Update in Settings ▸ General."),
      "retry: a gate refusal is not")
// force: the same list again, for the resend that restarts a lost route owner.
eq(LiveSplit.decide(record: record, sessionMode: .exclude, profile: prof, supportCurrent: true,
                    transportLive: true, force: true),
   .apply(SplitPayloadBuilder.buildLive(profile: prof, hostRoutes: snapshot)),
   "decide(force:): unchanged list -> apply the same payload")
eq(LiveSplit.decide(record: record, sessionMode: .exclude, profile: prof, supportCurrent: false,
                    transportLive: true, force: true),
   .notice(LiveSplit.needsUpdateText), "decide(force:): the gates still apply")
eq(LiveSplit.decide(record: record, sessionMode: nil, profile: prof, supportCurrent: true,
                    transportLive: true, force: true),
   .none, "decide(force:): no session -> none")
// A record written before the route owner existed has no routeOwner and still decodes.
let oldRecordJSON = #"{"profileID":"p-old","mode":"exclude","hostRoutes":{"zoom.us":["3.7.35.1/32"]},"#
    + #""routes":["3.7.35.1/32"],"domains":["zoom.us"],"localProxy":false}"#
let oldRecord = try? JSONDecoder().decode(LiveSplit.Record.self, from: Data(oldRecordJSON.utf8))
eq(oldRecord?.profileID, "p-old", "Record: old JSON without routeOwner decodes")
eq(oldRecord?.routeOwner, nil, "Record: old JSON -> routeOwner nil")
eq(record.routeOwner, nil, "Record: routeOwner defaults to nil")

// Record file
let livePath = scratch + "/split-live-test.json"
unlink(livePath)
check(record.save(path: livePath), "Record.save")
eq(LiveSplit.Record.load(path: livePath), record, "Record save/load round trip")
let liveMode = (try? fm.attributesOfItem(atPath: livePath))?[.posixPermissions] as? NSNumber
eq(liveMode?.intValue, 0o600, "Record file is 0600")
check(!fm.fileExists(atPath: livePath + ".tmp"), "no temporary file left behind")
check(LiveSplit.Record.load(path: scratch + "/no-such-live.json") == nil, "Record.load: missing file -> nil")
try? Data(repeating: 0x20, count: LiveSplit.maxRecordBytes + 1).write(to: URL(fileURLWithPath: livePath))
check(LiveSplit.Record.load(path: livePath) == nil, "Record.load: file over 1 MiB -> nil")
try? Data("{not json".utf8).write(to: URL(fileURLWithPath: livePath))
check(LiveSplit.Record.load(path: livePath) == nil, "Record.load: undecodable -> nil")
let liveLink = scratch + "/split-live-link.json"
unlink(liveLink)
check(record.save(path: livePath), "Record.save over an existing file")
symlink(livePath, liveLink)
check(LiveSplit.Record.load(path: liveLink) == nil, "Record.load: symlink -> nil")
unlink(liveLink)
var ownerRecord = record
ownerRecord.routeOwner = true
check(ownerRecord.save(path: livePath), "Record.save with routeOwner")
eq(LiveSplit.Record.load(path: livePath)?.routeOwner, true, "Record: routeOwner round trip")
unlink(livePath)

// ── LiveSplitScheduler ───────────────────────────────────────────────────────
print("== LiveSplitScheduler ==")
/// A clock the test moves by hand: schedule() records (due time, block), advance()
/// runs every due block in time order, cancel removes one.
final class FakeClock {
    private(set) var now: TimeInterval = 0
    private var nextID = 0
    private var items: [(id: Int, at: TimeInterval, block: () -> Void)] = []
    var waiting: Int { items.count }
    func schedule(_ delay: TimeInterval, _ block: @escaping () -> Void) -> (() -> Void) {
        nextID += 1
        let id = nextID
        items.append((id, now + delay, block))
        return { [weak self] in self?.items.removeAll { $0.id == id } }
    }
    func advance(_ dt: TimeInterval) {
        let end = now + dt
        while let i = items.indices.filter({ items[$0].at <= end + 1e-9 })
                .min(by: { items[$0].at < items[$1].at }) {
            let item = items.remove(at: i)
            now = item.at
            item.block()
        }
        now = end
    }
}
/// A scheduler on a FakeClock whose evaluations are recorded. With `hold`, an
/// evaluation's done is kept for the test to call; otherwise it answers `retry` at once.
final class SchedProbe {
    let clock = FakeClock()
    var evals: [(at: TimeInterval, force: Bool)] = []
    var held: [(Bool) -> Void] = []
    var hold = false
    var retry = false
    lazy var s = LiveSplitScheduler(
        schedule: { [unowned self] d, b in self.clock.schedule(d, b) },
        evaluate: { [unowned self] force, done in
            self.evals.append((self.clock.now, force))
            if self.hold { self.held.append(done) } else { done(self.retry) }
        })
    func poll(ready: Bool, disconnected: Bool = false, ownerLost: Bool = false, session: Int32? = nil) {
        s.refreshed(ready: ready, disconnected: disconnected, ownerLost: ownerLost, session: session)
    }
    func near(_ a: TimeInterval, _ b: TimeInterval) -> Bool { abs(a - b) < 1e-6 }
}
do {
    // Connected before the wrapper wrote the session file: the evaluation then found no
    // session, so the file appearing evaluates again, once.
    let p = SchedProbe()
    p.poll(ready: true)
    p.clock.advance(1.5)
    eq(p.evals.count, 1, "scheduler: connected, no session file yet -> the usual evaluation")
    p.poll(ready: true)
    p.clock.advance(3)
    eq(p.evals.count, 1, "scheduler: still no session file -> nothing more")
    p.poll(ready: true, session: 4242)
    p.clock.advance(1.5)
    eq(p.evals.count, 2, "scheduler: the session file appears -> evaluated again")
    p.poll(ready: true, session: 4242)
    p.clock.advance(5)
    eq(p.evals.count, 2, "scheduler: the same session on later polls -> nothing more")
    p.poll(ready: false, disconnected: true)
    p.poll(ready: true, session: 4242)
    p.clock.advance(1.5)
    eq(p.evals.count, 3, "scheduler: a reconnect counts again (one evaluation, not two)")
    p.poll(ready: true, session: 5151)
    p.clock.advance(1.5)
    eq(p.evals.count, 4, "scheduler: a new tunnel's session file -> evaluated")
}
do {
    // A completed connect: ready false -> true, evaluated once 1 s later.
    let p = SchedProbe()
    p.poll(ready: false)
    p.clock.advance(5)
    eq(p.evals.count, 0, "scheduler: not ready -> nothing")
    p.poll(ready: true)
    p.clock.advance(0.99)
    eq(p.evals.count, 0, "scheduler: connect complete -> nothing before 1 s")
    p.clock.advance(0.02)
    eq(p.evals.count, 1, "scheduler: connect complete -> one evaluation at 1 s")
    check(p.evals.first.map { p.near($0.at, 6) && !$0.force } ?? false, "scheduler: connect evaluation is not forced")
    p.poll(ready: true)
    p.clock.advance(5)
    eq(p.evals.count, 1, "scheduler: ready true -> true does nothing")
    // Busy (connected, ready false) and then ready: the edge fires again, once.
    p.poll(ready: false)
    p.clock.advance(3)
    eq(p.evals.count, 1, "scheduler: busy -> nothing")
    p.poll(ready: true)
    p.poll(ready: true)
    p.clock.advance(1.01)
    eq(p.evals.count, 2, "scheduler: busy then ready -> one evaluation")
    p.clock.advance(10)
    eq(p.evals.count, 2, "scheduler: and no more")
}
do {
    // Three changes 0.3 s apart: one evaluation 1 s after the last.
    let p = SchedProbe()
    p.s.listChanged()
    p.clock.advance(0.3)
    p.s.listChanged()
    p.clock.advance(0.3)
    p.s.listChanged()
    p.clock.advance(0.99)
    eq(p.evals.count, 0, "scheduler: debounce -> nothing before 1 s after the last change")
    p.clock.advance(0.02)
    eq(p.evals.count, 1, "scheduler: debounce of three changes -> one evaluation")
    check(p.evals.first.map { p.near($0.at, 1.6) } ?? false, "scheduler: debounce -> at 1 s after the last change")
    eq(p.clock.waiting, 0, "scheduler: debounce -> no timer left")
}
do {
    // Changes during an evaluation: exactly one more, after it.
    let p = SchedProbe()
    p.hold = true
    p.s.listChanged()
    p.clock.advance(1.01)
    eq(p.evals.count, 1, "scheduler: in flight -> one evaluation running")
    p.s.listChanged()
    p.clock.advance(1.5)
    p.s.listChanged()
    p.clock.advance(3)
    eq(p.evals.count, 1, "scheduler: changes during an evaluation wait for it")
    p.held.removeFirst()(false)
    p.clock.advance(0.99)
    eq(p.evals.count, 1, "scheduler: the next one waits the debounce after the first ends")
    p.clock.advance(0.02)
    eq(p.evals.count, 2, "scheduler: change during an evaluation -> exactly one more")
    p.held.removeFirst()(false)
    p.clock.advance(10)
    eq(p.evals.count, 2, "scheduler: and no third")
}
do {
    // The single retry.
    let p = SchedProbe()
    p.retry = true
    p.poll(ready: true)
    p.clock.advance(1.01)
    eq(p.evals.count, 1, "scheduler: first evaluation asks for a retry")
    p.clock.advance(4.9)
    eq(p.evals.count, 1, "scheduler: retry -> nothing before 5 s")
    p.clock.advance(0.2)
    eq(p.evals.count, 2, "scheduler: retry -> one more after 5 s")
    p.clock.advance(20)
    eq(p.evals.count, 2, "scheduler: a second retry request -> none")
    // A fresh change gives the result its retry again.
    p.s.listChanged()
    p.clock.advance(1.01)
    eq(p.evals.count, 3, "scheduler: listChanged -> evaluation")
    p.clock.advance(5.1)
    eq(p.evals.count, 4, "scheduler: listChanged resets the retry")
    p.clock.advance(20)
    eq(p.evals.count, 4, "scheduler: still only one retry per change")
}
do {
    // A retry only while ready.
    let p = SchedProbe()
    p.hold = true
    p.poll(ready: true)
    p.clock.advance(1.01)
    p.poll(ready: false)
    p.held.removeFirst()(true)
    p.clock.advance(20)
    eq(p.evals.count, 1, "scheduler: retry -> none once no longer ready")
}
do {
    // A disconnect cancels a waiting evaluation and a pending one.
    let p = SchedProbe()
    p.s.listChanged()
    p.clock.advance(0.5)
    p.poll(ready: false, disconnected: true)
    p.clock.advance(5)
    eq(p.evals.count, 0, "scheduler: disconnect cancels the waiting evaluation")
    eq(p.clock.waiting, 0, "scheduler: disconnect leaves no timer")
    p.hold = true
    p.s.listChanged()
    p.clock.advance(1.01)
    p.s.listChanged()
    p.clock.advance(1.01)
    p.poll(ready: false, disconnected: true)
    p.held.removeFirst()(false)
    p.clock.advance(5)
    eq(p.evals.count, 1, "scheduler: disconnect drops a change that waited for the running evaluation")
}
do {
    // A lost route owner: one forced evaluation per loss.
    let p = SchedProbe()
    p.poll(ready: true)
    p.clock.advance(1.01)
    eq(p.evals.count, 1, "scheduler owner: connect evaluation")
    p.poll(ready: true, ownerLost: true)
    p.clock.advance(1.01)
    eq(p.evals.count, 2, "scheduler owner: lost -> one evaluation")
    eq(p.evals.last?.force, true, "scheduler owner: that evaluation is forced")
    for _ in 0..<4 {
        p.poll(ready: true, ownerLost: true)
        p.clock.advance(2)
    }
    eq(p.evals.count, 2, "scheduler owner: still lost -> not repeated")
    p.poll(ready: true, ownerLost: false)
    p.clock.advance(2)
    eq(p.evals.count, 2, "scheduler owner: seen running again -> nothing to do")
    p.poll(ready: true, ownerLost: true)
    p.clock.advance(1.01)
    eq(p.evals.count, 3, "scheduler owner: lost again after re-arming -> one more")
    eq(p.evals.last?.force, true, "scheduler owner: forced again")
    // A plain change during the wait keeps the resend forced.
    p.poll(ready: true, ownerLost: false)
    p.poll(ready: true, ownerLost: true)
    p.clock.advance(0.5)
    p.s.listChanged()
    p.clock.advance(1.01)
    eq(p.evals.count, 4, "scheduler owner: a change during the wait -> one evaluation")
    eq(p.evals.last?.force, true, "scheduler owner: and it stays forced")
}
do {
    // Lost while not ready: waits for ready, then one forced evaluation (the
    // connect-complete one merged into it).
    let p = SchedProbe()
    p.poll(ready: false, ownerLost: true)
    p.clock.advance(5)
    eq(p.evals.count, 0, "scheduler owner: lost while busy -> nothing yet")
    p.poll(ready: true, ownerLost: true)
    p.clock.advance(1.01)
    eq(p.evals.count, 1, "scheduler owner: ready and lost -> one evaluation")
    eq(p.evals.first?.force, true, "scheduler owner: forced")
    p.clock.advance(10)
    eq(p.evals.count, 1, "scheduler owner: and only one")
}
do {
    // The retry of a forced evaluation is forced too, or it would find nothing to send.
    let p = SchedProbe()
    p.retry = true
    p.poll(ready: true, ownerLost: true)
    p.clock.advance(1.01)
    p.clock.advance(5.1)
    eq(p.evals.map { $0.force }, [true, true], "scheduler owner: forced evaluation's retry is forced")
    p.clock.advance(20)
    eq(p.evals.count, 2, "scheduler owner: one retry only")
}

// ── RouteOwnerProbe ──────────────────────────────────────────────────────────
print("== RouteOwnerProbe ==")
do {
    let dir = scratch + "/probe"
    try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let pidPath = dir + "/" + RouteOwnerProbe.pidFile
    func writePID(_ text: String) {
        unlink(pidPath)
        try? Data(text.utf8).write(to: URL(fileURLWithPath: pidPath))
    }
    unlink(pidPath)
    check(!RouteOwnerProbe.alive(dir: dir, name: "a"), "probe: missing pid file -> not running")
    writePID("hello\n")
    check(!RouteOwnerProbe.alive(dir: dir, name: "a"), "probe: garbage -> not running")
    writePID("")
    check(!RouteOwnerProbe.alive(dir: dir, name: "a"), "probe: empty file -> not running")
    writePID("\(getpid())\n")
    check(RouteOwnerProbe.alive(dir: dir, name: "a"), "probe: own pid, name 'a' -> running")
    check(!RouteOwnerProbe.alive(dir: dir, name: "anyway-dnsroute"),
          "probe: own pid under another name -> not running (a reused pid)")
    check(!RouteOwnerProbe.alive(dir: dir), "probe: defaults (anyway-dnsroute) -> not this harness")
    writePID("1\n")
    check(!RouteOwnerProbe.alive(dir: dir, name: "launchd"), "probe: pid 1 -> refused")
    writePID("100000\n")
    check(!RouteOwnerProbe.alive(dir: dir, name: "a"), "probe: pid above 99999 -> refused")
    writePID(String(repeating: " ", count: 64) + "\(getpid())\n")
    check(!RouteOwnerProbe.alive(dir: dir, name: "a"), "probe: file over 64 bytes -> refused")
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try? child.run()
    child.waitUntilExit()
    writePID("\(child.processIdentifier)\n")
    check(!RouteOwnerProbe.alive(dir: dir, name: "true"), "probe: a reaped child's pid -> not running")
    let real = dir + "/real.pid"
    unlink(pidPath)
    unlink(real)
    try? Data("\(getpid())\n".utf8).write(to: URL(fileURLWithPath: real))
    symlink(real, pidPath)
    check(!RouteOwnerProbe.alive(dir: dir, name: "a"), "probe: symlinked pid file -> refused")
    unlink(pidPath)
    unlink(real)
    mkdir(pidPath, 0o755)
    check(!RouteOwnerProbe.alive(dir: dir, name: "a"), "probe: a directory -> refused")
    rmdir(pidPath)

    // A crashed owner's pid reused by another root process. proc_name gives nothing
    // for it and kill(pid, 0) says EPERM, which used to read as "alive"; p_comm from
    // sysctl names it. The harness runs unprivileged, so any root daemon stands in.
    let ps = Process()
    ps.executableURL = URL(fileURLWithPath: "/bin/ps")
    ps.arguments = ["-axo", "pid=,uid=,ucomm="]
    let psOut = Pipe()
    ps.standardOutput = psOut
    try? ps.run()
    let psText = String(decoding: psOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    ps.waitUntilExit()
    var rootProc: [String]?
    for line in psText.split(separator: "\n") {
        let f: [String] = line.split(separator: " ").map(String.init)
        guard f.count == 3, f[1] == "0", let v = Int32(f[0]), v >= 2, v <= 99999 else { continue }
        guard f[2] != "anyway-dnsroute", f[2].utf8.count < 16 else { continue }
        rootProc = f
        break
    }
    if let f = rootProc, let rpid = Int32(f[0]) {
        var nameBuf = [CChar](repeating: 0, count: 64)
        check(proc_name(rpid, &nameBuf, UInt32(nameBuf.count)) <= 0 && kill(rpid, 0) != 0 && errno == EPERM,
              "probe: a root process (pid \(rpid)) hides its name from proc_name and answers EPERM")
        eq(RouteOwnerProbe.processName(rpid), String(f[2]), "probe: sysctl p_comm names a root process")
        writePID("\(rpid)\n")
        check(!RouteOwnerProbe.alive(dir: dir), "probe: a pid reused by another root process -> not running")
        check(RouteOwnerProbe.alive(dir: dir, name: String(f[2])), "probe: the same pid under its own name -> running")
    } else {
        check(false, "probe: found a root process to stand in for a reused pid")
    }
    eq(RouteOwnerProbe.processName(getpid()), "a", "probe: p_comm of this harness")
    eq(RouteOwnerProbe.processName(child.processIdentifier), nil, "probe: no process -> no name")
    writePID("\(getpid())\n")
    check(RouteOwnerProbe.alive(dir: dir, name: "a"), "probe: own pid still running")
    unlink(pidPath)
    rmdir(dir)
}

// ── anyway-dnsroute ──────────────────────────────────────────────────────────
// Everything below runs the forwarder's own code with a recording route executor and
// a scripted upstream transport: no port 53, no /sbin/route, no dynamic store.
final class LogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    func count(_ needle: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return lines.filter { $0.contains(needle) }.count
    }
}
let drLogs = LogCollector()
DNSRouteLog.sink = { drLogs.add($0) }

let drConfKeys: [(String, String)] = [
    ("version", "2"), ("reason", "connect"), ("token", "17000000001234"), ("mode", "include"), ("tundev", "utun10"),
    ("vpnpid", "\(getpid())"), ("tun_addr", "192.168.207.69"), ("tun_subnet", "192.168.192.0/18"),
    ("vpn_gateway", "13.215.245.246"), ("vpn_dns", "172.17.192.154 172.17.193.64"), ("phys_if", "en0"),
    ("phys_gw", "10.0.1.1"), ("local_subnet", "10.0.1.0/24"), ("tunnel_ipv6", "0"), ("server_inc", "-"),
    ("routes", "-"), ("lan", "0"), ("proxy_route", "0"), ("domains", "corp.example amazon.dev"),
]
/// The good config with `over` applied: a nil value removes the key.
func drConf(_ over: [String: String?] = [:], extra: [String] = []) -> String {
    var lines: [String] = []
    for (k, v) in drConfKeys {
        if let o = over[k] { if let o { lines.append("\(k)=\(o)") } } else { lines.append("\(k)=\(v)") }
    }
    return (lines + extra).map { $0 + "\n" }.joined()
}
func drParse(_ text: String, alive: Bool = true) -> DNSRouteConfig? {
    try? DNSRouteConfig.parse(text, pidExists: { _ in alive })
}
func drErrKey(_ text: String, alive: Bool = true) -> String? {
    do { _ = try DNSRouteConfig.parse(text, pidExists: { _ in alive }); return nil }
    catch let e as DNSRouteConfig.ConfigError { return e.key }
    catch { return "?" }
}

print("== DNSRouteConfig ==")
do {
    let c = drParse(drConf())
    check(c != nil, "good dnsroute.conf parses")
    eq(c?.reason, .connect, "reason")
    eq(c?.token, "17000000001234", "token")
    eq(c?.mode, .include, "mode")
    eq(c?.vpnDNS, ["172.17.192.154", "172.17.193.64"], "vpn_dns list")
    eq(c?.domains, ["corp.example", "amazon.dev"], "domains list")
    eq(c?.tunnelIPv6, false, "tunnel_ipv6 0")
    eq(c?.vpnpid, getpid(), "vpnpid")
    check(c?.routes == [] && c?.serverInc == [] && c?.lan == false && c?.proxyRoute == false,
          "routes and server_inc '-' are none, lan and proxy_route 0")
    eq(DNSRouteConfig.keys, drConfKeys.map { $0.0 }, "the v2 key list, in order")
    for (k, _) in drConfKeys {
        eq(drErrKey(drConf([k: nil] as [String: String?])), k, "missing \(k) rejected, naming the key")
        eq(drErrKey(drConf(extra: ["\(k)=\(drConfKeys.first { $0.0 == k }!.1)"])), k, "duplicate \(k) rejected")
    }
    eq(drErrKey(drConf(extra: ["colour=blue"])), "line 20", "unknown key rejected")
    eq(drErrKey(drConf(extra: ["static_hosts=-"])), "line 20", "the v1 static_hosts key is unknown")
    eq(drErrKey(drConf(extra: ["no equals sign"])), "line 20", "line without '=' rejected")
    eq(drErrKey(drConf(extra: [""])), "line 20", "empty line rejected")
    let manyNets = { (n: Int) in (0..<n).map { "10.\($0 / 256).\($0 % 256).0/24" }.joined(separator: " ") }
    let bads: [(String, String)] = [
        ("version", "1"), ("version", "3"), ("reason", ""), ("reason", "Connect"), ("reason", "disconnect"),
        ("token", ""), ("token", "12a"), ("token", "-1"), ("token", String(repeating: "7", count: 25)),
        ("mode", "full"), ("mode", "Include"), ("tundev", "utun12345"), ("tundev", "en0"),
        ("tundev", "utun"), ("tundev", "utun1 "), ("vpnpid", "1"), ("vpnpid", "100000"), ("vpnpid", "12a"),
        ("vpnpid", "-5"), ("vpnpid", ""), ("tun_addr", "1.2.3"), ("tun_addr", "-"), ("tun_subnet", "10.0.0.0/33"),
        ("tun_subnet", "10.0.0.0"), ("vpn_gateway", "gw.example"), ("vpn_gateway", "-"), ("vpn_dns", ""),
        ("vpn_dns", "1.1.1.1 2.2.2.2 3.3.3.3 4.4.4.4"), ("vpn_dns", "1.1.1.300"), ("vpn_dns", "-"),
        ("vpn_dns", "1.1.1.1  2.2.2.2"),
        ("phys_if", "utun3"), ("phys_if", "ppp0"), ("phys_if", "ipsec0"), ("phys_if", "EN0"), ("phys_if", ""),
        ("phys_if", "en0;x"), ("phys_gw", "10.0.1"), ("local_subnet", "10.0.1.0"), ("local_subnet", ""),
        ("tunnel_ipv6", "2"), ("tunnel_ipv6", ""), ("domains", ""), ("domains", "Corp.example"),
        ("domains", "*.corp.example"), ("domains", "example"), ("domains", "corp.example."),
        ("domains", "- corp.example"), ("domains", "corp.example  amazon.dev"),
        ("domains", (0...256).map { "d\($0).example" }.joined(separator: " ")),
        ("server_inc", ""), ("server_inc", "10.43.0.0"), ("server_inc", "10.43.1.0/16"), ("server_inc", "10.0.0.0/33"),
        ("server_inc", "10.43.0.0/16  10.44.0.0/16"), ("server_inc", "- 10.43.0.0/16"), ("server_inc", "010.43.0.0/16"),
        ("server_inc", manyNets(4097)),
        ("routes", ""), ("routes", "198.51.100.7"), ("routes", "198.51.100.7/24"), ("routes", "1.2.3/32"),
        ("routes", "203.0.113.0/24  198.51.100.7/32"), ("routes", "- 203.0.113.0/24"), ("routes", "::1/128"),
        ("routes", manyNets(513)),
        ("lan", ""), ("lan", "2"), ("lan", "yes"), ("proxy_route", ""), ("proxy_route", "true"),
    ]
    for (k, v) in bads {
        eq(drErrKey(drConf([k: v])), k, "\(k)='\(v.count > 40 ? String(v.prefix(40)) + "…" : v)' rejected")
    }
    eq(drErrKey(drConf(), alive: false), "vpnpid", "vpnpid of a dead process rejected")
    eq(drErrKey(drConf(["mode": "exclude", "phys_gw": "-"])), "phys_gw", "phys_gw '-' rejected in exclude")
    let inc = drParse(drConf(["phys_gw": "-", "tun_subnet": "-", "local_subnet": "-"]))
    check(inc != nil && inc?.physGW == nil && inc?.tunSubnet == nil && inc?.localSubnet == nil,
          "'-' for phys_gw (include), tun_subnet and local_subnet")
    eq(drParse(drConf(["vpn_dns": "1.1.1.1 2.2.2.2 3.3.3.3"]))?.vpnDNS.count, 3, "three VPN DNS accepted")
    let none = drParse(drConf(["vpn_dns": "-", "domains": "-"]))
    check(none != nil && none?.vpnDNS == [] && none?.domains == [], "vpn_dns '-' accepted with domains '-'")
    eq(drParse(drConf(["domains": "-"]))?.domains, [], "domains '-' is none")
    for r in ["reconnect", "update"] {
        eq(drParse(drConf(["reason": r]))?.reason.rawValue, r, "reason \(r) accepted")
    }
    eq(drParse(drConf(["token": String(repeating: "9", count: 24)]))?.token.count, 24, "a 24-digit token accepted")
    eq(drParse(drConf(["routes": "203.0.113.0/24 198.51.100.7/32 0.0.0.0/0"]))?.routes,
       ["203.0.113.0/24", "198.51.100.7/32", "0.0.0.0/0"], "routes list, in order")
    eq(drParse(drConf(["routes": manyNets(512)]))?.routes.count, 512, "512 routes accepted")
    eq(drParse(drConf(["server_inc": manyNets(4096)]))?.serverInc.count, 4096, "4096 server includes accepted")
    eq(drParse(drConf(["domains": (0..<256).map { "d\($0).example" }.joined(separator: " ")]))?.domains.count, 256,
       "256 domains accepted")
    eq(drParse(drConf(["tundev": "utun1234", "tunnel_ipv6": "1", "mode": "exclude"]))?.tunnelIPv6, true,
       "utun1234, exclude, tunnel_ipv6 1 accepted")
    // What the owner is handed.
    let full = drParse(drConf(["mode": "exclude", "server_inc": "10.43.0.0/16", "routes": "203.0.113.0/24",
                               "lan": "1", "proxy_route": "1", "tundev": "utun11"]))
    eq(full?.context, RouteContext(mode: .exclude, tundev: "utun11", tunAddr: "192.168.207.69",
                                   tunSubnet: "192.168.192.0/18", vpnGateway: "13.215.245.246",
                                   vpnDNS: ["172.17.192.154", "172.17.193.64"], physIF: "en0", physGW: "10.0.1.1",
                                   localSubnet: "10.0.1.0/24", serverInc: ["10.43.0.0/16"]), "context")
    eq(full?.input, RouteInput(routes: ["203.0.113.0/24"], lan: true, proxyRoute: true,
                               domains: ["corp.example", "amazon.dev"]), "input")
    eq(full?.session, LedgerSession(vpnpid: getpid(), tundev: "utun11", mode: .exclude), "session")

    // load(): owner, mode, symlink, size, on files in the scratch directory.
    let path = scratch + "/dnsroute-test.conf"
    let link = scratch + "/dnsroute-link.conf"
    unlink(path); unlink(link)
    try? drConf().write(toFile: path, atomically: false, encoding: .utf8)
    func loadKey(_ p: String, owner: uid_t = getuid()) -> String? {
        do { _ = try DNSRouteConfig.load(path: p, expectedOwner: owner); return nil }
        catch let e as DNSRouteConfig.ConfigError { return e.key }
        catch { return "?" }
    }
    chmod(path, 0o644)
    eq(loadKey(path), "file", "load: mode 0644 rejected")
    chmod(path, 0o640)
    eq(loadKey(path), "file", "load: mode 0640 rejected")
    chmod(path, 0o600)
    eq(loadKey(path), nil, "load: 0600 owned by the expected user accepted")
    eq(loadKey(path, owner: getuid() == 0 ? 1 : 0), "file", "load: another owner rejected")
    symlink(path, link)
    eq(loadKey(link), "file", "load: symlink rejected")
    eq(loadKey(scratch + "/no-such.conf"), "file", "load: missing file rejected")
    // The wrapper and both privileged paths accept 256 domains of 253 bytes each.
    let longDomains = (0..<256).map { i -> String in
        String(format: "%03d", i) + String(repeating: "a", count: 60) + "." + String(repeating: "b", count: 63) + "."
            + String(repeating: "c", count: 63) + "." + String(repeating: "d", count: 61)
    }
    check(longDomains.allSatisfy { $0.utf8.count == 253 && SplitTunnelRules.isValidNormalizedDomain($0) },
          "load: test domains are 253-byte valid names")
    try? drConf(["domains": longDomains.joined(separator: " ")]).write(toFile: path, atomically: false, encoding: .utf8)
    chmod(path, 0o600)
    eq(try? DNSRouteConfig.load(path: path, expectedOwner: getuid()).domains.count, 256,
       "load: 256 domains of 253 bytes fit under the size cap")
    try? drConf(["domains": longDomains.joined(separator: " "),
                 "routes": (0..<512).map { "52.\($0 / 256).\($0 % 256).0/24" }.joined(separator: " "),
                 "server_inc": (0..<4096).map { "10.\($0 / 256).\($0 % 256).128/25" }.joined(separator: " ")])
        .write(toFile: path, atomically: false, encoding: .utf8)
    chmod(path, 0o600)
    eq(try? DNSRouteConfig.load(path: path, expectedOwner: getuid()).serverInc.count, 4096,
       "load: 256 long domains, 512 routes and 4096 server includes fit under the size cap")
    try? (drConf() + String(repeating: "#", count: DNSRouteConfig.maxBytes + 1024)).write(toFile: path, atomically: false, encoding: .utf8)
    chmod(path, 0o600)
    eq(loadKey(path), "file", "load: over the size cap rejected")
    unlink(path); unlink(link)
}

// ── UpstreamPolicy ──────────────────────────────────────────────────────────
print("== UpstreamPolicy ==")
/// A reply to `msg`'s question, with upstream ID 0x7777.
func drReply(_ msg: Data, rcode: Int = 0, ips: [[UInt8]] = [], cname: String? = nil, tc: Bool = false) -> Data {
    let q = queryOK([UInt8](msg))!
    var answers: [[UInt8]] = []
    var aOwner: [UInt8] = [0xc0, 0x0c]
    var body = wire(q.question.nameWire, be16(Int(q.question.type)), be16(Int(q.question.qclass)))
    if let cname {
        let rdataAt = 12 + body.count + 2 + 10
        answers.append(rr([0xc0, 0x0c], type: 5, rdata: name(cname)))
        aOwner = be16(0xc000 | rdataAt)
    }
    for ip in ips { answers.append(rr(aOwner, type: 1, rdata: ip)) }
    body += answers.flatMap { $0 }
    return Data(hdr(id: 0x7777, flags: 0x8180 | rcode | (tc ? 0x0200 : 0), an: answers.count) + body)
}
final class ScriptedTransport: UpstreamTransport, @unchecked Sendable {
    var script: [String: (Data) -> UpstreamOutcome] = [:]
    var calls: [(server: UpstreamServer, tcp: Bool, at: UInt64, deadline: DispatchTime)] = []
    var onCall: (() -> Void)?
    func exchange(_ msg: Data, server: UpstreamServer, tcp: Bool, deadline: DispatchTime) -> UpstreamOutcome {
        calls.append((server, tcp, DispatchTime.now().uptimeNanoseconds, deadline))
        onCall?()
        return script[server.address]?(msg) ?? .timeout
    }
}
let drQueryBytes = wire(hdr(id: 0x5151, flags: 0x0100), name("wiki.corp.example"), be16(1), be16(1))
let drQuery = queryOK(drQueryBytes)!
let drRaw = Data(drQueryBytes)
func drServers(_ n: Int) -> [UpstreamServer] { (0..<n).map { UpstreamServer(address: "10.9.9.\($0 + 1)", interface: "en0") } }
typealias Outcome = (Data) -> UpstreamOutcome
let oTimeout: Outcome = { _ in .timeout }
let oError: Outcome = { _ in .error(ECONNREFUSED) }
let oServFail: Outcome = { .reply(drReply($0, rcode: 2)) }
let oRefused: Outcome = { .reply(drReply($0, rcode: 5)) }
let oNX: Outcome = { .reply(drReply($0, rcode: 3)) }
let oEmpty: Outcome = { .reply(drReply($0)) }
let oCNAMEOnly: Outcome = { .reply(drReply($0, cname: "edge.cdn.example")) }
let oGood: Outcome = { .reply(drReply($0, ips: [[52, 1, 1, 1]])) }
func drRun(_ outcomes: [Outcome], tcp: Bool = false) -> (rcode: UInt16?, id: UInt16?, calls: Int, acceptable: Bool) {
    let t = ScriptedTransport()
    let servers = drServers(outcomes.count)
    for (s, o) in zip(servers, outcomes) { t.script[s.address] = o }
    let (ans, _) = UpstreamPolicy.run(drRaw, query: drQuery, servers: servers, tcp: tcp, transport: t)
    let h = DNSWire.header([UInt8](ans.data))
    return (h?.rcode, h?.id, t.calls.count, ans.acceptable)
}
do {
    let named: [(String, Outcome)] = [("timeout", oTimeout), ("socket error", oError), ("SERVFAIL", oServFail),
                                      ("REFUSED", oRefused), ("NXDOMAIN", oNX), ("NOERROR empty", oEmpty),
                                      ("CNAME alone", oCNAMEOnly)]
    for (label, o) in named {
        let r = drRun([o, oGood])
        check(r.calls == 2 && r.acceptable && r.rcode == 0, "\(label) moves on to the next server")
    }
    let all = drRun([oTimeout, oServFail, oRefused, oNX, oEmpty, oGood])
    check(all.calls == 6 && all.acceptable, "six servers: the sixth's answer wins")
    eq(all.id, 0x5151, "the client's ID is restored")
    eq(drRun([oGood, oRefused]).calls, 1, "an acceptable reply stops the search")
    eq(drRun([oRefused, oRefused, oRefused]).rcode, 2, "all REFUSED gives SERVFAIL")
    eq(drRun([oNX, oTimeout]).rcode, 3, "NXDOMAIN then timeout gives NXDOMAIN")
    eq(drRun([oEmpty, oNX]).rcode, 3, "NXDOMAIN wins over an earlier NOERROR without data")
    let nd = drRun([oRefused, oEmpty, oServFail])
    check(nd.rcode == 0 && !nd.acceptable, "REFUSED, empty, SERVFAIL gives the NOERROR without data")
    eq(drRun([{ _ in .reply(Data([1, 2, 3, 4])) }]).rcode, 2, "an unparseable reply counts as nothing")
    eq(drRun([]).rcode, 2, "no servers at all gives SERVFAIL")
    check(drRun([{ .reply(drReply($0, tc: true)) }, oGood]).calls == 1, "a truncated NOERROR reply passes through")
    let v = UpstreamServer(address: "172.17.192.154", interface: "utun10")
    let p = UpstreamServer(address: "192.168.1.53", interface: "en0")
    eq(UpstreamPolicy.order(mode: .include, vpn: [v], phys: [p]), [v, p], "include: VPN DNS first")
    eq(UpstreamPolicy.order(mode: .exclude, vpn: [v], phys: [p]), [p, v], "exclude: physical DNS first")
    // The 4.5 s budget, on a fake clock where each attempt takes its full 1.5 s.
    var clock = DispatchTime(uptimeNanoseconds: 1_000_000_000)
    let t = ScriptedTransport()
    t.onCall = { clock = clock + 1.5 }
    let five = drServers(5)
    _ = UpstreamPolicy.run(drRaw, query: drQuery, servers: five, tcp: false, transport: t, now: { clock })
    eq(t.calls.count, 3, "the 4.5 s budget stops after three 1.5 s attempts")
    let budgetEnd = DispatchTime(uptimeNanoseconds: 1_000_000_000) + 4.5
    check(t.calls.allSatisfy { $0.deadline <= budgetEnd }, "no attempt deadline beyond the query budget")
    clock = DispatchTime(uptimeNanoseconds: 1_000_000_000)
    let tt = ScriptedTransport()
    _ = UpstreamPolicy.run(drRaw, query: drQuery, servers: five, tcp: true, transport: tt, now: { clock })
    check(tt.calls.first?.tcp == true, "a TCP client is forwarded over TCP")
    eq(tt.calls.first.map { $0.deadline.uptimeNanoseconds - 1_000_000_000 }, 3_000_000_000, "TCP attempt gets 3 s")

    // 500 seeded random outcome sequences: the client never sees REFUSED.
    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
    }
    var rng = SplitMix(state: 20240603)
    var refusedSeen = 0, wrongID = 0, refusedOffered = 0
    for _ in 0..<500 {
        var seq: [UpstreamOutcome] = []
        for _ in 0..<Int.random(in: 0...6, using: &rng) {
            switch Int.random(in: 0...3, using: &rng) {
            case 0: seq.append(.timeout)
            case 1: seq.append(.error(Int32.random(in: 1...60, using: &rng)))
            default:
                let rcode = Int.random(in: 0...15, using: &rng)
                if rcode == 5 { refusedOffered += 1 }
                let ips: [[UInt8]] = Bool.random(using: &rng) ? [[52, 0, 0, UInt8.random(in: 1...254, using: &rng)]] : []
                seq.append(.reply(drReply(drRaw, rcode: rcode, ips: ips, tc: Int.random(in: 0...9, using: &rng) == 0)))
            }
        }
        let a = UpstreamPolicy.finalAnswer(attempts: seq, query: drQuery)
        let h = DNSWire.header([UInt8](a.data))
        if h == nil || h!.rcode == 5 { refusedSeen += 1 }
        if h?.id != 0x5151 { wrongID += 1 }
    }
    check(refusedOffered > 50, "the random table offers REFUSED often (\(refusedOffered) times)")
    eq(refusedSeen, 0, "500 random upstream sequences: rcode is never 5")
    eq(wrongID, 0, "500 random upstream sequences: always the client's ID")
}

// ── Route test helpers ──────────────────────────────────────────────────────
// A recording /sbin/route and the configs the route owner sections below share. The
// old RouteBook section is gone with RouteBook: its coverage (guards, record before
// install, a failed append, the cap, partial pairs, the legacy state sweep) lives in
// the RouteOwner section.
final class RecordingExecutor: RouteExecutor, @unchecked Sendable {
    var calls: [[String]] = []
    var times: [UInt64] = []
    var stateAtRun: [String] = []
    var statePath: String
    var respond: ([String]) -> (Int32, String) = { _ in (0, "") }
    init(statePath: String) { self.statePath = statePath }
    func run(_ args: [String]) -> (status: Int32, stderr: String) {
        calls.append(args)
        times.append(DispatchTime.now().uptimeNanoseconds)
        stateAtRun.append((try? String(contentsOfFile: statePath, encoding: .utf8)) ?? "")
        let r = respond(args)
        return (r.0, r.1)
    }
}
func drState(_ p: String) -> [String] {
    ((try? String(contentsOfFile: p, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
}
let drIncConf = drParse(drConf())!
let drExcConf = drParse(drConf(["mode": "exclude"]))!
/// The ledger the QueryHandler and Reload sections' owners write.
let drLedgerPath = scratch + "/dnsroute-test.ledger"

// ── RouteRules ──────────────────────────────────────────────────────────────
print("== RouteRules ==")
let roLedgerPath = scratch + "/routes-test.ledger"
let roLegacyPath = scratch + "/dnsroute-legacy-test.state"
/// A table that holds nothing to delete: every delete fails, every add succeeds, so a
/// drain costs one command.
let roTable: ([String]) -> (Int32, String) = { a in
    a[1] == "delete" ? (1, "route: writing to routing socket: not in table") : (0, "")
}
func roAddRoute(_ d: String, _ gw: String, _ ifc: String) -> [[String]] {
    let a = RouteDest.args(d)
    return [["-n", "delete"] + a, ["-n", "delete"] + a + ["-ifscope", ifc],
            ["-n", "add"] + a + [gw, "-ifscope", ifc], ["-n", "add"] + a + [gw]]
}
func roDelRoute(_ d: String, _ gw: String, _ ifc: String) -> [[String]] {
    let a = RouteDest.args(d)
    return [["-n", "delete"] + a + [gw], ["-n", "delete"] + a + ["-ifscope", ifc]]
}
func roAddOnlink(_ d: String, _ ifc: String) -> [[String]] {
    let a = RouteDest.args(d)
    return [["-n", "delete"] + a, ["-n", "delete"] + a + ["-ifscope", ifc], ["-n", "add"] + a + ["-interface", ifc]]
}
func roAddTunnel(_ d: String, _ tun: String = "utun99") -> [[String]] {
    [["-n", "add"] + RouteDest.args(d) + ["-interface", tun]]
}
func roDelTunnel(_ d: String, _ tun: String = "utun99") -> [[String]] {
    [["-n", "delete"] + RouteDest.args(d) + ["-interface", tun]]
}
func roDomainPair(_ ip: String, _ gw: String = "10.0.1.1", _ ifc: String = "en0") -> [[String]] {
    [["-n", "add", "-host", ip, gw, "-ifscope", ifc], ["-n", "add", "-host", ip, gw]]
}
let roScopedAdd = ["-n", "add", "-ifscope", "utun99", "default", "-interface", "utun99"]
let roScopedDel = ["-n", "delete", "default", "-ifscope", "utun99"]
func roCtx(_ mode: SplitMode, physIF: String = "en0", physGW: String? = "10.0.1.1",
           local: String? = "10.0.1.0/24", serverInc: [String] = []) -> RouteContext {
    RouteContext(mode: mode, tundev: "utun99", tunAddr: "192.168.207.69", tunSubnet: "192.168.192.0/18",
                 vpnGateway: "13.215.245.246", vpnDNS: ["172.17.192.154", "172.17.193.64"],
                 physIF: physIF, physGW: physGW, localSubnet: local, serverInc: serverInc)
}
func roInput(_ routes: [String] = [], lan: Bool = false, proxy: Bool = false, domains: [String] = []) -> RouteInput {
    RouteInput(routes: routes, lan: lan, proxyRoute: proxy, domains: domains)
}
func roOwner(_ mode: SplitMode, _ ex: RecordingExecutor, cap: Int = 2000, path: String = roLedgerPath) -> RouteOwner {
    unlink(path)
    return RouteOwner(ctx: roCtx(mode), session: LedgerSession(vpnpid: 4242, tundev: "utun99", mode: mode),
                      executor: ex, ledgerPath: path, domainCap: cap)
}
func roExec() -> RecordingExecutor {
    let ex = RecordingExecutor(statePath: roLedgerPath)
    ex.respond = roTable
    return ex
}
func roRoutes(_ path: String = roLedgerPath) -> [String] { drState(path).filter { $0.hasPrefix("route ") } }
/// Waits for the owner's background re-point to finish. pendingRepoints reads on the
/// owner's queue, so a 0 also means the batch that took the last one has returned.
func roSettle(_ o: RouteOwner) {
    var n = 0
    while o.pendingRepoints > 0 && n < 10_000 { usleep(1000); n += 1 }
}
do {
    eq(RouteDest.args("52.1.1.1/32"), ["-host", "52.1.1.1"], "dest: a /32 is spelled -host")
    eq(RouteDest.args("52.1.0.0/16"), ["-net", "52.1.0.0/16"], "dest: a network is spelled -net")
    eq(RouteDest.masked("10.1.2.3/8"), "10.0.0.0/8", "masked: host bits cleared")
    eq(RouteDest.masked("1.2.3.4"), "1.2.3.4/32", "masked: an address is a /32")
    eq(RouteDest.masked("0.0.0.0/0"), "0.0.0.0/0", "masked: /0 accepted")
    for bad in ["fe80::/10", "::1", "1.2.3", "1.2.3.4/33", "1.2.3.4/", "1.2.3.4/+8", " 1.2.3.4", "1.2.3.4/8/8",
                "1.2.3.256", "a.b.c.d", ""] {
        eq(RouteDest.masked(bad), nil, "masked refuses '\(bad)'")
    }
    check(RouteDest.contains("10.0.1.0/24", "10.0.1.77"), "contains: an address inside")
    check(RouteDest.contains("10.0.1.0/24", "10.0.1.128/25"), "contains: a narrower network inside")
    check(!RouteDest.contains("10.0.1.0/24", "10.0.0.0/16"), "contains: a broader network is not inside")
    check(!RouteDest.contains("10.0.1.0/24", "10.0.2.1"), "contains: an address outside")
    check(RouteDest.contains("0.0.0.0/0", "52.1.1.1"), "contains: /0 holds everything")

    // add_route: bounded drains while the deletes keep succeeding, scoped then plain.
    let ex = RecordingExecutor(statePath: roLedgerPath)
    let rules = RouteRules(run: ex)
    let ar = rules.addRoute("52.1.0.0/16", gw: "10.0.1.1", iface: "en0")
    eq(ex.calls, Array(repeating: ["-n", "delete", "-net", "52.1.0.0/16"], count: 8)
        + Array(repeating: ["-n", "delete", "-net", "52.1.0.0/16", "-ifscope", "en0"], count: 8)
        + [["-n", "add", "-net", "52.1.0.0/16", "10.0.1.1", "-ifscope", "en0"], ["-n", "add", "-net", "52.1.0.0/16", "10.0.1.1"]],
       "addRoute: 8 plain drains, 8 scoped drains, scoped add, plain add")
    check(ar.forms == .both && ar.ok, "addRoute: both forms, ok")
    ex.calls = []
    ex.respond = roTable
    _ = rules.addRoute("52.9.9.9/32", gw: "10.0.1.1", iface: "en0")
    eq(ex.calls, [["-n", "delete", "-host", "52.9.9.9"], ["-n", "delete", "-host", "52.9.9.9", "-ifscope", "en0"],
                  ["-n", "add", "-host", "52.9.9.9", "10.0.1.1", "-ifscope", "en0"], ["-n", "add", "-host", "52.9.9.9", "10.0.1.1"]],
       "addRoute: a /32 is spelled -host throughout; a failing drain stops at once")
    ex.respond = { a in a.contains("-ifscope") && a[1] == "add" ? (1, "File exists") : roTable(a) }
    let ar2 = rules.addRoute("52.1.0.0/16", gw: "10.0.1.1", iface: "en0")
    check(ar2.forms == .plain && ar2.ok, "addRoute: scoped add refused -> plain only, ok")
    ex.respond = { a in a[1] == "add" && !a.contains("-ifscope") ? (1, "Network is unreachable") : roTable(a) }
    let ar3 = rules.addRoute("52.1.0.0/16", gw: "10.0.1.1", iface: "en0")
    check(ar3.forms == .scoped && !ar3.ok, "addRoute: plain add failed -> scoped only, not ok")

    // add_onlink_route: both drains, the unscoped interface add only.
    ex.calls = []; ex.respond = { _ in (0, "") }
    check(rules.addOnlink("10.0.1.0/24", iface: "en0"), "addOnlink: ok")
    eq(ex.calls.count, 17, "addOnlink: 8 + 8 drains and one add")
    eq(ex.calls.last, ["-n", "add", "-net", "10.0.1.0/24", "-interface", "en0"], "addOnlink: unscoped -interface add")
    eq(ex.calls.filter { $0[1] == "add" }.count, 1, "addOnlink: no -ifscope copy is added")
    eq(ex.calls[8], ["-n", "delete", "-net", "10.0.1.0/24", "-ifscope", "en0"], "addOnlink: drains the scoped form too")

    // del_route: exactly one plain delete with the gateway, one scoped delete without it.
    ex.calls = []; ex.respond = { _ in (1, "not in table") }
    rules.delRoute("52.1.0.0/16", gw: "10.0.1.1", iface: "en0")
    eq(ex.calls, [["-n", "delete", "-net", "52.1.0.0/16", "10.0.1.1"], ["-n", "delete", "-net", "52.1.0.0/16", "-ifscope", "en0"]],
       "delRoute: one plain delete with the gateway, one scoped delete, no drain")
    ex.calls = []
    rules.delRoute("52.1.1.1/32", gw: "10.0.1.1", iface: "en0", forms: .plain)
    eq(ex.calls, [["-n", "delete", "-host", "52.1.1.1", "10.0.1.1"]], "delRoute: a plain-only pair deletes the plain form")

    // Scoped default and tunnel routes.
    ex.calls = []; ex.respond = { _ in (0, "") }
    check(rules.addScopedDefault(tundev: "utun99"), "scoped default: added")
    ex.respond = { _ in (1, "route: writing to routing socket: File exists") }
    check(rules.addScopedDefault(tundev: "utun99"), "scoped default: File exists counts as installed")
    ex.respond = { _ in (1, "route: writing to routing socket: Network is unreachable") }
    check(!rules.addScopedDefault(tundev: "utun99"), "scoped default: other failure")
    rules.delScopedDefault(tundev: "utun99")
    eq(ex.calls, [roScopedAdd, roScopedAdd, roScopedAdd, roScopedDel], "scoped default add and delete lines")
    ex.calls = []; ex.respond = { _ in (0, "") }
    eq(rules.addTunnel("52.1.0.0/16", tundev: "utun99"), .added, "addTunnel: added")
    ex.respond = { _ in (1, "add net 52.1.0.0: gateway utun99: File exists") }
    eq(rules.addTunnel("52.1.0.0/16", tundev: "utun99"), .exists, "addTunnel: File exists")
    ex.respond = { _ in (1, "route: writing to routing socket: Network is unreachable") }
    eq(rules.addTunnel("52.1.0.0/16", tundev: "utun99"), .failed("route: writing to routing socket: Network is unreachable"),
       "addTunnel: other failure")
    rules.delTunnel("52.1.1.1/32", tundev: "utun99")
    eq(ex.calls, roAddTunnel("52.1.0.0/16") + roAddTunnel("52.1.0.0/16") + roAddTunnel("52.1.0.0/16") + roDelTunnel("52.1.1.1/32"),
       "tunnel add and delete lines")

    // The reply-path pair: scoped first, then plain, no drain; File exists is no failure.
    ex.calls = []; ex.respond = { a in a.contains("-ifscope") ? (1, "File exists") : (0, "") }
    let dp = rules.addDomainPair("52.2.2.2", gw: "10.0.1.1", iface: "en0")
    eq(ex.calls, roDomainPair("52.2.2.2"), "addDomainPair: scoped then plain, no drain")
    check(dp.forms == .plain && dp.failure == nil, "addDomainPair: File exists is not a failure")
    ex.calls = []; ex.respond = { _ in (0, "") }
    let dp2 = rules.addDomainPair("52.2.2.3", gw: "10.0.1.1", iface: "en0", have: .scoped)
    eq(ex.calls, [roDomainPair("52.2.2.3")[1]], "addDomainPair: only the missing form")
    eq(dp2.forms, .both, "addDomainPair: have plus added")
    ex.respond = { _ in (1, "route: writing to routing socket: Network is unreachable") }
    check(rules.addDomainPair("52.2.2.4", gw: "10.0.1.1", iface: "en0").failure != nil, "addDomainPair: a real failure")

    // Stop between commands.
    var n = 0
    let stopping = RouteRules(run: ex, stopRequested: { n >= 3 })
    ex.calls = []; ex.respond = { _ in n += 1; return (0, "") }
    let st = stopping.addRoute("52.1.0.0/16", gw: "10.0.1.1", iface: "en0")
    eq(ex.calls.count, 3, "stopRequested: checked between drain commands")
    check(st.forms.isEmpty && !st.ok, "stopRequested: nothing added")

    // The reply-path guard list, RouteBook's verbatim.
    let gctx = roCtx(.include)
    for ip in ["0.1.2.3", "127.0.0.1", "169.254.10.1", "224.0.0.251", "239.255.255.250", "240.0.0.1",
               "255.255.255.255", "10.0.1.77", "192.168.200.1", "192.168.207.69", "172.17.192.154",
               "172.17.193.64", "13.215.245.246", "not-an-ip", "1.2.3"] {
        check(RouteRules.domainGuard(ip, ctx: gctx) != nil, "domainGuard: \(ip) refused")
    }
    eq(RouteRules.domainGuard("52.1.1.1", ctx: gctx), nil, "domainGuard: a public address passes")
}

// ── RouteLedger ─────────────────────────────────────────────────────────────
print("== RouteLedger ==")
func roPair(_ d: String, _ gw: String = "10.0.1.1", _ ifc: String = "en0", forms: PairForms = .both,
            _ owners: Set<RouteOwnerTag> = [.static]) -> LedgerEntry {
    LedgerEntry(dest: d, form: .pair, via: gw, iface: ifc, forms: forms, owners: owners)
}
func roTun(_ d: String, _ owners: Set<RouteOwnerTag> = [.static], _ tun: String = "utun99") -> LedgerEntry {
    LedgerEntry(dest: d, form: .tunnel, via: nil, iface: tun, forms: [], owners: owners)
}
func roOn(_ d: String, _ owners: Set<RouteOwnerTag> = [.static], _ ifc: String = "en0") -> LedgerEntry {
    LedgerEntry(dest: d, form: .onlink, via: nil, iface: ifc, forms: [], owners: owners)
}
let roDefault = LedgerEntry(dest: "default", form: .scopedDefault, via: nil, iface: "utun99", forms: [], owners: [.proxy])
/// Include mode's scoped default, held with the proxy off.
let roEgress = LedgerEntry(dest: "default", form: .scopedDefault, via: nil, iface: "utun99", forms: [], owners: [.egress])
do {
    // Exclude: the gateway's /32 skipped, a range containing it kept, LAN entries on-link.
    let dx = RouteLedger.desired(ctx: roCtx(.exclude),
                                 input: roInput(["13.215.245.246/32", "13.215.0.0/16", "10.0.1.50/32", "52.1.0.0/16",
                                                 "fe80::/10", "bogus", "10.0.0.0/8", "52.1.0.0/16"]),
                                 current: [])
    eq(dx.entries, [roPair("13.215.0.0/16"), roOn("10.0.1.50/32"), roPair("52.1.0.0/16"), roPair("10.0.0.0/8")],
       "desired exclude: pairs, a LAN entry on-link, a duplicate merged")
    eq(dx.skipped, [SkippedRoute(dest: "13.215.245.246/32", reason: "the VPN gateway"),
                    SkippedRoute(dest: "fe80::/10", reason: "not an IPv4 address or network"),
                    SkippedRoute(dest: "bogus", reason: "not an IPv4 address or network")],
       "desired exclude: the VPN gateway, IPv6 and bad text skipped")
    let dxn = RouteLedger.desired(ctx: roCtx(.exclude, physGW: nil), input: roInput(["52.1.0.0/16", "10.0.1.50/32"]), current: [])
    eq(dxn.entries, [roOn("10.0.1.50/32")], "desired exclude without a gateway: only on-link entries")
    eq(dxn.skipped, [SkippedRoute(dest: "52.1.0.0/16", reason: "no physical gateway")], "desired exclude without a gateway: skipped")

    // Include: length 0 and server-owned skipped, LAN-internal includes not filtered.
    let di = RouteLedger.desired(ctx: roCtx(.include, serverInc: ["10.200.0.0/16"]),
                                 input: roInput(["0.0.0.0/0", "13.215.245.246/32", "13.215.0.0/16", "172.17.192.154/32",
                                                 "10.200.0.0/16", "10.0.1.0/24", "52.1.0.0/16", "::/0"]),
                                 current: [])
    eq(di.entries, [roTun("13.215.0.0/16"), roTun("10.0.1.0/24"), roTun("52.1.0.0/16"), roEgress],
       "desired include: tunnel form, a range containing the gateway kept, the LAN not filtered, the scoped default (egress)")
    eq(di.skipped.map(\.reason), ["a default route", "the VPN gateway", "server-owned", "server-owned",
                                  "not an IPv4 address or network"], "desired include: /0, gateway, VPN DNS, server include, IPv6")

    // lan and proxyRoute.
    let dl = RouteLedger.desired(ctx: roCtx(.include), input: roInput(["10.0.1.0/24"], lan: true, proxy: true), current: [])
    var both = roDefault
    both.owners = [.proxy, .egress]
    eq(dl.entries, [roOn("10.0.1.0/24", [.lan, .static]), both],
       "desired: lan on-link first (its form wins), the scoped default owned by the proxy and egress")
    let dln = RouteLedger.desired(ctx: roCtx(.exclude, local: nil), input: roInput(lan: true), current: [])
    check(dln.entries.isEmpty && dln.skipped == [SkippedRoute(dest: "lan", reason: "no local subnet")], "desired: lan without a subnet skipped")

    // Domain owners re-owned, dropped, merged into a static entry.
    let cur = [roPair("52.20.0.1/32", forms: .plain, [.domain("www.c.example")]),
               roPair("52.20.0.2/32", forms: .both, [.domain("gone.example")]),
               roPair("52.20.0.3/32", forms: .both, [.domain("shop.example")])]
    let dd = RouteLedger.desired(ctx: roCtx(.exclude), input: roInput(["52.20.0.3/32"], domains: ["c.example", "shop.example"]),
                                 current: cur)
    eq(dd.entries, [roPair("52.20.0.3/32", forms: .both, [.static, .domain("shop.example")]),
                    roPair("52.20.0.1/32", forms: .both, [.domain("c.example")])],
       "desired: re-owned to the broader domain, an unlisted one dropped, owners merged into the static entry")
    let ddi = RouteLedger.desired(ctx: roCtx(.include), input: roInput(domains: ["c.example"]), current: cur)
    eq(ddi.entries, [roEgress, roTun("52.20.0.1/32", [.domain("c.example")])], "desired: a domain entry takes the mode's form")
    let ddl = RouteLedger.desired(ctx: roCtx(.exclude, physIF: "en1", physGW: "52.20.0.254", local: "52.20.0.0/24"),
                                  input: roInput(domains: ["c.example"]), current: cur)
    eq(ddl.entries, [], "desired: a domain answer inside the new LAN is dropped")

    // Plan: keep, change, stale variants removed and re-added, add.
    let current = [roPair("52.1.0.0/16"), roTun("52.2.0.0/16"), roPair("52.3.0.0/16"), roPair("52.4.0.0/16"),
                   roPair("52.4.0.0/16", "192.168.1.1", "en1")]
    let want = [roPair("52.1.0.0/16", forms: .both, [.static, .domain("a.example")]), roTun("52.2.0.0/16", [.static], "utun98"),
                roPair("52.4.0.0/16"), roPair("52.5.0.0/16")]
    let p = RouteLedger.plan(current: current, want: want)
    eq(p.keeps.map(\.old.dest), ["52.1.0.0/16"], "plan: same variant kept")
    eq(p.keeps.first?.new.owners, [.static, .domain("a.example")], "plan: the keep carries the new owners")
    eq(p.changes.map(\.new), [roTun("52.2.0.0/16", [.static], "utun98")], "plan: another variant is a change")
    eq(p.removes, [roPair("52.3.0.0/16"), roPair("52.4.0.0/16"), roPair("52.4.0.0/16", "192.168.1.1", "en1")],
       "plan: unwanted and every stale variant removed")
    eq(p.adds.map(\.dest), ["52.4.0.0/16", "52.5.0.0/16"], "plan: a stale destination is added again, a new one added")

    // Format.
    let sess = LedgerSession(vpnpid: 4242, tundev: "utun99", mode: .exclude)
    let all = [roPair("52.1.0.0/16"), roPair("52.6.0.1/32", forms: .scoped, [.domain("b.example"), .domain("a.example"), .static]),
               roTun("52.2.0.0/16", [.domain("a.example")]), roOn("10.0.1.0/24", [.lan]), roDefault]
    let text = RouteLedger.encode(session: sess, entries: all)
    eq(text, """
        anyway-ledger 1
        session 4242 utun99 exclude
        route 52.1.0.0/16 pair 10.0.1.1 en0 both static
        route 52.6.0.1/32 pair 10.0.1.1 en0 scoped static,domain:a.example,domain:b.example
        route 52.2.0.0/16 tunnel - utun99 - domain:a.example
        route 10.0.1.0/24 onlink - en0 - lan
        route default scoped-default - utun99 - proxy

        """, "encode: header, session, one line per entry, owners in order")
    let back = RouteLedger.parse(text)
    eq(back, ParsedLedger(session: sess, entries: all, stale: [], badLines: 0), "encode -> parse round trip")
    eq(RouteLedger.parse(text.replacingOccurrences(of: "anyway-ledger 1", with: "anyway-ledger 2")), nil, "parse: unknown version refused")
    eq(RouteLedger.parse("route 52.1.0.0/16 pair 10.0.1.1 en0 both static\n"), nil, "parse: no header refused")
    eq(RouteLedger.parse("anyway-ledger 1\nsession 1 utun99 exclude\n"), nil, "parse: a bad session line refused")
    eq(RouteLedger.parse("anyway-ledger 1\nsession 42 utun99 both\n"), nil, "parse: an unknown mode refused")
    eq(RouteLedger.parse("anyway-ledger 1\nsession 42 utun99 include\n")?.entries, [], "parse: an empty ledger")
    let head = "anyway-ledger 1\nsession 42 utun99 include\n"
    let lines4096 = (0..<4096).map { "route 52.\($0 / 250).\($0 % 250).1/32 tunnel - utun99 - domain:a.example\n" }.joined()
    eq(RouteLedger.parse(head + lines4096)?.entries.count, 4096, "parse: 4096 route lines accepted")
    eq(RouteLedger.parse(head + lines4096 + "route 53.0.0.1/32 tunnel - utun99 - static\n")?.entries.count, 4097,
       "parse: no line cap (the byte cap is the bound): 4097 destinations accepted")
    // Appends between rewrites: 5000 lines for one pair (owner gains, partial retries)
    // and one more destination. Once over the old 4096-line refusal, now merged.
    var appended = head
    for i in 0..<5000 {
        appended += "route 52.9.0.1/32 pair 10.0.1.1 en0 \(i % 2 == 0 ? "scoped" : "plain") domain:a.example"
            + (i == 4999 ? ",domain:b.example" : "") + "\n"
    }
    appended += "route 52.9.0.2/32 tunnel - utun99 - static\n"
    let pa = RouteLedger.parse(appended)
    eq(pa?.entries, [roPair("52.9.0.1/32", forms: .both, [.domain("a.example"), .domain("b.example")]),
                     roTun("52.9.0.2/32")],
       "parse: 5001 lines with duplicates -> 2 entries, forms unioned, the last line's owners")
    eq(pa?.stale, [], "parse: same-variant duplicates are not stale")
    check(appended.utf8.count < RouteLedger.maxBytes, "parse: such a ledger is far below the byte cap")
    let bads = ["route 52.1.1.0/16 pair 10.0.1.1 en0 both static", "route 52.1.0.0/16 pair 10.0.1.1 utun3 both static",
                "route 52.1.0.0/16 pair - en0 both static", "route 52.1.0.0/16 pair 10.0.1.1 en0 - static",
                "route 52.1.0.0/16 tunnel - en0 - static", "route 52.1.0.0/16 tunnel 10.0.1.1 utun99 - static",
                "route 52.1.0.0/16 tunnel - utun99 both static", "route default pair 10.0.1.1 en0 both static",
                "route 0.0.0.0/0 scoped-default - utun99 - proxy", "route 52.1.0.0/16 onlink - ppp0 - lan",
                "route 52.1.0.0/16 tunnel - utun99 -", "route 52.1.0.0/16 tunnel - utun99 - owner:x",
                "route 52.1.0.0/16 tunnel - utun99 - domain:Bad.example", "route 52.1.0.0/16 tunnel - utun99 - static,",
                "route 52.1.0.0/16 bridge - utun99 - static", "route  52.1.0.0/16 tunnel - utun99 - static",
                "route 52.1.0.0/16 tunnel - utun99 - static extra", "route fe80::/10 tunnel - utun99 - static",
                "rm -rf /", ""]
    let pb = RouteLedger.parse(head + bads.map { $0 + "\n" }.joined() + "route 52.7.0.0/16 tunnel - utun99 - static\n")
    eq(pb?.badLines, bads.count, "parse: every bad route line counted")
    eq(pb?.entries, [roTun("52.7.0.0/16")], "parse: the good line still counts")
    let dup = RouteLedger.parse(head + """
        route 52.8.0.1/32 pair 10.0.1.1 en0 plain domain:a.example
        route 52.8.0.1/32 pair 10.0.1.1 en0 scoped static
        route 52.8.0.1/32 pair 192.168.1.1 en1 both static
        route 52.8.0.1/32 pair 192.168.1.1 en1 both domain:b.example

        """)
    eq(dup?.entries, [roPair("52.8.0.1/32", forms: .both, [.static])],
       "parse: same-variant duplicates merged (forms unioned, the last line's owners)")
    eq(dup?.stale, [roPair("52.8.0.1/32", "192.168.1.1", "en1", forms: .both, [.domain("b.example")])],
       "parse: another variant kept as stale, its duplicates merged the same way")
}

// ── RouteOwner ──────────────────────────────────────────────────────────────
print("== RouteOwner ==")
do {
    // Add, edit, remove in Exclude mode.
    let ex = roExec()
    let o = roOwner(.exclude, ex)
    let r1 = o.reconcile(ctx: roCtx(.exclude), input: roInput(["52.1.0.0/16", "52.2.0.0/16"]), reassert: false)
    eq(r1.status, .ok, "exclude add: ok")
    eq(r1.installed, 2, "exclude add: two installed")
    eq(ex.calls, roAddRoute("52.1.0.0/16", "10.0.1.1", "en0") + roAddRoute("52.2.0.0/16", "10.0.1.1", "en0"),
       "exclude add: add_route per entry")
    check(ex.stateAtRun.allSatisfy { $0.contains("route 52.2.0.0/16 pair 10.0.1.1 en0 both static\n") },
          "exclude add: the intent is recorded before the first command")
    eq(roRoutes(), ["route 52.1.0.0/16 pair 10.0.1.1 en0 both static", "route 52.2.0.0/16 pair 10.0.1.1 en0 both static"],
       "exclude add: the ledger")
    check(drState(roLedgerPath).first == "anyway-ledger 1" && drState(roLedgerPath).dropFirst().first == "session 4242 utun99 exclude",
          "the ledger starts with its header and session")
    ex.calls = []
    _ = o.reconcile(ctx: roCtx(.exclude), input: roInput(["52.1.0.0/16", "52.3.0.0/16"]), reassert: false)
    eq(ex.calls, roDelRoute("52.2.0.0/16", "10.0.1.1", "en0") + roAddRoute("52.3.0.0/16", "10.0.1.1", "en0"),
       "exclude edit: del_route of the old entry before add_route of the new")
    ex.calls = []
    _ = o.reconcile(ctx: roCtx(.exclude), input: roInput([]), reassert: false)
    eq(ex.calls, roDelRoute("52.3.0.0/16", "10.0.1.1", "en0") + roDelRoute("52.1.0.0/16", "10.0.1.1", "en0"),
       "exclude remove: newest first, one plain and one scoped delete each")
    eq(roRoutes(), [], "exclude remove: the ledger is empty")
    ex.calls = []
    _ = o.reconcile(ctx: roCtx(.exclude), input: roInput([]), reassert: false)
    eq(ex.calls.count, 0, "an unchanged reconcile runs nothing")
    ex.calls = []
    _ = o.reconcile(ctx: roCtx(.exclude), input: roInput(["10.0.1.50/32"]), reassert: false)
    _ = o.reconcile(ctx: roCtx(.exclude), input: roInput([]), reassert: false)
    eq(ex.calls, roAddOnlink("10.0.1.50/32", "en0"), "exclude: a LAN entry is added on-link and never deleted")
    o.shutdown()
}
do {
    // Add, edit, remove in Include mode.
    let ex = roExec()
    let o = roOwner(.include, ex)
    _ = o.reconcile(ctx: roCtx(.include), input: roInput(["52.1.0.0/16", "52.2.2.2/32"]), reassert: false)
    eq(ex.calls, roAddTunnel("52.1.0.0/16") + roAddTunnel("52.2.2.2/32") + [roScopedAdd],
       "include add: one tunnel add each, then the scoped default")
    eq(ex.calls[1], ["-n", "add", "-host", "52.2.2.2", "-interface", "utun99"], "include add: a /32 is -host into the utun")
    ex.calls = []
    _ = o.reconcile(ctx: roCtx(.include), input: roInput(["52.1.0.0/16", "52.3.0.0/16"]), reassert: false)
    eq(ex.calls, roDelTunnel("52.2.2.2/32") + roAddTunnel("52.3.0.0/16"), "include edit: delete before add")
    ex.calls = []
    _ = o.reconcile(ctx: roCtx(.include), input: roInput([]), reassert: false)
    eq(ex.calls, roDelTunnel("52.3.0.0/16") + roDelTunnel("52.1.0.0/16"), "include remove: newest first")
    ex.respond = { a in a[1] == "add" ? (1, "route: writing to routing socket: File exists") : roTable(a) }
    ex.calls = []
    let rx = o.reconcile(ctx: roCtx(.include), input: roInput(["52.4.0.0/16"]), reassert: false)
    eq(rx.installed, 1, "include: File exists on a static add is not recorded (only the scoped default is held)")
    eq(rx.failed, 0, "include: and is not a failure")
    o.shutdown()
    eq(ex.calls, roAddTunnel("52.4.0.0/16") + [roScopedDel], "include: someone else's route is never deleted")
}
for mode in [SplitMode.exclude, .include] {
    // Ownership hand-over in one reconcile: domain -> static and static -> domain.
    let m = mode.rawValue
    // Include mode also holds the utun's scoped default (egress); it isn't part of
    // the hand-over.
    func noDefault(_ o: RouteOwner) -> [Set<RouteOwnerTag>] {
        o.ledgerEntries.filter { $0.form != .scopedDefault }.map(\.owners)
    }
    let ex = roExec()
    let o = roOwner(mode, ex)
    _ = o.reconcile(ctx: roCtx(mode), input: roInput(domains: ["shop.example"]), reassert: false)
    eq(o.install(["52.30.0.1"], owner: "shop.example")["52.30.0.1"], .added, "\(m) hand-over: answered for shop.example")
    eq(ex.calls, mode == .exclude ? roDomainPair("52.30.0.1") : [roScopedAdd] + roAddTunnel("52.30.0.1/32"),
       "\(m) hand-over: the reply path's add")
    ex.calls = []
    let handLog = drLogs.count("52.30.0.1/32: owners domain:shop.example -> static, no route command")
    let r = o.reconcile(ctx: roCtx(mode), input: roInput(["52.30.0.1/32"], domains: []), reassert: false)
    eq(ex.calls.count, 0, "\(m) hand-over: routes += X, domains -= shop.example -> zero commands")
    eq(drLogs.count("52.30.0.1/32: owners domain:shop.example -> static, no route command") - handLog, 1,
       "\(m) hand-over: logged by destination")
    eq(r.installed, mode == .include ? 2 : 1, "\(m) hand-over: X still installed")
    eq(noDefault(o), [[.static]], "\(m) hand-over: the ledger owner is static")
    check(roRoutes().contains("route 52.30.0.1/32 " + (mode == .include ? "tunnel - utun99 -" : "pair 10.0.1.1 en0 both")
                              + " static"), "\(m) hand-over: the file says static")
    // Reverse: a static X answered for shop.example, then the static entry goes.
    _ = o.reconcile(ctx: roCtx(mode), input: roInput(["52.30.0.1/32"], domains: ["shop.example"]), reassert: false)
    eq(o.install(["52.30.0.1"], owner: "shop.example")["52.30.0.1"], .present, "\(m): install of a static address is present")
    eq(ex.calls.count, 0, "\(m): install of a static address runs no command")
    eq(noDefault(o), [[.static, .domain("shop.example")]], "\(m): the owner is added to the static entry")
    check(roRoutes().last?.hasSuffix(" static,domain:shop.example") == true, "\(m): the new owner is appended to the ledger")
    _ = o.reconcile(ctx: roCtx(mode), input: roInput([], domains: ["shop.example"]), reassert: false)
    eq(ex.calls.count, 0, "\(m) reverse hand-over: static removed, domain kept -> zero commands")
    eq(noDefault(o), [[.domain("shop.example")]], "\(m) reverse hand-over: owned by the domain")
    o.shutdown()

    // The old TERM path: domains emptied and X added static in one reconcile.
    let ex2 = roExec()
    let o2 = roOwner(mode, ex2)
    _ = o2.reconcile(ctx: roCtx(mode), input: roInput(domains: ["shop.example"]), reassert: false)
    _ = o2.install(["52.31.0.1"], owner: "shop.example")
    ex2.calls = []
    _ = o2.reconcile(ctx: roCtx(mode), input: roInput(["52.31.0.1/32"], domains: []), reassert: false)
    eq(ex2.calls.count, 0, "\(m) old TERM path: X kept with no command")
    o2.shutdown()
    eq(ex2.calls, mode == .exclude ? roDelRoute("52.31.0.1/32", "10.0.1.1", "en0") : roDelTunnel("52.31.0.1/32") + [roScopedDel],
       "\(m) old TERM path: shutdown deletes X exactly once (and Include's scoped default)")
}
do {
    // Gateway change, then reassert.
    let ex = roExec()
    let o = roOwner(.exclude, ex)
    let input = roInput(["52.1.0.0/16", "10.0.1.50/32"], lan: true, proxy: true, domains: ["shop.example"])
    _ = o.reconcile(ctx: roCtx(.exclude), input: input, reassert: false)
    _ = o.install(["52.30.0.1"], owner: "shop.example")
    ex.calls = []; ex.stateAtRun = []
    let newCtx = roCtx(.exclude, physIF: "en1", physGW: "192.168.1.1", local: "192.168.1.0/24")
    let r = o.reconcile(ctx: newCtx, input: input, reassert: false)
    roSettle(o)
    eq(r.status, .ok, "gateway change: ok")
    check(r.proxyRoute, "gateway change: the proxy route is still there")
    eq(ex.calls, roDelRoute("52.1.0.0/16", "10.0.1.1", "en0") + roAddRoute("52.1.0.0/16", "192.168.1.1", "en1")
        + roAddRoute("10.0.1.50/32", "192.168.1.1", "en1")
        + roAddOnlink("192.168.1.0/24", "en1")
        + roDelRoute("52.30.0.1/32", "10.0.1.1", "en0") + roDomainPair("52.30.0.1", "192.168.1.1", "en1"),
       "gateway change: each pair re-pointed delete-old then add-new, the new LAN added on-link, "
        + "then the domain pair in the background with the cheap add")
    check(ex.stateAtRun.first?.contains("route 52.1.0.0/16 pair 192.168.1.1 en1 both static\n") == true
          && ex.stateAtRun.first?.contains("route 52.1.0.0/16 pair 10.0.1.1 en0 both static\n") == true,
          "gateway change: old and new variants recorded before the first command")
    check(!ex.calls.contains { $0.contains("10.0.1.0/24") }, "gateway change: the old LAN on-link route is not deleted")
    check(!ex.calls.contains { $0.contains("default") }, "gateway change: the tunnel's scoped default is untouched")
    eq(roRoutes(), ["route 52.1.0.0/16 pair 192.168.1.1 en1 both static",
                    "route 10.0.1.50/32 pair 192.168.1.1 en1 both static",
                    "route default scoped-default - utun99 - proxy",
                    "route 52.30.0.1/32 pair 192.168.1.1 en1 both domain:shop.example",
                    "route 192.168.1.0/24 onlink - en1 - lan"], "gateway change: the final ledger")
    ex.calls = []
    _ = o.reconcile(ctx: newCtx, input: input, reassert: true)
    eq(ex.calls, roAddRoute("52.1.0.0/16", "192.168.1.1", "en1") + roAddRoute("10.0.1.50/32", "192.168.1.1", "en1")
        + [roScopedAdd] + roAddOnlink("192.168.1.0/24", "en1"),
       "reassert: unchanged statics, the proxy default and the LAN re-added, domain entries not")
    ex.calls = []
    eq(o.install(["52.30.0.1"], owner: "shop.example")["52.30.0.1"], .present, "reassert: a domain entry is present")
    eq(ex.calls, roDomainPair("52.30.0.1", "192.168.1.1", "en1"), "reassert: its next answer runs the cheap add again")
    ex.calls = []
    _ = o.install(["52.30.0.1"], owner: "shop.example")
    eq(ex.calls.count, 0, "reassert: and only once")
    o.shutdown()
}
do {
    // Mode flip at the ledger level: removes, then changes, then adds.
    let ex = roExec()
    let o = roOwner(.exclude, ex)
    _ = o.reconcile(ctx: roCtx(.exclude), input: roInput(["52.1.0.0/16", "52.2.0.0/16"], lan: true), reassert: false)
    ex.calls = []
    _ = o.reconcile(ctx: roCtx(.include), input: roInput(["52.1.0.0/16", "52.5.0.0/16"], lan: true), reassert: false)
    eq(ex.calls, roDelRoute("52.2.0.0/16", "10.0.1.1", "en0")
        + roDelRoute("52.1.0.0/16", "10.0.1.1", "en0") + roAddTunnel("52.1.0.0/16")
        + roAddTunnel("52.5.0.0/16") + [roScopedAdd],
       "mode flip: the removed pair, then pair -> tunnel, then the adds (Include's scoped default last); the LAN stays")
    eq(roRoutes(), ["route 10.0.1.0/24 onlink - en0 - lan", "route 52.1.0.0/16 tunnel - utun99 - static",
                    "route 52.5.0.0/16 tunnel - utun99 - static",
                    "route default scoped-default - utun99 - egress"], "mode flip: the ledger")
    o.shutdown()
}
do {
    // The utun's scoped default and its two owners. Include mode holds it for the
    // whole session (egress), the proxy adds itself as a second owner, and toggling
    // the proxy only edits the owners column. Exclude mode keeps the proxy's rule.
    let defLine = { (owners: String) in "route default scoped-default - utun99 - " + owners }
    func scopedLines() -> [String] { roRoutes().filter { $0.hasPrefix("route default ") } }
    for proxyFirst in [false, true] {
        let tag = proxyFirst ? "include, proxy on at connect" : "include, proxy off at connect"
        let ex = roExec()
        let o = roOwner(.include, ex)
        let r1 = o.reconcile(ctx: roCtx(.include), input: roInput(["52.1.0.0/16"], proxy: proxyFirst), reassert: false)
        eq(ex.calls, roAddTunnel("52.1.0.0/16") + [roScopedAdd], "\(tag): connect adds the scoped default once")
        check(r1.proxyRoute, "\(tag): the ack says it is held")
        eq(scopedLines(), [defLine(proxyFirst ? "proxy,egress" : "egress")], "\(tag): the ledger owners")
        check(drLogs.count("scoped default on utun99 for " + (proxyFirst ? "the local proxy and bound sockets (Include mode)"
                                                                       : "bound sockets (Include mode)")) > 0,
              "\(tag): logged with its owners")
        // Toggle the proxy twice: owners only, no route command, never withdrawn.
        for proxy in [!proxyFirst, proxyFirst] {
            ex.calls = []
            let r = o.reconcile(ctx: roCtx(.include), input: roInput(["52.1.0.0/16"], proxy: proxy), reassert: false)
            eq(ex.calls.count, 0, "\(tag): proxy \(proxy ? "on" : "off") runs no route command")
            check(r.proxyRoute, "\(tag): proxy \(proxy ? "on" : "off"): still held")
            eq(scopedLines(), [defLine(proxy ? "proxy,egress" : "egress")], "\(tag): proxy \(proxy ? "on" : "off"): owners")
        }
        check(drLogs.count("default: owners egress -> proxy,egress, no route command") > 0
              && drLogs.count("default: owners proxy,egress -> egress, no route command") > 0,
              "\(tag): the owner changes are logged by destination")
        // An emptied list keeps it too.
        ex.calls = []
        _ = o.reconcile(ctx: roCtx(.include), input: roInput([]), reassert: false)
        eq(ex.calls, roDelTunnel("52.1.0.0/16"), "\(tag): an empty list deletes the static route only")
        eq(scopedLines(), [defLine("egress")], "\(tag): the scoped default stays with an empty list")
        // Reconnect reasserts it.
        ex.calls = []
        _ = o.reconcile(ctx: roCtx(.include), input: roInput([]), reassert: true)
        eq(ex.calls, [roScopedAdd], "\(tag): reconnect re-adds the scoped default")
        // Disconnect deletes it exactly once.
        ex.calls = []
        o.shutdown()
        eq(ex.calls, [roScopedDel], "\(tag): disconnect deletes the scoped default once")
        eq(roRoutes(), [], "\(tag): and the ledger is empty")
    }
    // A different utun at the owner level: the old variant deleted, the new one added.
    let ex = roExec()
    let o = roOwner(.include, ex)
    _ = o.reconcile(ctx: roCtx(.include), input: roInput(), reassert: false)
    ex.calls = []
    var moved = roCtx(.include)
    moved.tundev = "utun98"
    _ = o.reconcile(ctx: moved, input: roInput(), reassert: false)
    eq(ex.calls, [roScopedDel, ["-n", "add", "-ifscope", "utun98", "default", "-interface", "utun98"]],
       "utun change: the scoped default re-pointed, old one deleted first")
    eq(roRoutes(), ["route default scoped-default - utun98 - egress"], "utun change: the ledger names the new utun")
    o.shutdown()
    // A new session on another utun after a crash: the old ledger's default swept, the
    // new owner adds its own.
    let ex2 = roExec()
    let crashed = roOwner(.include, ex2)
    _ = crashed.reconcile(ctx: roCtx(.include), input: roInput(proxy: true), reassert: false)
    ex2.calls = []
    unlink(roLegacyPath)
    RouteOwner.sweep(ledgerPath: roLedgerPath, legacyStatePath: roLegacyPath, executor: ex2)
    eq(ex2.calls, [roScopedDel], "new session: the sweep deletes the old utun's scoped default")
    var next = roCtx(.include)
    next.tundev = "utun97"
    let o3 = RouteOwner(ctx: next, session: LedgerSession(vpnpid: 4343, tundev: "utun97", mode: .include),
                        executor: ex2, ledgerPath: roLedgerPath)
    ex2.calls = []
    _ = o3.reconcile(ctx: next, input: roInput(), reassert: false)
    eq(ex2.calls, [["-n", "add", "-ifscope", "utun97", "default", "-interface", "utun97"]],
       "new session: the scoped default on the new utun, with the proxy off")
    o3.shutdown()
    // Exclude: no scoped default without the proxy; the proxy alone adds and removes it.
    let ex4 = roExec()
    let o4 = roOwner(.exclude, ex4)
    _ = o4.reconcile(ctx: roCtx(.exclude), input: roInput(["52.1.0.0/16"]), reassert: false)
    check(!ex4.calls.contains(roScopedAdd), "exclude, proxy off: no scoped default")
    eq(scopedLines(), [], "exclude, proxy off: none in the ledger")
    ex4.calls = []
    let r4 = o4.reconcile(ctx: roCtx(.exclude), input: roInput(["52.1.0.0/16"], proxy: true), reassert: false)
    eq(ex4.calls, [roScopedAdd], "exclude, proxy on: the proxy's scoped default added")
    check(r4.proxyRoute, "exclude, proxy on: held")
    eq(scopedLines(), [defLine("proxy")], "exclude, proxy on: owned by the proxy only")
    ex4.calls = []
    let r5 = o4.reconcile(ctx: roCtx(.exclude), input: roInput(["52.1.0.0/16"]), reassert: false)
    eq(ex4.calls, [roScopedDel], "exclude, proxy off again: withdrawn, as before")
    check(!r5.proxyRoute, "exclude, proxy off again: not held")
    ex4.calls = []
    _ = o4.reconcile(ctx: roCtx(.exclude), input: roInput(["52.1.0.0/16"], proxy: true), reassert: false)
    ex4.calls = []
    o4.shutdown()
    check(ex4.calls.contains(roScopedDel), "exclude, proxy on: disconnect deletes it")
    // The owner tag round-trips through the ledger.
    eq(RouteOwnerTag(text: "egress"), .egress, "the egress owner parses")
    let both = LedgerEntry(dest: "default", form: .scopedDefault, via: nil, iface: "utun99", forms: [], owners: [.egress, .proxy])
    let sessI = LedgerSession(vpnpid: 4242, tundev: "utun99", mode: .include)
    eq(RouteLedger.parse(RouteLedger.encode(session: sessI, entries: [both]))?.entries, [both],
       "proxy,egress round-trips through the ledger")
}
do {
    // Crash sweep: exactly the listed forms, newest first, stale variants too.
    try? """
        anyway-ledger 1
        session 999 utun98 exclude
        route 52.40.0.1/32 pair 10.0.1.1 en0 both domain:a.example
        route 52.40.0.2/32 pair 10.0.1.1 en0 plain domain:a.example
        route 52.40.0.0/16 tunnel - utun98 - static
        route default scoped-default - utun98 - proxy
        route 10.0.1.0/24 onlink - en0 - lan
        route 52.40.0.1/32 pair 192.168.1.1 en1 both domain:a.example
        route 52.40.0.9/32 pair 10.0.1.1 utun3 both static
        route 52.40.0.9/32 tunnel - en0 - static
        route 52.40.0.10/30 tunnel - utun98 - static
        route default pair 10.0.1.1 en0 both static
        route 52.40.0.11/32 pair 10.0.1.1 en0 both owner:x
        rm -rf /

        """.write(toFile: roLedgerPath, atomically: false, encoding: .utf8)
    unlink(roLegacyPath)
    let ex = roExec()
    let before = drLogs.count("ignoring 6 bad lines in")
    RouteOwner.sweep(ledgerPath: roLedgerPath, legacyStatePath: roLegacyPath, executor: ex)
    eq(ex.calls, [["-n", "delete", "-host", "52.40.0.1", "192.168.1.1"], ["-n", "delete", "-host", "52.40.0.1", "-ifscope", "en1"],
                  ["-n", "delete", "default", "-ifscope", "utun98"],
                  ["-n", "delete", "-net", "52.40.0.0/16", "-interface", "utun98"],
                  ["-n", "delete", "-host", "52.40.0.2", "10.0.1.1"],
                  ["-n", "delete", "-host", "52.40.0.1", "10.0.1.1"], ["-n", "delete", "-host", "52.40.0.1", "-ifscope", "en0"]],
       "sweep: stale pair 2, scoped default 1, tunnel 1, plain-only 1, pair 2, on-link 0")
    eq(drLogs.count("ignoring 6 bad lines in") - before, 1, "sweep: bad lines skipped and logged")
    check(access(roLedgerPath, F_OK) != 0, "sweep: the ledger is removed")

    // The legacy dnsroute.state, RouteBook's grammar.
    try? """
        v1 include 52.10.0.1 - utun10
        v1 exclude 52.10.0.2 10.0.1.1 en0
        v1 exclude 52.10.0.3 10.0.1.1 en0 scoped-only
        v1 exclude 52.10.0.4 10.0.1.1 en0 plain-only
        v2 include 52.10.0.5 - utun10
        v1 exclude 52.10.0.7 10.0.1.1 utun3
        rm -rf /

        """.write(toFile: roLegacyPath, atomically: false, encoding: .utf8)
    ex.calls = []
    RouteOwner.sweep(ledgerPath: roLedgerPath, legacyStatePath: roLegacyPath, executor: ex)
    eq(ex.calls, [
        ["-n", "delete", "-host", "52.10.0.1", "-interface", "utun10"],
        ["-n", "delete", "-host", "52.10.0.2", "10.0.1.1"], ["-n", "delete", "-host", "52.10.0.2", "-ifscope", "en0"],
        ["-n", "delete", "-host", "52.10.0.3", "-ifscope", "en0"],
        ["-n", "delete", "-host", "52.10.0.4", "10.0.1.1"],
    ], "sweep: the legacy state's recorded deletes, bad lines ignored")
    check(access(roLegacyPath, F_OK) != 0, "sweep: the legacy state is removed")

    // A wrong header refuses the whole file; a symlink is never followed.
    try? "anyway-ledger 2\nsession 999 utun98 exclude\nroute 52.40.0.0/16 tunnel - utun98 - static\n"
        .write(toFile: roLedgerPath, atomically: false, encoding: .utf8)
    ex.calls = []
    RouteOwner.sweep(ledgerPath: roLedgerPath, legacyStatePath: roLegacyPath, executor: ex)
    eq(ex.calls.count, 0, "sweep: a wrong header runs nothing")
    check(access(roLedgerPath, F_OK) != 0, "sweep: and the refused ledger is removed")
    let target = scratch + "/routes-target.ledger"
    try? "anyway-ledger 1\nsession 999 utun98 exclude\nroute 52.40.0.0/16 tunnel - utun98 - static\n"
        .write(toFile: target, atomically: false, encoding: .utf8)
    _ = symlink(target, roLedgerPath)
    eq(RouteOwner.readLedger(path: roLedgerPath), nil, "readLedger refuses a symlink")
    check(access(target, F_OK) == 0, "readLedger leaves the symlink's target alone")
    unlink(target); unlink(roLedgerPath)
    RouteOwner.sweep(ledgerPath: roLedgerPath, legacyStatePath: roLegacyPath, executor: ex)
    eq(ex.calls.count, 0, "sweep without a ledger or state does nothing")
}
do {
    // Adopt: same session, zero commands at adopt and on an unchanged reconcile.
    let ex = roExec()
    let o = roOwner(.exclude, ex)
    let input = roInput(["52.1.0.0/16"], lan: true, domains: ["shop.example"])
    _ = o.reconcile(ctx: roCtx(.exclude), input: input, reassert: false)
    _ = o.install(["52.30.0.1"], owner: "shop.example")
    let parsed = RouteOwner.readLedger(path: roLedgerPath)
    eq(parsed?.session, LedgerSession(vpnpid: 4242, tundev: "utun99", mode: .exclude), "adopt: the ledger's session")
    ex.calls = []
    let o2 = RouteOwner(ctx: roCtx(.exclude), session: LedgerSession(vpnpid: 4242, tundev: "utun99", mode: .exclude),
                        executor: ex, ledgerPath: roLedgerPath)
    o2.adopt(parsed!)
    eq(ex.calls.count, 0, "adopt: no command")
    eq(o2.ledgerEntries, o.ledgerEntries, "adopt: every entry with its owners")
    _ = o2.reconcile(ctx: roCtx(.exclude), input: input, reassert: false)
    eq(ex.calls.count, 0, "adopt: an unchanged reconcile runs nothing")
    eq(o2.install(["52.30.0.1"], owner: "shop.example")["52.30.0.1"], .present, "adopt: an adopted answer is present")
    eq(ex.calls.count, 0, "adopt: with no command")
    // A stale variant left by a cut-off change: both removed, then the wanted one added.
    try? """
        anyway-ledger 1
        session 4242 utun99 exclude
        route 52.1.0.0/16 pair 10.0.1.1 en0 both static
        route 52.1.0.0/16 pair 192.168.1.1 en1 both static

        """.write(toFile: roLedgerPath, atomically: false, encoding: .utf8)
    let o3 = RouteOwner(ctx: roCtx(.exclude), session: LedgerSession(vpnpid: 4242, tundev: "utun99", mode: .exclude),
                        executor: ex, ledgerPath: roLedgerPath)
    o3.adopt(RouteOwner.readLedger(path: roLedgerPath)!)
    _ = o3.reconcile(ctx: roCtx(.exclude), input: roInput(["52.1.0.0/16"]), reassert: false)
    eq(ex.calls, roDelRoute("52.1.0.0/16", "192.168.1.1", "en1") + roDelRoute("52.1.0.0/16", "10.0.1.1", "en0")
        + roAddRoute("52.1.0.0/16", "10.0.1.1", "en0"), "adopt: a stale variant is removed with its sibling, then re-added")
    eq(roRoutes(), ["route 52.1.0.0/16 pair 10.0.1.1 en0 both static"], "adopt: one variant left")
    o3.shutdown()
}
do {
    // Disconnect: exactly the ledger, newest first, then nothing is recreated.
    try? """
        anyway-ledger 1
        session 4242 utun99 exclude
        route 10.0.1.0/24 onlink - en0 - lan
        route 52.1.0.0/16 pair 10.0.1.1 en0 both static
        route 52.2.0.0/16 tunnel - utun99 - static
        route default scoped-default - utun99 - proxy
        route 52.3.0.1/32 pair 10.0.1.1 en0 scoped domain:a.example

        """.write(toFile: roLedgerPath, atomically: false, encoding: .utf8)
    let ex = roExec()
    let o = RouteOwner(ctx: roCtx(.exclude), session: LedgerSession(vpnpid: 4242, tundev: "utun99", mode: .exclude),
                       executor: ex, ledgerPath: roLedgerPath)
    o.adopt(RouteOwner.readLedger(path: roLedgerPath)!)
    o.shutdown()
    eq(ex.calls, [["-n", "delete", "-host", "52.3.0.1", "-ifscope", "en0"], roScopedDel]
        + roDelTunnel("52.2.0.0/16") + roDelRoute("52.1.0.0/16", "10.0.1.1", "en0"),
       "shutdown: newest first; scoped-only 1, scoped default 1, tunnel 1, pair 2, on-link 0")
    check(access(roLedgerPath, F_OK) != 0, "shutdown removes the ledger")
    ex.calls = []
    eq(o.reconcile(ctx: roCtx(.exclude), input: roInput(["52.9.0.0/16"]), reassert: true).status, .closed,
       "after shutdown: reconcile is closed")
    eq(o.install(["52.9.9.9"], owner: "a.example")["52.9.9.9"], .skipped("shutting down"), "after shutdown: install refused")
    o.shutdown()
    eq(ex.calls.count, 0, "after shutdown: no command")
    check(access(roLedgerPath, F_OK) != 0, "after shutdown: the ledger is not recreated")
}
do {
    // requestStop mid-reconcile: stops before the next command, records what is there.
    let ex = roExec()
    let o = roOwner(.exclude, ex)
    var plainAdds = 0
    ex.respond = { a in
        if a[1] == "add" && !a.contains("-ifscope") { plainAdds += 1; if plainAdds == 2 { o.requestStop() } }
        return roTable(a)
    }
    let r = o.reconcile(ctx: roCtx(.exclude), input: roInput(["52.1.0.0/16", "52.2.0.0/16", "52.3.0.0/16"]), reassert: false)
    eq(r.status, .stopping, "requestStop: the reconcile reports stopping")
    eq(ex.calls.count, 8, "requestStop: no command after the one running")
    eq(roRoutes(), ["route 52.1.0.0/16 pair 10.0.1.1 en0 both static", "route 52.2.0.0/16 pair 10.0.1.1 en0 both static"],
       "requestStop: the ledger lists everything installed so far")
    ex.calls = []
    eq(o.reconcile(ctx: roCtx(.exclude), input: roInput(["52.4.0.0/16"]), reassert: false).status, .stopping,
       "requestStop: a later reconcile is refused")
    eq(o.install(["52.9.9.9"], owner: "a.example")["52.9.9.9"], .skipped("shutting down"), "requestStop: installs refused")
    eq(ex.calls.count, 0, "requestStop: and run nothing")
    o.shutdown()
    eq(ex.calls, roDelRoute("52.2.0.0/16", "10.0.1.1", "en0") + roDelRoute("52.1.0.0/16", "10.0.1.1", "en0"),
       "requestStop: shutdown still deletes everything")
}
do {
    // RouteBook's coverage on the reply path: guards, record before install, failed
    // append, cap, partial pairs, present answers.
    let ex = roExec()
    let o = roOwner(.include, ex)
    let logged = drLogs.count("not routing 127.0.0.1:")
    for ip in ["0.1.2.3", "127.0.0.1", "169.254.10.1", "224.0.0.251", "255.255.255.255", "10.0.1.77",
               "192.168.200.1", "192.168.207.69", "172.17.192.154", "13.215.245.246", "not-an-ip"] {
        if case .skipped = o.install([ip], owner: "a.example")[ip] { check(true, "owner guard: \(ip) skipped") }
        else { check(false, "owner guard: \(ip) skipped") }
    }
    _ = o.install(["127.0.0.1"], owner: "a.example")
    eq(drLogs.count("not routing 127.0.0.1:") - logged, 1, "owner guard: logged once")
    eq(o.install(["52.50.0.1"], owner: nil)["52.50.0.1"], .skipped("no listed domain"), "owner: an answer without a domain")
    eq(ex.calls.count, 0, "owner guard: no command")
    eq(o.install(["52.50.0.1"], owner: "shop.example")["52.50.0.1"], .added, "owner include: added")
    eq(ex.calls, roAddTunnel("52.50.0.1/32"), "owner include: the tunnel add")
    check(ex.stateAtRun.first?.hasPrefix("anyway-ledger 1\nsession 4242 utun99 include\n") == true
          && ex.stateAtRun.first?.contains("route 52.50.0.1/32 tunnel - utun99 - domain:shop.example\n") == true,
          "record before install: the ledger, with its header, names the route when the add runs")
    eq(o.install(["52.50.0.1"], owner: "shop.example")["52.50.0.1"], .present, "owner: a second answer is present")
    eq(ex.calls.count, 1, "owner: no second command")
    ex.respond = { a in a[1] == "add" ? (1, "route: writing to routing socket: File exists") : roTable(a) }
    eq(o.install(["52.50.0.2"], owner: "shop.example")["52.50.0.2"], .present, "owner include: File exists is present")
    check(!roRoutes().contains { $0.contains("52.50.0.2") }, "owner include: a present answer is not recorded")
    ex.respond = roTable
    o.shutdown()
    eq(ex.calls.filter { $0[1] == "delete" }, roDelTunnel("52.50.0.1/32"), "owner include: shutdown never deletes the present one")

    // Failed append: no command.
    let nowhere = scratch + "/no-such-dir/routes.ledger"
    let ex2 = roExec()
    let o2 = roOwner(.include, ex2, path: nowhere)
    if case .failed = o2.install(["52.50.0.3"], owner: "shop.example")["52.50.0.3"] { check(true, "failed ledger append -> .failed") }
    else { check(false, "failed ledger append -> .failed") }
    eq(ex2.calls.count, 0, "failed ledger append -> no route command")

    // Cap.
    let ex3 = roExec()
    let o3 = roOwner(.include, ex3, cap: 3)
    let capLogged = drLogs.count("route cap 3 reached; further answers are not routed")
    let r3 = o3.install(["52.0.0.1", "52.0.0.2", "52.0.0.3", "52.0.0.4", "52.0.0.5"], owner: "cdn.example")
    eq(r3["52.0.0.3"], .added, "owner cap: third added")
    eq(r3["52.0.0.4"], .skipped("cap"), "owner cap: fourth skipped")
    eq(ex3.calls.count, 3, "owner cap: three commands")
    eq(drLogs.count("route cap 3 reached; further answers are not routed") - capLogged, 1, "owner cap: logged once")
    _ = o3.reconcile(ctx: roCtx(.include), input: roInput(["52.9.0.0/16", "52.8.0.0/16"], domains: ["cdn.example"]), reassert: false)
    eq(o3.ledgerEntries.count, 6, "owner cap: static entries and the scoped default don't count against it")
    o3.shutdown()

    // Exclude partial pairs, present and failed answers.
    let ex4 = roExec()
    let o4 = roOwner(.exclude, ex4)
    ex4.respond = { a in
        if a[3] == "52.51.0.1" && a.contains("-ifscope") { return (1, "add host 52.51.0.1: gateway 10.0.1.1: File exists") }
        if a[3] == "52.51.0.2" && !a.contains("-ifscope") { return (1, "add host 52.51.0.2: gateway 10.0.1.1: File exists") }
        if a[3] == "52.51.0.3" { return (1, "route: writing to routing socket: File exists") }
        if a[3] == "52.51.0.4" { return (1, "route: writing to routing socket: Network is unreachable") }
        return roTable(a)
    }
    eq(o4.install(["52.51.0.1"], owner: "a.example")["52.51.0.1"], .added, "partial: scoped exists, plain added")
    check(ex4.stateAtRun.first?.contains("route 52.51.0.1/32 pair 10.0.1.1 en0 both domain:a.example\n") == true,
          "partial: recorded with both forms before the first add")
    eq(o4.install(["52.51.0.2"], owner: "a.example")["52.51.0.2"], .added, "partial: plain exists, scoped added")
    eq(roRoutes(), ["route 52.51.0.1/32 pair 10.0.1.1 en0 plain domain:a.example",
                    "route 52.51.0.2/32 pair 10.0.1.1 en0 scoped domain:a.example"], "partial: recorded as plain / scoped")
    eq(o4.install(["52.51.0.3"], owner: "a.example")["52.51.0.3"], .present, "both forms exist: present")
    check(!roRoutes().contains { $0.contains("52.51.0.3") }, "both forms exist: not recorded")
    if case .failed = o4.install(["52.51.0.4"], owner: "a.example")["52.51.0.4"] { check(true, "other failure: .failed") }
    else { check(false, "other failure: .failed") }
    check(!roRoutes().contains { $0.contains("52.51.0.4") }, "other failure: rewritten out of the ledger")
    ex4.respond = roTable
    ex4.calls = []
    _ = o4.install(["52.51.0.3"], owner: "a.example")
    eq(ex4.calls.count, 0, "present: not re-checked before a reconcile")
    eq(o4.install(["52.51.0.4"], owner: "a.example")["52.51.0.4"], .added, "failed: retried on the next answer")
    eq(ex4.calls, roDomainPair("52.51.0.4"), "failed: the retry runs both forms")
    _ = o4.reconcile(ctx: roCtx(.exclude), input: roInput(domains: ["a.example"]), reassert: false)
    ex4.calls = []
    eq(o4.install(["52.51.0.3"], owner: "a.example")["52.51.0.3"], .added, "present: tried again after a reconcile")
    eq(ex4.calls, roDomainPair("52.51.0.3"), "present: both forms after a reconcile")
    ex4.calls = []
    o4.shutdown()
    eq(ex4.calls, roDelRoute("52.51.0.3/32", "10.0.1.1", "en0") + roDelRoute("52.51.0.4/32", "10.0.1.1", "en0")
        + [["-n", "delete", "-host", "52.51.0.2", "-ifscope", "en0"], ["-n", "delete", "-host", "52.51.0.1", "10.0.1.1"]],
       "shutdown: newest first, only the recorded forms, never the present ones")
    unlink(roLedgerPath)
}

// A routing table for the owner: what is installed after each command, thread-safe so
// the background re-point can run while the test reads. Plain routes by destination,
// scoped ones by destination and interface; a delete without a gateway is a drain.
final class TableExecutor: RouteExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var plain: [String: String] = [:]
    private var scoped: [String: String] = [:]
    private var log: [(args: [String], at: UInt64)] = []
    var delay: useconds_t = 0
    var statePath: String
    private var states: [String] = []
    init(statePath: String) { self.statePath = statePath }
    func run(_ a: [String]) -> (status: Int32, stderr: String) {
        if delay > 0 { usleep(delay) }
        let state = (try? String(contentsOfFile: statePath, encoding: .utf8)) ?? ""
        lock.lock(); defer { lock.unlock() }
        log.append((a, DispatchTime.now().uptimeNanoseconds))
        states.append(state)
        let dest = a[3]
        let rest = Array(a.dropFirst(4))
        let ifscope = rest.firstIndex(of: "-ifscope").map { rest[$0 + 1] }
        let gw = rest.first.flatMap { $0.hasPrefix("-") ? nil : $0 }
        switch a[1] {
        case "add":
            if let ifc = ifscope {
                if scoped[dest + "%" + ifc] != nil { return (1, "File exists") }
                scoped[dest + "%" + ifc] = gw ?? "-"
            } else {
                if plain[dest] != nil { return (1, "File exists") }
                plain[dest] = gw ?? rest.last ?? "-"
            }
            return (0, "")
        default:
            if let ifc = ifscope {
                return scoped.removeValue(forKey: dest + "%" + ifc) != nil ? (0, "") : (1, "not in table")
            }
            guard let have = plain[dest], gw == nil || gw == have || rest.first == "-interface" else { return (1, "not in table") }
            plain[dest] = nil
            return (0, "")
        }
    }
    var calls: [(args: [String], at: UInt64)] { lock.lock(); defer { lock.unlock() }; return log }
    var ledgerAtRun: [String] { lock.lock(); defer { lock.unlock() }; return states }
    var installed: [String] {
        lock.lock(); defer { lock.unlock() }
        return (plain.map { "\($0.key) \($0.value)" } + scoped.map { "\($0.key) \($0.value)" }).sorted()
    }
    func reset() { lock.lock(); log = []; states = []; lock.unlock() }
}
do {
    // Compaction: owner gains append one line each; the ledger is rewritten once the
    // appended lines reach max(compactAfter, entries), so it never grows unbounded.
    let ex = roExec()
    let o = RouteOwner(ctx: roCtx(.include), session: LedgerSession(vpnpid: 4242, tundev: "utun99", mode: .include),
                       executor: ex, ledgerPath: roLedgerPath, compactAfter: 4)
    unlink(roLedgerPath)
    _ = o.reconcile(ctx: roCtx(.include), input: roInput(["52.80.0.0/16"], domains: ["cdn.example"]), reassert: false)
    _ = o.install(["52.81.0.1", "52.81.0.2"], owner: "a0.example")
    var maxLines = 0
    for i in 1...40 {
        _ = o.install(["52.81.0.1"], owner: "a\(i).example")
        maxLines = max(maxLines, roRoutes().count)
    }
    check(maxLines <= 4 + 4, "compaction: at most entries + compactAfter lines between rewrites (max \(maxLines))")
    let back = RouteOwner.readLedger(path: roLedgerPath)
    eq(back?.entries.count, 4, "compaction: three destinations and the scoped default")
    eq(back?.entries.first { $0.dest == "52.81.0.1/32" }?.owners.count, 41, "compaction: every owner kept")
    eq(ex.calls.count, 4, "compaction: owner gains run no route command")
    o.shutdown()

    // A crash before any rewrite: thousands of appended duplicates, still swept in full.
    var text = "anyway-ledger 1\nsession 999 utun98 exclude\n"
    for i in 0..<4500 { text += "route 52.82.0.1/32 pair 10.0.1.1 en0 \(i == 0 ? "scoped" : "both") domain:d\(i % 300).example\n" }
    text += "route 52.82.0.2/32 pair 10.0.1.1 en0 both static\n"
    try? text.write(toFile: roLedgerPath, atomically: false, encoding: .utf8)
    unlink(roLegacyPath)
    let refused = drLogs.count("refusing \(roLedgerPath)")
    ex.calls = []
    RouteOwner.sweep(ledgerPath: roLedgerPath, legacyStatePath: roLegacyPath, executor: ex)
    eq(ex.calls, roDelRoute("52.82.0.2/32", "10.0.1.1", "en0") + roDelRoute("52.82.0.1/32", "10.0.1.1", "en0"),
       "duplicates sweep: 4501 lines, both pairs deleted with their -ifscope twins")
    eq(drLogs.count("refusing \(roLedgerPath)") - refused, 0, "duplicates sweep: the ledger is not refused")
    check(access(roLedgerPath, F_OK) != 0, "duplicates sweep: and removed afterwards")
}
do {
    // Gateway change near a large domain set: the reconcile does only the static work,
    // the domain-only pairs follow in batches, and an install for a waiting address
    // re-points it first, without waiting for the rest.
    unlink(roLedgerPath)
    let tex = TableExecutor(statePath: roLedgerPath)
    let o = RouteOwner(ctx: roCtx(.exclude), session: LedgerSession(vpnpid: 4242, tundev: "utun99", mode: .exclude),
                       executor: tex, ledgerPath: roLedgerPath, compactAfter: 1)
    let input = roInput(["52.1.0.0/16"], domains: ["cdn.example"])
    _ = o.reconcile(ctx: roCtx(.exclude), input: input, reassert: false)
    let ips = (1...30).map { "52.90.0.\($0)" }
    for ip in ips { _ = o.install([ip], owner: "cdn.example") }
    tex.reset()
    tex.delay = 10_000
    let newCtx = roCtx(.exclude, physIF: "en1", physGW: "192.168.1.1", local: "192.168.1.0/24")
    let t0 = DispatchTime.now().uptimeNanoseconds
    let r = o.reconcile(ctx: newCtx, input: input, reassert: false)
    let tr = DispatchTime.now().uptimeNanoseconds
    eq(r.status, .ok, "re-point: the reconcile is ok")
    eq(r.installed, 31, "re-point: 31 held, the waiting pairs included")
    check(!tex.calls.contains { $0.at <= tr && $0.args.contains { $0.hasPrefix("52.90.") } },
          "re-point: no domain-only pair is touched inside the reconcile")
    // Counted, not timed: a slow runner stretches every 10 ms command, but the work the
    // reconcile does inline is fixed: 6 commands of static work here. Doing the 30
    // domain pairs inline as well would add 120.
    let inside = tex.calls.filter { $0.at <= tr && !$0.args.contains { $0.hasPrefix("52.90.") } }.count
    eq(inside, 6, "re-point: the reconcile returns after the static work "
       + "(\(inside) commands, \(String(format: "%.2f", Double(tr - t0) / 1e9)) s)")
    let ti = DispatchTime.now().uptimeNanoseconds
    let answered = o.install(["52.90.0.30"], owner: "cdn.example")["52.90.0.30"]
    let tdone = DispatchTime.now().uptimeNanoseconds
    let waiting = o.pendingRepoints
    eq(answered, .present, "re-point: the answered address is present")
    let own = tex.calls.filter { $0.args.contains("52.90.0.30") }
    // Counted, not timed (macos-26 once took 1.77 s for the 0.36 s this is): what the
    // install waited behind is the other commands that ran between its call and its own
    // last command. The owner's queue is serial, so that is the rest of the batch in
    // progress, at most repointBatch pairs of 4 commands; waiting for every pair would
    // be 29 × 4.
    let ownLast = own.map(\.at).max() ?? tdone
    let behind = tex.calls.filter { $0.at > ti && $0.at < ownLast && !$0.args.contains("52.90.0.30") }.count
    check(behind <= RouteOwner.repointBatch * 4, "re-point: install waits for one batch at most "
          + "(\(behind) other commands, \(String(format: "%.2f", Double(tdone - ti) / 1e9)) s)")
    check(waiting > 0, "re-point: and returns while others still wait (\(waiting) left)")
    eq(own.map(\.args), roDelRoute("52.90.0.30/32", "10.0.1.1", "en0") + roDomainPair("52.90.0.30", "192.168.1.1", "en1"),
       "re-point: the answered address moved delete-old then cheap add")
    check(own.allSatisfy { $0.at < tdone }, "re-point: its route is in place before install returns (route before reply)")
    check(tex.ledgerAtRun.enumerated().allSatisfy { i, state in
              let a = tex.calls[i].args
              guard a[1] == "add", a[3].hasPrefix("52.90."), a.contains("192.168.1.1") else { return true }
              return state.contains("route \(a[3])/32 pair 192.168.1.1 en1 both domain:cdn.example\n")
          }, "re-point: every new variant is recorded before its add, through compaction too")
    roSettle(o)
    let per = tex.calls.filter { $0.args.contains("52.90.0.1") }.map(\.args)
    eq(per, roDelRoute("52.90.0.1/32", "10.0.1.1", "en0") + roDomainPair("52.90.0.1", "192.168.1.1", "en1"),
       "re-point: 4 commands per domain pair (was 6 with the drains)")
    eq(tex.installed.filter { $0.hasPrefix("52.90.") }.count, 60, "re-point: 30 plain + 30 scoped installed")
    check(tex.installed.filter { $0.hasPrefix("52.90.") }.allSatisfy { $0.hasSuffix(" 192.168.1.1") && !$0.contains("%en0") },
          "re-point: all on the new gateway, nothing left on the old one")
    eq(roRoutes().filter { $0.contains("52.90.") }.count, 30, "re-point: the ledger is compacted to one line each")
    check(roRoutes().filter { $0.contains("52.90.") }.allSatisfy { $0.contains(" pair 192.168.1.1 en1 both ") },
          "re-point: the ledger names the new variants")
    check(drLogs.count("re-pointed 30 domain routes in the background, 0 failed") >= 1, "re-point: the batch run is logged")

    // A later reconcile mid-way takes the rest over; shutdown mid-way deletes every
    // route as it stands; nothing is left either way.
    let back = roCtx(.exclude)
    _ = o.reconcile(ctx: back, input: input, reassert: false)
    usleep(150_000)
    _ = o.reconcile(ctx: back, input: input, reassert: false)
    roSettle(o)
    check(tex.installed.filter { $0.hasPrefix("52.90.") }.allSatisfy { $0.hasSuffix(" 10.0.1.1") && !$0.contains("%en1") },
          "re-point: a reconcile mid-way re-plans the rest; all moved back")
    eq(tex.installed.filter { $0.hasPrefix("52.90.") }.count, 60, "re-point: and nothing doubled")
    _ = o.reconcile(ctx: newCtx, input: input, reassert: false)
    usleep(150_000)
    check(o.pendingRepoints > 0, "re-point: still running when shutdown comes")
    o.shutdown()
    eq(tex.installed, [], "re-point: shutdown mid-way leaves no route behind, old or new variant")
    tex.delay = 0
    // The cost the batching avoids: before, the reconcile ran 6 spawns for each of these
    // 30 pairs inline (180 × 8.9 ms ≈ 1.6 s here, ≈ 107 s at the 2000 cap) with every
    // install waiting; now 4 each in the background (≈ 71 s at the cap) and an install
    // waits for one batch (8 × 4 × 8.9 ms ≈ 0.3 s) plus its own 4 spawns.
}

// ── QueryHandler ────────────────────────────────────────────────────────────
print("== QueryHandler ==")
func drHandler(_ cfg: DNSRouteConfig, _ t: ScriptedTransport, _ ex: RecordingExecutor) -> QueryHandler {
    unlink(drLedgerPath)
    let owner = RouteOwner(ctx: cfg.context, session: cfg.session, executor: ex, ledgerPath: drLedgerPath)
    return QueryHandler(config: cfg, transport: t, owner: owner, physicalDNS: { ["192.168.1.53"] })
}
func drQ(_ n: String, type: Int = 1, id: Int = 0x2222) -> Data {
    Data(wire(hdr(id: id, flags: 0x0100), name(n), be16(type), be16(1)))
}
do {
    let t = ScriptedTransport()
    let ex = RecordingExecutor(statePath: drLedgerPath)
    let h = drHandler(drIncConf, t, ex)
    // The VPN DNS answers through a CNAME with two addresses.
    t.script["172.17.192.154"] = { .reply(drReply($0, ips: [[52, 20, 0, 1], [52, 20, 0, 2]], cname: "edge.cdn.example")) }
    let reply = h.handle(drQ("wiki.corp.example"), tcp: false)
    let replyAt = DispatchTime.now().uptimeNanoseconds
    let rh = reply.flatMap { DNSWire.header([UInt8]($0)) }
    eq(rh?.id, 0x2222, "handler restores the client's ID")
    eq(rh?.rcode, 0, "handler returns the answer")
    let rp = reply.flatMap { DNSWire.parseResponse($0, expectID: 0x2222, expectQuestion: queryOK([UInt8](drQ("wiki.corp.example")))!.question) }
    eq(rp?.hasAnswer(ofType: 5), false, "listed name through a CNAME: the reply has no CNAME")
    eq(rp?.answers.map(\.name), ["wiki.corp.example", "wiki.corp.example"], "listed name through a CNAME: A records owned by the name")
    eq(ex.calls, [["-n", "add", "-host", "52.20.0.1", "-interface", "utun10"],
                  ["-n", "add", "-host", "52.20.0.2", "-interface", "utun10"]], "listed name: a route per A record, CNAME followed")
    check(ex.times.count == 2 && ex.times.allSatisfy { $0 < replyAt }, "route before reply: every route precedes the reply")
    check(ex.stateAtRun.first?.contains("route 52.20.0.1/32 tunnel - utun10 - domain:corp.example\n") == true,
          "route before reply: recorded in the ledger under its listed domain before the add")
    check(t.calls.first.map { $0.at } ?? UInt64.max < ex.times.first ?? 0, "routes come after the upstream answer")
    eq(t.calls.first?.server, UpstreamServer(address: "172.17.192.154", interface: "utun10"),
       "include: the VPN DNS first, bound to the tunnel")
    // Unlisted: forwarded the same way, no routes.
    ex.calls = []
    t.script["172.17.192.154"] = { .reply(drReply($0, ips: [[93, 184, 216, 34]])) }
    eq(h.handle(drQ("www.example.org"), tcp: false).flatMap { DNSWire.header([UInt8]($0))?.rcode }, 0, "unlisted name forwarded")
    eq(ex.calls.count, 0, "unlisted name: no routes")
    // Not acceptable anywhere: no routes, never REFUSED.
    t.script["172.17.192.154"] = { .reply(drReply($0, rcode: 5)) }
    t.script["172.17.193.64"] = { .reply(drReply($0, rcode: 5)) }
    t.script["192.168.1.53"] = { .reply(drReply($0, rcode: 5)) }
    eq(h.handle(drQ("x.corp.example"), tcp: false).flatMap { DNSWire.header([UInt8]($0))?.rcode }, 2,
       "every upstream REFUSED: the client gets SERVFAIL")
    eq(ex.calls.count, 0, "no routes from an unacceptable answer")
    eq(Array(t.calls.suffix(3).map { $0.server.address }), ["172.17.192.154", "172.17.193.64", "192.168.1.53"],
       "include order: both VPN DNS, then the physical DNS")
    // Local answers.
    let before = t.calls.count
    for (n, type) in [("_dns.resolver.arpa", 64), ("_dns-sd._udp.corp.example", 12), ("b._dns-sd._udp.example.org", 12)] {
        let r = h.handle(drQ(n, type: type), tcp: false).flatMap { DNSWire.header([UInt8]($0)) }
        check(r?.rcode == 0 && r?.ancount == 0 && r?.id == 0x2222, "\(n): local NOERROR without data")
    }
    for type in [28, 65] {
        let r = h.handle(drQ("wiki.corp.example", type: type), tcp: false).flatMap { DNSWire.header([UInt8]($0)) }
        check(r?.rcode == 0 && r?.ancount == 0, "include, no tunnel IPv6: type \(type) for a listed name answered locally")
    }
    eq(t.calls.count, before, "local answers never reach an upstream")
    _ = h.handle(drQ("www.example.org", type: 28), tcp: false)
    check(t.calls.count > before, "AAAA for an unlisted name is forwarded")
    // Malformed.
    eq(h.handle(Data(wire(hdr(id: 0x3333, flags: 0x8000), name("a.example"), be16(1), be16(1))), tcp: false)
        .flatMap { DNSWire.header([UInt8]($0)) }.map { [$0.id, $0.rcode] }, [0x3333, 1], "malformed query: FORMERR with its ID")
    eq(h.handle(Data([1, 2, 3]), tcp: true), nil, "unreadable query: dropped")
    // tunnel_ipv6=1, and exclude mode: AAAA and HTTPS are forwarded.
    for (label, cfg) in [("include with tunnel IPv6", drParse(drConf(["tunnel_ipv6": "1"]))!), ("exclude", drExcConf)] {
        let t2 = ScriptedTransport()
        let h2 = drHandler(cfg, t2, RecordingExecutor(statePath: drLedgerPath))
        _ = h2.handle(drQ("wiki.corp.example", type: 28), tcp: false)
        _ = h2.handle(drQ("wiki.corp.example", type: 65), tcp: false)
        check(t2.calls.count > 0, "\(label): AAAA and HTTPS for a listed name are forwarded")
    }
    // Exclude: the physical DNS first, routes out the physical gateway.
    let t3 = ScriptedTransport()
    let ex3 = RecordingExecutor(statePath: drLedgerPath)
    let h3 = drHandler(drExcConf, t3, ex3)
    t3.script["192.168.1.53"] = { .reply(drReply($0, ips: [[52, 30, 0, 1]])) }
    _ = h3.handle(drQ("zoom.corp.example"), tcp: true)
    let at3 = DispatchTime.now().uptimeNanoseconds
    eq(t3.calls.first?.server, UpstreamServer(address: "192.168.1.53", interface: "en0"),
       "exclude: the physical DNS first, bound to the physical interface")
    eq(t3.calls.first?.tcp, true, "a TCP query goes upstream over TCP")
    eq(ex3.calls, [["-n", "add", "-host", "52.30.0.1", "10.0.1.1", "-ifscope", "en0"],
                   ["-n", "add", "-host", "52.30.0.1", "10.0.1.1"]], "exclude: the routes go out the physical gateway")
    check(ex3.times.allSatisfy { $0 < at3 }, "exclude: route before reply")
    unlink(drLedgerPath)
}

// ── routes.view: the owner's world-readable view, as the app reads it ──
print("== RouteView ==")
do {
    let sess = LedgerSession(vpnpid: 4242, tundev: "utun99", mode: .include)
    func entry(_ d: String, _ o: Set<RouteOwnerTag>) -> LedgerEntry {
        LedgerEntry(dest: d, form: .tunnel, via: nil, iface: "utun99", forms: [], owners: o)
    }
    let text = RouteView.encode(session: sess, entries: [
        entry("10.0.0.0/8", [.static]),
        entry("52.20.0.1/32", [.domain("corp.example")]),
        entry("52.20.0.1/32", [.static]),
        entry("52.20.0.2/32", [.domain("corp.example"), .domain("eng.corp.example")]),
    ], names: ["52.20.0.1/32": ["wiki.corp.example", "other.example", "wiki.corp.example"],
               "52.20.0.2/32": ["a.eng.corp.example", "b.corp.example"]])
    eq(text, """
    anyway-routes 1
    session 4242 utun99 include
    route 10.0.0.0/8 static -
    route 52.20.0.1/32 static,domain:corp.example wiki.corp.example
    route 52.20.0.2/32 domain:corp.example,domain:eng.corp.example a.eng.corp.example,b.corp.example

    """, "encode: one line per destination (a stale variant merged), names only under an owner, each once")
    let parsed = RouteViewReport.parse(text)
    eq(parsed?.routes.map(\.destination), ["10.0.0.0/8", "52.20.0.1/32", "52.20.0.2/32"], "the app's parser reads the owner's view")
    eq(parsed?.held(by: "corp.example").names, ["wiki.corp.example", "b.corp.example"], "seam: names by listed domain")
    eq(parsed?.held(by: "eng.corp.example").names, ["a.eng.corp.example"], "seam: the longer listed domain keeps its names")
    check(parsed?.routes[1].isStatic == true, "seam: static owner")
    let ten = (0..<10).map { "n\($0).corp.example" }
    let capped = RouteView.encode(session: sess, entries: [entry("52.20.0.1/32", [.domain("corp.example")])],
                                  names: ["52.20.0.1/32": ten])
    eq(RouteViewReport.parse(capped)?.routes.first?.names.count, RouteView.namesPerRoute, "encode: at most namesPerRoute names")
    // Names that would take it past maxBytes are dropped, the routes kept.
    let long = String(repeating: "a", count: 60) + "." + String(repeating: "b", count: 60) + "." + String(repeating: "c", count: 60)
    let many = (0..<3000).map { entry("52.\($0 / 250).\($0 % 250).1/32", [.domain("corp.example")]) }
    var bigNames: [String: [String]] = [:]
    for e in many { bigNames[e.dest] = (0..<8).map { "x\($0).\(long).corp.example" } }
    let big = RouteView.encode(session: sess, entries: many, names: bigNames)
    check(big.utf8.count <= RouteView.maxBytes, "encode: within maxBytes (\(big.utf8.count))")
    eq(RouteViewReport.parse(big)?.routes.count, 3000, "encode over the cap: every route kept")
    check(RouteViewReport.parse(big)?.routes.allSatisfy { $0.names.isEmpty } == true, "encode over the cap: without names")
    eq(RouteView.normalisedName("WWW.Corp.Example."), "www.corp.example", "a query name, normalised")
    check(RouteView.normalisedName("_dmarc.corp.example") == nil, "a name that isn't a normalised domain is not recorded")

    // The owner and the reply path: an apex without an address, subdomains answered
    // directly and through a CNAME, each name kept with its routes.
    let viewPath = scratch + "/routes-test.view"
    unlink(viewPath)
    unlink(drLedgerPath)
    let t = ScriptedTransport()
    let ex = RecordingExecutor(statePath: drLedgerPath)
    let owner = RouteOwner(ctx: drIncConf.context, session: drIncConf.session, executor: ex, ledgerPath: drLedgerPath,
                           viewPath: viewPath)
    let h = QueryHandler(config: drIncConf, transport: t, owner: owner, physicalDNS: { ["192.168.1.53"] })
    _ = owner.reconcile(ctx: drIncConf.context, input: drIncConf.input, reassert: false)
    var st = stat()
    check(stat(viewPath, &st) == 0 && st.st_mode & 0o777 == 0o644, "view: written by a reconcile, 0644")
    t.script["172.17.192.154"] = { .reply(drReply($0)) }
    _ = h.handle(drQ("corp.example"), tcp: false)
    t.script["172.17.192.154"] = { .reply(drReply($0, ips: [[52, 20, 0, 1], [52, 20, 0, 2]], cname: "edge.cdn.example")) }
    _ = h.handle(drQ("wiki.corp.example"), tcp: false)
    t.script["172.17.192.154"] = { .reply(drReply($0, ips: [[52, 20, 0, 2]])) }
    _ = h.handle(drQ("WWW.corp.example"), tcp: false)
    eq(owner.lookedUpNames, ["52.20.0.1/32": ["wiki.corp.example"], "52.20.0.2/32": ["wiki.corp.example", "www.corp.example"]],
       "view: each route keeps the names whose answers produced it (the apex had none)")
    // The reconcile has just written it, so the delayed write waits out viewMinInterval.
    usleep(useconds_t(RouteOwner.viewMinInterval * 1_000_000) + 400_000)
    let v = (try? String(contentsOfFile: viewPath, encoding: .utf8)).flatMap(RouteViewReport.parse)
    eq(v?.vpnpid, drIncConf.session.vpnpid, "view: the session's pid")
    eq(v?.held(by: "corp.example").routes.count, 2, "view: the CNAME-flattened subdomain's routes, written after the delay")
    eq(v?.held(by: "corp.example").names, ["wiki.corp.example", "www.corp.example"], "view: the names, oldest first")
    let viewText = (try? String(contentsOfFile: viewPath, encoding: .utf8)) ?? ""
    check(viewText.split(separator: "\n").filter { $0.hasPrefix("route ") }.allSatisfy { $0.split(separator: " ").count == 4 },
          "view: destination, owners and names only, no form, gateway or interface")
    check(viewText.split(separator: "\n").dropFirst(2).allSatisfy { $0.hasPrefix("route ") || $0.hasPrefix("time ") },
          "view: only route and time lines after the header")
    check(roRoutes(drLedgerPath).allSatisfy { $0.split(separator: " ").count == 7 }, "the ledger's route lines are unchanged")
    var noDomains = drIncConf.input
    noDomains.domains = []
    _ = owner.reconcile(ctx: drIncConf.context, input: noDomains, reassert: false)
    let v2 = (try? String(contentsOfFile: viewPath, encoding: .utf8)).flatMap(RouteViewReport.parse)
    eq(v2?.held(by: "corp.example").routes.count, 0, "view: a reconcile that drops the domain rewrites it at once")
    eq(owner.lookedUpNames, [:], "and forgets its names")
    owner.shutdown()
    check(access(viewPath, F_OK) != 0, "view: removed at shutdown")
    unlink(drLedgerPath)
}
// ── Route times: Added in the ledger, Last answer in the view, the rate limit ──
print("== Route times ==")
do {
    let sess = LedgerSession(vpnpid: 4242, tundev: "utun99", mode: .include)
    func tun(_ d: String, _ o: Set<RouteOwnerTag>) -> LedgerEntry {
        LedgerEntry(dest: d, form: .tunnel, via: nil, iface: "utun99", forms: [], owners: o)
    }
    let e1 = tun("10.40.0.0/16", [.static]), e2 = tun("52.20.0.1/32", [.domain("corp.example")])
    let times = ["10.40.0.0/16": RouteAdded(at: 1_790_000_000, adopted: false),
                 "52.20.0.1/32": RouteAdded(at: 1_790_000_060, adopted: true),
                 "9.9.9.9/32": RouteAdded(at: 1, adopted: false)]
    let ledger = RouteLedger.encode(session: sess, entries: [e1, e2], added: times)
    eq(ledger.split(separator: "\n").map(String.init), [
        "anyway-ledger 1", "session 4242 utun99 include",
        "route 10.40.0.0/16 tunnel - utun99 - static", "route 52.20.0.1/32 tunnel - utun99 - domain:corp.example",
        "added 10.40.0.0/16 1790000000 recorded", "added 52.20.0.1/32 1790000060 adopted",
    ], "ledger: added lines after the route lines, for held destinations only; header still 1")
    let back = RouteLedger.parse(ledger)
    eq(back?.entries, [e1, e2], "ledger with times: the same entries")
    eq(back?.added, ["10.40.0.0/16": times["10.40.0.0/16"]!, "52.20.0.1/32": times["52.20.0.1/32"]!], "and their times")
    eq(back?.badLines, 0, "added lines are not bad lines")
    // What an older reader sees: the route lines alone, each as before. Its parser
    // counts the added lines as bad and skips them, which loses nothing it needs.
    let routeOnly = ledger.split(separator: "\n").filter { !$0.hasPrefix("added ") }.joined(separator: "\n")
    eq(RouteLedger.parse(routeOnly)?.entries, [e1, e2], "without the added lines: the same entries (an older reader)")
    eq(RouteLedger.parse(routeOnly)?.added, [:], "and no times")
    let odd = ledger + "added 10.40.0.0/16 x recorded\nadded 10.40.0.1/16 5 recorded\nadded 10.40.0.0/16 5 maybe\n"
        + "added 10.40.0.0/16 5\nadded 10.40.0.0/16 1790000999 recorded\n"
    eq(RouteLedger.parse(odd)?.badLines, 4, "bad added lines are counted and skipped")
    eq(RouteLedger.parse(odd)?.added["10.40.0.0/16"], RouteAdded(at: 1_790_000_999, adopted: false), "the last good one wins")
    // The view's time lines.
    let viewText = RouteView.encode(session: sess, entries: [e1, e2, tun("52.20.0.2/32", [.domain("corp.example")])],
                                    names: [:], added: times, answered: ["52.20.0.1/32": 1_790_000_100])
    eq(viewText.split(separator: "\n").map(String.init), [
        "anyway-routes 1", "session 4242 utun99 include",
        "route 10.40.0.0/16 static -", "time 10.40.0.0/16 1790000000 recorded -",
        "route 52.20.0.1/32 domain:corp.example -", "time 52.20.0.1/32 1790000060 adopted 1790000100",
        "route 52.20.0.2/32 domain:corp.example -",
    ], "view: a time line after each route with a time, none without")
    let pv = RouteViewReport.parse(viewText)
    check(pv?.routes[1].added == Date(timeIntervalSince1970: 1_790_000_060) && pv?.routes[1].addedAdopted == true
          && pv?.routes[1].lastAnswer == Date(timeIntervalSince1970: 1_790_000_100) && pv?.badLines == 0,
          "seam: the app reads the owner's times")
    eq(RouteView.timeLine("default", added: nil, answered: 7), "time default - - 7", "a time line with only an answer")
    eq(RouteOwner.viewWait(sinceLastWrite: nil), RouteOwner.viewDelay, "rate limit: the first delayed write waits viewDelay")
    eq(RouteOwner.viewWait(sinceLastWrite: 0.2), RouteOwner.viewMinInterval - 0.2, "0.2 s after a write: waits out the second")
    eq(RouteOwner.viewWait(sinceLastWrite: 5), RouteOwner.viewDelay, "long after a write: viewDelay")

    // Persistence across an owner restart.
    let tLock = NSLock()
    var now = 1_790_000_000
    func setNow(_ n: Int) { tLock.lock(); now = n; tLock.unlock() }
    let clock: () -> Int = { tLock.lock(); defer { tLock.unlock() }; return now }
    unlink(drLedgerPath)
    let input = RouteInput(routes: ["10.40.0.0/16"], lan: false, proxyRoute: false, domains: ["corp.example"])
    let ex = RecordingExecutor(statePath: drLedgerPath)
    let o1 = RouteOwner(ctx: drIncConf.context, session: drIncConf.session, executor: ex, ledgerPath: drLedgerPath,
                        clock: clock)
    _ = o1.reconcile(ctx: drIncConf.context, input: input, reassert: false)
    eq(o1.routeTimes.added, ["10.40.0.0/16": RouteAdded(at: 1_790_000_000, adopted: false),
                             "default": RouteAdded(at: 1_790_000_000, adopted: false)],
       "a static entry and Include's scoped default: their install time")
    let t = ScriptedTransport()
    let h1 = QueryHandler(config: drIncConf, transport: t, owner: o1, physicalDNS: { ["192.168.1.53"] })
    t.script["172.17.192.154"] = { .reply(drReply($0, ips: [[52, 20, 0, 1]])) }
    setNow(1_790_000_060)
    _ = h1.handle(drQ("wiki.corp.example"), tcp: false)
    eq(o1.routeTimes.added["52.20.0.1/32"], RouteAdded(at: 1_790_000_060, adopted: false), "a domain route: its first routed answer")
    eq(o1.routeTimes.answered, ["52.20.0.1/32": 1_790_000_060], "and its first answer is its last answer")
    setNow(1_790_000_120)
    _ = h1.handle(drQ("www.corp.example"), tcp: false)
    eq(o1.routeTimes.added["52.20.0.1/32"]?.at, 1_790_000_060, "another answer keeps Added")
    eq(o1.routeTimes.answered["52.20.0.1/32"], 1_790_000_120, "and moves Last answer")
    check(drState(drLedgerPath).contains("added 52.20.0.1/32 1790000060 recorded"), "the reply path records Added with the route")
    check(!drState(drLedgerPath).contains { $0.contains("1790000120") }, "Last answer is never written to the ledger")
    // A restart: the next owner adopts the ledger and keeps the times.
    let viewPath = scratch + "/routes-times.view"
    unlink(viewPath)
    setNow(1_790_000_500)
    let o2 = RouteOwner(ctx: drIncConf.context, session: drIncConf.session, executor: ex, ledgerPath: drLedgerPath,
                        viewPath: viewPath, clock: clock)
    o2.adopt(RouteOwner.readLedger(path: drLedgerPath)!)
    eq(o2.routeTimes.added, ["10.40.0.0/16": RouteAdded(at: 1_790_000_000, adopted: false),
                             "default": RouteAdded(at: 1_790_000_000, adopted: false),
                             "52.20.0.1/32": RouteAdded(at: 1_790_000_060, adopted: false)],
       "after a restart: the recorded times, not the adopt time")
    eq(o2.routeTimes.answered, [:], "Last answer starts again")
    var v = (try? String(contentsOfFile: viewPath, encoding: .utf8)).flatMap(RouteViewReport.parse)
    check(v?.routes.first { $0.destination == "52.20.0.1/32" }.map {
        $0.added == Date(timeIntervalSince1970: 1_790_000_060) && !$0.addedAdopted && $0.lastAnswer == nil } == true,
          "the adopt's view: the original time, no answer yet")
    // A ledger an older owner wrote, without times: the adopt time, marked adopted, and
    // kept as such through the next rewrite and restart.
    let oldLedger = drState(drLedgerPath).filter { !$0.hasPrefix("added ") }.joined(separator: "\n") + "\n"
    unlink(drLedgerPath)
    try? oldLedger.write(toFile: drLedgerPath, atomically: false, encoding: .utf8)
    setNow(1_790_000_900)
    let o3 = RouteOwner(ctx: drIncConf.context, session: drIncConf.session, executor: ex, ledgerPath: drLedgerPath,
                        viewPath: viewPath, clock: clock)
    o3.adopt(RouteOwner.readLedger(path: drLedgerPath)!)
    check(o3.routeTimes.added.count == 3 && o3.routeTimes.added.values.allSatisfy { $0 == RouteAdded(at: 1_790_000_900, adopted: true) },
          "no recorded time: the adopt time, marked adopted")
    v = (try? String(contentsOfFile: viewPath, encoding: .utf8)).flatMap(RouteViewReport.parse)
    check(v?.routes.allSatisfy { $0.addedAdopted && $0.added == Date(timeIntervalSince1970: 1_790_000_900) } == true,
          "the view says so")
    _ = o3.reconcile(ctx: drIncConf.context, input: input, reassert: false)
    check(drState(drLedgerPath).contains("added 10.40.0.0/16 1790000900 adopted"), "the rewrite records the adopted time as adopted")
    setNow(1_790_001_500)
    let o4 = RouteOwner(ctx: drIncConf.context, session: drIncConf.session, executor: ex, ledgerPath: drLedgerPath,
                        clock: clock)
    o4.adopt(RouteOwner.readLedger(path: drLedgerPath)!)
    eq(o4.routeTimes.added["10.40.0.0/16"], RouteAdded(at: 1_790_000_900, adopted: true), "a second restart keeps it")
    // A route that leaves and comes back starts again.
    _ = o4.reconcile(ctx: drIncConf.context, input: RouteInput(routes: [], lan: false, proxyRoute: false, domains: []),
                     reassert: false)
    setNow(1_790_002_000)
    _ = o4.reconcile(ctx: drIncConf.context, input: input, reassert: false)
    eq(o4.routeTimes.added["10.40.0.0/16"], RouteAdded(at: 1_790_002_000, adopted: false), "removed, then added again: a new time")
    o4.shutdown()
    o3.shutdown()
    unlink(drLedgerPath)

    // The rate limit: busy DNS moves Last answer on every reply, the view is written at
    // most once a second, and the last answer still gets out.
    let rateView = scratch + "/routes-rate.view"
    unlink(rateView)
    var tick = 1_790_100_000
    let rateLock = NSLock()
    let ticking: () -> Int = { rateLock.lock(); defer { rateLock.unlock() }; tick += 1; return tick }
    let ex5 = RecordingExecutor(statePath: drLedgerPath)
    let o5 = RouteOwner(ctx: drIncConf.context, session: drIncConf.session, executor: ex5, ledgerPath: drLedgerPath,
                        viewPath: rateView, clock: ticking)
    _ = o5.reconcile(ctx: drIncConf.context, input: input, reassert: false)
    eq(o5.viewWrites, 1, "rate limit: the reconcile writes the view at once")
    let h5 = QueryHandler(config: drIncConf, transport: t, owner: o5, physicalDNS: { ["192.168.1.53"] })
    func viewMTime() -> Date {
        var st = stat()
        guard stat(rateView, &st) == 0 else { return Date() }
        return Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
    }
    // Each write's time is the view file's mtime, set by the write itself, so a slow
    // runner that notices a write late can't shorten the gap it measures.
    var writes: [(Int, Date)] = [(1, viewMTime())]
    let start = Date()
    var replies = 0
    while Date().timeIntervalSince(start) < 2.6 {
        _ = h5.handle(drQ("wiki.corp.example", id: 0x3000 + replies % 1000), tcp: false)
        replies += 1
        let w = o5.viewWrites
        if w != writes.last!.0 { writes.append((w, viewMTime())) }
        usleep(20_000)
    }
    let gaps = zip(writes, writes.dropFirst()).map { $1.1.timeIntervalSince($0.1) }
    // CI runners answer only ~30 replies in 2.6 s; 20 is still several times the write count.
    check(replies >= 20 && writes.last!.0 <= 4 && writes.last!.0 >= 2,
          "rate limit: \(replies) replies over 2.6 s, \(writes.last!.0) view writes")
    check(gaps.allSatisfy { $0 >= RouteOwner.viewMinInterval - 0.05 }, "rate limit: at least a second apart (\(gaps))")
    let lastAnswer = o5.routeTimes.answered["52.20.0.1/32"]
    usleep(useconds_t((RouteOwner.viewMinInterval + 0.4) * 1_000_000))
    let rv = (try? String(contentsOfFile: rateView, encoding: .utf8)).flatMap(RouteViewReport.parse)
    check(lastAnswer != nil && rv?.routes.first { $0.destination == "52.20.0.1/32" }?.lastAnswer
          == lastAnswer.map { Date(timeIntervalSince1970: TimeInterval($0)) },
          "coalesced: the final write carries the last answer")
    o5.shutdown()
    unlink(drLedgerPath)
}
// CNAME chains, CNAME-only AAAA, HTTPS, in both modes.
/// A reply to `msg` with ID 0x7777: `qname` CNAME cnames[0] (TTL 60) -> cnames[1] (TTL
/// 3600) ..., then a record of `type` per rdata, TTL 300, owned by the last name.
func drChain(_ msg: Data, rcode: Int = 0, cnames: [String], type: Int = 1, rdatas: [[UInt8]] = [], soa: Bool = false) -> Data {
    let q = queryOK([UInt8](msg))!
    var answers: [[UInt8]] = []
    var owner = q.question.name
    for (i, c) in cnames.enumerated() {
        answers.append(rrT(owner, type: 5, ttl: i == 0 ? 60 : 3600, rdata: name(c)))
        owner = c
    }
    for d in rdatas { answers.append(rrT(owner, type: type, ttl: 300, rdata: d)) }
    let ns = soa ? [rrT("akamaiedge.net", type: 6, ttl: 60, rdata: wire(name("ns.akamaiedge.net"), name("h.akamaiedge.net"), [UInt8](repeating: 0, count: 20)))] : []
    return Data(wire(hdr(id: 0x7777, flags: 0x8180 | rcode, an: answers.count, ns: ns.count),
        q.question.nameWire, be16(Int(q.question.type)), be16(Int(q.question.qclass)),
        answers.flatMap { $0 }, ns.flatMap { $0 }))
}
func drParsed(_ reply: Data?, _ query: Data) -> DNSResponse? {
    guard let reply, let h = DNSWire.header([UInt8](reply)) else { return nil }
    return DNSWire.parseResponse(reply, expectID: h.id, expectQuestion: queryOK([UInt8](query))!.question)
}
let drCDN = ["w.edgekey.net", "e1.a.akamaiedge.net"]
let drAllServers = ["192.168.1.53", "172.17.192.154", "172.17.193.64"]
let drSvcHints = wire(be16(1), [0], be16(1), be16(3), [2, 0x68, 0x32], be16(4), be16(8), [52, 40, 0, 1, 52, 40, 0, 2])
func drExcPair(_ ip: String) -> [[String]] {
    [["-n", "add", "-host", ip, "10.0.1.1", "-ifscope", "en0"], ["-n", "add", "-host", ip, "10.0.1.1"]]
}
do {
    let t = ScriptedTransport()
    let ex = RecordingExecutor(statePath: drLedgerPath)
    let h = drHandler(drExcConf, t, ex)
    func run(_ n: String, type: Int = 1, _ o: @escaping Outcome, servers: [String] = ["192.168.1.53"]) -> DNSResponse? {
        t.script = [:]
        for s in servers { t.script[s] = o }
        ex.calls = []
        let q = drQ(n, type: type)
        return drParsed(h.handle(q, tcp: false), q)
    }

    // A through a two-CNAME chain from the physical DNS.
    let a = run("shop.corp.example") { .reply(drChain($0, cnames: drCDN, rdatas: [[52, 40, 1, 1], [52, 40, 1, 2]])) }
    eq(a?.hasAnswer(ofType: 5), false, "exclude A chain: no CNAME in the reply")
    eq(a?.answers.map(\.name), ["shop.corp.example", "shop.corp.example"], "exclude A chain: owned by the query name")
    eq(a?.answers.map(\.ttl), [60, 60], "exclude A chain: the chain's minimum TTL")
    eq(a?.header.id, 0x2222, "exclude A chain: the client's ID")
    eq(ex.calls, drExcPair("52.40.1.1") + drExcPair("52.40.1.2"), "exclude A chain: routes for exactly the returned addresses")
    eq(t.calls.last?.server.address, "192.168.1.53", "exclude A chain: answered by the physical DNS")
    eq(drLogs.count("answer for shop.corp.example A: flattened 2 CNAMEs to 2 records, ttl 60"), 1, "exclude A chain: flattening logged")
    _ = run("shop.corp.example") { .reply(drChain($0, cnames: drCDN, rdatas: [[52, 40, 1, 1], [52, 40, 1, 2]])) }
    eq(drLogs.count("answer for shop.corp.example A: flattened"), 1, "flattening logged once a minute per name and type")

    // CNAME-only AAAA, with SOA, from every server.
    let aaaa = run("shop.corp.example", type: 28, { .reply(drChain($0, cnames: drCDN, soa: true)) }, servers: drAllServers)
    eq([aaaa?.rcode, aaaa?.header.ancount, aaaa?.header.nscount], [0, 0, 0], "CNAME-only AAAA: NOERROR, empty, no SOA")
    eq(aaaa?.hasAnswer(ofType: 5), false, "CNAME-only AAAA: no CNAME")
    eq(ex.calls.count, 0, "CNAME-only AAAA: no routes")
    eq(drLogs.count("no usable answer for shop.corp.example AAAA from 3 of 3 servers; answering no data (flattened 2 CNAMEs)"), 1,
       "CNAME-only AAAA: logged with the type and the flattening")

    // AAAA chain ending in AAAA records.
    let v6: [UInt8] = wire([0x20, 0x01, 0x0d, 0xb8], [UInt8](repeating: 0, count: 11), [7])
    let aaaa2 = run("v6.corp.example", type: 28) { .reply(drChain($0, cnames: drCDN, type: 28, rdatas: [v6])) }
    eq(aaaa2?.answers.map(\.type), [28], "AAAA chain: flattened to the AAAA record")
    eq(aaaa2?.answers.map(\.name), ["v6.corp.example"], "AAAA chain: owned by the query name")
    eq(ex.calls.count, 0, "AAAA chain: IPv6 is not routed")

    // HTTPS.
    let h1 = run("h1.corp.example", type: 65, { .reply(drChain($0, cnames: drCDN, soa: true)) }, servers: drAllServers)
    eq([h1?.rcode, h1?.header.ancount], [0, 0], "HTTPS CNAME-only: NOERROR, empty")
    eq(drLogs.count("no usable answer for h1.corp.example HTTPS from 3 of 3 servers; answering no data (flattened 2 CNAMEs)"), 1,
       "HTTPS CNAME-only: logged with the type")
    let h2 = run("h2.corp.example", type: 65) { .reply(drChain($0, cnames: drCDN, type: 65, rdatas: [drSvcHints])) }
    eq([h2?.rcode, h2?.header.ancount], [0, 0], "HTTPS at the end of a chain: empty")
    eq(ex.calls.count, 0, "HTTPS at the end of a chain: hints not routed")
    eq(drLogs.count("answer for h2.corp.example HTTPS: not passed (CNAME); answering no data"), 1, "HTTPS at the end of a chain: logged")
    var upstream = Data()
    let hq = drQ("h3.corp.example", type: 65)
    t.script = ["192.168.1.53": { m in upstream = drChain(m, cnames: [], type: 65, rdatas: [drSvcHints]); return .reply(upstream) }]
    ex.calls = []
    let h3r = h.handle(hq, tcp: false)
    eq(h3r.map { Array($0.dropFirst(2)) }, Array(upstream.dropFirst(2)), "HTTPS ServiceMode '.': passed unchanged apart from the ID")
    eq(h3r.flatMap { DNSWire.header([UInt8]($0))?.id }, 0x2222, "HTTPS ServiceMode '.': the client's ID")
    eq(ex.calls, drExcPair("52.40.0.1") + drExcPair("52.40.0.2"), "HTTPS ServiceMode '.': ipv4hint addresses routed")
    eq(drLogs.count("answer for h3.corp.example HTTPS: routing 2 ipv4hint addresses"), 1, "HTTPS ipv4hint routing logged")
    let h4 = run("h4.corp.example", type: 65) { .reply(drChain($0, cnames: [], type: 65, rdatas: [be16(0) + name("svc.example")])) }
    eq([h4?.rcode, h4?.header.ancount], [0, 0], "HTTPS AliasMode: empty")
    eq(ex.calls.count, 0, "HTTPS AliasMode: no routes")
    eq(drLogs.count("answer for h4.corp.example HTTPS: not passed (AliasMode); answering no data"), 1, "HTTPS AliasMode: logged")
    let h5 = run("h5.corp.example", type: 65) { .reply(drChain($0, cnames: [], type: 65, rdatas: [be16(1) + name("svc.example")])) }
    eq(h5?.header.ancount, 0, "HTTPS with another TargetName: empty")
    eq(drLogs.count("answer for h5.corp.example HTTPS: not passed (TargetName)"), 1, "HTTPS TargetName: logged")
    let h6 = run("h6.corp.example", type: 65) { .reply(drChain($0, cnames: [], type: 65, rdatas: [be16(1) + [0, 0xff]])) }
    eq(h6?.header.ancount, 0, "HTTPS unparseable: empty")
    eq(drLogs.count("answer for h6.corp.example HTTPS: not passed (unparseable)"), 1, "HTTPS unparseable: logged")

    // NXDOMAIN with a CNAME from every server.
    let nx = run("gone.corp.example", { .reply(drChain($0, rcode: 3, cnames: drCDN, soa: true)) }, servers: drAllServers)
    eq([nx?.rcode, nx?.header.ancount], [3, 0], "NXDOMAIN with a CNAME: NXDOMAIN, empty")
    eq(drLogs.count("no usable answer for gone.corp.example A from 3 of 3 servers; answering NXDOMAIN (flattened 2 CNAMEs)"), 1,
       "NXDOMAIN with a CNAME: logged")

    // Plain A without a CNAME: unchanged.
    let pq = drQ("plain.corp.example")
    t.script = ["192.168.1.53": { m in upstream = drReply(m, ips: [[52, 40, 2, 1]]); return .reply(upstream) }]
    ex.calls = []
    eq(h.handle(pq, tcp: false).map { Array($0.dropFirst(2)) }, Array(upstream.dropFirst(2)), "plain A: passed unchanged apart from the ID")
    eq(ex.calls, drExcPair("52.40.2.1"), "plain A: routed")
    eq(drLogs.count("answer for plain.corp.example"), 0, "plain A: no flattening line")

    // Unlisted name with a chain: untouched, no routes.
    let un = run("www.example.org", { .reply(drChain($0, cnames: drCDN, rdatas: [[52, 40, 9, 1]])) },
                 servers: ["192.168.1.53", "172.17.192.154"])
    eq(un?.hasAnswer(ofType: 5), true, "unlisted name: CNAMEs kept")
    eq(ex.calls.count, 0, "unlisted name: no routes")

    // The getaddrinfo order: AAAA first, then A, on one handler.
    let seq = ScriptedTransport()
    let exSeq = RecordingExecutor(statePath: drLedgerPath)
    let hSeq = drHandler(drExcConf, seq, exSeq)
    seq.script["192.168.1.53"] = { m in
        queryOK([UInt8](m))!.question.type == 28
            ? .reply(drChain(m, cnames: drCDN, soa: true))
            : .reply(drChain(m, cnames: drCDN, rdatas: [[52, 40, 3, 1]]))
    }
    let q6 = drQ("seq.corp.example", type: 28)
    eq(drParsed(hSeq.handle(q6, tcp: false), q6)?.hasAnswer(ofType: 5), false, "AAAA then A: the AAAA reply carries no CNAME")
    let q4 = drQ("seq.corp.example")
    let r4 = drParsed(hSeq.handle(q4, tcp: false), q4)
    eq(r4.map { DNSWire.aRecords(in: $0, for: "seq.corp.example") }, ["52.40.3.1"], "AAAA then A: the A reply has the address")
    eq(exSeq.calls, drExcPair("52.40.3.1"), "AAAA then A: the A query's route is installed")
    unlink(drLedgerPath)
}
do {
    // Include: the VPN DNS answers through a chain.
    let t = ScriptedTransport()
    let ex = RecordingExecutor(statePath: drLedgerPath)
    let h = drHandler(drIncConf, t, ex)
    t.script["172.17.192.154"] = { .reply(drChain($0, cnames: drCDN, rdatas: [[52, 41, 0, 1]])) }
    let q = drQ("app.corp.example")
    let r = drParsed(h.handle(q, tcp: false), q)
    eq(r?.hasAnswer(ofType: 5), false, "include A chain: no CNAME")
    eq(r?.answers.map(\.name), ["app.corp.example"], "include A chain: owned by the query name")
    eq(ex.calls, [["-n", "add", "-host", "52.41.0.1", "-interface", "utun10"]], "include A chain: routed through the tunnel")
    eq(t.calls.first?.server.address, "172.17.192.154", "include A chain: answered by the VPN DNS")
    // Include with tunnel IPv6: CNAME-only AAAA and HTTPS are forwarded and flattened.
    let t6 = ScriptedTransport()
    let h6 = drHandler(drParse(drConf(["tunnel_ipv6": "1"]))!, t6, RecordingExecutor(statePath: drLedgerPath))
    for s in drAllServers { t6.script[s] = { .reply(drChain($0, cnames: drCDN, soa: true)) } }
    for type in [28, 65] {
        let q6 = drQ("app.corp.example", type: type)
        let r6 = drParsed(h6.handle(q6, tcp: false), q6)
        check(r6?.rcode == 0 && r6?.header.ancount == 0 && t6.calls.count > 0,
              "include with tunnel IPv6: CNAME-only type \(type) answered empty, no CNAME")
    }
    unlink(drLedgerPath)
}
// ── Reload ──────────────────────────────────────────────────────────────────
print("== Reload ==")
do {
    let inc = drIncConf
    eq(ReloadPlan.refusals(old: inc, new: drParse(drConf(["mode": "exclude"]))!), ["mode"], "refusals: mode")
    eq(ReloadPlan.refusals(old: inc, new: drParse(drConf(["tundev": "utun11"]))!), ["tundev"], "refusals: tundev")
    eq(ReloadPlan.refusals(old: inc, new: drParse(drConf(["vpnpid": "4242"]))!), ["vpnpid"], "refusals: vpnpid")
    eq(ReloadPlan.refusals(old: inc, new: drParse(drConf(["mode": "exclude", "tundev": "utun11", "vpnpid": "4242"]))!),
       ["mode", "tundev", "vpnpid"], "refusals: all three, in order")
    eq(ReloadPlan.refusals(old: inc, new: drParse(drConf(["domains": "other.example", "routes": "52.1.0.0/16",
                                                          "reason": "update", "token": "9"]))!), [],
       "refusals: never domains, routes, reason or token")
    // An update's conf after disconnect began: no owner may start from it or take it.
    check(StartGate.refusal(reason: .update, abortText: "disconnect\n") != nil, "start gate: update after disconnect refused")
    eq(StartGate.refusal(reason: .update, abortText: "reconnect\n"), nil, "start gate: a reconnect's marker is not a disconnect")
    eq(StartGate.refusal(reason: .update, abortText: nil), nil, "start gate: no marker")
    eq(StartGate.refusal(reason: .update, abortText: "disconnected\n"), nil, "start gate: only the exact word")
    eq(StartGate.refusal(reason: .connect, abortText: "disconnect\n"), nil, "start gate: connect is never refused")
    eq(StartGate.refusal(reason: .reconnect, abortText: "disconnect\n"), nil, "start gate: reconnect is never refused")
    let dc = ReloadPlan.domainChange(old: inc, new: drParse(drConf(["domains": "zeta.example amazon.dev alpha.example"]))!)
    eq(dc.added, ["zeta.example", "alpha.example"], "domainChange: added in the new list's order")
    eq(dc.removed, ["corp.example"], "domainChange: removed in the old list's order")

    // The ack grammar the wrapper's wait_ack reads.
    eq(AckState(status: .ok, dns: .running, proxyRoute: true, installed: 7, failed: 1).text(token: "123"),
       "anyway-ack 1\ntoken 123\nstatus ok\ndns running\nproxy_route 1\nroutes 7 1\n", "ack: text")
    eq(AckState.final(RouteOwner.ReconcileResult(status: .stopping, installed: 2), dns: .off).status, .stopping,
       "ack: a stopped reconcile is 'stopping'")
    eq(AckState.final(RouteOwner.ReconcileResult(status: .closed), dns: .off).status, .stopping,
       "ack: a closed owner is 'stopping'")

    // Include: one owner, a fake DNS service, the reply path between reloads.
    unlink(drLedgerPath)
    let t = ScriptedTransport()
    let ex = RecordingExecutor(statePath: drLedgerPath)
    ex.respond = roTable
    let owner = RouteOwner(ctx: inc.context, session: inc.session, executor: ex, ledgerPath: drLedgerPath)
    let h = QueryHandler(config: inc, transport: t, owner: owner, physicalDNS: { ["192.168.1.53"] })
    var dnsCalls: [[String]] = []
    var dnsAnswer = DNSState.running
    let r = Reloader(handler: h, owner: owner, dnsState: .running,
                     dns: { dnsCalls.append($0); return $0.isEmpty ? .off : dnsAnswer })
    let addrs: [String: UInt8] = ["wiki.corp.example": 1, "new.example": 2, "a.amazon.dev": 3, "other.example": 4]
    t.script["172.17.192.154"] = { m in .reply(drReply(m, ips: [[52, 50, 0, addrs[queryOK([UInt8](m))!.question.name] ?? 9]])) }
    func incAdd(_ ip: String) -> [String] { ["-n", "add", "-host", ip, "-interface", "utun10"] }
    func incDel(_ ip: String) -> [String] { ["-n", "delete", "-host", ip, "-interface", "utun10"] }
    func conf(_ over: [String: String?]) -> DNSRouteConfig { drParse(drConf(over.merging(["reason": "update"]) { a, _ in a }))! }

    var (cur, ack) = r.apply(old: inc, fresh: inc)
    eq(cur, inc, "same list: the fresh config is taken")
    eq(dnsCalls.count, 0, "same list: the DNS service is left alone")
    // Include mode holds the utun's scoped default (egress) with the proxy off.
    let incScoped = ["-n", "add", "-ifscope", "utun10", "default", "-interface", "utun10"]
    eq(ack, AckState(status: .ok, dns: .running, proxyRoute: true, installed: 1, failed: 0),
       "same list: ack ok, the scoped default held")
    eq(ex.calls, [incScoped], "same list: Include's scoped default added")
    eq(roRoutes(drLedgerPath), ["route default scoped-default - utun10 - egress"], "same list: owned by egress")
    ex.calls = []
    _ = h.handle(drQ("wiki.corp.example"), tcp: false)
    eq(ex.calls, [incAdd("52.50.0.1")], "a listed name is routed")

    ex.calls = []
    _ = h.handle(drQ("new.example"), tcp: false)
    eq(ex.calls.count, 0, "before the reload new.example is not listed")
    (cur, ack) = r.apply(old: cur, fresh: conf(["domains": "corp.example amazon.dev new.example"]))
    eq(dnsCalls, [["corp.example", "amazon.dev", "new.example"]], "added domain: the DNS service gets the new list")
    eq(ack.dns, .running, "added domain: ack dns running")
    eq(drLogs.count("reloaded (update): domains +1 -0, 2 routes held"), 1, "added domain: logged with the counts")
    _ = h.handle(drQ("new.example"), tcp: false)
    eq(ex.calls, [incAdd("52.50.0.2")], "added domain: its names are routed")

    ex.calls = []
    (cur, ack) = r.apply(old: cur, fresh: conf(["domains": "amazon.dev new.example"]))
    eq(dnsCalls.last, ["amazon.dev", "new.example"], "removed domain: the DNS service gets the new list")
    eq(ex.calls, [incDel("52.50.0.1")], "removed domain: its route is deleted")
    eq(roRoutes(drLedgerPath), ["route default scoped-default - utun10 - egress",
                                "route 52.50.0.2/32 tunnel - utun10 - domain:new.example"],
       "removed domain: the ledger keeps the rest")
    eq(ack.installed, 2, "removed domain: ack counts what is held")
    ex.calls = []
    _ = h.handle(drQ("wiki.corp.example"), tcp: false)
    eq(ex.calls.count, 0, "removed domain: its names are no longer routed")

    // A refused reload changes nothing and says so.
    let calls = dnsCalls.count
    let (back, refusedAck) = r.apply(old: cur, fresh: conf(["mode": "exclude", "domains": "amazon.dev new.example"]))
    eq(back, cur, "mode change: the old config is returned")
    eq(refusedAck, AckState(status: .refused, dns: .running, proxyRoute: true, installed: 2, failed: 0),
       "mode change: ack refused")
    eq(drLogs.count("reload refused: mode changed; keeping the old config"), 1, "mode change: refused and logged")
    eq(dnsCalls.count, calls, "mode change: the DNS service is left alone")
    eq(ex.calls.count, 0, "mode change: no route command")
    _ = h.handle(drQ("a.amazon.dev"), tcp: false)
    eq(ex.calls, [incAdd("52.50.0.3")], "mode change: the handler keeps routing in the old mode")

    // A DNS service that fails is reported, never fatal, and tried again next time.
    ex.calls = []
    dnsAnswer = .failed
    (cur, ack) = r.apply(old: cur, fresh: conf(["domains": "amazon.dev new.example other.example"]))
    eq([ack.status.rawValue, ack.dns.rawValue], ["ok", "failed"], "dns fails: ack ok with dns failed")
    eq(drLogs.count("WARNING: DNS forwarding for the listed domains failed"), 1, "dns fails: warning logged")
    eq(cur.domains, ["amazon.dev", "new.example", "other.example"], "dns fails: the reload still goes on")
    _ = h.handle(drQ("other.example"), tcp: false)
    eq(ex.calls, [incAdd("52.50.0.4")], "dns fails: the handler is still updated")
    dnsAnswer = .running
    (cur, ack) = r.apply(old: cur, fresh: cur)
    eq(dnsCalls.count, calls + 2, "dns failed: the same list tries the DNS service again")
    eq(ack.dns, .running, "dns failed: and reports it running once it is")

    // A domain's address handed to the static list, then the last domain removed: one
    // HUP each, the static route kept, the domain-only routes deleted, DNS off.
    ex.calls = []
    (cur, ack) = r.apply(old: cur, fresh: conf(["domains": "amazon.dev new.example other.example", "routes": "52.50.0.3/32"]))
    eq(ex.calls.count, 0, "static takes a domain's address: no route command")
    check(roRoutes(drLedgerPath).contains("route 52.50.0.3/32 tunnel - utun10 - static,domain:amazon.dev"),
          "static takes a domain's address: co-owned in the ledger")
    (cur, ack) = r.apply(old: cur, fresh: conf(["domains": "-", "routes": "52.50.0.3/32"]))
    eq(dnsCalls.last, [], "last domain removed: the DNS service is stopped")
    eq(ack, AckState(status: .ok, dns: .off, proxyRoute: true, installed: 2, failed: 0),
       "last domain removed: ack ok, dns off, the static route and the scoped default held")
    eq(Set(ex.calls), Set([incDel("52.50.0.2"), incDel("52.50.0.4")]), "last domain removed: only domain-only routes deleted")
    eq(roRoutes(drLedgerPath), ["route default scoped-default - utun10 - egress", "route 52.50.0.3/32 tunnel - utun10 - static"],
       "last domain removed: the static route stays")
    ex.calls = []
    _ = h.handle(drQ("a.amazon.dev"), tcp: false)
    eq(ex.calls.count, 0, "no domains: nothing is routed by DNS")
    // reason=reconnect reasserts the static route.
    (cur, ack) = r.apply(old: cur, fresh: drParse(drConf(["reason": "reconnect", "domains": "-", "routes": "52.50.0.3/32"]))!)
    eq(ex.calls, [incScoped, incAdd("52.50.0.3")], "reconnect: the scoped default and the static route are applied again")
    eq(ack.status, .ok, "reconnect: ack ok")
    owner.requestStop()
    (cur, ack) = r.apply(old: cur, fresh: conf(["domains": "-", "routes": "-"]))
    eq(ack.status, .stopping, "stopping: a reload after requestStop is acked 'stopping'")
    owner.shutdown()
    unlink(drLedgerPath)

    // Exclude: a moved physical pair through a reconnect reload re-points the static
    // and the domain routes; the old LAN leaves the ledger without a delete.
    let exc = drParse(drConf(["mode": "exclude", "routes": "52.70.0.0/16", "lan": "1"]))!
    let tx = ScriptedTransport()
    let exx = RecordingExecutor(statePath: drLedgerPath)
    exx.respond = roTable
    let ownx = RouteOwner(ctx: exc.context, session: exc.session, executor: exx, ledgerPath: drLedgerPath)
    let hx = QueryHandler(config: exc, transport: tx, owner: ownx, physicalDNS: { ["192.168.1.53"] })
    let rx = Reloader(handler: hx, owner: ownx, dnsState: .running, dns: { $0.isEmpty ? .off : .running })
    tx.script["192.168.1.53"] = { m in .reply(drReply(m, ips: [[52, 60, 0, 1]])) }
    var (curx, ackx) = rx.apply(old: exc, fresh: exc)
    eq(exx.calls, roAddOnlink("10.0.1.0/24", "en0") + roAddRoute("52.70.0.0/16", "10.0.1.1", "en0"),
       "exclude: the LAN on-link and the static pair")
    eq(ackx.installed, 2, "exclude: two held")
    _ = hx.handle(drQ("wiki.corp.example"), tcp: false)
    exx.calls = []
    let moved = drParse(drConf(["mode": "exclude", "reason": "reconnect", "routes": "52.70.0.0/16", "lan": "1",
                                "phys_if": "en1", "phys_gw": "10.0.2.1", "local_subnet": "10.0.2.0/24"]))!
    (curx, ackx) = rx.apply(old: curx, fresh: moved)
    roSettle(ownx)
    eq(exx.calls, roDelRoute("52.70.0.0/16", "10.0.1.1", "en0") + roAddRoute("52.70.0.0/16", "10.0.2.1", "en1")
                    + roAddOnlink("10.0.2.0/24", "en1")
                    + roDelRoute("52.60.0.1/32", "10.0.1.1", "en0") + roDomainPair("52.60.0.1", "10.0.2.1", "en1"),
       "gateway change: the old pairs deleted, the new ones added, the old LAN left alone")
    eq(roRoutes(drLedgerPath).sorted(), ["route 10.0.2.0/24 onlink - en1 - lan",
                                         "route 52.60.0.1/32 pair 10.0.2.1 en1 both domain:corp.example",
                                         "route 52.70.0.0/16 pair 10.0.2.1 en1 both static"],
       "gateway change: the ledger names the new pair")
    eq([ackx.status.rawValue, "\(ackx.installed)", "\(ackx.failed)"], ["ok", "3", "0"], "gateway change: ack")
    exx.calls = []
    _ = hx.handle(drQ("wiki.corp.example"), tcp: false)
    eq(exx.calls.count, 0, "gateway change: the re-pointed domain route counts as present")
    ownx.shutdown()
    unlink(drLedgerPath)
}
// ── DNS cache flush ─────────────────────────────────────────────────────────
// Never executed here: a recording `run` and a manual `schedule` on a fake clock.
print("== DNS cache flush ==")
do {
    eq(DNSCacheFlusher.commands, [
        DNSCacheFlusher.Command(path: "/usr/bin/killall", args: ["-HUP", "mDNSResponder"]),
        DNSCacheFlusher.Command(path: "/usr/bin/dscacheutil", args: ["-flushcache"]),
    ], "flush: exactly the two fixed argument vectors")
    // killall must carry -HUP: without it, killall terminates mDNSResponder. launchctl
    // kill was refused live ("Not privileged to signal service."), so it is not used.
    eq(DNSCacheFlusher.commands.first?.args, ["-HUP", "mDNSResponder"], "flush: killall sends HUP to mDNSResponder only")
    check(!DNSCacheFlusher.commands.contains { $0.path.hasSuffix("/launchctl") }, "flush: launchctl is not used")
    let signals = DNSCacheFlusher.commands.flatMap(\.args).filter { $0.hasPrefix("SIG") || Int($0) != nil || $0.hasPrefix("-") && $0 != "-flushcache" }
    eq(signals, ["-HUP"], "flush: HUP is the only signal named")
    check(DNSCacheFlusher.commands.allSatisfy { $0.path.hasPrefix("/") && !$0.args.joined().contains("$") },
          "flush: absolute paths, nothing to expand")

    var ran: [DNSCacheFlusher.Command] = []
    var clock = 100.0
    var waiting: [(delay: Double, block: () -> Void)] = []
    var answer: (DNSCacheFlusher.Command) -> (Int32, String) = { _ in (0, "") }
    let f = DNSCacheFlusher(run: { c in ran.append(c); let a = answer(c); return (a.0, a.1) },
                            schedule: { d, b in waiting.append((d, b)) }, now: { clock })
    func fireAll() { let w = waiting; waiting = []; for x in w { clock += x.delay; x.block() } }

    check(f.request("connect"), "flush: the first request schedules")
    eq(waiting.map(\.delay), [DNSCacheFlusher.settle], "flush: after the settle delay")
    eq(ran.count, 0, "flush: nothing runs before the delay")
    var joined = 0
    for i in 1...5 { if !f.request("update: +\(i) domains") { joined += 1 } }
    eq(joined, 5, "flush: a burst joins the waiting flush")
    eq(waiting.count, 1, "flush: a burst schedules once")
    fireAll()
    eq(ran, DNSCacheFlusher.commands, "flush: a burst of six requests runs the two commands once")
    eq(drLogs.count("flushed the system DNS cache (connect, update: +1 domains"), 1, "flush: one log line, naming the reasons")
    // Within minInterval of that flush: deferred to its end.
    clock += 1
    check(f.request("update: +1 domains"), "flush: a later request schedules again")
    eq(waiting.map(\.delay), [DNSCacheFlusher.minInterval - 1], "flush: not within 5 s of the previous flush")
    fireAll()
    eq(ran.count, 4, "flush: then runs once more")
    // Long after: the settle delay only.
    clock += 60
    f.request("connect")
    eq(waiting.map(\.delay), [DNSCacheFlusher.settle], "flush: long after, only the settle delay")
    // A failing command is logged on the flush's line; the other still runs.
    answer = { c in c.path == "/usr/bin/killall" ? (1, "No matching processes belonging to you were found") : (0, "") }
    fireAll()
    eq(ran.count, 6, "flush: a failed killall doesn't stop dscacheutil")
    eq(drLogs.count("DNS cache flush FAILED, carrying on (connect): killall -HUP mDNSResponder: "
                    + "No matching processes belonging to you were found; dscacheutil -flushcache: ok"), 1, "flush: the failure logged on one line")
    check(ran.allSatisfy { DNSCacheFlusher.commands.contains($0) }, "flush: nothing else was ever run")
    // Both commands failing: still exactly one line.
    answer = { _ in (1, "boom") }
    clock += 60
    f.request("connect")
    fireAll()
    eq(drLogs.count("DNS cache flush FAILED, carrying on (connect): killall -HUP mDNSResponder: "
                    + "boom; dscacheutil -flushcache: boom"), 1, "flush: both failing, one line")
}

// ── Pre-route ───────────────────────────────────────────────────────────────
print("== Pre-route ==")
/// Thread-safe: the pre-router asks servers in parallel.
final class ParallelTransport: UpstreamTransport, @unchecked Sendable {
    private let lock = NSLock()
    var script: [String: (Data) -> UpstreamOutcome] = [:]
    /// Seconds to sleep before answering, per server; capped at the deadline unless
    /// `ignoreDeadline`.
    var delay: [String: Double] = [:]
    var ignoreDeadline = false
    private(set) var calls: [(server: UpstreamServer, type: UInt16, name: String, at: DispatchTime, deadline: DispatchTime)] = []
    func exchange(_ msg: Data, server: UpstreamServer, tcp: Bool, deadline: DispatchTime) -> UpstreamOutcome {
        let q = queryOK([UInt8](msg))!
        let at = DispatchTime.now()
        lock.lock(); calls.append((server, q.question.type, q.question.name, at, deadline)); lock.unlock()
        if let d = delay[server.address] {
            let until = at + d
            let stop = ignoreDeadline ? until : min(until, deadline)
            while DispatchTime.now() < stop { usleep(2000) }
            if !ignoreDeadline && until >= deadline { return .timeout }
        }
        return script[server.address]?(msg) ?? .timeout
    }
}
func prOwner(_ cfg: DNSRouteConfig, _ ex: RecordingExecutor, cap: Int = 2000) -> RouteOwner {
    unlink(drLedgerPath)
    return RouteOwner(ctx: cfg.context, session: cfg.session, executor: ex, ledgerPath: drLedgerPath, domainCap: cap)
}
func prIncAdd(_ ip: String) -> [String] { ["-n", "add", "-host", ip, "-interface", "utun10"] }
let prPhys = ["192.168.1.53"]
do {
    // Include: the VPN DNS and the physical DNS disagree; a CNAME chain on the second
    // VPN server. Every address of the union is routed under the domain itself.
    let t = ParallelTransport()
    t.script["172.17.192.154"] = { .reply(drReply($0, ips: [[52, 80, 0, 1]])) }
    t.script["172.17.193.64"] = { .reply(drChain($0, cnames: drCDN, rdatas: [[52, 80, 0, 3], [52, 80, 0, 1]])) }
    t.script["192.168.1.53"] = { .reply(drReply($0, ips: [[52, 80, 0, 2]])) }
    let ex = RecordingExecutor(statePath: drLedgerPath)
    let o = prOwner(drIncConf, ex)
    let pr = PreRouter(transport: t, owner: o)
    let r = pr.run(domains: ["github.example"], config: drIncConf, physicalDNS: prPhys, why: "update")
    eq(r.addresses["github.example"].map { Set($0) }, Set(["52.80.0.1", "52.80.0.3", "52.80.0.2"]),
       "pre-route include: the union of VPN and physical answers, CNAME flattened")
    eq(Set(ex.calls), Set([prIncAdd("52.80.0.1"), prIncAdd("52.80.0.2"), prIncAdd("52.80.0.3")]),
       "pre-route include: each address routed into the tunnel once")
    eq(r.added, 3, "pre-route include: three routes added")
    eq(Set(roRoutes(drLedgerPath)), Set(["52.80.0.1", "52.80.0.2", "52.80.0.3"].map {
        "route \($0)/32 tunnel - utun10 - domain:github.example" }), "pre-route include: owned by domain:github.example")
    eq(Set(t.calls.map(\.server.address)), Set(["172.17.192.154", "172.17.193.64", "192.168.1.53"]),
       "pre-route include: every VPN DNS and physical DNS server asked")
    eq(t.calls.first { $0.server.address == "192.168.1.53" }?.server.interface, "en0", "pre-route: the physical DNS on phys_if")
    eq(t.calls.first { $0.server.address == "172.17.192.154" }?.server.interface, "utun10", "pre-route: the VPN DNS on the tunnel")
    check(t.calls.allSatisfy { $0.type == DNSType.a && $0.name == "github.example" },
          "pre-route: only A for the domain's own name (IPv6 is never routed)")
    eq(drLogs.count("pre-route github.example: 3 addresses from 3 of 3 servers, 3 routes added"), 1, "pre-route: per-domain line")
    eq(drLogs.count("pre-route (update): 1 domains, 3 routes added in "), 1, "pre-route: summary line")
    // Run again: already held, nothing added, no command.
    ex.calls = []
    eq(pr.run(domains: ["github.example"], config: drIncConf, physicalDNS: prPhys, why: "update").added, 0,
       "pre-route again: nothing new")
    eq(ex.calls.count, 0, "pre-route again: no route command")
    o.shutdown()

    // Guards: the VPN gateway, a VPN DNS server, the tunnel address, the local subnet,
    // loopback are never routed; the rest is.
    let tg = ParallelTransport()
    tg.script["172.17.192.154"] = { .reply(drReply($0, ips: [[13, 215, 245, 246], [172, 17, 193, 64], [52, 81, 0, 1]])) }
    tg.script["192.168.1.53"] = { .reply(drReply($0, ips: [[10, 0, 1, 9], [192, 168, 207, 69], [127, 0, 0, 1]])) }
    let exg = RecordingExecutor(statePath: drLedgerPath)
    let og = prOwner(drIncConf, exg)
    let guardLines = [("13.215.245.246", "the VPN gateway"), ("172.17.193.64", "a VPN DNS server"),
                      ("10.0.1.9", "inside the local subnet"), ("192.168.207.69", "inside the tunnel subnet"),
                      ("127.0.0.1", "loopback")]
    let guardBefore = guardLines.map { drLogs.count("not routing \($0.0): \($0.1)") }
    _ = PreRouter(transport: tg, owner: og).run(domains: ["guard.example"], config: drIncConf, physicalDNS: prPhys, why: "update")
    eq(exg.calls, [prIncAdd("52.81.0.1")], "pre-route guards: only the ordinary address is routed")
    for ((ip, why), n) in zip(guardLines, guardBefore) {
        eq(drLogs.count("not routing \(ip): \(why)") - n, 1, "pre-route guards: \(ip) refused (\(why))")
    }
    og.shutdown()

    // The domain-route cap holds.
    let tc = ParallelTransport()
    tc.script["172.17.192.154"] = { .reply(drReply($0, ips: [[52, 82, 0, 1], [52, 82, 0, 2], [52, 82, 0, 3]])) }
    let exc = RecordingExecutor(statePath: drLedgerPath)
    let oc = prOwner(drIncConf, exc, cap: 2)
    let rc = PreRouter(transport: tc, owner: oc).run(domains: ["cap.example"], config: drIncConf, physicalDNS: [], why: "update")
    eq(exc.calls.count, 2, "pre-route cap: two of three routed at cap 2")
    eq(rc.added, 2, "pre-route cap: two added")
    check(drLogs.count("route cap 2 reached") >= 1, "pre-route cap: logged")
    oc.shutdown()

    // Exclude: out the physical gateway, both DNS sets asked.
    let te = ParallelTransport()
    te.script["192.168.1.53"] = { .reply(drReply($0, ips: [[52, 83, 0, 1]])) }
    te.script["172.17.192.154"] = { .reply(drReply($0, ips: [[52, 83, 0, 2]])) }
    let exe = RecordingExecutor(statePath: drLedgerPath)
    let oe = prOwner(drExcConf, exe)
    _ = PreRouter(transport: te, owner: oe).run(domains: ["shop.example"], config: drExcConf, physicalDNS: prPhys, why: "update")
    eq(Set(exe.calls), Set(drExcPair("52.83.0.1") + drExcPair("52.83.0.2")),
       "pre-route exclude: the union out the physical gateway")
    eq(Set(roRoutes(drLedgerPath)), Set(["52.83.0.1", "52.83.0.2"].map { "route \($0)/32 pair 10.0.1.1 en0 both domain:shop.example" }),
       "pre-route exclude: owned by domain:shop.example")
    oe.shutdown()

    // Unanswerable: NXDOMAIN, SERVFAIL, an error, REFUSED. Logged, nothing routed.
    let tn = ParallelTransport()
    tn.script["172.17.192.154"] = { .reply(drReply($0, rcode: 3)) }
    tn.script["172.17.193.64"] = { .reply(drReply($0, rcode: 5)) }
    tn.script["192.168.1.53"] = { _ in .error(ECONNREFUSED) }
    let exn = RecordingExecutor(statePath: drLedgerPath)
    let on = prOwner(drIncConf, exn)
    let rn = PreRouter(transport: tn, owner: on).run(domains: ["gone.example"], config: drIncConf, physicalDNS: prPhys, why: "update")
    eq([rn.added, rn.unanswered, exn.calls.count], [0, 3, 0], "pre-route: no usable answer routes nothing, counted")
    eq(drLogs.count("pre-route gone.example: 0 addresses from 0 of 3 servers, 0 routes added"), 1, "pre-route: no answer logged")
    on.shutdown()

    // Timeouts: one server never answers within its own deadline; the others' answers
    // are still routed, inside the budget.
    let tt = ParallelTransport()
    tt.script["172.17.192.154"] = { .reply(drReply($0, ips: [[52, 84, 0, 1]])) }
    tt.script["192.168.1.53"] = { .reply(drReply($0, ips: [[52, 84, 0, 2]])) }
    tt.delay["172.17.193.64"] = 5
    let ext = RecordingExecutor(statePath: drLedgerPath)
    let ot = prOwner(drIncConf, ext)
    let t0 = DispatchTime.now()
    // The budget is far above the 0.25 s deadline so the bound can be generous: without
    // the per-server deadline the silent lookup would run to the 4 s budget.
    let rt = PreRouter(transport: tt, owner: ot, budget: 4, perServer: 0.25)
        .run(domains: ["slow.example"], config: drIncConf, physicalDNS: prPhys, why: "update")
    let took = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
    check(took < 2, "pre-route timeout: returns after the per-server deadline (\(String(format: "%.2f", took)) s, budget 4 s)")
    check(tt.calls.allSatisfy { $0.deadline <= $0.at + 0.25 }, "pre-route timeout: each lookup has its own deadline")
    eq(Set(ext.calls), Set([prIncAdd("52.84.0.1"), prIncAdd("52.84.0.2")]), "pre-route timeout: the answers that came are routed")
    eq(rt.unanswered, 1, "pre-route timeout: the silent server counted")
    ot.shutdown()

    // The whole budget: a transport that ignores its deadlines is cut off by it, and
    // lookups never started are counted. 8 domains, one worker, 0.3 s per lookup: about
    // 0.6 s bounded, 2.4 s if the budget stopped nothing, so a slow runner has room.
    let tb = ParallelTransport()
    tb.ignoreDeadline = true
    tb.delay["172.17.192.154"] = 0.3
    tb.script["172.17.192.154"] = { .reply(drReply($0, ips: [[52, 85, 0, 1]])) }
    let exb = RecordingExecutor(statePath: drLedgerPath)
    let ob = prOwner(drIncConf, exb)
    let cfgOne = drParse(drConf(["vpn_dns": "172.17.192.154"]))!
    let t1 = DispatchTime.now()
    let rb = PreRouter(transport: tb, owner: ob, budget: 0.4, perServer: 0.4, maxParallel: 1)
        .run(domains: (1...8).map { "d\($0).example" }, config: cfgOne, physicalDNS: [], why: "connect")
    let tookB = Double(DispatchTime.now().uptimeNanoseconds - t1.uptimeNanoseconds) / 1e9
    check(tookB < 1.6, "pre-route budget: bounded (\(String(format: "%.2f", tookB)) s for a 0.4 s budget + 0.25 s grace, 2.4 s unbounded)")
    eq(rb.notStarted, 6, "pre-route budget: the lookups after the second were never started")
    eq(exb.calls, [prIncAdd("52.85.0.1")], "pre-route budget: a lookup finished in time is routed, a late one is not")
    check(drLogs.count("6 not started within 0.4 s") == 1, "pre-route budget: logged")
    usleep(300_000)   // let the late worker finish before the next owner
    ob.shutdown()

    // The install phase is bounded: route commands that take 0.1 s each stop being
    // started once the install budget is spent; the rest wait for their first query.
    // 20 addresses: about 0.3 s bounded, 2 s if the budget stopped nothing.
    let tl = ParallelTransport()
    tl.script["172.17.192.154"] = { .reply(drReply($0, ips: (1...20).map { [52, 88, 0, UInt8($0)] })) }
    let exl = RecordingExecutor(statePath: drLedgerPath)
    exl.respond = { _ in usleep(100_000); return (0, "") }
    let ol = prOwner(drIncConf, exl)
    let tl0 = DispatchTime.now()
    let rl = PreRouter(transport: tl, owner: ol, installBudget: 0.25)
        .run(domains: ["many.example"], config: cfgOne, physicalDNS: [], why: "update")
    let tookL = Double(DispatchTime.now().uptimeNanoseconds - tl0.uptimeNanoseconds) / 1e9
    check(rl.added >= 1 && rl.added <= 4 && rl.added + rl.notInstalled == 20,
          "pre-route install budget: some routed, the rest left (\(rl.added) + \(rl.notInstalled))")
    check(tookL < 1.5, "pre-route install budget: bounded (\(String(format: "%.2f", tookL)) s for 20 × 0.1 s at 0.25 s)")
    eq(drLogs.count(", \(rl.notInstalled) addresses left to their first query (install limit 0.25 s)"), 1,
       "pre-route install budget: logged")
    eq(drLogs.count("pre-route many.example: 20 addresses from 1 of 1 servers, \(rl.added) routes added, \(rl.notInstalled) not routed in time"), 1,
       "pre-route install budget: per-domain line")
    exl.respond = { _ in (0, "") }
    ol.shutdown()

    // Connect: the VPN DNS gets no reply until the ack lets openconnect's script
    // return (live: `from 1 of 2 servers`, `3 lookups unanswered`). The physical
    // answers are routed at once; the VPN lookups are asked again after the ack.
    let tq = ParallelTransport()
    tq.script["192.168.1.53"] = { m in
        queryOK([UInt8](m))!.question.name == "gone.example" ? .reply(drReply(m, rcode: 3)) : .reply(drReply(m, ips: [[52, 89, 0, 9]]))
    }
    let exq = RecordingExecutor(statePath: drLedgerPath)
    let oq = prOwner(drIncConf, exq)
    let prq = PreRouter(transport: tq, owner: oq, budget: 0.5, perServer: 0.15)
    let vpnOne = UpstreamServer(address: "172.17.192.154", interface: "utun10")
    let rq = prq.run(domains: ["a.example", "b.example", "gone.example"], config: cfgOne, physicalDNS: prPhys, why: "connect")
    eq(rq.noReply, ["a.example", "b.example", "gone.example"].map { PreRouter.Lookup(domain: $0, server: vpnOne) },
       "connect retry: only the silent VPN lookups are kept (the physical NXDOMAIN is final)")
    eq(exq.calls, [prIncAdd("52.89.0.9")], "connect retry: the physical answers routed before the ack")
    eq(drLogs.count("pre-route a.example: 1 addresses from 1 of 2 servers, 1 routes added"), 1,
       "connect retry: the connect line as seen live")
    var waitingQ: [(delay: Double, block: () -> Void)] = []
    var listedQ: [String]? = ["a.example", "b.example", "gone.example"]
    func fireQ() { let w = waitingQ; waitingQ = []; for x in w { x.block() } }
    let retryArgs = (schedule: { (d: Double, b: @escaping () -> Void) in waitingQ.append((d, b)) },
                     commit: { (b: @escaping () -> Void) in b() })
    prq.retry(rq.noReply, why: "connect", schedule: retryArgs.schedule, commit: retryArgs.commit, listed: { listedQ })
    eq(waitingQ.map(\.delay), [PreRouter.retryDelays[0]], "connect retry: scheduled after the first delay")
    eq(exq.calls.count, 1, "connect retry: nothing asked before the delay")
    // The tunnel now carries traffic, for a.example only so far.
    tq.script["172.17.192.154"] = { m in
        let n = queryOK([UInt8](m))!.question.name
        return n == "a.example" ? .reply(drReply(m, ips: [[52, 89, 0, 1]])) : .timeout
    }
    let aLineBefore = drLogs.count("pre-route a.example: 1 addresses from 1 of 1 servers, 1 routes added")
    fireQ()
    eq(exq.calls, [prIncAdd("52.89.0.9"), prIncAdd("52.89.0.1")], "connect retry 1: the VPN answer routed")
    eq(drLogs.count("pre-route (connect retry 1): 3 domains, 1 routes added in "), 1, "connect retry 1: summary")
    eq(drLogs.count("pre-route a.example: 1 addresses from 1 of 1 servers, 1 routes added") - aLineBefore, 1,
       "connect retry 1: per-domain line")
    eq(waitingQ.map(\.delay), [PreRouter.retryDelays[1]], "connect retry: the still-silent ones scheduled again")
    // gone.example removed by a reload in between: asked, but never routed.
    listedQ = ["a.example", "b.example"]
    tq.script["172.17.192.154"] = { m in
        let n = queryOK([UInt8](m))!.question.name
        return .reply(drReply(m, ips: n == "b.example" ? [[52, 89, 0, 2]] : [[52, 89, 0, 7]]))
    }
    fireQ()
    eq(exq.calls, [prIncAdd("52.89.0.9"), prIncAdd("52.89.0.1"), prIncAdd("52.89.0.2")],
       "connect retry 2: b.example routed, the removed domain not")
    eq(drLogs.count("pre-route (connect retry 2): 1 domains, 1 routes added in "), 1, "connect retry 2: summary")
    eq(waitingQ.count, 0, "connect retry: nothing left, nothing scheduled")
    // A server that never answers: asked at each delay, then given up.
    tq.script["172.17.192.154"] = nil
    let silent = [PreRouter.Lookup(domain: "a.example", server: vpnOne)]
    var delaysSeen: [Double] = []
    prq.retry(silent, why: "connect", schedule: { d, b in delaysSeen.append(d); waitingQ.append((d, b)) },
              commit: retryArgs.commit, listed: { listedQ })
    while !waitingQ.isEmpty { fireQ() }
    eq(delaysSeen, PreRouter.retryDelays, "connect retry: at most one attempt per delay (1 s, 2 s, 4 s apart)")
    // Disconnect begun: nothing installed, nothing scheduled.
    tq.script["172.17.192.154"] = { .reply(drReply($0, ips: [[52, 89, 0, 3]])) }
    listedQ = nil
    let callsBefore = exq.calls.count
    prq.retry(silent, why: "connect", schedule: retryArgs.schedule, commit: retryArgs.commit, listed: { listedQ })
    fireQ()
    eq([exq.calls.count - callsBefore, waitingQ.count], [0, 0], "connect retry while stopping: nothing routed or scheduled")
    oq.shutdown()

    // Through the Reloader: before the ack, only for added domains, then one flush.
    let tr = ParallelTransport()
    tr.script["172.17.192.154"] = { m in
        let n = queryOK([UInt8](m))!.question.name
        return .reply(drReply(m, ips: n == "github.example" ? [[52, 86, 0, 1]] : [[52, 86, 0, 9]]))
    }
    tr.script["192.168.1.53"] = { m in
        queryOK([UInt8](m))!.question.name == "github.example" ? .reply(drReply(m, ips: [[52, 86, 0, 2]])) : .timeout
    }
    let exr = RecordingExecutor(statePath: drLedgerPath)
    exr.respond = roTable
    let orr = prOwner(drIncConf, exr)
    let hr = QueryHandler(config: drIncConf, transport: tr, owner: orr, physicalDNS: { prPhys })
    let prr = PreRouter(transport: tr, owner: orr)
    var preCalls: [[String]] = []
    var flushes: [String] = []
    var dnsAns = DNSState.running
    let rr = Reloader(handler: hr, owner: orr, dnsState: .running, dns: { $0.isEmpty ? .off : dnsAns },
                      preRoute: { added, cfg in preCalls.append(added); prr.run(domains: added, config: cfg, physicalDNS: prPhys, why: "update") },
                      flush: { flushes.append($0) })
    func upd(_ d: String) -> DNSRouteConfig { drParse(drConf(["reason": "update", "domains": d]))! }
    let heldBefore = drLogs.count("reloaded (update): domains +1 -0, 3 routes held")
    var (cur, ack) = rr.apply(old: drIncConf, fresh: upd("corp.example amazon.dev github.example"))
    eq(preCalls, [["github.example"]], "reload add: pre-route for the added domain only")
    eq(Set(roRoutes(drLedgerPath)), Set(["route default scoped-default - utun10 - egress",
                                         "route 52.86.0.1/32 tunnel - utun10 - domain:github.example",
                                         "route 52.86.0.2/32 tunnel - utun10 - domain:github.example"]),
       "reload add: VPN and physical answers routed before apply returns (before the ack)")
    eq(ack.installed, 3, "reload add: the ack counts the pre-routed routes (and Include's scoped default)")
    eq(flushes, ["update: +1 domains"], "reload add: one flush requested")
    eq(drLogs.count("reloaded (update): domains +1 -0, 3 routes held") - heldBefore, 1, "reload add: logged with the routes held")
    (cur, ack) = rr.apply(old: cur, fresh: upd("corp.example github.example"))
    eq([preCalls.count, flushes.count], [1, 1], "reload remove: no pre-route, no flush")
    (cur, ack) = rr.apply(old: cur, fresh: cur)
    eq([preCalls.count, flushes.count], [1, 1], "reload unchanged: no pre-route, no flush")
    (cur, ack) = rr.apply(old: cur, fresh: drParse(drConf(["reason": "update", "domains": "github.example", "routes": "52.1.0.0/16"]))!)
    eq([preCalls.count, flushes.count], [1, 1], "reload routes only: no pre-route, no flush")
    dnsAns = .failed
    (cur, ack) = rr.apply(old: cur, fresh: upd("github.example new.example"))
    eq(preCalls.last, ["new.example"], "reload add, DNS failed: still pre-routed")
    eq(flushes.count, 1, "reload add, DNS failed: no flush (nothing to re-ask)")
    dnsAns = .running
    orr.requestStop()
    (cur, ack) = rr.apply(old: cur, fresh: upd("github.example new.example third.example"))
    eq(preCalls.count, 2, "reload add while stopping: no pre-route")
    eq(ack.status, .stopping, "reload add while stopping: ack stopping")
    orr.shutdown()
    unlink(drLedgerPath)
}
// ── Local VPN proxy: SOCKS5 ──────────────────────────────────────────────────
print("== Local proxy: SOCKS5 ==")
eq(SOCKS5.parseGreeting([]), .incomplete, "greeting: nothing yet -> incomplete")
eq(SOCKS5.parseGreeting([5]), .incomplete, "greeting: version only -> incomplete")
eq(SOCKS5.parseGreeting([5, 2, 2]), .incomplete, "greeting: methods still arriving -> incomplete")
eq(SOCKS5.parseGreeting([5, 1, 0]), .accepted(consumed: 3), "greeting: no-auth -> accepted")
eq(SOCKS5.parseGreeting([5, 3, 2, 1, 0, 9]), .accepted(consumed: 5), "greeting: no-auth among others -> accepted, extra byte left")
eq(SOCKS5.parseGreeting([5, 1, 2]), .noAcceptableMethod, "greeting: username/password only -> no acceptable method")
eq(SOCKS5.parseGreeting([5, 0]), .noAcceptableMethod, "greeting: no methods -> no acceptable method")
eq(SOCKS5.parseGreeting([4, 1, 0]), .invalid, "greeting: version 4 -> invalid")
func socksDomain(_ name: [UInt8], cmd: UInt8 = 1, port: UInt16 = 443) -> [UInt8] {
    wire([5, cmd, 0, 3, UInt8(name.count)], name, [UInt8(port >> 8), UInt8(port & 0xff)])
}
eq(SOCKS5.parseRequest([5, 1, 0, 1, 10, 1, 2, 3, 0x01, 0xBB]),
   .ok(SOCKS5.Request(address: .ipv4("10.1.2.3"), port: 443), consumed: 10), "CONNECT IPv4")
eq(SOCKS5.parseRequest(socksDomain(Array("wiki.corp.example".utf8), port: 22) + [0xAA]),
   .ok(SOCKS5.Request(address: .domain("wiki.corp.example"), port: 22), consumed: 24),
   "CONNECT domain, early data left unconsumed")
eq(SOCKS5.parseRequest([5, 1, 0]), .incomplete, "request: header still arriving -> incomplete")
eq(SOCKS5.parseRequest([5, 1, 0, 1, 10, 1]), .incomplete, "request: IPv4 address still arriving -> incomplete")
eq(SOCKS5.parseRequest([5, 1, 0, 3, 5, 97]), .incomplete, "request: name still arriving -> incomplete")
eq(SOCKS5.parseRequest([5, 2, 0, 1, 10, 1, 2, 3, 0, 80]), .refused(.commandNotSupported), "BIND -> 0x07")
eq(SOCKS5.parseRequest([5, 3, 0, 1, 10, 1, 2, 3, 0, 80]), .refused(.commandNotSupported), "UDP ASSOCIATE -> 0x07")
eq(SOCKS5.parseRequest([5, 1, 0, 4] + [UInt8](repeating: 0, count: 18)), .refused(.addressTypeNotSupported), "ATYP 4 (IPv6) -> 0x08")
eq(SOCKS5.parseRequest([5, 1, 0, 9, 0, 0]), .refused(.addressTypeNotSupported), "unknown ATYP -> 0x08")
eq(SOCKS5.parseRequest([4, 1, 0, 1]), .refused(.generalFailure), "request: wrong version -> 0x01")
eq(SOCKS5.parseRequest([5, 1, 1, 1, 10, 1, 2, 3, 0, 80]), .refused(.generalFailure), "request: non-zero RSV -> 0x01")
eq(SOCKS5.parseRequest([5, 1, 0, 3, 0, 0, 80]), .refused(.generalFailure), "name of length 0 -> 0x01")
eq(SOCKS5.parseRequest(socksDomain(Array("a\u{0}b.example".utf8))), .refused(.generalFailure), "name with NUL -> 0x01")
eq(SOCKS5.parseRequest(socksDomain(Array("bücher.example".utf8))), .refused(.generalFailure), "non-ASCII name -> 0x01")
eq(SOCKS5.parseRequest(socksDomain(Array("a b.example".utf8))), .refused(.generalFailure), "name with a space -> 0x01")
let socksLongName = [UInt8](repeating: 97, count: 255)
eq(SOCKS5.parseRequest(socksDomain(socksLongName)),
   .ok(SOCKS5.Request(address: .domain(String(repeating: "a", count: 255)), port: 443), consumed: 262),
   "255-byte name accepted")
eq(SOCKS5.reply(code: .networkUnreachable), [5, 3, 0, 1, 0, 0, 0, 0, 0, 0], "reply 0x03 with 0.0.0.0:0")
eq(SOCKS5.reply(code: .succeeded, bound: ("10.0.0.2", 51000)), [5, 0, 0, 1, 10, 0, 0, 2, 0xC7, 0x38],
   "success reply carries the bound address and port")
eq([SOCKS5.Reply.generalFailure, .networkUnreachable, .hostUnreachable, .connectionRefused, .timedOut,
    .commandNotSupported, .addressTypeNotSupported].map(\.rawValue), [1, 3, 4, 5, 6, 7, 8], "reply codes")
// ── Local VPN proxy: loopback listener ───────────────────────────────────────
// Port 11999, never 11080 (the user's app may be listening there), and a session
// directory with no session in it, so the proxy must answer "VPN down".
print("== Local proxy: loopback listener ==")
func lpDial(_ port: UInt16) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var sa = sockaddr_in()
    sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    sa.sin_family = sa_family_t(AF_INET)
    sa.sin_port = port.bigEndian
    sa.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
    let r = withUnsafePointer(to: &sa) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard r == 0 else { close(fd); return nil }
    return fd
}
func lpSend(_ fd: Int32, _ b: [UInt8]) { _ = b.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } }
/// Up to `count` bytes, or everything until EOF when count is nil; stops at the 3 s timeout.
func lpRead(_ fd: Int32, _ count: Int? = nil) -> [UInt8] {
    var out: [UInt8] = []
    var buf = [UInt8](repeating: 0, count: 4096)
    while count.map({ out.count < $0 }) ?? true {
        let want = count.map { $0 - out.count } ?? buf.count
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, min(want, $0.count)) }
        if n <= 0 { break }
        out += buf[0..<n]
    }
    return out
}
do {
    let proxy = LocalVPNProxy(sessionDir: scratch + "/nosession", sessionOwner: getuid())
    proxy.start(port: 11999)
    eq(proxy.status, .listening(port: 11999), "listening on 127.0.0.1:11999")
    check(proxy.currentTunnel() == nil && !proxy.isVPNUp, "no session file: VPN down")
    // SOCKS5 only: the PAC file is gone, so an HTTP GET gets no answer, just a close.
    if let fd = lpDial(11999) {
        lpSend(fd, Array("GET /proxy.pac HTTP/1.1\r\nHost: 127.0.0.1:11999\r\n\r\n".utf8))
        eq(lpRead(fd), [], "live: GET /proxy.pac -> closed with no response")
        close(fd)
    } else { check(false, "live: connect for the HTTP request") }
    if let fd = lpDial(11999) {
        lpSend(fd, Array("GET /wpad.dat HTTP/1.0\r\n\r\n".utf8))
        eq(lpRead(fd), [], "live: GET /wpad.dat -> closed with no response")
        close(fd)
    } else { check(false, "live: connect for the second HTTP request") }
    if let fd = lpDial(11999) {
        lpSend(fd, [5, 1, 0])
        eq(lpRead(fd, 2), [5, 0], "live: SOCKS5 greeting -> no-auth chosen")
        lpSend(fd, [5, 1, 0, 1, 10, 0, 0, 1, 0, 80])
        let r = lpRead(fd, 10)
        eq(r.count > 1 ? r[1] : 0xEE, 0x03, "live: SOCKS5 CONNECT with no tunnel -> reply 0x03 (VPN down)")
        eq(lpRead(fd), [], "live: closed after the refusal")
        close(fd)
    } else { check(false, "live: connect for the SOCKS5 request") }
    if let fd = lpDial(11999) {
        lpSend(fd, [5, 1, 0] + socksDomain(Array("wiki.corp.example".utf8)))
        let r = lpRead(fd, 12)
        eq(Array(r.dropFirst(2).prefix(2)), [5, 0x03], "live: socks5h CONNECT with no tunnel -> 0x03, no lookup")
        close(fd)
    } else { check(false, "live: connect for the socks5h request") }
    if let fd = lpDial(11999) {
        lpSend(fd, [5, 1, 2])
        eq(lpRead(fd), [5, 0xFF], "live: no acceptable method -> 05 FF, closed")
        close(fd)
    } else { check(false, "live: connect for the method refusal") }
    if let fd = lpDial(11999) {
        lpSend(fd, [4, 1, 0, 80, 10, 0, 0, 1, 0])
        eq(lpRead(fd), [0x00, 0x5B], "live: SOCKS4 -> 00 5B, closed")
        close(fd)
    } else { check(false, "live: connect for SOCKS4") }
    if let fd = lpDial(11999) {
        lpSend(fd, Array("X".utf8))
        eq(lpRead(fd), [], "live: unknown first byte -> closed")
        close(fd)
    } else { check(false, "live: connect for the unknown protocol") }
    proxy.stop()
    eq(proxy.status, .off, "stop() -> off")
    let after = lpDial(11999)
    check(after == nil, "stopped: the port no longer accepts")
    if let after { close(after) }
    proxy.start(port: 11999)
    eq(proxy.status, .listening(port: 11999), "restart on the same port right after stop()")
    // A port held by someone else: the status says so and nothing else is tried.
    let other = LocalVPNProxy(sessionDir: scratch + "/nosession", sessionOwner: getuid())
    other.start(port: 11999)
    eq(other.status, .portInUse(port: 11999), "port already taken -> portInUse, no other port tried")
    other.stop()
    proxy.stop()
}
// ── Local VPN proxy: the rules per CONNECT ───────────────────────────────────
print("== Local proxy: rule decision ==")
let rsA = ProxyRuleSet(rules: [ProxyRule(pattern: "wiki.corp.example", action: .direct),
                               ProxyRule(pattern: "corp.example", action: .proxy),
                               ProxyRule(pattern: "*.github.com", action: .proxy),
                               ProxyRule(pattern: ".zoom.us", action: .direct),
                               ProxyRule(pattern: "10.0.0.0/8", action: .proxy),
                               ProxyRule(pattern: "10.9.0.0/16", action: .direct),
                               ProxyRule(pattern: "fe80::1", action: .direct),
                               ProxyRule(pattern: "192.0.2.7", action: .direct)],
                       defaultAction: .direct)
eq(rsA.decide("corp.example"), ProxyDecision(action: .proxy, reason: .rule(1)), "decide: a domain rule matches the name itself")
eq(rsA.decide("a.b.corp.example"), ProxyDecision(action: .proxy, reason: .rule(1)), "decide: and its subdomains")
eq(rsA.decide("WIKI.Corp.Example."), ProxyDecision(action: .direct, reason: .rule(0)), "decide: case and trailing dot ignored; first match wins")
eq(rsA.decide("xcorp.example"), ProxyDecision(action: .direct, reason: .defaultAction), "decide: only whole labels match")
eq(rsA.decide("github.com"), ProxyDecision(action: .proxy, reason: .rule(2)), "decide: *.x covers the apex too")
eq(rsA.decide("api.github.com"), ProxyDecision(action: .proxy, reason: .rule(2)), "decide: *.x covers subdomains")
eq(rsA.decide("zoom.us"), ProxyDecision(action: .direct, reason: .rule(3)), "decide: .x covers the apex")
eq(rsA.decide("us02web.zoom.us"), ProxyDecision(action: .direct, reason: .rule(3)), "decide: .x covers subdomains")
eq(rsA.decide("10.9.1.1"), ProxyDecision(action: .proxy, reason: .rule(4)), "decide: an address in two networks takes the first listed")
eq(rsA.decide("192.0.2.7"), ProxyDecision(action: .direct, reason: .rule(7)), "decide: a single address; the invalid rule before it is skipped")
eq(rsA.decide("192.0.2.8"), ProxyDecision(action: .direct, reason: .defaultAction), "decide: an address no network covers -> Default")
eq(rsA.decide("intranet"), ProxyDecision(action: .direct, reason: .plainName), "decide: a name without a dot goes direct")
eq(rsA.decide("localhost"), ProxyDecision(action: .direct, reason: .plainName), "decide: localhost goes direct")
let rsNet = ProxyRuleSet(rules: [ProxyRule(pattern: "10.0.0.0/8", action: .direct)], defaultAction: .proxy)
eq(rsNet.decide("10.1.2.3"), ProxyDecision(action: .direct, reason: .rule(0)), "decide: a network matches an address sent as numbers")
eq(rsNet.decide("host.in-ten.example"), ProxyDecision(action: .proxy, reason: .defaultAction),
   "decide: a network never matches a name (nothing is looked up)")
eq(rsNet.decide("intranet"), ProxyDecision(action: .direct, reason: .plainName), "decide: plain names go direct even with Default Proxy")
eq(ProxyRuleSet.allProxy.decide("example.com").action, .proxy, "decide: before the app sets rules, everything through the VPN")
eq(ProxyRuleSet(rules: [ProxyRule(pattern: "a.example", action: .direct)] + (0..<600).map { ProxyRule(pattern: "h\($0).example", action: .direct) },
                defaultAction: .proxy).decide("h599.example").action, .proxy, "decide: only the first 512 rules count")
eq([ProxyDecision(action: .proxy, reason: .rule(0)).reasonText, ProxyDecision(action: .proxy, reason: .defaultAction).reasonText,
    ProxyDecision(action: .direct, reason: .plainName).reasonText], ["rule 1", "default", "plain name"], "decision reasons for the log")
var lpSettings = LocalProxySettings()
lpSettings.rules = [ProxyRule(pattern: "corp.example", action: .proxy)]
lpSettings.defaultAction = .direct
eq(ProxyRuleSet(lpSettings).decide("a.corp.example").action, .proxy, "ProxyRuleSet from a profile's settings")
eq(ProxyRuleSet(lpSettings).decide("example.org").action, .direct, "ProxyRuleSet takes the profile's Default")

print("== Local proxy: log limiter ==")
var lim = ProxyLogLimiter()
eq(lim.admit("a", now: 1000), "a", "limiter: first line written")
eq(lim.admit("a", now: 1010), nil, "limiter: the same line within a minute left out")
eq(lim.admit("b", now: 1011), "b (1 more not logged)", "limiter: the next line says how many were left out")
eq(lim.admit("a", now: 1061), "a", "limiter: the same line again after a minute")
var lim2 = ProxyLogLimiter()
let burst = (0..<40).compactMap { lim2.admit("h\($0)", now: 5000) }
eq(burst.count, ProxyLogLimiter.perMinute, "limiter: at most 30 lines a minute")
eq(lim2.admit("late", now: 5060), "late (10 more not logged)", "limiter: the next minute reports the burst's rest")

print("== Local proxy: physical network ==")
let svcEn0 = PhysicalNetwork.Service(id: "A", interface: "en0", hasRouter: true, dns: ["10.0.1.1", "172.17.192.154", "fe80::1", "10.0.1.1"])
let svcEn1 = PhysicalNetwork.Service(id: "B", interface: "en1", hasRouter: true, dns: ["192.168.5.1"])
let svcUtun = PhysicalNetwork.Service(id: "C", interface: "utun10", hasRouter: true, dns: ["172.17.192.154"])
let svcNoRouter = PhysicalNetwork.Service(id: "D", interface: "en5", hasRouter: false, dns: ["10.9.9.9"])
let pnInc = PhysicalNetwork.choose(primaryInterface: "en0", serviceOrder: ["B", "A"], services: [svcEn1, svcEn0, svcUtun],
                                   excludingDNS: ["172.17.192.154"])
eq(pnInc?.interface, "en0", "physical: Include mode / no VPN: the primary service (unscoped default)")
eq(pnInc?.dns ?? [], ["10.0.1.1"], "physical: its IPv4 DNS without the VPN's, no duplicates")
let pnExc = PhysicalNetwork.choose(primaryInterface: "utun10", serviceOrder: ["D", "A", "B", "C"],
                                   services: [svcUtun, svcEn1, svcNoRouter, svcEn0], excludingDNS: [])
eq(pnExc?.interface, "en0", "physical: full tunnel (utun primary): the first physical service with a router in the order")
check(PhysicalNetwork.choose(primaryInterface: "utun10", serviceOrder: [], services: [svcUtun, svcNoRouter], excludingDNS: []) == nil,
      "physical: no physical service with a router -> none (Direct fails closed)")
eq(PhysicalNetwork.choose(primaryInterface: nil, serviceOrder: [], services: [svcEn1, svcEn0], excludingDNS: [])?.interface, "en0",
   "physical: no order: by service ID")
check(["utun3", "ipsec0", "ppp0", "lo0", "gif0", "stf0"].allSatisfy { !PhysicalNetwork.isPhysicalCandidate($0) }
      && ["en0", "en7", "bridge100"].allSatisfy(PhysicalNetwork.isPhysicalCandidate), "physical: tunnels and loopback never count")

// A loopback listener with seams: lo0 stands in for the utun (the tunnel seam) and for
// the physical interface (the physical seam); index 9999 is an interface that doesn't
// exist, so a socket bound to it fails at once with ENXIO rather than going anywhere.
print("== Local proxy: rules on the listener ==")
func lpEcho(_ port: UInt16) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    var sa = sockaddr_in()
    sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    sa.sin_family = sa_family_t(AF_INET)
    sa.sin_port = port.bigEndian
    sa.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
    _ = withUnsafePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    listen(fd, 16)
    Thread.detachNewThread {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 { return }
            Thread.detachNewThread {
                var b = [UInt8](repeating: 0, count: 256)
                while true {
                    let n = b.withUnsafeMutableBytes { read(c, $0.baseAddress, $0.count) }
                    if n <= 0 { break }
                    _ = b.withUnsafeBytes { write(c, $0.baseAddress, n) }
                }
                close(c)
            }
        }
    }
    return fd
}
let echoFD = lpEcho(11998)
let lo0 = if_nametoindex("lo0")
let fakeSession = SplitSession(vpnpid: getpid(), tundev: "utun99", tunAddr: "127.0.0.1", mode: .exclude,
                               vpnDNS: [], tunnelIPv6: false, dnsroute: .off, proxyRoute: false)
final class LPBox<T> { var value: T; init(_ v: T) { value = v } }
let tunBox = LPBox<LocalVPNProxy.Tunnel?>(nil)
let physBox = LPBox<LocalVPNProxy.DirectEgress?>(nil)
let logBox = LPBox<[String]>([])
let logLock = NSLock()
let rp = LocalVPNProxy(sessionDir: scratch + "/nosession", sessionOwner: getuid())
rp.tunnel = { tunBox.value }
rp.physical = { _ in physBox.value }
rp.onLog = { l in logLock.lock(); logBox.value.append(l); logLock.unlock() }
func lastLog() -> String { logLock.lock(); defer { logLock.unlock() }; return logBox.value.last ?? "" }
/// CONNECT through the proxy; the reply code, and whether the echo came back.
func lpConnect(_ req: [UInt8]) -> (code: UInt8?, echoed: Bool) {
    guard let fd = lpDial(11997) else { return (nil, false) }
    defer { close(fd) }
    lpSend(fd, [5, 1, 0])
    guard lpRead(fd, 2) == [5, 0] else { return (nil, false) }
    lpSend(fd, req)
    let r = lpRead(fd, 10)
    guard r.count == 10 else { return (r.count > 1 ? r[1] : nil, false) }
    guard r[1] == 0 else { return (r[1], false) }
    lpSend(fd, Array("ping".utf8))
    return (0, lpRead(fd, 4) == Array("ping".utf8))
}
let to127: [UInt8] = [5, 1, 0, 1, 127, 0, 0, 1, 0x2E, 0xDE]          // 127.0.0.1:11998
let to192: [UInt8] = [5, 1, 0, 1, 192, 0, 2, 1, 0x2E, 0xDE]          // 192.0.2.1:11998
let toLocalhost = socksDomain(Array("localhost".utf8), port: 11998)
rp.rules = ProxyRuleSet(rules: [ProxyRule(pattern: "127.0.0.0/8", action: .proxy)], defaultAction: .direct)
rp.start(port: 11997)
eq(rp.status, .listening(port: 11997), "rules listener on 127.0.0.1:11997")
// Proxy, VPN down: refused, never sent another way.
var res = lpConnect(to127)
eq(res.code, 0x03, "Proxy rule, VPN down -> 0x03 (fail closed)")
check(lastLog().hasPrefix("[anyway-proxy] 127.0.0.1 → VPN (rule 1, VPN down, refused)"), "log: VPN down: " + lastLog())
// Proxy, tunnel up (stand-in on lo0): bound to the tunnel's index and relayed.
tunBox.value = LocalVPNProxy.Tunnel(index: lo0, session: fakeSession)
res = lpConnect(to127)
check(res.code == 0 && res.echoed, "Proxy rule, tunnel up: connected over the tunnel's interface and relayed")
check(lastLog().hasPrefix("[anyway-proxy] 127.0.0.1 → VPN (rule 1, utun99)"), "log: one line naming the VPN, the rule and the utun" + ": " + lastLog())
tunBox.value = LocalVPNProxy.Tunnel(index: 9999, session: fakeSession)
eq(lpConnect(to127).code, 0x03, "Proxy rule: the socket is bound to the tunnel's index (a missing one -> 0x03, not unbound)")
// Direct: bound to the physical interface, VPN up or down.
tunBox.value = nil
physBox.value = LocalVPNProxy.DirectEgress(interface: "en9", index: 9999, dns: [])
eq(lpConnect(to192).code, 0x03, "Direct: bound to the physical interface's index (a missing one -> 0x03, never unbound)")
check(lastLog().hasPrefix("[anyway-proxy] 192.0.2.1 → Direct (default, en9)"), "log: Direct, default, the interface" + ": " + lastLog())
physBox.value = nil
eq(lpConnect(to192).code, 0x03, "Direct with no physical network -> 0x03")
check(lastLog().hasPrefix("[anyway-proxy] 192.0.2.1 → Direct (default, no physical network)"), "log: no physical network" + ": " + lastLog())
// Loopback needs no physical network: still no egress, and 127.0.0.1 is relayed on lo0.
rp.rules = ProxyRuleSet(rules: [], defaultAction: .direct)
let loopNoPhys = lpConnect(to127)
check(loopNoPhys.code == 0 && loopNoPhys.echoed && lastLog().hasPrefix("[anyway-proxy] 127.0.0.1 → Direct (default, lo0)"),
      "loopback with no physical network: relayed on lo0, logged as lo0: " + lastLog())
rp.rules = ProxyRuleSet(rules: [ProxyRule(pattern: "127.0.0.0/8", action: .proxy)], defaultAction: .direct)
check(LocalVPNProxy.loopbackTarget("localhost").map { String(cString: inet_ntoa($0)) } == "127.0.0.1"
      && LocalVPNProxy.loopbackTarget("127.8.9.10") != nil && LocalVPNProxy.loopbackTarget("192.0.2.1") == nil
      && LocalVPNProxy.loopbackTarget("localhost.example") == nil, "loopbackTarget: localhost and 127/8 only")
check(LocalVPNProxy.directMaySystemResolve("intranet", tunnelMode: .exclude)
      && LocalVPNProxy.directMaySystemResolve("host.example", tunnelMode: nil)
      && LocalVPNProxy.directMaySystemResolve("host.example", tunnelMode: .include)
      && !LocalVPNProxy.directMaySystemResolve("host.example", tunnelMode: .exclude),
      "Direct names: the system resolver only for plain names, with the VPN down, or in Include mode")
// Live rule update: the next connection follows, no restart.
rp.rules = ProxyRuleSet(rules: [ProxyRule(pattern: "127.0.0.1", action: .direct)], defaultAction: .proxy)
physBox.value = LocalVPNProxy.DirectEgress(interface: "lo0", index: lo0, dns: [])
res = lpConnect(to127)
check(res.code == 0 && res.echoed, "live update: the same address now goes Direct and connects while the VPN is down")
check(lastLog().hasPrefix("[anyway-proxy] 127.0.0.1 → Direct (rule 1, lo0)"), "live update: logged with the new rule" + ": " + lastLog())
eq(rp.status, .listening(port: 11997), "live update: no restart")
eq(lpConnect(to192).code, 0x03, "live update: Default Proxy with the VPN down -> 0x03")
// A plain name goes direct whatever Default says, and loopback is bound to lo0.
physBox.value = LocalVPNProxy.DirectEgress(interface: "en9", index: 9999, dns: [])
res = lpConnect(toLocalhost)
check(res.code == 0 && res.echoed, "socks5h localhost: plain name -> Direct, looked up by the system, loopback bound to lo0")
check(lastLog().hasPrefix("[anyway-proxy] localhost → Direct (plain name, lo0)"),
      "log: plain name, and the interface it actually used (lo0, not en9)" + ": " + lastLog())
rp.stop()
close(echoFD)

// config/config.sample.json, the documented reference, must decode into what it claims.
// test/test-split-tunnel.sh passes the repo path; never ~/.config.
if let samplePath = ProcessInfo.processInfo.environment["ANYWAY_SAMPLE_CONFIG"],
   let sampleData = FileManager.default.contents(atPath: samplePath) {
    let sample = try? JSONDecoder().decode(AppConfig.self, from: sampleData)
    check(sample != nil, "sample config decodes")
    let lan = sample?.profiles.first?.lanAccess
    eq(lan?.splitMode, .exclude, "sample: splitMode exclude")
    eq(lan?.includeRoutes ?? [], ["10.0.0.0/8", "*.corp.example"], "sample: includeRoutes")
    eq(lan?.localProxy.port, 11080, "sample: proxy port 11080")
    eq(lan?.localProxy.enabled, false, "sample: proxy off")
    eq(lan?.localProxy.rules, [ProxyRule(pattern: "*.corp.example", action: .proxy),
                               ProxyRule(pattern: "10.0.0.0/8", action: .proxy)], "sample: two proxy rules")
    eq(lan?.localProxy.defaultAction, .direct, "sample: proxy Default Direct")
    eq(lan?.localProxy.rulesVersion, 1, "sample: rulesVersion 1")
} else {
    check(false, "sample config readable (ANYWAY_SAMPLE_CONFIG)")
}
// ── Wrapper ⇄ owner seam ─────────────────────────────────────────────────────
// The control channel has a shell half and a Swift half: the wrapper writes
// dnsroute.conf v2 and reads dnsroute.ack, the owner the reverse. The sections above
// test each half against its own idea of the grammar; this one runs the real wrapper
// (its non-root test seam: state in the scratch directory, no route command, the fake
// owner acking at once) and hands what it wrote to DNSRouteConfig and RouteLedger, and
// hands AckState's text to the wrapper's own read_ack. test/test-split-tunnel.sh
// passes the wrapper's path.
print("== Wrapper ⇄ owner seam ==")
if let wrapper = ProcessInfo.processInfo.environment["ANYWAY_ROUTE_WRAPPER"],
   let wrapperText = try? String(contentsOfFile: wrapper, encoding: .utf8) {
    let fm = FileManager.default
    let seamDir = scratch + "/seam"
    try? fm.removeItem(atPath: seamDir)
    try? fm.createDirectory(atPath: seamDir, withIntermediateDirectories: true)
    let routeLog = seamDir + "/routes.log"
    fm.createFile(atPath: routeLog, contents: nil)
    fm.createFile(atPath: seamDir + "/wrapper.log", contents: nil)
    let wrapperLog = FileHandle(forWritingAtPath: seamDir + "/wrapper.log")
    let me = "\(getpid())"
    // What openconnect hands the wrapper: test-connect-flow.sh's fixture A with a /24
    // tunnel netmask. VPNPID is this process, so the update's "openconnect alive" holds.
    let session: [String: String] = [
        "INTERNAL_IP4_DNS": "172.17.192.154 172.17.193.64", "VPNPID": me, "TUNDEV": "utun99",
        "INTERNAL_IP4_ADDRESS": "10.255.77.2", "INTERNAL_IP4_NETMASK": "255.255.255.0",
        "VPNGATEWAY": "13.215.245.246",
    ]
    /// Runs the wrapper with only PATH, the seam and `env` (the helper's env -i for an
    /// update, openconnect's session variables otherwise), state in `state`.
    func runWrapper(_ state: String, _ env: [String: String], openconnect: Bool = true) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [wrapper]
        var e: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "ANYWAY_TEST_ROUTE_LOG": routeLog,
            "ANYWAY_TEST_STATE_DIR": state, "ANYWAY_VPNC_SCRIPT": "/usr/bin/true", "ANYWAY_TEST_ACK_WAIT": "5",
        ]
        if openconnect { e.merge(session) { $1 } }
        e.merge(env) { $1 }
        p.environment = e
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = wrapperLog ?? FileHandle.nullDevice
        p.standardError = wrapperLog ?? FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
    /// The conf the wrapper left in `state`, through the owner's own parser.
    func wrapperConf(_ state: String) -> DNSRouteConfig? {
        guard let t = try? String(contentsOfFile: state + "/dnsroute.conf", encoding: .utf8) else { return nil }
        do { return try DNSRouteConfig.parse(t, pidExists: { _ in true }) } catch {
            print("    the owner refused the wrapper's conf: \(error)")
            return nil
        }
    }
    func desiredText(_ c: DNSRouteConfig?) -> [String] {
        guard let c else { return [] }
        return RouteLedger.desired(ctx: c.context, input: c.input, current: []).entries
            .map { "\($0.dest) \($0.form.rawValue) \($0.via ?? "-") \($0.iface)" }
    }
    func skippedText(_ c: DNSRouteConfig?) -> [String] {
        guard let c else { return [] }
        return RouteLedger.desired(ctx: c.context, input: c.input, current: []).skipped
            .map { "\($0.dest): \($0.reason)" }
    }
    let exSession = LedgerSession(vpnpid: getpid(), tundev: "utun99", mode: .exclude)

    // Exclude connect: LAN on-link, a bare address, a bad entry, the VPN gateway, domains,
    // and the proxy (no scoped default for an Exclude full tunnel).
    let ex = seamDir + "/ex"
    eq(runWrapper(ex, ["reason": "connect", "ANYWAY_SPLIT_MODE": "exclude",
                       "ANYWAY_EXCEPTION_ROUTES": "203.0.113.9/24 198.51.100.7 13.215.245.246/32 bad",
                       "ANYWAY_SPLIT_DOMAINS": "shop.example corp.example", "ANYWAY_AUTO_SUBNET": "1",
                       "ANYWAY_TEST_LAN": "1", "ANYWAY_LOCAL_PROXY": "1"]), 0, "seam: exclude connect exits 0")
    let c1 = wrapperConf(ex)
    check(c1 != nil, "seam: the owner parses the wrapper's exclude connect conf")
    eq(c1?.reason, .connect, "seam: exclude connect: reason")
    eq(c1?.session, exSession, "seam: exclude connect: session (vpnpid, tundev, mode)")
    eq(c1?.tunSubnet, "10.255.77.0/24", "seam: exclude connect: tun_subnet from the netmask")
    eq(c1?.vpnDNS ?? [], ["172.17.192.154", "172.17.193.64"], "seam: exclude connect: vpn_dns")
    eq(c1.map { "\($0.physIF) \($0.physGW ?? "-") \($0.localSubnet ?? "-")" }, "en0 10.0.1.1 10.0.1.0/24",
       "seam: exclude connect: physical path and LAN")
    eq(c1?.routes ?? [], ["203.0.113.0/24", "198.51.100.7/32"], "seam: exclude connect: routes masked, bad and gateway dropped")
    eq(c1.map { "\($0.lan) \($0.proxyRoute) \($0.serverInc)" }, "true false []", "seam: exclude connect: lan, proxy_route, server_inc")
    eq(c1?.domains ?? [], ["shop.example", "corp.example"], "seam: exclude connect: domains")
    eq(desiredText(c1), ["10.0.1.0/24 onlink - en0", "203.0.113.0/24 pair 10.0.1.1 en0",
                         "198.51.100.7/32 pair 10.0.1.1 en0"], "seam: exclude connect: the owner's desired set")
    eq(skippedText(c1), [], "seam: exclude connect: nothing skipped by the owner")
    // The fake owner's ack is what the real one writes for the same answer.
    eq(try? String(contentsOfFile: ex + "/dnsroute.ack", encoding: .utf8),
       AckState(status: .ok, dns: .running).text(token: c1?.token ?? "?"),
       "seam: the test seam's ack is byte-identical to AckState's")

    // A live update, as the helper runs it (env -i: no openconnect variables). The
    // session context comes from split.state, so the owner's reload plan accepts it.
    // ANYWAY_TEST_LAN stands for the machine's ifconfig, which the update asks again.
    eq(runWrapper(ex, ["reason": "update", "ANYWAY_SPLIT_MODE": "exclude", "ANYWAY_LOCAL_PROXY": "0",
                       "ANYWAY_EXCEPTION_ROUTES": "203.0.113.0/24 192.0.2.0/25",
                       "ANYWAY_SPLIT_DOMAINS": "corp.example", "ANYWAY_TEST_LAN": "1"], openconnect: false), 0,
       "seam: update exits 0")
    let c2 = wrapperConf(ex)
    check(c2 != nil, "seam: the owner parses the wrapper's update conf")
    eq(c2?.reason, .update, "seam: update: reason")
    check(c2 != nil && c2?.token != c1?.token, "seam: update: a fresh token")
    eq(c2?.session, exSession, "seam: update: same session, so no reload refusal")
    if let c1, let c2 { eq(ReloadPlan.refusals(old: c1, new: c2), [], "seam: update: the reload plan accepts it") }
    eq(c2.map { "\($0.tunSubnet ?? "-") \($0.localSubnet ?? "-") \($0.lan)" }, "10.255.77.0/24 10.0.1.0/24 true",
       "seam: update: tunnel netmask and LAN carried over from split.state")
    eq(c2?.routes ?? [], ["203.0.113.0/24", "192.0.2.0/25"], "seam: update: the new routes")
    eq(c2?.domains ?? [], ["corp.example"], "seam: update: the new domains")

    // Reconnect: openconnect's connect-time environment again, the live list from
    // split.state.
    eq(runWrapper(ex, ["reason": "reconnect", "ANYWAY_SPLIT_MODE": "exclude",
                       "ANYWAY_EXCEPTION_ROUTES": "203.0.113.9/24", "ANYWAY_AUTO_SUBNET": "1",
                       "ANYWAY_TEST_LAN": "1"]), 0, "seam: reconnect exits 0")
    let c3 = wrapperConf(ex)
    eq(c3?.reason, .reconnect, "seam: reconnect: the owner parses it, reason reconnect")
    eq(c3?.session, exSession, "seam: reconnect: same session")
    eq(c3?.routes ?? [], ["203.0.113.0/24", "192.0.2.0/25"], "seam: reconnect: the live list, not the environment's")
    eq(c3?.domains ?? [], ["corp.example"], "seam: reconnect: the live domains")

    // Include connect: the server's includes are named (server_inc), the user's
    // duplicates of them and of the VPN DNS are left to vpnc-script by the owner, and the
    // proxy asks for the scoped default.
    let inc = seamDir + "/inc"
    eq(runWrapper(inc, ["reason": "connect", "ANYWAY_SPLIT_MODE": "include", "ANYWAY_LOCAL_PROXY": "1",
                        "ANYWAY_INCLUDE_ROUTES": "10.43.0.0/16 192.168.5.7/24 172.17.192.154/32 0.0.0.0/0",
                        "ANYWAY_SPLIT_DOMAINS": "corp.example", "CISCO_SPLIT_INC": "2",
                        "CISCO_SPLIT_INC_0_ADDR": "10.43.0.0", "CISCO_SPLIT_INC_0_MASK": "255.255.0.0",
                        "CISCO_SPLIT_INC_0_MASKLEN": "16", "CISCO_SPLIT_INC_1_ADDR": "0.0.0.0",
                        "CISCO_SPLIT_INC_1_MASK": "0.0.0.0", "CISCO_SPLIT_INC_1_MASKLEN": "0"]), 0,
       "seam: include connect exits 0")
    let c4 = wrapperConf(inc)
    check(c4 != nil, "seam: the owner parses the wrapper's include connect conf")
    eq(c4?.session, LedgerSession(vpnpid: getpid(), tundev: "utun99", mode: .include), "seam: include connect: session")
    eq(c4?.serverInc ?? [], ["10.43.0.0/16"], "seam: include connect: server_inc without the server's default")
    eq(c4?.routes ?? [], ["10.43.0.0/16", "192.168.5.0/24", "172.17.192.154/32"],
       "seam: include connect: routes masked, length 0 dropped")
    eq(c4?.proxyRoute, true, "seam: include connect: proxy_route 1")
    eq(desiredText(c4), ["192.168.5.0/24 tunnel - utun99", "default scoped-default - utun99"],
       "seam: include connect: the owner's desired set")
    eq(skippedText(c4), ["10.43.0.0/16: server-owned", "172.17.192.154/32: server-owned"],
       "seam: include connect: server-owned entries left to vpnc-script")

    // Include on a link with no router: phys_gw "-", which only Include may send.
    let nogw = seamDir + "/nogw"
    eq(runWrapper(nogw, ["reason": "connect", "ANYWAY_SPLIT_MODE": "include", "ANYWAY_TEST_NO_GW": "1",
                         "ANYWAY_INCLUDE_ROUTES": "192.168.5.0/24"]), 0, "seam: include with no gateway exits 0")
    let c5 = wrapperConf(nogw)
    check(c5 != nil, "seam: the owner parses phys_gw '-' in include mode")
    eq(c5.map { "\($0.physIF) \($0.physGW ?? "-")" }, "en0 -", "seam: include with no gateway: phys_gw '-'")
    eq(c5?.proxyRoute, false, "seam: include, proxy off: proxy_route 0 (the proxy's own request)")
    eq(c5.map { RouteLedger.desired(ctx: $0.context, input: $0.input, current: []).entries
        .filter { $0.form == .scopedDefault }.map(\.owners) }, [[.egress]],
       "seam: include, proxy off: the owner still holds the scoped default (egress)")
    check((try? String(contentsOfFile: nogw + "/session", encoding: .utf8))?.contains("\nproxy_route 1\n") == true,
          "seam: include, proxy off: the session file says the scoped default is held")

    // Domains but no VPN DNS from the server: the wrapper drops the domains, so the
    // owner's "vpn_dns '-' only with domains '-'" rule holds.
    let nodns = seamDir + "/nodns"
    eq(runWrapper(nodns, ["reason": "connect", "ANYWAY_SPLIT_MODE": "exclude", "INTERNAL_IP4_DNS": "",
                          "ANYWAY_SPLIT_DOMAINS": "corp.example"]), 0, "seam: no VPN DNS exits 0")
    let c6 = wrapperConf(nodns)
    check(c6 != nil, "seam: the owner parses vpn_dns '-' with the domains dropped")
    eq(c6.map { "\($0.vpnDNS) \($0.domains)" }, "[] []", "seam: no VPN DNS: no DNS and no domains")

    // The ack, Swift to shell: AckState's text through the wrapper's own read_ack and
    // is_count, cut out of the script, in a directory of ours.
    func shellFunction(_ name: String) -> String? {
        guard let start = wrapperText.range(of: "\n\(name)() {\n"),
              let end = wrapperText.range(of: "\n}\n", range: start.upperBound..<wrapperText.endIndex) else { return nil }
        return String(wrapperText[start.lowerBound..<end.upperBound])
    }
    let readAck = shellFunction("read_ack"), isCount = shellFunction("is_count")
    check(readAck != nil && isCount != nil, "seam: read_ack and is_count found in the wrapper")
    let ackDir = seamDir + "/ack"
    try? fm.createDirectory(atPath: ackDir, withIntermediateDirectories: true)
    func wrapperReads(_ text: String, token: String) -> String {
        guard let readAck, let isCount else { return "no reader" }
        fm.createFile(atPath: ackDir + "/dnsroute.ack", contents: Data(text.utf8))
        let script = "set -f\nSTATE_DIR=\"$1\"\n" + isCount + readAck
            + "if read_ack \"$2\"; then printf '%s|%s|%s|%s' \"$ACK_STATUS\" \"$ACK_DNS\" \"$ACK_PROXY\" \"$ACK_ROUTES\"; else printf none; fi\n"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "sh", ackDir, token]
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "no shell" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
    // 512 routes + the LAN + the proxy default + the 2000-entry domain cap = 2514, inside
    // read_ack's 4096 count limit.
    for (i, status) in [AckState.Status.accepted, .ok, .refused, .stopping].enumerated() {
        for dns in [DNSState.off, .running, .failed] {
            let ack = AckState(status: status, dns: dns, proxyRoute: i % 2 == 0, installed: 2514, failed: 3)
            eq(wrapperReads(ack.text(token: "1700000000123"), token: "1700000000123"),
               "\(status.rawValue)|\(dns.rawValue)|\(i % 2 == 0 ? 1 : 0)|2514 held, 3 failed",
               "seam: read_ack reads AckState(\(status.rawValue), dns \(dns.rawValue))")
        }
    }
    eq(wrapperReads(AckState(status: .ok, dns: .off).text(token: "42"), token: "42"), "ok|off|0|0 held, 0 failed",
       "seam: read_ack reads an empty owner's ack")
    eq(wrapperReads(AckState(status: .ok, dns: .off, installed: 4096).text(token: "42"), token: "42"),
       "ok|off|0|4096 held, 0 failed", "seam: read_ack takes the ledger's 4096-route maximum")
    eq(wrapperReads(AckState(status: .ok, dns: .off).text(token: "42"), token: "43"), "none",
       "seam: read_ack ignores another token's ack")
    try? wrapperLog?.close()
    try? fm.removeItem(atPath: seamDir)
} else {
    check(false, "seam: route wrapper readable (ANYWAY_ROUTE_WRAPPER)")
}
// ── Daemon gates (live regression of 2026-12-26) ─────────────────────────────
// Exclude-mode host names must reach the forwarder with the marker this build
// installs (kRouteWrapperProtocol, read from the repo's wrapper as the daemon reads the
// installed one), and a daemon left running from another build must not pass as
// current just because it answers the same protocol number. That is how a 07d8abf
// dev daemon (protocol 4, wanting marker 2) dropped all six listed names.
print("== Daemon gates ==")
do {
    let wrapperMarker = ProcessInfo.processInfo.environment["ANYWAY_ROUTE_WRAPPER"]
        .flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
        .map { routeWrapperProtocol(in: $0) }
    eq(wrapperMarker, kRouteWrapperProtocol, "gate: the repo's wrapper marker reads as kRouteWrapperProtocol")
    eq(routeWrapperProtocol(in: "#!/bin/sh\nexit 0\n"), 0, "gate: a markerless (released) wrapper reads as 0")
    eq(routeWrapperProtocol(in: "ANYWAY_WRAPPER_PROTOCOL=1 # note\n"), 0, "gate: a marker with a trailing comment is no marker")
    eq(routeWrapperProtocol(in: "x\nANYWAY_WRAPPER_PROTOCOL=7\nANYWAY_WRAPPER_PROTOCOL=9\n"), 7, "gate: the first marker line counts")

    let six = ["www.yodobashi.com", "www.yatoen.com", "www.yamada-denkiweb.com",
               "tokyo1.kaiserver.com", "tokyo2.kaiserver.com", "nflxvideo.net"]
    var live = Profile()
    live.lanAccess.splitMode = .exclude
    live.lanAccess.manualExceptionRoutes = six
    let p = SplitPayloadBuilder.build(profile: live, supportCurrent: true, resolve: { _ in ["23.63.76.84"] })
    eq(p.domains, six, "gate: the six Exclude host names are in the connect payload's domains")
    eq(p.routes, ["23.63.76.84/32"], "gate: and their connect-time /32s in its routes")
    let marker = wrapperMarker ?? kRouteWrapperProtocol
    eq(splitDomainsAllowed(include: false, domains: p.domains, wrapperProtocol: marker), six,
       "gate: Exclude host names pass the daemon's gate with the installed marker (\(marker))")
    eq(splitDomainsAllowed(include: true, domains: six, wrapperProtocol: marker), six,
       "gate: Include domains pass with the installed marker")
    eq(splitDomainsAllowed(include: true, domains: [], wrapperProtocol: marker), [],
       "gate: Include without domains passes with the installed marker")
    eq(splitDomainsAllowed(include: false, domains: six, wrapperProtocol: 0), [],
       "gate: a markerless wrapper drops Exclude domains")
    eq(splitDomainsAllowed(include: true, domains: six, wrapperProtocol: 0), nil,
       "gate: a markerless wrapper refuses Include")
    eq(splitDomainsAllowed(include: false, domains: [], wrapperProtocol: 0), [],
       "gate: plain Exclude still connects on a markerless wrapper")

    check(daemonIsCurrent(version: 4, expected: 4, runsBundledBuild: true), "stale daemon: same number, this build -> current")
    check(!daemonIsCurrent(version: 4, expected: 4, runsBundledBuild: false),
          "stale daemon: same number, another build -> outdated")
    check(daemonIsCurrent(version: 4, expected: 4, runsBundledBuild: nil), "stale daemon: can't tell -> the version decides")
    check(!daemonIsCurrent(version: 3, expected: 4, runsBundledBuild: true), "stale daemon: a lower number -> outdated")
    let selfPath = Bundle.main.executablePath ?? CommandLine.arguments[0]
    eq(processRunsBinary(pid: getpid(), path: selfPath), true, "stale daemon: this process runs its own binary")
    eq(processRunsBinary(pid: getpid(), path: "/bin/ls"), false, "stale daemon: and not another binary")
    eq(processRunsBinary(pid: getpid(), path: scratch + "/no-such-binary"), nil, "stale daemon: an unreadable binary -> nil")
}

// ── Route spawn cost ─────────────────────────────────────────────────────────
// The owner's executor must not wait on a run loop per command: Foundation's
// Process.waitUntilExit made every connect-time route cost about 3 s in the root owner.
// `route -n get` needs no root and is the same binary. The bound is 30 ms a command;
// posix_spawn + waitpid takes about 5 ms, Process about 70 ms here.
print("== Route spawn cost ==")
do {
    let exec = ProcessRouteExecutor()
    let r = exec.run(["-n", "get", "127.0.0.1"])
    eq(r.status, 0, "spawn: route -n get 127.0.0.1 exits 0")
    check(r.stderr.contains("interface:"), "spawn: its output is captured")
    let bad = exec.run(["-n", "get", "999.1.1.1"])
    check(bad.status != 0 && bad.stderr.contains("bad address"), "spawn: a failure's status and text come back")
    let missing = ProcessRouteExecutor(path: scratch + "/no-such-route").run(["-n"])
    check(missing.status == -1 && missing.stderr.hasPrefix("cannot run"), "spawn: a missing binary is -1, not a crash")
    let t0 = Date()
    for _ in 0..<20 { _ = exec.run(["-n", "get", "127.0.0.1"]) }
    let per = Date().timeIntervalSince(t0) / 20
    check(per < 0.03, "spawn: 20 route commands average under 30 ms (\(String(format: "%.1f", per * 1000)) ms)")
    // A pair add is four commands (two drains, scoped and plain add); 11 of them, as at
    // the live connect, must fit well inside openconnect's 10 s disconnect budget.
    let ex = RecordingExecutor(statePath: scratch + "/no-such-state")
    ex.respond = { $0.contains("delete") ? (1, "route: writing to routing socket: not in table") : (0, "") }
    let rules = RouteRules(run: ex)
    _ = rules.addRoute("23.63.76.84/32", gw: "10.0.1.1", iface: "en0")
    check(Double(ex.calls.count) * per * 11 < 2, "spawn: 11 pair adds (\(ex.calls.count) commands each) take under 2 s")
}

// ── XPC delivery ─────────────────────────────────────────────────────────────
// The daemon's updateSplit runs the wrapper inside PrivilegedWork.offConnection so a
// stopTunnel on the same connection is not held behind it. The daemon itself can't run
// here, so this drives the mechanism: an anonymous listener exporting a
// PrivilegedHelperProtocol stub, one client connection, an updateSplit that takes
// 1.5 s and a stopTunnel sent right after it. The control stub does the 1.5 s on the
// handler's own thread, as an earlier draft of the daemon did, which must hold the
// stopTunnel back; without that the fast case would prove nothing.
print("== XPC delivery ==")
final class DeliveryStub: NSObject, PrivilegedHelperProtocol {
    let offConnection: Bool
    init(offConnection: Bool) { self.offConnection = offConnection }
    func version(reply: @escaping (Int) -> Void) { reply(kPrivilegedProtocolVersion) }
    func startTunnel(protocolName: String, host: String, fingerprint: String, resolve: String,
                     autoAddLocalSubnet: Bool, splitMode: String, routes: [String], domains: [String],
                     localProxy: Bool, logPath: String, cookie: String,
                     reply: @escaping (Bool, String) -> Void) { reply(false, "stub") }
    func updateSplit(splitMode: String, routes: [String], domains: [String], localProxy: Bool,
                     logPath: String, reply: @escaping (Bool, String) -> Void) {
        if offConnection {
            PrivilegedWork.offConnection {
                Thread.sleep(forTimeInterval: 1.5)
                reply(true, LiveSplitExit.text(status: 0))
            }
        } else {
            Thread.sleep(forTimeInterval: 1.5)
            reply(true, LiveSplitExit.text(status: 0))
        }
    }
    func stopTunnel(reply: @escaping (Bool, String) -> Void) { reply(true, "stopped") }
    func tunnelStatus(reply: @escaping (Bool, Int) -> Void) { reply(false, 0) }
    func restoreDefaultRoute(gateway: String, interface: String,
                             reply: @escaping (Bool, String) -> Void) { reply(false, "stub") }
}
final class DeliveryListener: NSObject, NSXPCListenerDelegate {
    let stub: DeliveryStub
    init(stub: DeliveryStub) { self.stub = stub }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: PrivilegedHelperProtocol.self)
        c.exportedObject = stub
        c.resume()
        return true
    }
}
var deliveryDelegates: [DeliveryListener] = []
/// Seconds from sending stopTunnel (right after updateSplit) to its reply, and from
/// sending updateSplit to its reply; nil for a reply that didn't come within 6 s.
func deliveryTimes(offConnection: Bool) -> (stop: Double?, update: Double?) {
    let listener = NSXPCListener.anonymous()
    let delegate = DeliveryListener(stub: DeliveryStub(offConnection: offConnection))
    // The listener holds its delegate weakly.
    deliveryDelegates.append(delegate)
    listener.delegate = delegate
    listener.resume()
    let conn = NSXPCConnection(listenerEndpoint: listener.endpoint)
    conn.remoteObjectInterface = NSXPCInterface(with: PrivilegedHelperProtocol.self)
    conn.resume()
    defer { conn.invalidate(); listener.invalidate() }
    guard let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in }) as? PrivilegedHelperProtocol else {
        return (nil, nil)
    }
    // A round trip first, so the connection is set up before anything is timed.
    let ready = DispatchSemaphore(value: 0)
    proxy.version { _ in ready.signal() }
    guard ready.wait(timeout: .now() + 5) == .success else { return (nil, nil) }
    let updated = DispatchSemaphore(value: 0)
    let stopped = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var updateAt: Date?, stopAt: Date?
    let updateSent = Date()
    proxy.updateSplit(splitMode: "exclude", routes: ["1.2.3.4/32"], domains: [], localProxy: false,
                      logPath: "/dev/null") { _, _ in
        lock.lock(); updateAt = Date(); lock.unlock(); updated.signal()
    }
    let stopSent = Date()
    proxy.stopTunnel { _, _ in lock.lock(); stopAt = Date(); lock.unlock(); stopped.signal() }
    _ = stopped.wait(timeout: .now() + 6)
    _ = updated.wait(timeout: .now() + 6)
    lock.lock(); defer { lock.unlock() }
    return (stopAt.map { $0.timeIntervalSince(stopSent) }, updateAt.map { $0.timeIntervalSince(updateSent) })
}
do {
    let fast = deliveryTimes(offConnection: true)
    check(fast.stop.map { $0 < 0.5 } ?? false,
          "XPC: stopTunnel after an off-connection updateSplit replies in < 0.5 s (\(fast.stop.map { String(format: "%.3f", $0) } ?? "no reply") s)")
    check(fast.update.map { $0 >= 1.4 } ?? false,
          "XPC: the off-connection updateSplit still replies, later (\(fast.update.map { String(format: "%.3f", $0) } ?? "no reply") s)")
    let slow = deliveryTimes(offConnection: false)
    check(slow.stop.map { $0 >= 1.2 } ?? false,
          "XPC control: a handler that blocks holds stopTunnel back >= 1.2 s (\(slow.stop.map { String(format: "%.3f", $0) } ?? "no reply") s)")
    check(slow.update != nil, "XPC control: its updateSplit replies")
}

print("== RESULT: \(passed) passed, \(failed) failed ==")
exit(failed == 0 ? 0 : 1)
