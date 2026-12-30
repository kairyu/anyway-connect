import AppKit

// ── Routing sheets ───────────────────────────────────────────────────────────
//
// What is left of the sheets Profiles ▸ Routing used to open. The Local VPN proxy's
// settings (status, its rules and the examples per tool) moved to their own tab, Profiles ▸ Proxy (ProxyTab.swift). What the server
// pushed for the session is the Status window's Server Routes tab (StatusWindow.swift,
// model in RoutingStatus.swift).

/// A pid the session file names is alive when signal 0 reaches it, or when it exists
/// but belongs to root (EPERM), which is how the app sees openconnect.
func splitSessionIsLive(_ pid: Int32) -> Bool {
    kill(pid, 0) == 0 || errno == EPERM
}
