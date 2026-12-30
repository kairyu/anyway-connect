import Foundation

// ── DNS wire format, the little of it the forwarder needs ────────────────────
//
// Foundation only: compiled into anyway-dnsroute (root), the app and the test
// harness. Everything here is pure and bounded, because its input arrives from any
// local process (queries) and from the network (replies).
//
// Parse limits, from the design: names of at most 255 octets and labels of at most
// 63; compression pointers must point inside the message, with at most 32 jumps per
// name; RR counts are bounded by the message length; rdlength must fit. Anything
// else is a parse failure. A reply that fails to parse is treated as unacceptable by
// the caller, and no routes are installed from it.
//
// Queries are forwarded byte-for-byte (withID only swaps the two ID bytes), so EDNS
// OPT, DO and CD survive untouched; nothing here re-encodes a client's message.

enum DNSType {
    static let a: UInt16 = 1
    static let cname: UInt16 = 5
    static let aaaa: UInt16 = 28
    static let opt: UInt16 = 41
    static let https: UInt16 = 65

    /// For log lines: "A", "CNAME", "AAAA", "HTTPS", else "TYPEnn".
    static func name(_ t: UInt16) -> String {
        switch t {
        case a: return "A"
        case cname: return "CNAME"
        case aaaa: return "AAAA"
        case https: return "HTTPS"
        default: return "TYPE\(t)"
        }
    }
}

enum DNSRcode {
    static let noError: UInt16 = 0
    static let formErr: UInt16 = 1
    static let servFail: UInt16 = 2
    static let nxDomain: UInt16 = 3
    static let refused: UInt16 = 5
}

struct DNSHeader: Equatable {
    var id: UInt16
    var flags: UInt16
    var qdcount: UInt16
    var ancount: UInt16
    var nscount: UInt16
    var arcount: UInt16

    var isResponse: Bool { flags & 0x8000 != 0 }
    var opcode: UInt16 { (flags >> 11) & 0x0f }
    var truncated: Bool { flags & 0x0200 != 0 }
    var rcode: UInt16 { flags & 0x000f }
}

struct DNSQuestion: Equatable {
    /// Presentation form, lowercased, no trailing dot ("" for the root). A byte that
    /// isn't a plain host-name character is written as \DDD, so a crafted label can
    /// never read as a listed domain.
    var name: String
    var type: UInt16
    var qclass: UInt16
    /// The name re-encoded without compression, for building replies.
    var nameWire: [UInt8]

    /// Names compare case-insensitively; `name` is already lowercased.
    func sameQuestion(_ o: DNSQuestion) -> Bool {
        name == o.name && type == o.type && qclass == o.qclass
    }
}

struct DNSQuery {
    var header: DNSHeader
    var question: DNSQuestion
    var hasOPT: Bool
}

enum DNSQueryParse {
    case ok(DNSQuery)
    /// The header was readable, so the caller can answer FORMERR with this ID.
    case malformed(id: UInt16)
    /// Not even a header: drop it.
    case unreadable
}

struct DNSRecord {
    var name: String
    var type: UInt16
    var rclass: UInt16
    var ttl: UInt32
    var rdata: [UInt8]
    /// The target, for a CNAME.
    var cnameTarget: String?
}

/// The parts of an SVCB/HTTPS record's rdata the forwarder looks at (RFC 9460).
struct SVCBInfo: Equatable {
    /// 0 is AliasMode, anything else ServiceMode.
    var priority: UInt16
    /// TargetName is "." (the record's owner itself).
    var targetIsRoot: Bool
    /// The ipv4hint addresses (SvcParamKey 4), dotted, in order.
    var ipv4Hints: [String]
}

struct DNSResponse {
    var header: DNSHeader
    var question: DNSQuestion
    var answers: [DNSRecord]

    var rcode: UInt16 { header.rcode }
    var truncated: Bool { header.truncated }

    /// Whether the ANSWER section holds a record of this type. A CNAME alone is not an
    /// answer to an A query.
    func hasAnswer(ofType t: UInt16) -> Bool {
        answers.contains { $0.type == t }
    }
}

enum DNSWire {
    static let maxNameOctets = 255
    static let maxLabel = 63
    static let maxJumps = 32
    static let headerSize = 12
    /// The smallest possible RR: a root name, then type, class, TTL and rdlength.
    private static let minRR = 11

    // ── Parsing ──────────────────────────────────────────────────────────────

    static func header(_ b: [UInt8]) -> DNSHeader? {
        guard b.count >= headerSize else { return nil }
        return DNSHeader(id: u16(b, 0), flags: u16(b, 2), qdcount: u16(b, 4),
                         ancount: u16(b, 6), nscount: u16(b, 8), arcount: u16(b, 10))
    }

