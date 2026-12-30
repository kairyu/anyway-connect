import Foundation
// ── The privileged helper's log ──────────────────────────────────────────────
//
// /var/log/anyway-connect-helper.log (root:wheel 0644) is the daemon's stderr. The
// daemon rotates it at the start of each tunnel session (PrivilegedFile.rotateLog): the
// last two sessions' files are kept as .1 and .2, and the current file holds this
// session, or the last one while disconnected, plus what the daemon logged outside a
// session since then ("listening on", refusals). The app never writes to them. The
// Connection log (openconnect.log) follows the same pattern, rotated by the app
// (SessionLog below). The Status window's Logs tab and get_logs show any of the three
// files of either log, each read through the last `maxReadBytes` only.
enum HelperLog {
    static let url = URL(fileURLWithPath: "/var/log/anyway-connect-helper.log")
    static func previous(of url: URL) -> URL { URL(fileURLWithPath: url.path + ".1") }
    /// How much of the end of a file is read at most.
    static let maxReadBytes = 1024 * 1024
    /// The lines in the last `maxBytes` of the file, without the one the bound cut into;
    /// nil when it can't be opened.
    static func tailLines(url: URL, maxBytes: Int = maxReadBytes) -> [String]? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        var data = Data()
        if start > 0 {
            // One byte before the bound, to tell whether its first line is whole.
            try? fh.seek(toOffset: start - 1)
            data = (try? fh.read(upToCount: maxBytes + 1)) ?? Data()
            guard let nl = data.firstIndex(of: 0x0A) else { return [] }
            data = data[data.index(after: nl)...]
        } else {
            try? fh.seek(toOffset: 0)
            data = (try? fh.read(upToCount: maxBytes)) ?? Data()
        }
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }
    static let noFileText = "(no privileged helper log)"
    static let noPreviousText = "(no previous helper session)"
    static let emptyText = "(the privileged helper log is empty)"
    /// What the Status window shows for a read of the current (`previous` false) or the
    /// previous session's file.
    static func displayText(_ lines: [String]?, previous: Bool) -> String {
        guard let lines else { return previous ? noPreviousText : noFileText }
        return lines.isEmpty ? emptyText : lines.joined(separator: "\n") + "\n"
    }
}

// ── Per-session log files, for both logs ─────────────────────────────────────
//
// Each log keeps the current file plus .1 and .2, the two sessions before. The daemon
// rotates the helper log; the app rotates openconnect.log at the start of each connect
// (VPNRunner), by renaming, with the old file's mode, and writes a header as the new
// file's first line:
//   [2026-12-29 02:42:10] [anyway] session start 2026-12-28T17:42:10Z mode=include endpoint=vpn.example.com name=Office
// A session's start is that header (Connection) or the daemon's first "tunnel started"
// line (Privileged helper); else the file's first timestamped line; else its mtime.
// Foundation only: the MCP host and the unit harness use it as the app does.

/// The Logs tab's Type and get_logs' `source`.
enum LogType: String, CaseIterable {
    case connection, helper
    var title: String { self == .connection ? "Connection" : "Privileged helper" }
}

/// One of a log's files.
struct LogSessionInfo: Equatable {
    /// 0 for the current file, 1 and 2 for the sessions before.
    let index: Int
    let url: URL
    let start: Date?
    let startSource: StartSource
    /// The endpoint the header names (Connection only): its label, else its host.
    let endpoint: String?
    enum StartSource: String {
        /// The Connection header, or the helper's "tunnel started" line.
        case header
        case firstLine = "first_line"
        case modified
        case none
    }
}

enum SessionLog {
    /// Previous sessions kept: .1 and .2.
    static let keep = 2
    static let headerMarker = "[anyway] session start "
    /// How much of a file's head is read to find its start.
    static let headBytes = 64 * 1024

    static func url(_ base: URL, index: Int) -> URL {
        index == 0 ? base : URL(fileURLWithPath: base.path + ".\(index)")
    }

    // MARK: Rotation

