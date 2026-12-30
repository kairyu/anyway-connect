import Darwin
import Foundation

// ── What each AI assistant host may do ───────────────────────────────────────
//
// Compiled into the app, the MCP end-to-end test host and the unit harness, so it
// stays Foundation/Darwin-only.
//
// Each client (a host record in MCPHostApprovals) has an access level. The levels are
// cumulative over the tool categories on MCPOp (MCPWire.swift): Read only, Read and
// change settings, Full control; Custom names the tools one by one; Not allowed
// refuses every call. The gate (MCPHostApprovals.gate) asks the user about a call
// outside the level.
//
// Stored in mcp-permissions.json (format version 2) beside approved-hosts.json, which
// is kept as the migration source and as the mirror an older build reads. The rules
// are the v1 file's: every unreadable shape reads as empty ("ask again"), nothing
// unreadable becomes an allow, and after launch the in-memory map is the only truth.

enum MCPAccessLevel: String, CaseIterable, Equatable {
    case notAllowed = "not_allowed"
    case readOnly = "read_only"
    case readAndSettings = "read_and_settings"
    case fullControl = "full_control"
    case custom = "custom"

    var displayName: String {
        switch self {
        case .notAllowed:      return "Not allowed"
        case .readOnly:        return "Read only"
        case .readAndSettings: return "Read and change settings"
        case .fullControl:     return "Full control"
        case .custom:          return "Custom"
        }
    }
}

/// A client's access. `tools` is used only by Custom (sorted, distinct) and may hold
/// names this build does not know: they are kept and never grant anything.
struct MCPAccess: Equatable {
    let level: MCPAccessLevel
    let tools: [String]

    init(level: MCPAccessLevel, tools: [String] = []) {
        self.level = level
        self.tools = level == .custom ? Array(Set(tools)).sorted() : []
    }

    static let notAllowed = MCPAccess(level: .notAllowed)
    static let readOnly = MCPAccess(level: .readOnly)
    static let readAndSettings = MCPAccess(level: .readAndSettings)
    static let fullControl = MCPAccess(level: .fullControl)

    func permits(_ op: MCPOp) -> Bool {
        switch level {
        case .notAllowed:      return false
        case .readOnly:        return op.category == .read
        case .readAndSettings: return op.category == .read || op.category == .settings
        case .fullControl:     return true
        case .custom:          return tools.contains(op.rawValue)
        }
    }

    /// The tools of this build it may use, in MCPOp order.
    var allowedOps: [MCPOp] { MCPOp.allCases.filter(permits) }

    /// Always Allow This Tool: Custom with what it may use now, the Custom names this
    /// build does not know, and `op`.
    func adding(_ op: MCPOp) -> MCPAccess {
        MCPAccess(level: .custom, tools: allowedOps.map(\.rawValue) + tools + [op.rawValue])
    }

    /// Whether this access lets the client use a tool `old` did not.
    func widens(over old: MCPAccess) -> Bool {
        !Set(allowedOps).isSubset(of: Set(old.allowedOps))
    }

    /// The new-tool rule, for tools added to a later build. `newTools` = current tool
    /// names not in `knownTools`. A level client gets them by category through
    /// `permits`, so nothing changes here. A Custom client gets a new tool of category
    /// c only if c has known tools and the client has all of them; otherwise it does
    /// not. Pure, so tests can feed a synthetic tool list.
    static func newToolRule(_ access: MCPAccess, knownTools: Set<String>,
                            current: [(name: String, category: MCPToolCategory)])
        -> (access: MCPAccess, added: [String], denied: [String]) {
        guard access.level == .custom else { return (access, [], []) }
        let have = Set(access.tools)
        var added: [String] = []
        var denied: [String] = []
        for t in current where !knownTools.contains(t.name) {
            let known = Set(current.filter { $0.category == t.category && knownTools.contains($0.name) }.map(\.name))
            if !known.isEmpty, known.isSubset(of: have) { added.append(t.name) } else { denied.append(t.name) }
        }
        guard !added.isEmpty else { return (access, [], denied) }
        return (MCPAccess(level: .custom, tools: access.tools + added), added, denied)
    }
}

// ── mcp-permissions.json ─────────────────────────────────────────────────────

final class MCPPermissionStore {
    static let version = 2
    static let maxRecords = MCPApprovalStore.maxRecords
    static let maxToolNames = 64
    static let topKeys: Set<String> = ["version", "knownTools", "clients"]
    static let recordKeys: Set<String> = ["decidedAt", "identifier", "key", "kind", "level", "name", "path",
                                          "requirement", "team", "tools"]

    let path: String
    /// approved-hosts.json: the migration source and the downgrade mirror.
    let legacy: MCPApprovalStore
    /// knownTools names from the loaded file that this build does not have; kept on save.
    private var foreignKnownTools: Set<String> = []

    init(path: String, legacyPath: String) {
        self.path = path
        legacy = MCPApprovalStore(path: legacyPath)
    }

    static var currentTools: [(name: String, category: MCPToolCategory)] {
        MCPOp.allCases.map { ($0.rawValue, $0.category) }
    }