    /// A client query: QR=0, OPCODE=0, exactly one question, no answer or authority
    /// records, and at most one ADDITIONAL record, which must be OPT.
    static func parseQuery(_ data: Data) -> DNSQueryParse {
        let b = [UInt8](data)
        guard let h = header(b) else { return .unreadable }
        guard !h.isResponse, h.opcode == 0, h.qdcount == 1,
              h.ancount == 0, h.nscount == 0, h.arcount <= 1 else { return .malformed(id: h.id) }
        var off = headerSize
        guard let q = readQuestion(b, &off) else { return .malformed(id: h.id) }
        var hasOPT = false
        if h.arcount == 1 {
            guard let rr = readRecord(b, &off), rr.type == DNSType.opt, rr.name.isEmpty else {
                return .malformed(id: h.id)
            }
            hasOPT = true
        }
        guard off == b.count else { return .malformed(id: h.id) }
        return .ok(DNSQuery(header: h, question: q, hasOPT: hasOPT))
    }

    /// An upstream reply. The ID and the echoed question must match what was sent, or
    /// it is ignored as spoofed or stale.
    static func parseResponse(_ data: Data, expectID: UInt16,
                              expectQuestion: DNSQuestion) -> DNSResponse? {
        let b = [UInt8](data)
        guard let h = header(b), h.isResponse, h.id == expectID, h.qdcount == 1 else { return nil }
        // Every RR takes at least minRR bytes, so a count the message can't hold is a
        // lie, and refusing it up front bounds the work below.
        let rrs = Int(h.ancount) + Int(h.nscount) + Int(h.arcount)
        guard rrs * minRR <= b.count - headerSize else { return nil }
        var off = headerSize
        guard let q = readQuestion(b, &off), q.sameQuestion(expectQuestion) else { return nil }
        var answers: [DNSRecord] = []
        for i in 0..<rrs {
            guard let rr = readRecord(b, &off) else { return nil }
            if i < Int(h.ancount) { answers.append(rr) }
        }
        return DNSResponse(header: h, question: q, answers: answers)
    }

    /// The IPv4 addresses the ANSWER section gives for `qname`, following CNAMEs in the
    /// order they appear. Only type A, class IN, rdlength 4 counts.
    static func aRecords(in r: DNSResponse, for qname: String) -> [String] {
        var out: [String] = []
        for rr in chainRecords(r, qname) where rr.type == DNSType.a && rr.rdata.count == 4 {
            let ip = dotted(rr.rdata[...])
            if !out.contains(ip) { out.append(ip) }
        }
        return out
    }

    /// The names on `qname`'s CNAME chain (itself included) and the CNAME records that
    /// make it up, from the same in-order pass `aRecords` uses.
    static func cnameChain(in r: DNSResponse, for qname: String) -> (names: Set<String>, cnames: [DNSRecord]) {
        var names: Set<String> = [normalise(qname)]
        var cnames: [DNSRecord] = []
        for rr in chainRecords(r, qname) where rr.type == DNSType.cname {
            if let t = rr.cnameTarget { names.insert(t) }
            cnames.append(rr)
        }
        return (names, cnames)
    }

    /// Class-IN ANSWER records owned by `qname` or by a CNAME target met earlier in the
    /// section, in order.
    private static func chainRecords(_ r: DNSResponse, _ qname: String) -> [DNSRecord] {
        var names: Set<String> = [normalise(qname)]
        var out: [DNSRecord] = []
        for rr in r.answers where rr.rclass == 1 && names.contains(rr.name) {
            if rr.type == DNSType.cname, let t = rr.cnameTarget { names.insert(t) }
            out.append(rr)
        }
        return out
    }

    /// SVCB/HTTPS rdata: SvcPriority, an uncompressed TargetName, then SvcParams
    /// (key, length, value) to exactly the end. An ipv4hint must hold a non-zero
    /// multiple of 4 bytes. Nil for anything that overruns or is left over.
    static func parseSVCB(_ rdata: [UInt8]) -> SVCBInfo? {
        guard rdata.count >= 3 else { return nil }
        let priority = u16(rdata, 0)
        var off = 2
        var octets = 0
        var labels = 0
        while true {
            guard off < rdata.count else { return nil }
            let len = Int(rdata[off])
            // Compression is not allowed in TargetName (RFC 9460 section 2.2).
            guard len & 0xc0 == 0 else { return nil }
            octets += 1 + len
            guard octets <= maxNameOctets else { return nil }
            if len == 0 { off += 1; break }
            guard off + 1 + len <= rdata.count else { return nil }
            off += 1 + len
            labels += 1
        }
        var hints: [String] = []
        while off < rdata.count {
            guard off + 4 <= rdata.count else { return nil }
            let key = u16(rdata, off), len = Int(u16(rdata, off + 2))
            off += 4
            guard off + len <= rdata.count else { return nil }
            if key == 4 {
                guard len > 0, len % 4 == 0 else { return nil }
                for i in stride(from: off, to: off + len, by: 4) { hints.append(dotted(rdata[i..<i + 4])) }
            }
            off += len
        }
        return SVCBInfo(priority: priority, targetIsRoot: labels == 0, ipv4Hints: hints)
    }

