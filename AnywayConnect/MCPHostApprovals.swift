import Darwin
import Foundation

// ── Which AI assistant hosts the user allowed or declined ────────────────────
//
// Compiled into the app, the MCP end-to-end test host and the unit harness, so it
// stays Foundation/Darwin-only. The prompt itself is behind MCPApprovalPrompting; the
// app's is the AppKit panel in MCPApprovalPanel.swift.
//
// This is a record of the user's consent, not a boundary against malware running as
// the user: any same-user process can edit the file, start the helper through an
// approved host, or exec into an approved binary. What it does is make first use by a
// new host visible and asked about. See docs/FEATURES.md, "Residual risk".
//
// Taken from kairyu/annotate (HostApprovalStore, PeerAuthority, ADR 0017):
//  - a 0600 JSON file in the 0700 socket directory, not the keychain (annotate
//    measured that a foreign-signed binary could overwrite a keychain item silently,
//    and that a foreign read blocked on a prompt);
//  - every unreadable shape reads as empty, which means "ask again", and nothing ever
//    turns into an allow;
//  - the stored requirement is a witness that must equal what is derived from the
//    live parent, never a policy compiled from the file (SecRequirementCreateWithString
//    accepts tautologies such as `! identifier "x"`); declines are witnessed too;
//  - after launch the in-memory map is the only truth and every write writes all of
//    it, so a failed write cannot resurrect a removed entry;
//  - prompts are coalesced per key, at most 3 open at once.
// A stored access level can be changed in Settings (setAccess) or removed (remove);
// a level that grants more is confirmed first, with the identity the record carries.
// The levels, the v2 file (mcp-permissions.json) and the migration from this file's
// v1 format are in MCPPermissions.swift.

/// The v1 file's answer. Only the downgrade mirror and the migration source use it:
/// allowed is Full control, declined is Not allowed.
enum MCPHostDecision: String, Equatable {
    case allowed, declined
}

struct MCPApprovalRecord: Equatable {
    enum Kind: String { case signed, unsigned }
    let key: String
    let kind: Kind
    let requirement: String?
    let identifier: String?
    let team: String?
    let path: String
    let name: String
    let access: MCPAccess
    let decidedAt: Date

    init(key: String, kind: Kind, requirement: String?, identifier: String?, team: String?,
         path: String, name: String, access: MCPAccess, decidedAt: Date) {
        self.key = key; self.kind = kind; self.requirement = requirement
        self.identifier = identifier; self.team = team; self.path = path
        self.name = name; self.access = access; self.decidedAt = decidedAt
    }

    init(host: MCPHost, access: MCPAccess, at date: Date) {
        switch host.kind {
        case .signed(let team, let identifier, let requirement):
            self.init(key: host.key, kind: .signed, requirement: requirement, identifier: identifier,
                      team: team, path: host.path, name: host.name, access: access, decidedAt: date)
        case .unsigned:
            self.init(key: host.key, kind: .unsigned, requirement: nil, identifier: nil, team: nil,
                      path: host.path, name: host.name, access: access, decidedAt: date)
        }
    }

    /// The same identity with another access level and date.
    func with(access: MCPAccess, at date: Date) -> MCPApprovalRecord {
        MCPApprovalRecord(key: key, kind: kind, requirement: requirement, identifier: identifier, team: team,
                          path: path, name: name, access: access, decidedAt: date)
    }

    /// Whether this record and `other` speak for the same identity.
    func sameIdentity(as other: MCPApprovalRecord) -> Bool {
        key == other.key && kind == other.kind && requirement == other.requirement
            && identifier == other.identifier && team == other.team && path == other.path
    }

    /// Whether this record speaks for the live host: same kind, and the same
    /// designated requirement (signed) or the same path (unsigned).
    func witnesses(_ host: MCPHost) -> Bool {
        guard key == host.key else { return false }
        switch (kind, host.kind) {
        case (.signed, .signed(_, _, let r)): return requirement == r
        case (.unsigned, .unsigned):          return path == host.path
        default:                              return false
        }
    }

