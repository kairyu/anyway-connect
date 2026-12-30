import Foundation

// ── Tunnel log, redacted, for the get_logs tool ──────────────────────────────
//
// What openconnect.log can contain (VPNRunner, the daemon, route-wrapper.sh,
// anyway-root-helper.sh): [anyway] lines with endpoint keys and hosts, HOST=,
// RESOLVE=, FINGERPRINT=present|- and COOKIE=<N bytes> (the app logs only the
// cookie's length); candidate node IPs and exception routes; openconnect phase-2
// output; [anyway-route] lines; root-helper and sudo messages. Phase-1 output, which
// carries the cookie, is captured in memory and never written there.
//
// Every line is still treated as though it could hold a secret — a future -v, a
// gateway banner, a pasted URL — and redaction runs here, in the app, so a secret
// never crosses the socket. Internal hosts and addresses are kept: the Status window's
// Logs tab already shows them, and they are what makes the log useful.

enum MCPLogRedactor {
    /// How much of the end of the file is read at most.
    static let maxReadBytes = 512 * 1024
    /// Per-line cap, in UTF-8 bytes, after redaction.
    static let maxLineBytes = 1000
    /// Budget for all returned lines, as JSON-encoded strings.
    static let maxTotalBytes = 512 * 1024

    private static func rx(_ p: String) -> NSRegularExpression {
        // The patterns are literals below; a typo is a programming error caught by the
        // unit harness, not something input can trigger.
        (try? NSRegularExpression(pattern: p)) ?? NSRegularExpression()
    }

    /// Rules 1–6, applied in order. Each counts its matches.
    private static let rules: [(NSRegularExpression, String)] = [
        // 1. Cookie headers, whole value to end of line. The header name survives.
        (rx(#"(?i)\b((?:set-)?cookie)\s*:.*$"#), "$1: <redacted>"),
        // 2. Authorization headers and bearer tokens.
        (rx(#"(?i)\b((?:proxy-)?authorization)\s*:.*$"#), "$1: <redacted>"),
        (rx(#"(?i)\bbearer\s+\S+"#), "Bearer <redacted>"),
        // 3. COOKIE=… always to end of line, so a quoted value with spaces and ';' goes
        //    whole. Only the app's own length marker, COOKIE=<N bytes>, is kept.
        (rx(#"(?i)\bcookie\s*=\s*(?!<\d+ bytes>(?:\s|$)).*$"#), "COOKIE=<redacted>"),
        // 4. Named session values.
        (rx(#"(?i)\b(webvpn\w*|strapkey|dsid|dssignin\w*|svpncookie|mrhsession|f5_st|authcookie|portal-\w*cookie|prelogin-cookie|samlresponse|samlrequest|relaystate|session[-_]?token|access_token|id_token|refresh_token|password|passwd|secret)\s*[=:]\s*[^;&\s'"]+"#),
         "$1=<redacted>"),
        // 5. Any URL query string.
        (rx(#"(https?://[^\s?#]+)\?\S*"#), "$1?<redacted>"),
        // 6. Long base64url or hex runs. Also hides long fingerprints, an accepted loss.
        (rx(#"[A-Za-z0-9_-]{40,}"#), "<redacted-token>"),
    ]

    /// Redact one line. Returns the line and how many matches were replaced.
    static func redact(_ line: String) -> (String, Int) {
        var s = line
        var count = 0
        for (re, template) in rules {
            let range = NSRange(s.startIndex..., in: s)
            let n = re.numberOfMatches(in: s, range: range)
            guard n > 0 else { continue }
            count += n
            s = re.stringByReplacingMatches(in: s, range: range, withTemplate: template)
        }
        // 7. Control characters, tab excepted.
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter {
            !($0.value < 0x20 && $0.value != 0x09) && $0.value != 0x7F
        }))
        return (s, count)
    }

    /// Cut to `maxLineBytes` UTF-8 bytes on a Unicode scalar boundary, adding "…".
    static func capLine(_ s: String) -> String {
        guard s.utf8.count > maxLineBytes else { return s }
        let budget = maxLineBytes - "…".utf8.count
        var out = String.UnicodeScalarView()
        var used = 0
        for u in s.unicodeScalars {
            let w = String(u).utf8.count
            if used + w > budget { break }
            out.append(u)
            used += w
        }
        return String(out) + "…"
    }

    static func jsonSize(_ s: String) -> Int {
        (try? JSONSerialization.data(withJSONObject: s, options: [.fragmentsAllowed, .withoutEscapingSlashes]))?.count
            ?? s.utf8.count * 6
    }

    /// Redact, cap and budget the last `want` lines of `raw`.
    static func shape(_ raw: [String], want: Int) -> [String: Any] {
        let tail = raw.suffix(want)
        var redactions = 0
        var kept: [String] = []
        var total = 0
        var truncated = false
        for line in tail.reversed() {
            let (r, n) = redact(line)
            let capped = capLine(r)
            let size = jsonSize(capped)
            if total + size > maxTotalBytes { truncated = true; break }
            total += size
            redactions += n
            kept.append(capped)
        }
        kept.reverse()
        return ["lines": kept, "returned": kept.count, "redactions": redactions, "truncated": truncated]
    }

    /// The get_logs result for the file at `url`.
    static func tail(url: URL, lines want: Int) -> [String: Any] {
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            return ["lines": [String](), "returned": 0, "redactions": 0, "truncated": false,
                    "message": "No tunnel log yet"]
        }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        let start = size > UInt64(maxReadBytes) ? size - UInt64(maxReadBytes) : 0
        try? fh.seek(toOffset: start)
        let data = (try? fh.readToEnd()) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        if start > 0, let nl = text.unicodeScalars.firstIndex(of: "\n") {
            // The first line was cut by the seek.
            text = String(text.unicodeScalars[text.unicodeScalars.index(after: nl)...])
        }
        var raw = text.components(separatedBy: "\n")
        if raw.last == "" { raw.removeLast() }
        return shape(raw, want: want)
    }
    /// The get_logs {source: "helper"} result for one session file (MCPServer.logResult): the helper log's
    /// current or previous session file, read through HelperLog's byte bound, then
    /// redacted and capped as above.
    static func helperTail(url: URL, previous: Bool, lines want: Int) -> [String: Any] {
        let read = HelperLog.tailLines(url: url)
        var r = shape(read ?? [], want: want)
        r["source"] = previous ? "helper_previous" : "helper"
        if read == nil {
            r["message"] = previous ? "No previous privileged helper session" : "No privileged helper log"
        } else if read?.isEmpty == true {
            r["message"] = "The privileged helper log is empty"
        }
        return r
    }
}