    /// Starts a new session's file: unlink .keep, rename each .n to .n+1, the current
    /// file to .1, then create an empty current file with the old file's mode (0644 when
    /// there was none). A missing file in the chain is skipped. A symlink or anything but
    /// a regular file at the current path is refused before anything is renamed. Returns
    /// nil, or why it didn't rotate; the caller still needs an empty current file then.
    static func rotate(_ base: URL, keep: Int = keep) -> String? {
        let path = base.path
        var st = stat()
        var mode: mode_t = 0o644
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFREG else { return "\(path) is not a regular file" }
            mode = st.st_mode & 0o7777
            let last = url(base, index: keep).path
            if unlink(last) != 0, errno != ENOENT { return "couldn't remove \(last): \(String(cString: strerror(errno)))" }
            var n = keep - 1
            while n >= 1 {
                let from = url(base, index: n).path
                if rename(from, url(base, index: n + 1).path) != 0, errno != ENOENT {
                    return "couldn't rename \(from): \(String(cString: strerror(errno)))"
                }
                n -= 1
            }
            if rename(path, url(base, index: 1).path) != 0 {
                return "couldn't rename \(path): \(String(cString: strerror(errno)))"
            }
        } else if errno != ENOENT {
            return "couldn't read \(path): \(String(cString: strerror(errno)))"
        }
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
        guard fd >= 0 else { return "couldn't create \(path): \(String(cString: strerror(errno)))" }
        // The umask may have narrowed it.
        fchmod(fd, mode)
        close(fd)
        return nil
    }

    // MARK: Session start

    /// The Connection header's text, without the line stamp appendLog adds.
    static func header(start: Date, mode: String, host: String, name: String) -> String {
        var h = headerMarker + iso(start) + " mode=\(mode) endpoint=\(host)"
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty, n != host { h += " name=\(n.replacingOccurrences(of: "\n", with: " "))" }
        return h
    }

    /// The start and endpoint a Connection header line names; nil for any other line.
    static func parseHeader(_ line: String) -> (start: Date, endpoint: String?)? {
        guard let r = line.range(of: headerMarker) else { return nil }
        let rest = line[r.upperBound...]
        let fields = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let first = fields.first, let start = parseISO(String(first)) else { return nil }
        var endpoint: String?
        if let e = rest.range(of: " endpoint=") {
            let after = rest[e.upperBound...]
            if let n = after.range(of: " name=") {
                let name = after[n.upperBound...].trimmingCharacters(in: .whitespaces)
                endpoint = name.isEmpty ? String(after[..<n.lowerBound]) : name
            } else {
                endpoint = after.split(separator: " ").first.map(String.init)
            }
        }
        return (start, endpoint?.isEmpty == true ? nil : endpoint)
    }

    /// The time of a line starting "[yyyy-MM-dd HH:mm:ss]" (local time, as both logs
    /// stamp them); nil for any other line.
    static func parseStamp(_ line: String, timeZone: TimeZone = .current) -> Date? {
        guard line.hasPrefix("["), line.count >= 21 else { return nil }
        let i = line.index(line.startIndex, offsetBy: 20)
        guard line[i] == "]" else { return nil }
        let text = String(line[line.index(after: line.startIndex)..<i])
        return DateFormatterCache.shared.formatter("stamp|\(timeZone.identifier)") {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = timeZone
            f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return f
        }.date(from: text)
    }

    /// The helper's session line: "[stamp] [anyway-helper] tunnel started …".
    static func isHelperStart(_ line: String) -> Bool {
        line.contains("] [anyway-helper] tunnel started")
    }

    /// The file's first lines, from its first `headBytes`; nil when it can't be read.
    static func headLines(_ url: URL) -> [String]? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        let data = (try? fh.read(upToCount: headBytes)) ?? Data()
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        // The last line may be cut by the bound, or empty after the final newline.
        if data.count >= headBytes || lines.last == "" { lines.removeLast() }
        return lines
    }

    /// A session file's start: the header, the first stamped line, then the mtime. nil
    /// when the file doesn't exist.
    static func info(_ type: LogType, base: URL, index: Int, timeZone: TimeZone = .current) -> LogSessionInfo? {
        let u = url(base, index: index)
        guard let lines = headLines(u) else { return nil }
        for line in lines {
            if type == .connection, let h = parseHeader(line) {
                return LogSessionInfo(index: index, url: u, start: h.start, startSource: .header, endpoint: h.endpoint)
            }
            if type == .helper, isHelperStart(line), let d = parseStamp(line, timeZone: timeZone) {
                return LogSessionInfo(index: index, url: u, start: d, startSource: .header, endpoint: nil)
            }
        }
        if let d = lines.lazy.compactMap({ parseStamp($0, timeZone: timeZone) }).first {
            return LogSessionInfo(index: index, url: u, start: d, startSource: .firstLine, endpoint: nil)
        }
        if let m = (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date {
            return LogSessionInfo(index: index, url: u, start: m, startSource: .modified, endpoint: nil)
        }
        return LogSessionInfo(index: index, url: u, start: nil, startSource: .none, endpoint: nil)
    }

    /// The current file (listed even when missing) and the previous ones that exist,
    /// newest first.
    static func sessions(_ type: LogType, base: URL, timeZone: TimeZone = .current) -> [LogSessionInfo] {
        let current = info(type, base: base, index: 0, timeZone: timeZone)
            ?? LogSessionInfo(index: 0, url: base, start: nil, startSource: .none, endpoint: nil)
        return [current] + (1...keep).compactMap { info(type, base: base, index: $0, timeZone: timeZone) }
    }

    /// The pop-up's title: the start as "Dec 29 02:42" ("Dec 29 2025 02:42" in another
    /// year) and the endpoint where known, with " (Current)" after the current file's.
    /// The current file's start counts only from its header or a stamped line (its
    /// mtime is its last write): without one it reads "Current".
    /// `withEndpoint: false` leaves the endpoint out, for the Logs sidebar, which shows it
    /// in the row's tooltip instead (`tooltip(_:)`).
    static func label(_ s: LogSessionInfo, now: Date = Date(), calendar: Calendar = .current,
                      withEndpoint: Bool = true) -> String {
        let ep = withEndpoint ? s.endpoint : nil
        if s.index == 0 {
            guard let d = s.start, s.startSource == .header || s.startSource == .firstLine else { return "Current" }
            return startText(d, endpoint: ep, now: now, calendar: calendar) + " (Current)"
        }
        guard let d = s.start else { return "Session \(s.index)" }
        return startText(d, endpoint: ep, now: now, calendar: calendar)
    }

    /// A sidebar row's tooltip: the full start time and, where known, the endpoint.
    static func tooltip(_ s: LogSessionInfo, fullTime: (Date) -> String) -> String? {
        let parts = [s.start.map { "Started " + fullTime($0) }, s.endpoint].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func startText(_ d: Date, endpoint: String?, now: Date, calendar: Calendar) -> String {
        let format = calendar.component(.year, from: d) == calendar.component(.year, from: now)
            ? "MMM d HH:mm" : "MMM d yyyy HH:mm"
        let text = DateFormatterCache.shared.formatter(
            "label|\(format)|\(calendar.identifier)|\(calendar.timeZone.identifier)") {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            f.dateFormat = format
            return f
        }.string(from: d)
        return endpoint.map { text + " · " + $0 } ?? text
    }

    /// get_logs' `session`: "current", "1", "2", or a start time in ISO 8601, which picks
    /// the existing session whose start is that second. A numbered session is returned
    /// even when its file is missing, so the caller can say so; nil for a time no
    /// session started at.
    static func find(_ session: String, type: LogType, base: URL) -> LogSessionInfo? {
        if session == "current" {
            return info(type, base: base, index: 0)
                ?? LogSessionInfo(index: 0, url: base, start: nil, startSource: .none, endpoint: nil)
        }
        if let n = Int(session), (1...keep).contains(n) {
            return info(type, base: base, index: n)
                ?? LogSessionInfo(index: n, url: url(base, index: n), start: nil, startSource: .none, endpoint: nil)
        }
        guard let want = parseISO(session) else { return nil }
        return sessions(type, base: base).first {
            $0.start.map { Int($0.timeIntervalSince1970) == Int(want.timeIntervalSince1970) } == true
        }
    }

    /// ISO8601DateFormatter is thread-safe, so one serves every caller.
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func iso(_ d: Date) -> String { isoFormatter.string(from: d) }

    static func parseISO(_ s: String) -> Date? { isoFormatter.date(from: s) }
}

/// One DateFormatter per format (and locale, calendar and time zone), built on first use:
/// the Routes table formats two times per row on every reload. DateFormatter is safe to
/// share across threads since macOS 10.9; the lock guards the dictionary.
final class DateFormatterCache {
    static let shared = DateFormatterCache()
    private var formatters: [String: DateFormatter] = [:]
    private let lock = NSLock()
    /// How many formatters have been built, for the tests.
    var count: Int { lock.lock(); defer { lock.unlock() }; return formatters.count }
    func formatter(_ key: String, make: () -> DateFormatter) -> DateFormatter {
        lock.lock(); defer { lock.unlock() }
        if let f = formatters[key] { return f }
        let f = make()
        formatters[key] = f
        return f
    }
}