    /// The list's identity column.
    var identityLabel: String {
        switch kind {
        case .signed:   return "\(team ?? "no team") · \(identifier ?? "?")"
        case .unsigned: return "unsigned, identified by path"
        }
    }

    var recomputedKey: String? {
        switch kind {
        case .signed:
            guard let identifier else { return nil }
            return MCPHost.key(team: team, identifier: identifier)
        case .unsigned:
            return MCPHost.key(path: path)
        }
    }
}

// ── The files ────────────────────────────────────────────────────────────────

/// The hardened read and the atomic write both approval files use.
enum MCPPrivateFile {
    static let maxBytes = 1 << 20

    /// The file's bytes, nil data when it is absent, or the reason it cannot be used:
    /// opened without following a symlink, a regular file, ours, no group or other
    /// access, at most 1 MiB.
    static func read(_ path: String, maxBytes: Int = maxBytes) -> (data: Data?, problem: String?) {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let e = errno
            if e == ENOENT { return (nil, nil) }
            return (nil, e == ELOOP ? "it is a symlink" : "open errno \(e)")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return (nil, "fstat errno \(errno)") }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return (nil, "not a regular file") }
        guard st.st_uid == getuid() else { return (nil, "owned by uid \(st.st_uid)") }
        guard st.st_mode & 0o077 == 0 else {
            return (nil, "mode \(String(st.st_mode & 0o777, radix: 8)) is open to others")
        }
        guard st.st_size <= off_t(maxBytes) else { return (nil, "larger than 1 MiB") }
        let want = Int(st.st_size)
        var data = Data(count: want)
        var got = 0
        while got < want {
            let n = data.withUnsafeMutableBytes { raw in Darwin.read(fd, raw.baseAddress! + got, want - got) }
            if n < 0 { if errno == EINTR || errno == EAGAIN { continue }; return (nil, "read errno \(errno)") }
            if n == 0 { break }
            got += n
        }
        guard got == want else { return (nil, "short read") }
        return (data, nil)
    }

    /// Write everything: a 0600 temporary file (`.<name>.<hex>.tmp`) in the checked
    /// 0700 directory, fsync, then rename over the target, all anchored to the
    /// directory's descriptor. On failure the previous file is left as it was.
    static func write(_ data: Data, to path: String) throws {
        let directory = (path as NSString).deletingLastPathComponent
        let fileName = (path as NSString).lastPathComponent
        let dfd: Int32
        switch MCPPaths.preparePrivateDirectory(directory) {
        case .success(let d): dfd = d
        case .failure(let problem):
            NSLog("AnywayConnect MCP: approvals directory: %@", problem.message)
            throw POSIXError(.EACCES)
        }
        defer { close(dfd) }
        var rnd = [UInt8](repeating: 0, count: 4)
        arc4random_buf(&rnd, rnd.count)
        let stem = (fileName as NSString).deletingPathExtension
        let tmp = "." + stem + "." + rnd.map { String(format: "%02x", $0) }.joined() + ".tmp"
        let fd = openat(dfd, tmp, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var failure: Int32 = 0
        if fchmod(fd, 0o600) != 0 { failure = errno }
        if failure == 0 {
            let ok = data.withUnsafeBytes { raw -> Bool in
                var off = 0
                while off < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                    if n < 0 { if errno == EINTR { continue }; failure = errno; return false }
                    off += n
                }
                return true
            }
            if ok, fsync(fd) != 0 { failure = errno }
        }
        if close(fd) != 0, failure == 0 { failure = errno }
        if failure == 0, renameat(dfd, tmp, dfd, fileName) != 0 { failure = errno }
        if failure != 0 {
            unlinkat(dfd, tmp, 0)
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
    }
}

