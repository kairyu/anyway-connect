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
    let decision: MCPHostDecision
    let decidedAt: Date

    init(key: String, kind: Kind, requirement: String?, identifier: String?, team: String?,
         path: String, name: String, decision: MCPHostDecision, decidedAt: Date) {
        self.key = key; self.kind = kind; self.requirement = requirement
        self.identifier = identifier; self.team = team; self.path = path
        self.name = name; self.decision = decision; self.decidedAt = decidedAt
    }

    init(host: MCPHost, decision: MCPHostDecision, at date: Date) {
        switch host.kind {
        case .signed(let team, let identifier, let requirement):
            self.init(key: host.key, kind: .signed, requirement: requirement, identifier: identifier,
                      team: team, path: host.path, name: host.name, decision: decision, decidedAt: date)
        case .unsigned:
            self.init(key: host.key, kind: .unsigned, requirement: nil, identifier: nil, team: nil,
                      path: host.path, name: host.name, decision: decision, decidedAt: date)
        }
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

// ── The file ─────────────────────────────────────────────────────────────────

final class MCPApprovalStore {
    static let version = 1
    static let maxBytes = 1 << 20
    static let maxRecords = 1000
    static let recordKeys: Set<String> = ["decidedAt", "decision", "identifier", "key", "kind",
                                          "name", "path", "requirement", "team"]

    let path: String
    init(path: String) { self.path = path }

    var directory: String { (path as NSString).deletingLastPathComponent }
    var fileName: String { (path as NSString).lastPathComponent }

    private static func dateFormatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }

    /// The records, or empty with the reason it could not be used. Never throws.
    /// Absent is empty with no problem.
    func load() -> (records: [String: MCPApprovalRecord], problem: String?) {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let e = errno
            if e == ENOENT { return ([:], nil) }
            return ([:], e == ELOOP ? "it is a symlink" : "open errno \(e)")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return ([:], "fstat errno \(errno)") }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return ([:], "not a regular file") }
        guard st.st_uid == getuid() else { return ([:], "owned by uid \(st.st_uid)") }
        guard st.st_mode & 0o077 == 0 else {
            return ([:], "mode \(String(st.st_mode & 0o777, radix: 8)) is open to others")
        }
        guard st.st_size <= off_t(Self.maxBytes) else { return ([:], "larger than 1 MiB") }
        let want = Int(st.st_size)
        var data = Data(count: want)
        var got = 0
        while got < want {
            let n = data.withUnsafeMutableBytes { raw in read(fd, raw.baseAddress! + got, want - got) }
            if n < 0 { if errno == EINTR || errno == EAGAIN { continue }; return ([:], "read errno \(errno)") }
            if n == 0 { break }
            got += n
        }
        guard got == want else { return ([:], "short read") }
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
            func str(_ k: String) -> String? { r[k] as? String }
            /// .some(nil) for JSON null, .some(s) for a string, nil for anything else.
            func optStr(_ k: String) -> String?? {
                if r[k] is NSNull { return .some(nil) }
                if let s = r[k] as? String { return .some(s) }
                return nil
            }
            guard let key = str("key"), let kindRaw = str("kind"), let kind = MCPApprovalRecord.Kind(rawValue: kindRaw),
                  let decisionRaw = str("decision"), let decision = MCPHostDecision(rawValue: decisionRaw),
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
                                        team: team, path: path, name: name, decision: decision, decidedAt: date)
            guard rec.recomputedKey == key else { return bad("record \(i): key does not match its fields") }
            guard out[key] == nil else { return bad("duplicate key") }
            out[key] = rec
        }
        return .success(out)
    }

    static func encode(_ records: [MCPApprovalRecord]) -> Data? {
        let dates = dateFormatter()
        let hosts: [[String: Any]] = records.sorted { $0.key < $1.key }.map { r in
            ["decidedAt": dates.string(from: r.decidedAt), "decision": r.decision.rawValue,
             "identifier": r.identifier.map { $0 as Any } ?? NSNull(), "key": r.key, "kind": r.kind.rawValue,
             "name": r.name, "path": r.path, "requirement": r.requirement.map { $0 as Any } ?? NSNull(),
             "team": r.team.map { $0 as Any } ?? NSNull()]
        }
        let obj: [String: Any] = ["version": version, "hosts": hosts]
        return try? JSONSerialization.data(withJSONObject: obj,
                                           options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// Write everything: a 0600 temporary file in the checked 0700 directory, fsync,
    /// then rename over the target, all anchored to the directory's descriptor. On
    /// failure the previous file is left as it was.
    func save(_ records: [MCPApprovalRecord]) throws {
        guard let data = Self.encode(records) else { throw POSIXError(.EINVAL) }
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
        let tmp = ".approved-hosts." + rnd.map { String(format: "%02x", $0) }.joined() + ".tmp"
        let fd = openat(dfd, tmp, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var failure: Int32 = 0
        if fchmod(fd, 0o600) != 0 { failure = errno }
        if failure == 0 {
            let ok = data.withUnsafeBytes { raw -> Bool in
                var off = 0
                while off < raw.count {
                    let n = write(fd, raw.baseAddress! + off, raw.count - off)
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

// ── The gate ─────────────────────────────────────────────────────────────────

enum MCPGateVerdict: Equatable {
    enum PendingReason: Equatable { case timedOut, waiterLimit, promptLimit }
    case allowed
    case declined(MCPApprovalRecord)
    case pending(PendingReason)
    /// The setting went off while waiting.
    case cancelled
}

enum MCPPromptOutcome: Equatable {
    case answered(MCPHostDecision)
    /// The prompt could not be shown.
    case failed
}

/// Asks the user. Main thread only. `dismiss` closes a prompt without an answer.
protocol MCPApprovalPrompting: AnyObject {
    func ask(_ host: MCPHost, completion: @escaping (MCPPromptOutcome) -> Void)
    func dismiss(key: String)
}

/// Owned by AppDelegate and shared by the server and the Settings tab. Main thread
/// only: coalescing and the limits are single-threaded state, so they cannot race.
/// Workers wait for a verdict on their own threads; main never waits here.
final class MCPHostApprovals {
    static let didChangeNotification = Notification.Name("MCPHostApprovalsDidChange")
    static let maxOpenPrompts = 3
    static let maxWaiters = 2

    let store: MCPApprovalStore?
    let prompt: MCPApprovalPrompting
    private let clock: () -> Date
    private var map: [String: MCPApprovalRecord]
    private(set) var lastSaveError: String?
    /// Why the file could not be used at launch, if it could not.
    let loadProblem: String?

    private struct Pending {
        let generation: Int
        let host: MCPHost
        var waiters: [Int: (MCPGateVerdict) -> Void] = [:]
    }
    private var pending: [String: Pending] = [:]
    private var nextID = 1
    private var liveWaiters: Int { pending.values.reduce(0) { $0 + $1.waiters.count } }

    init(store: MCPApprovalStore?, prompt: MCPApprovalPrompting, clock: @escaping () -> Date = Date.init) {
        self.store = store
        self.prompt = prompt
        self.clock = clock
        // Read once; nothing is created while the setting is off. A file edited from
        // outside takes effect at the next launch.
        let loaded: (records: [String: MCPApprovalRecord], problem: String?) = store?.load() ?? ([:], nil)
        map = loaded.records
        loadProblem = loaded.problem
        if let p = loaded.problem {
            NSLog("AnywayConnect MCP: approvals file unreadable (%@), treating as empty", p)
        }
    }

    /// Newest decision first.
    var records: [MCPApprovalRecord] {
        map.values.sorted { $0.decidedAt != $1.decidedAt ? $0.decidedAt > $1.decidedAt : $0.key < $1.key }
    }

    var openPromptCount: Int { pending.count }

    /// Decide for `host`. Either `done` runs before this returns (and nil is
    /// returned), or it runs later and the waiter's id is returned for `withdraw`.
    @discardableResult
    func gate(_ host: MCPHost, done: @escaping (MCPGateVerdict) -> Void) -> Int? {
        dispatchPrecondition(condition: .onQueue(.main))
        // 1. A record that witnesses the live host.
        if let r = map[host.key], r.witnesses(host) {
            done(r.decision == .allowed ? .allowed : .declined(r))
            return nil
        }
        // 2. A prompt is already up for this host: share it.
        if pending[host.key] != nil {
            guard liveWaiters < Self.maxWaiters else { done(.pending(.waiterLimit)); return nil }
            return addWaiter(host.key, done)
        }
        // 3. Too many prompts already.
        guard pending.count < Self.maxOpenPrompts else { done(.pending(.promptLimit)); return nil }
        // 4. A new prompt, raised on the next main turn so gate itself does no AppKit
        //    work. It is raised even when no waiter slot is free, so the host is asked
        //    and its next call after the answer succeeds.
        let generation = nextID
        nextID += 1
        pending[host.key] = Pending(generation: generation, host: host)
        NSLog("AnywayConnect MCP: approval %@ asked", host.key)
        let key = host.key
        DispatchQueue.main.async { [weak self] in
            guard let self, let p = self.pending[key], p.generation == generation else { return }
            self.prompt.ask(p.host) { [weak self] outcome in
                self?.finish(key: key, generation: generation, outcome)
            }
        }
        guard liveWaiters < Self.maxWaiters else { done(.pending(.waiterLimit)); return nil }
        return addWaiter(key, done)
    }

    private func addWaiter(_ key: String, _ done: @escaping (MCPGateVerdict) -> Void) -> Int {
        let id = nextID
        nextID += 1
        pending[key]?.waiters[id] = done
        return id
    }

    /// A worker stopped waiting. A no-op for a waiter that was already answered.
    func withdraw(waiter id: Int) {
        dispatchPrecondition(condition: .onQueue(.main))
        for k in pending.keys where pending[k]?.waiters[id] != nil {
            pending[k]?.waiters[id] = nil
        }
    }

    private func finish(key: String, generation: Int, _ outcome: MCPPromptOutcome) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let p = pending[key], p.generation == generation else { return }
        pending[key] = nil
        switch outcome {
        case .answered(let d):
            let record = MCPApprovalRecord(host: p.host, decision: d, at: clock())
            map[key] = record
            NSLog("AnywayConnect MCP: approval %@ %@ by user", key, d.rawValue)
            persist()
            let verdict: MCPGateVerdict = d == .allowed ? .allowed : .declined(record)
            for w in p.waiters.values { w(verdict) }
        case .failed:
            NSLog("AnywayConnect MCP: approval prompt for %@ could not be shown", key)
            for w in p.waiters.values { w(.pending(.timedOut)) }
        }
        post()
    }

    /// Forget a host: it is asked again next time.
    func remove(key: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard map.removeValue(forKey: key) != nil else { return }
        persist()
        post()
    }

    func removeAll() {
        dispatchPrecondition(condition: .onQueue(.main))
        map.removeAll()
        persist()
        post()
    }

    /// The setting went off: close open prompts without recording anything. The
    /// stored answers are kept, so turning it back on does not ask again.
    func cancelPending() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !pending.isEmpty else { return }
        let all = pending
        pending.removeAll()
        for (key, p) in all {
            prompt.dismiss(key: key)
            for w in p.waiters.values { w(.cancelled) }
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
