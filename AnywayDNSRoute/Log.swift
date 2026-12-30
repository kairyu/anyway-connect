import Foundation
// ── Logging for anyway-dnsroute ──────────────────────────────────────────────
//
// The forwarder's stderr is the descriptor the wrapper inherited from openconnect,
// which the root helper opened on openconnect.log, so every line lands next to the
// wrapper's "[anyway-route]" lines. Same timestamp format as the helper's logStamp,
// so the two interleave readably.
//
// A separate file (not main.swift) so the test harness can compile everything except
// the entry point and swap the sink for a collector.
enum DNSRouteLog {
    /// Replaced by the harness. Called from any queue.
    nonisolated(unsafe) static var sink: (String) -> Void = { line in
        FileHandle.standardError.write(Data(line.utf8))
    }

    static func stamp() -> String {
        var now = time(nil)
        var parts = tm()
        localtime_r(&now, &parts)
        // 19 characters plus the NUL.
        var buf = [CChar](repeating: 0, count: 20)
        guard strftime(&buf, 20, "%Y-%m-%d %H:%M:%S", &parts) == 19 else { return "" }
        return String(cString: buf)
    }
}

func dnsLog(_ message: String) {
    DNSRouteLog.sink("[\(DNSRouteLog.stamp())] [anyway-dns] \(message)\n")
}