/// approved-hosts.json, format version 1: allowed or declined per host. Kept as the
/// migration source and as the mirror an older build reads (MCPPermissionStore writes
/// it first on every save): Full control is written as allowed, Not allowed as
/// declined, and every other level is left out, so an older build asks again.
final class MCPApprovalStore {
    static let version = 1
    static let maxBytes = MCPPrivateFile.maxBytes
    static let maxRecords = 1000
    static let recordKeys: Set<String> = ["decidedAt", "decision", "identifier", "key", "kind",
                                          "name", "path", "requirement", "team"]

    let path: String
    init(path: String) { self.path = path }

    var directory: String { (path as NSString).deletingLastPathComponent }
    var fileName: String { (path as NSString).lastPathComponent }

    static func dateFormatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }

    /// The records, or empty with the reason it could not be used. Never throws.
    /// Absent is empty with no problem.
    func load() -> (records: [String: MCPApprovalRecord], problem: String?) {
        let file = MCPPrivateFile.read(path, maxBytes: Self.maxBytes)
        guard let data = file.data else { return ([:], file.problem) }
        switch Self.parse(data) {
        case .success(let r): return (r, nil)
        case .failure(let why): return ([:], why.message)
        }
    }

    struct ParseError: Error { let message: String }

    /// A partly valid file is a suspicious file: any bad record rejects all of it.
    static func parse(_ data: Data) -> Result<[String: MCPApprovalRecord], ParseError> {
        func bad(_ s: String) -> Result<[String: MCPApprovalRecord], ParseError> { .failure(ParseError(message: s)) }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return bad("not a JSON object")
        }
        guard Set(obj.keys) == ["version", "hosts"] else { return bad("unexpected top-level keys") }
        guard let v = obj["version"].flatMap(jsonInt), v == version else { return bad("unsupported version") }
        guard let hosts = obj["hosts"] as? [Any] else { return bad("hosts is not an array") }
        guard hosts.count <= maxRecords else { return bad("more than \(maxRecords) records") }
        let dates = dateFormatter()
        var out: [String: MCPApprovalRecord] = [:]
        for (i, h) in hosts.enumerated() {
            guard let r = h as? [String: Any], Set(r.keys) == recordKeys else { return bad("record \(i) has the wrong keys") }
            guard let decisionRaw = r["decision"] as? String, let decision = MCPHostDecision(rawValue: decisionRaw) else {
                return bad("record \(i) has a wrong type or value")
            }
            let access: MCPAccess = decision == .allowed ? .fullControl : .notAllowed
            switch parseIdentity(r, index: i, access: access, dates: dates) {
            case .failure(let e): return .failure(e)
            case .success(let rec):
                guard out[rec.key] == nil else { return bad("duplicate key") }
                out[rec.key] = rec
            }
        }
        return .success(out)
    }

    /// The identity fields every record of either format carries, checked by the same
    /// rules: key recomputed from the fields, valid requirement, identifier, team, path
    /// and name, and an unsigned record carrying no signing fields.
    static func parseIdentity(_ r: [String: Any], index i: Int, access: MCPAccess,
                              dates: ISO8601DateFormatter) -> Result<MCPApprovalRecord, ParseError> {
        func bad(_ s: String) -> Result<MCPApprovalRecord, ParseError> { .failure(ParseError(message: s)) }
        func str(_ k: String) -> String? { r[k] as? String }
        /// .some(nil) for JSON null, .some(s) for a string, nil for anything else.
        func optStr(_ k: String) -> String?? {
            if r[k] is NSNull { return .some(nil) }
            if let s = r[k] as? String { return .some(s) }
            return nil
        }
        guard let key = str("key"), let kindRaw = str("kind"), let kind = MCPApprovalRecord.Kind(rawValue: kindRaw),
              let dateRaw = str("decidedAt"), let date = dates.date(from: dateRaw),
              let path = str("path"), let name = str("name"),
              let requirement = optStr("requirement"), let identifier = optStr("identifier"),
              let team = optStr("team") else { return bad("record \(i) has a wrong type or value") }
        switch kind {
        case .signed:
            guard let req = requirement, MCPHostClassifier.isValidRequirement(req) else {
                return bad("record \(i): bad requirement")
            }
            guard let id = identifier, MCPHostClassifier.isValidIdentifier(id) else {
                return bad("record \(i): bad identifier")
            }
            if let t = team, !MCPIdentity.isSafeTeam(t) { return bad("record \(i): bad team") }
        case .unsigned:
            guard requirement == nil, identifier == nil, team == nil else {
                return bad("record \(i): an unsigned record carries signing fields")
            }
        }
        guard MCPHostClassifier.isValidPath(path) else { return bad("record \(i): bad path") }
        guard !name.isEmpty, name.count <= 200 else { return bad("record \(i): bad name") }
        let rec = MCPApprovalRecord(key: key, kind: kind, requirement: requirement, identifier: identifier,
                                    team: team, path: path, name: name, access: access, decidedAt: date)
        guard rec.recomputedKey == key else { return bad("record \(i): key does not match its fields") }
        return .success(rec)
    }

    /// The identity fields, as both formats write them.
    static func identityFields(_ r: MCPApprovalRecord, dates: ISO8601DateFormatter) -> [String: Any] {
        ["decidedAt": dates.string(from: r.decidedAt),
         "identifier": r.identifier.map { $0 as Any } ?? NSNull(), "key": r.key, "kind": r.kind.rawValue,
         "name": r.name, "path": r.path, "requirement": r.requirement.map { $0 as Any } ?? NSNull(),
         "team": r.team.map { $0 as Any } ?? NSNull()]
    }

    /// The v1 projection: Full control as allowed, Not allowed as declined; every other
    /// level is left out.
    static func encode(_ records: [MCPApprovalRecord]) -> Data? {
        let dates = dateFormatter()
        let hosts: [[String: Any]] = records.sorted { $0.key < $1.key }.compactMap { r in
            let decision: MCPHostDecision
            switch r.access.level {
            case .fullControl: decision = .allowed
            case .notAllowed:  decision = .declined
            case .readOnly, .readAndSettings, .custom: return nil
            }
            var o = identityFields(r, dates: dates)
            o["decision"] = decision.rawValue
            return o
        }
        let obj: [String: Any] = ["version": version, "hosts": hosts]
        return try? JSONSerialization.data(withJSONObject: obj,
                                           options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Write the projection of `records`, replacing the file atomically.
    func save(_ records: [MCPApprovalRecord]) throws {
        guard let data = Self.encode(records) else { throw POSIXError(.EINVAL) }
        try MCPPrivateFile.write(data, to: path)
    }
}

// ── The gate ─────────────────────────────────────────────────────────────────

enum MCPGateVerdict: Equatable {
    enum PendingReason: Equatable {
        case timedOut, waiterLimit, promptLimit
        /// An out-of-level prompt about another tool is open for this client.
        case clientPrompt
    }
    /// Why a call outside the client's level was refused.
    enum OutOfLevelReason: Equatable {
        case denied
        /// The prompt could not be shown, or was closed without an answer.
        case unanswered
        /// Asked about this tool less than `escalationCooldown` ago; this many seconds left.
        case rateLimited(seconds: Int)
        /// The first prompt just chose a level that does not include the tool.
        case levelChosen
    }
    case allowed
    case declined(MCPApprovalRecord)
    case outOfLevel(MCPApprovalRecord, MCPOp, OutOfLevelReason)
    case pending(PendingReason)
    /// The setting went off while waiting.
    case cancelled
}

/// The first prompt's answer: the level the user chose (Don't Allow is Not allowed).
enum MCPPromptOutcome: Equatable {
    case answered(MCPAccessLevel)
    /// The prompt could not be shown.
    case failed
}

/// The out-of-level prompt's answer.
enum MCPEscalationAnswer: Equatable {
    /// Allow the waiting call(s) only.
    case once
    /// Change the client to Custom: what it may use now, plus this tool.
    case always
    case deny
    /// Could not be shown, or closed without an answer.
    case unanswered
}

/// Asks the user. Main thread only. `dismiss` closes a prompt without an answer; its
/// key is the host key for a first prompt and `escalationKey` for an out-of-level one.
protocol MCPApprovalPrompting: AnyObject {
    func ask(_ host: MCPHost, tool: MCPOp, completion: @escaping (MCPPromptOutcome) -> Void)
    func askEscalation(_ host: MCPHost, tool: MCPOp, current: MCPAccess,
                       completion: @escaping (MCPEscalationAnswer) -> Void)
    func dismiss(key: String)
}

/// Owned by AppDelegate and shared by the server and the Settings tab. Main thread
/// only: coalescing and the limits are single-threaded state, so they cannot race.
/// Workers wait for a verdict on their own threads; main never waits here.
final class MCPHostApprovals {
    static let didChangeNotification = Notification.Name("MCPHostApprovalsDidChange")
    static let maxOpenPrompts = 3
    static let maxWaiters = 2

    /// The prompt key of an out-of-level prompt about `op` for the client `hostKey`.
    static func escalationKey(_ hostKey: String, _ op: MCPOp) -> String {
        hostKey + "\u{1F}" + op.rawValue
    }

    let store: MCPPermissionStore?
    let prompt: MCPApprovalPrompting
    /// No second out-of-level prompt for the same client and tool within this long
    /// after Deny, no answer, or a first-prompt level that does not include it.
    let escalationCooldown: TimeInterval
    /// How long an Allow Once with no call left waiting stays usable by the next call.
    let allowOnceCarry: TimeInterval
    private let clock: () -> Date
    private var map: [String: MCPApprovalRecord]
    private(set) var lastSaveError: String?
    /// Why a file could not be used at launch, if one could not.
    let loadProblem: String?

    private enum PromptKind {
        /// No record witnesses the host. `ops`: every tool asked for while it was up.
        case first(ops: Set<MCPOp>)
        case escalation(MCPOp, current: MCPAccess)
    }
    private struct Pending {
        let generation: Int
        let host: MCPHost
        var kind: PromptKind
        var waiters: [Int: (op: MCPOp, done: (MCPGateVerdict) -> Void)] = [:]
    }
    /// By prompt key.
    private var pending: [String: Pending] = [:]
    private var nextID = 1
    private var liveWaiters: Int { pending.values.reduce(0) { $0 + $1.waiters.count } }
    /// In memory only, by host key: when each tool may be asked about again.
    private var cooldowns: [String: [MCPOp: Date]] = [:]
    /// In memory only, by host key: an Allow Once nobody was waiting for, until when.
    private var allowances: [String: [MCPOp: Date]] = [:]

    init(store: MCPPermissionStore?, prompt: MCPApprovalPrompting, clock: @escaping () -> Date = Date.init,
         escalationCooldown: TimeInterval = 60, allowOnceCarry: TimeInterval = 60) {
        self.store = store
        self.prompt = prompt
        self.clock = clock
        self.escalationCooldown = escalationCooldown
        self.allowOnceCarry = allowOnceCarry
        // Read once; nothing is created while the setting is off. A file edited from
        // outside takes effect at the next launch.
        if let store {
            let loaded = store.load()
            map = loaded.records
            loadProblem = loaded.problems.isEmpty ? nil : loaded.problems.joined(separator: "; ")
        } else {
            map = [:]
            loadProblem = nil
        }
        if let p = loadProblem {
            NSLog("AnywayConnect MCP: approvals file unreadable (%@), treating as empty", p)
        }
    }

    /// Newest decision first.
    var records: [MCPApprovalRecord] {
        map.values.sorted { $0.decidedAt != $1.decidedAt ? $0.decidedAt > $1.decidedAt : $0.key < $1.key }
    }

    var openPromptCount: Int { pending.count }

    /// Decide whether `host` may call `op`. Either `done` runs before this returns (and
    /// nil is returned), or it runs later and the waiter's id is returned for `withdraw`.
    @discardableResult
    func gate(_ host: MCPHost, op: MCPOp, done: @escaping (MCPGateVerdict) -> Void) -> Int? {
        dispatchPrecondition(condition: .onQueue(.main))
        let now = clock()
        // 1. A record that witnesses the live host decides, or asks about this tool.
        if let r = map[host.key], r.witnesses(host) {
            if r.access.level == .notAllowed { done(.declined(r)); return nil }
            if r.access.permits(op) { done(.allowed); return nil }
            if let until = allowances[host.key]?[op] {
                allowances[host.key]?[op] = nil
                if until > now {
                    NSLog("AnywayConnect MCP: approval %@ %@: once", host.key, op.rawValue)
                    done(.allowed)
                    return nil
                }
            }
            if let until = cooldowns[host.key]?[op] {
                if until > now {
                    let left = max(1, Int(until.timeIntervalSince(now).rounded(.up)))
                    NSLog("AnywayConnect MCP: approval %@ %@: cooldown", host.key, op.rawValue)
                    done(.outOfLevel(r, op, .rateLimited(seconds: left)))
                    return nil
                }
                cooldowns[host.key]?[op] = nil
            }
            let key = Self.escalationKey(host.key, op)
            if pending[key] != nil {
                guard liveWaiters < Self.maxWaiters else { done(.pending(.waiterLimit)); return nil }
                return addWaiter(key, op, done)
            }
            let busy = pending.values.contains { p in
                if case .escalation = p.kind, p.host.key == host.key { return true }
                return false
            }
            if busy { done(.pending(.clientPrompt)); return nil }
            guard pending.count < Self.maxOpenPrompts else { done(.pending(.promptLimit)); return nil }
            let current = r.access
            NSLog("AnywayConnect MCP: approval %@ asked for %@", host.key, op.rawValue)
            raise(key, host: host, kind: .escalation(op, current: current)) { [weak self] p, finish in
                self?.prompt.askEscalation(p.host, tool: op, current: current) { finish(.escalation($0)) }
            }
            guard liveWaiters < Self.maxWaiters else { done(.pending(.waiterLimit)); return nil }
            return addWaiter(key, op, done)
        }
        // 2. A first prompt is already up for this host: share it.
        if var p = pending[host.key], case .first(var ops) = p.kind {
            ops.insert(op)
            p.kind = .first(ops: ops)
            pending[host.key] = p
            guard liveWaiters < Self.maxWaiters else { done(.pending(.waiterLimit)); return nil }
            return addWaiter(host.key, op, done)
        }
        // 3. Too many prompts already.
        guard pending.count < Self.maxOpenPrompts else { done(.pending(.promptLimit)); return nil }
        // 4. A new prompt, raised on the next main turn so gate itself does no AppKit
        //    work. It is raised even when no waiter slot is free, so the host is asked
        //    and its next call after the answer succeeds.
        NSLog("AnywayConnect MCP: approval %@ asked for %@", host.key, op.rawValue)
        raise(host.key, host: host, kind: .first(ops: [op])) { [weak self] p, finish in
            self?.prompt.ask(p.host, tool: op) { finish(.first($0)) }
        }
        guard liveWaiters < Self.maxWaiters else { done(.pending(.waiterLimit)); return nil }
        return addWaiter(host.key, op, done)
    }

    private enum Answer {
        case first(MCPPromptOutcome)
        case escalation(MCPEscalationAnswer)
    }

    private func raise(_ key: String, host: MCPHost, kind: PromptKind,
                       show: @escaping (Pending, @escaping (Answer) -> Void) -> Void) {
        let generation = nextID
        nextID += 1
        pending[key] = Pending(generation: generation, host: host, kind: kind)
        DispatchQueue.main.async { [weak self] in
            guard let self, let p = self.pending[key], p.generation == generation else { return }
            show(p) { [weak self] answer in self?.finish(key: key, generation: generation, answer) }
        }
    }

    private func addWaiter(_ key: String, _ op: MCPOp, _ done: @escaping (MCPGateVerdict) -> Void) -> Int {
        let id = nextID
        nextID += 1
        pending[key]?.waiters[id] = (op, done)
        return id
    }

    /// A worker stopped waiting. A no-op for a waiter that was already answered.
    func withdraw(waiter id: Int) {
        dispatchPrecondition(condition: .onQueue(.main))
        for k in pending.keys where pending[k]?.waiters[id] != nil {
            pending[k]?.waiters[id] = nil
        }
    }

    private func finish(key: String, generation: Int, _ answer: Answer) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let p = pending[key], p.generation == generation else { return }
        pending[key] = nil
        let hostKey = p.host.key
        switch (p.kind, answer) {
        case (.first(let ops), .first(.answered(let level))):
            let record = MCPApprovalRecord(host: p.host, access: MCPAccess(level: level), at: clock())
            map[hostKey] = record
            NSLog("AnywayConnect MCP: approval %@ set to %@ by user", hostKey, level.rawValue)
            clearTransient(hostKey)
            if level != .notAllowed {
                for op in ops where !record.access.permits(op) { cooldown(hostKey, op) }
            }
            persist()
            for w in p.waiters.values {
                if level == .notAllowed { w.done(.declined(record)) }
                else if record.access.permits(w.op) { w.done(.allowed) }
                else { w.done(.outOfLevel(record, w.op, .levelChosen)) }
            }
        case (.first, .first(.failed)):
            NSLog("AnywayConnect MCP: approval prompt for %@ could not be shown", hostKey)
            for w in p.waiters.values { w.done(.pending(.timedOut)) }
        case (.escalation(let op, let asked), .escalation(let a)):
            // The answer counts only for the record the prompt asked about. Removed, no
            // longer the live host's, or set to another level meanwhile (as Settings'
            // own "record unchanged" check): stores nothing and grants nothing.
            guard let r = map[hostKey], r.witnesses(p.host), r.access == asked else {
                NSLog("AnywayConnect MCP: approval %@ %@: unanswered, the record changed", hostKey, op.rawValue)
                answerAsNow(p, op: op, asked: asked)
                break
            }
            switch a {
            case .once:
                NSLog("AnywayConnect MCP: approval %@ %@: once", hostKey, op.rawValue)
                if p.waiters.isEmpty {
                    allowances[hostKey, default: [:]][op] = clock().addingTimeInterval(allowOnceCarry)
                }
                for w in p.waiters.values { w.done(.allowed) }
            case .always:
                let updated = r.with(access: r.access.adding(op), at: clock())
                map[hostKey] = updated
                NSLog("AnywayConnect MCP: approval %@ %@: always", hostKey, op.rawValue)
                cooldowns[hostKey]?[op] = nil
                persist()
                for w in p.waiters.values { w.done(.allowed) }
            case .deny:
                NSLog("AnywayConnect MCP: approval %@ %@: denied", hostKey, op.rawValue)
                cooldown(hostKey, op)
                for w in p.waiters.values { w.done(.outOfLevel(r, op, .denied)) }
            case .unanswered:
                NSLog("AnywayConnect MCP: approval %@ %@: unanswered", hostKey, op.rawValue)
                cooldown(hostKey, op)
                for w in p.waiters.values { w.done(.outOfLevel(r, op, .unanswered)) }
            }
        case (.first, .escalation), (.escalation, .first):
            // Not produced: each prompt kind completes with its own answer type.
            for w in p.waiters.values { w.done(.pending(.timedOut)) }
        }
        post()
    }

    private func cooldown(_ hostKey: String, _ op: MCPOp) {
        cooldowns[hostKey, default: [:]][op] = clock().addingTimeInterval(escalationCooldown)
    }

    /// Forget a client's cooldowns and one-time allowances.
    private func clearTransient(_ hostKey: String) {
        cooldowns[hostKey] = nil
        allowances[hostKey] = nil
    }

    /// The waiting calls of an out-of-level prompt whose record changed or went while
    /// it was up, answered from the record as it is now and never from the prompt: Not
    /// allowed is declined, a level that now includes the tool allows it, any other
    /// level refuses it as unanswered, and a removed record refuses it as unanswered
    /// with the level that was asked about.
    private func answerAsNow(_ p: Pending, op: MCPOp, asked: MCPAccess) {
        guard let r = map[p.host.key], r.witnesses(p.host) else {
            let gone = MCPApprovalRecord(host: p.host, access: asked, at: clock())
            for w in p.waiters.values { w.done(.outOfLevel(gone, w.op, .unanswered)) }
            return
        }
        for w in p.waiters.values {
            if r.access.level == .notAllowed { w.done(.declined(r)) }
            else if r.access.permits(w.op) { w.done(.allowed) }
            else { w.done(.outOfLevel(r, w.op, .unanswered)) }
        }
    }

    /// Settings changed or removed a client's record: close its open out-of-level
    /// prompts, whose text describes the old level, and answer their waiting calls
    /// from the record as it is now.
    private func closeEscalations(_ hostKey: String?) {
        let keys = pending.compactMap { key, p -> String? in
            guard case .escalation = p.kind, hostKey == nil || p.host.key == hostKey else { return nil }
            return key
        }
        for key in keys.sorted() {
            guard let p = pending.removeValue(forKey: key), case .escalation(let op, let asked) = p.kind else { continue }
            NSLog("AnywayConnect MCP: approval %@ %@: prompt closed, the record changed in Settings", p.host.key, op.rawValue)
            prompt.dismiss(key: key)
            answerAsNow(p, op: op, asked: asked)
        }
    }

    /// Change a stored access level in place, from Settings ▸ AI Assistants. The record
    /// keeps the identity it was answered for (the designated requirement, or the path
    /// of an unsigned host), so the new level, like the old one, only speaks for a live
    /// host that record witnesses. The next gate reads it; nothing needs restarting.
    func setAccess(key: String, to access: MCPAccess) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let r = map[key], r.access != access else { return }
        map[key] = r.with(access: access, at: clock())
        NSLog("AnywayConnect MCP: approval %@ changed to %@ in Settings", key, access.level.rawValue)
        clearTransient(key)
        persist()
        closeEscalations(key)
        post()
    }

    /// Forget a host: it is asked again next time.
    func remove(key: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard map.removeValue(forKey: key) != nil else { return }
        clearTransient(key)
        persist()
        closeEscalations(key)
        post()
    }

    func removeAll() {
        dispatchPrecondition(condition: .onQueue(.main))
        map.removeAll()
        cooldowns.removeAll()
        allowances.removeAll()
        persist()
        closeEscalations(nil)
        post()
    }

    /// The setting went off: close open prompts of both kinds without recording
    /// anything. The stored levels are kept, so turning it back on does not ask again.
    func cancelPending() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !pending.isEmpty else { return }
        let all = pending
        pending.removeAll()
        for (key, p) in all {
            prompt.dismiss(key: key)
            for w in p.waiters.values { w.done(.cancelled) }
        }
        post()
    }

    private func persist() {
        guard let store else { return }
        do {
            try store.save(Array(map.values))
            lastSaveError = nil
        } catch {
            let code = (error as? POSIXError)?.code.rawValue ?? EIO
            lastSaveError = String(cString: strerror(code))
            NSLog("AnywayConnect MCP: couldn't save approvals to %@: errno %d", store.path, code)
        }
    }

    private func post() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }
}