    // ── Building ─────────────────────────────────────────────────────────────

    /// The same message with only the two ID bytes replaced.
    static func withID(_ data: Data, _ id: UInt16) -> Data {
        guard data.count >= 2 else { return data }
        var d = data
        let s = d.startIndex
        d[s] = UInt8(id >> 8)
        d[s + 1] = UInt8(id & 0xff)
        return d
    }

    /// A recursive query (RD set) for `name`, class IN. Nil for a name that can't be
    /// encoded within the limits.
    static func buildQuery(name: String, type: UInt16, id: UInt16) -> Data? {
        guard let wire = encodeName(name) else { return nil }
        var b = headerBytes(id: id, flags: 0x0100, qd: 1)
        b += wire
        b += be16(type) + be16(1)
        return Data(b)
    }

    static func noData(for q: DNSQuery) -> Data { reply(q, rcode: DNSRcode.noError) }
    static func servFail(for q: DNSQuery) -> Data { reply(q, rcode: DNSRcode.servFail) }
    static func nxDomain(for q: DNSQuery) -> Data { reply(q, rcode: DNSRcode.nxDomain) }

    /// FORMERR for a query whose question couldn't be read: the header alone.
    static func formErr(id: UInt16) -> Data {
        Data(headerBytes(id: id, flags: 0x8000 | DNSRcode.formErr, qd: 0))
    }

    /// Max size of a flattened reply: valid over UDP for any client, EDNS or not.
    static let flattenedMax = 512

    /// The reply with the CNAME chain removed: the A/AAAA records of the query's type
    /// owned by a name on the chain, re-owned by the query name, deduplicated, each
    /// with the shortest TTL of its own and every CNAME on the chain. Every other
    /// record (CNAMEs, other types, AUTHORITY, ADDITIONAL, RRSIGs) is dropped, and the
    /// reply carries `r`'s rcode, AA/TC/AD clear and no OPT. Records stop once the
    /// next would take the message past 512 bytes; `records` is what was written.
    ///
    /// mDNSResponder follows a CNAME by asking the resolver for the target's own name,
    /// which for a CDN target is not the forwarder; a reply without one is cached and
    /// used under the listed name.
    static func flattened(_ r: DNSResponse, for q: DNSQuery) -> (data: Data, records: [DNSRecord], cnames: Int) {
        let qtype = q.question.type
        let chain = chainRecords(r, q.question.name)
        let cnames = chain.filter { $0.type == DNSType.cname }
        let cnameTTL = cnames.map(\.ttl).min() ?? UInt32.max
        let rdlen = qtype == DNSType.a ? 4 : qtype == DNSType.aaaa ? 16 : -1
        var size = headerSize + q.question.nameWire.count + 4
        var answers: [UInt8] = []
        var records: [DNSRecord] = []
        for rr in chain where rr.type == qtype && rr.rdata.count == rdlen {
            guard !records.contains(where: { $0.rdata == rr.rdata }) else { continue }
            let len = 12 + rr.rdata.count
            guard size + len <= flattenedMax else { break }
            size += len
            let ttl = min(rr.ttl, cnameTTL)
            answers += [0xc0, 0x0c] + be16(qtype) + be16(1)
            answers += be16(UInt16(ttl >> 16)) + be16(UInt16(ttl & 0xffff))
            answers += be16(UInt16(rr.rdata.count)) + rr.rdata
            records.append(DNSRecord(name: q.question.name, type: qtype, rclass: 1, ttl: ttl,
                                     rdata: rr.rdata, cnameTarget: nil))
        }
        return (reply(q, rcode: r.rcode, answers: answers, an: UInt16(records.count)), records, cnames.count)
    }

    // There is deliberately no REFUSED builder: the forwarder never sends REFUSED, so
    // every synthesised reply uses rcode 0, 1, 2 or 3.

    private static func reply(_ q: DNSQuery, rcode: UInt16, answers: [UInt8] = [], an: UInt16 = 0) -> Data {
        // QR, the client's RD, RA, and the rcode.
        let flags: UInt16 = 0x8000 | (q.header.flags & 0x0100) | 0x0080 | rcode
        var b = headerBytes(id: q.header.id, flags: flags, qd: 1, an: an)
        b += q.question.nameWire
        b += be16(q.question.type) + be16(q.question.qclass)
        b += answers
        return Data(b)
    }

    // ── Internals ────────────────────────────────────────────────────────────

    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 {
        UInt16(b[i]) << 8 | UInt16(b[i + 1])
    }