    /// `^[a-z][a-z0-9_]{0,63}$`
    static func isValidToolName(_ s: String) -> Bool {
        let u = Array(s.utf8)
        guard (1...64).contains(u.count), (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(u[0]) else { return false }
        return u.allSatisfy { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || $0 == UInt8(ascii: "_") }
    }

    /// Once at launch. Never writes.
    ///  1. mcp-permissions.json absent: migrate approved-hosts.json (allowed is Full
    ///     control, declined is Not allowed); knownTools is every current tool.
    ///  2. present and valid: use it, then reconcile with a readable approved-hosts.json
    ///     (a v1 decline always wins; a v1 allow adds a client the v2 file lacks as Full
    ///     control and never raises a v2 level).
    ///  3. present but unusable: empty, without falling back to v1.
    ///  4. then the new-tool rule, in memory.
    func load() -> (records: [String: MCPApprovalRecord], knownTools: Set<String>, problems: [String]) {
        var problems: [String] = []
        var records: [String: MCPApprovalRecord]
        var known: Set<String>
        let file = MCPPrivateFile.read(path)
        if let data = file.data {
            switch Self.parse(data) {
            case .failure(let e):
                problems.append("mcp-permissions.json: " + e.message)
                foreignKnownTools = []
                return ([:], [], problems)
            case .success(let v2):
                records = v2.records
                known = v2.knownTools
                let v1 = legacy.load()
                if let p = v1.problem {
                    problems.append("approved-hosts.json: " + p)
                } else {
                    for (key, r) in v1.records {
                        switch r.access.level {
                        case .notAllowed:
                            records[key] = r
                        case .fullControl where records[key] == nil:
                            records[key] = r
                        default:
                            break
                        }
                    }
                }
            }
        } else if let p = file.problem {
            problems.append("mcp-permissions.json: " + p)
            foreignKnownTools = []
            return ([:], [], problems)
        } else {
            let v1 = legacy.load()
            if let p = v1.problem { problems.append("approved-hosts.json: " + p) }
            records = v1.records
            known = Set(MCPOp.allCases.map(\.rawValue))
        }
        let current = Self.currentTools
        foreignKnownTools = known.subtracting(current.map(\.name))
        for (key, r) in records where r.access.level == .custom {
            let ruled = MCPAccess.newToolRule(r.access, knownTools: known, current: current)
            for t in ruled.added { NSLog("AnywayConnect MCP: approval %@: new tool %@ allowed by the new-tool rule", key, t) }
            for t in ruled.denied { NSLog("AnywayConnect MCP: approval %@: new tool %@ denied by the new-tool rule", key, t) }
            if ruled.access != r.access { records[key] = r.with(access: ruled.access, at: r.decidedAt) }
        }
        return (records, known, problems)
    }

    /// Write the v1 mirror first, then this file. Both are attempted; the first
    /// failure is thrown.
    func save(_ records: [MCPApprovalRecord]) throws {
        var first: Error?
        do { try legacy.save(records) } catch { first = error }
        let known = Set(MCPOp.allCases.map(\.rawValue)).union(foreignKnownTools)
        if let data = Self.encode(records, knownTools: known) {
            do { try MCPPrivateFile.write(data, to: path) } catch { if first == nil { first = error } }
        } else if first == nil {
            first = POSIXError(.EINVAL)
        }
        if let first { throw first }
    }

    typealias ParseError = MCPApprovalStore.ParseError

    /// Strict, as v1: any bad record rejects the whole file.
    static func parse(_ data: Data)
        -> Result<(records: [String: MCPApprovalRecord], knownTools: Set<String>), ParseError> {
        func bad(_ s: String) -> Result<(records: [String: MCPApprovalRecord], knownTools: Set<String>), ParseError> {
            .failure(ParseError(message: s))
        }
        func names(_ v: Any?) -> [String]? {
            guard let a = v as? [Any], a.count <= maxToolNames else { return nil }
            var out: [String] = []
            for x in a {
                guard let s = x as? String, isValidToolName(s), !out.contains(s) else { return nil }
                out.append(s)
            }
            return out
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return bad("not a JSON object")
        }
        guard Set(obj.keys) == topKeys else { return bad("unexpected top-level keys") }
        guard let v = obj["version"].flatMap(jsonInt), v == version else { return bad("unsupported version") }
        guard let known = names(obj["knownTools"]) else { return bad("bad knownTools") }
        guard let clients = obj["clients"] as? [Any] else { return bad("clients is not an array") }
        guard clients.count <= maxRecords else { return bad("more than \(maxRecords) records") }
        let dates = MCPApprovalStore.dateFormatter()
        var out: [String: MCPApprovalRecord] = [:]
        for (i, c) in clients.enumerated() {
            guard let r = c as? [String: Any], Set(r.keys) == recordKeys else { return bad("record \(i) has the wrong keys") }
            guard let levelRaw = r["level"] as? String, let level = MCPAccessLevel(rawValue: levelRaw) else {
                return bad("record \(i): bad level")
            }
            guard let tools = names(r["tools"]) else { return bad("record \(i): bad tools") }
            guard level == .custom || tools.isEmpty else { return bad("record \(i): tools on a level that is not custom") }
            switch MCPApprovalStore.parseIdentity(r, index: i, access: MCPAccess(level: level, tools: tools), dates: dates) {
            case .failure(let e): return .failure(e)
            case .success(let rec):
                guard out[rec.key] == nil else { return bad("duplicate key") }
                out[rec.key] = rec
            }
        }
        return .success((out, Set(known)))
    }

    static func encode(_ records: [MCPApprovalRecord], knownTools: Set<String>) -> Data? {
        let dates = MCPApprovalStore.dateFormatter()
        let clients: [[String: Any]] = records.sorted { $0.key < $1.key }.map { r in
            var o = MCPApprovalStore.identityFields(r, dates: dates)
            o["level"] = r.access.level.rawValue
            o["tools"] = r.access.tools
            return o
        }
        let obj: [String: Any] = ["version": version, "knownTools": knownTools.sorted(), "clients": clients]
        return try? JSONSerialization.data(withJSONObject: obj,
                                           options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }
}