    private static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xff)] }

    private static func headerBytes(id: UInt16, flags: UInt16, qd: UInt16, an: UInt16 = 0) -> [UInt8] {
        be16(id) + be16(flags) + be16(qd) + be16(an) + [0, 0, 0, 0]
    }

    private static func dotted(_ b: ArraySlice<UInt8>) -> String {
        b.map { String($0) }.joined(separator: ".")
    }

    private static func normalise(_ name: String) -> String {
        var n = name.lowercased()
        if n.hasSuffix(".") { n.removeLast() }
        return n
    }

    private static func readQuestion(_ b: [UInt8], _ off: inout Int) -> DNSQuestion? {
        guard let (name, wire) = readName(b, &off), off + 4 <= b.count else { return nil }
        let q = DNSQuestion(name: name, type: u16(b, off), qclass: u16(b, off + 2), nameWire: wire)
        off += 4
        return q
    }

    private static func readRecord(_ b: [UInt8], _ off: inout Int) -> DNSRecord? {
        guard let (name, _) = readName(b, &off), off + 10 <= b.count else { return nil }
        let type = u16(b, off), rclass = u16(b, off + 2)
        let ttl = UInt32(u16(b, off + 4)) << 16 | UInt32(u16(b, off + 6))
        let rdlen = Int(u16(b, off + 8))
        off += 10
        guard off + rdlen <= b.count else { return nil }
        let rdata = Array(b[off..<off + rdlen])
        var target: String?
        if type == DNSType.cname {
            // The target may itself be compressed against the whole message, and must
            // end exactly at the end of the rdata.
            var t = off
            guard let (n, _) = readName(b, &t), t == off + rdlen else { return nil }
            target = n
        }
        off += rdlen
        return DNSRecord(name: name, type: type, rclass: rclass, ttl: ttl,
                         rdata: rdata, cnameTarget: target)
    }

    /// Reads a possibly compressed name at `off`, advancing `off` past it in the
    /// message (not past whatever a pointer led to). Returns the presentation form and
    /// the uncompressed wire form.
    private static func readName(_ b: [UInt8], _ off: inout Int) -> (String, [UInt8])? {
        var pos = off
        var jumps = 0
        var end: Int?          // where the name ends in the message, once a pointer is taken
        var wire: [UInt8] = []
        var labels: [String] = []
        while true {
            guard pos < b.count else { return nil }
            let len = Int(b[pos])
            switch len & 0xc0 {
            case 0x00:
                if len == 0 {
                    wire.append(0)
                    guard wire.count <= maxNameOctets else { return nil }
                    off = end ?? pos + 1
                    return (labels.joined(separator: "."), wire)
                }
                guard len <= maxLabel, pos + 1 + len <= b.count else { return nil }
                let label = b[(pos + 1)...(pos + len)]
                wire.append(UInt8(len))
                wire += label
                // Checked as it grows, so a name can't run past the limit through
                // pointers before the terminator is reached.
                guard wire.count + 1 <= maxNameOctets else { return nil }
                labels.append(presentation(label))
                pos += 1 + len
            case 0xc0:
                guard pos + 1 < b.count else { return nil }
                jumps += 1
                guard jumps <= maxJumps else { return nil }
                let target = (len & 0x3f) << 8 | Int(b[pos + 1])
                guard target < b.count else { return nil }
                if end == nil { end = pos + 2 }
                pos = target
            default:
                // 0x40 and 0x80 are the obsolete extended-label types: refuse them.
                return nil
            }
        }
    }

    private static func presentation(_ label: ArraySlice<UInt8>) -> String {
        var s = ""
        for var c in label {
            if c >= UInt8(ascii: "A") && c <= UInt8(ascii: "Z") { c += 32 }
            let plain = (c >= UInt8(ascii: "a") && c <= UInt8(ascii: "z"))
                || (c >= UInt8(ascii: "0") && c <= UInt8(ascii: "9"))
                || c == UInt8(ascii: "-") || c == UInt8(ascii: "_")
            if plain {
                s.unicodeScalars.append(UnicodeScalar(c))
            } else {
                s += String(format: "\\%03d", Int(c))
            }
        }
        return s
    }

    /// Presentation name to uncompressed wire form. Plain labels only.
    private static func encodeName(_ name: String) -> [UInt8]? {
        let n = normalise(name)
        var wire: [UInt8] = []
        if !n.isEmpty {
            for label in n.split(separator: ".", omittingEmptySubsequences: false) {
                let bytes = Array(label.utf8)
                guard (1...maxLabel).contains(bytes.count) else { return nil }
                wire.append(UInt8(bytes.count))
                wire += bytes
            }
        }
        wire.append(0)
        return wire.count <= maxNameOctets ? wire : nil
    }
}
