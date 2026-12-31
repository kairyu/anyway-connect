import AppKit
import Foundation

// ── MCPAppControl for the real app ───────────────────────────────────────────
//
// A thin adapter: every action is a one-line call into the function the menu uses,
// so busy guards, watchdogs, public-IP handling and notifications are exactly the
// menu's. The decisions (which endpoint, busy, already connected) are made in
// MCPServer, which the end-to-end test runs against a stub of this protocol.

extension AppDelegate: MCPAppControl {
    var mcpSnapshot: MCPSnapshot {
        let cfg = ConfigStore.shared.config
        let active = ConfigStore.shared.activeProfile
        let profiles = cfg.profiles.map { p in
            MCPSnapshot.Profile(id: p.id, name: p.name, endpoints: p.endpoints.map {
                MCPSnapshot.Endpoint(key: $0.key, label: $0.label, host: $0.host, favorite: $0.favorite)
            })
        }
        let activeIndex = active.flatMap { a in cfg.profiles.firstIndex { $0.id == a.id } }

        let phase: MCPSnapshot.Phase
        switch stateForIcon() {
        case .disconnected:  phase = .disconnected
        case .connecting:    phase = .connecting
        case .connected:     phase = .connected
        case .disconnecting: phase = .disconnecting
        }
        var connectedKey: String?, connectedHost: String?
        if case let .connected(key, host) = state { connectedKey = key; connectedHost = host }

        let ip: MCPSnapshot.PublicIP
        if !publicIP.isShown { ip = .off }
        else if let info = publicIP.info { ip = .known(ip: info.ip, country: info.country) }
        else if publicIP.failed { ip = .unavailable }
        else { ip = .checking }
        // Both sides with split routing, as the menu shows them.
        var both: MCPSnapshot.PublicIPs?
        if publicIP.isShown, let r = publicIP.reading, let d = r.direct, let v = r.vpn {
            func side(_ s: PublicIPReading.Side, _ path: PublicIPPath) -> MCPSnapshot.PublicIP {
                switch s {
                case .known(let i): return .known(ip: i.ip, country: i.country)
                case .unavailable: return .unavailable
                case .notMeasured: return .notMeasured(reason: PublicIPReading.notMeasuredReason(path))
                }
            }
            both = .init(direct: side(d, .direct), vpn: side(v, .vpn))
        }

        let info = Bundle.main.infoDictionary ?? [:]
        return MCPSnapshot(
            phase: phase, busy: busy,
            connectedKey: connectedKey, connectedHost: connectedHost,
            connectingKey: connectingKey,
            profiles: profiles, activeProfileIndex: activeIndex,
            publicIP: ip,
            appVersion: info["CFBundleShortVersionString"] as? String ?? "0.0.0",
            appBuild: info["CFBundleVersion"] as? String ?? "0",
            publicIPs: both)
    }

    var mcpPrivilegedRoute: PrivilegedRoute { GeneralPane.currentPrivilegedRoute() }

    func mcpRequestConnect(key: String) { requestConnect(key) }
    func mcpRequestDisconnect() { disconnectMenu() }
    func mcpSwitchProfile(id: String) { activateProfile(id) }
    func mcpRefreshStatus() { doRefresh() }
    var mcpPublicIPInFlight: Bool { publicIP.inFlight }
    var mcpLogURL: URL { VPNRunner.shared.logFile }
    var mcpHelperLogURL: URL { HelperLog.url }

    func mcpRouting(profileID: String) -> MCPRoutingSettings? {
        ConfigStore.shared.config.profiles.first { $0.id == profileID }?.lanAccess.mcpRouting
    }

    /// The save Settings ▸ Profiles ▸ Routing makes: ConfigStore.update, whose change
    /// notification restarts the live-update debounce (configDidChange) and updates
    /// the open Profiles pane, then the same refresh() its notifyAppDelegate() does.
    func mcpSaveRouting(profileID: String, _ settings: MCPRoutingSettings) -> Bool {
        guard ConfigStore.shared.config.profiles.contains(where: { $0.id == profileID }) else { return false }
        ConfigStore.shared.update { c in
            guard let i = c.profiles.firstIndex(where: { $0.id == profileID }) else { return }
            c.profiles[i].lanAccess.applyMCPRouting(settings)
        }
        refresh()
        return true
    }

    var mcpLiveStatus: MCPLiveStatus {
        var connected = false
        if case .connected = state { connected = true }
        return liveLog.status(connected: connected, busy: busy)
    }

    var mcpServerRoutes: MCPServerRoutes? {
        guard case .connected = state,
              let r = ServerRoutes.loadServerRoutes(), splitSessionIsLive(r.session.vpnpid) else { return nil }
        return MCPServerRoutes(r)
    }
    func mcpSessionRoutes(profileID: String) -> [MCPSessionRoute]? {
        sessionRouteRows(profileID: profileID)?.map(MCPSessionRoute.init)
    }
    func mcpRouteCheckLive(profileID: String) -> MCPRouteCheckLive? {
        guard let rows = mcpSessionRoutes(profileID: profileID), let s = routingInputs?.session else { return nil }
        return MCPRouteCheckLive(tundev: s.tundev, mode: routingInputs?.record?.mode ?? s.mode, rows: rows)
    }
    func mcpKernelRoutes() -> [MCPKernelRoute]? {
        KernelRoutes.read()?.map { MCPKernelRoute(destination: $0.destination, netif: $0.netif, scoped: $0.isScoped) }
    }
    func mcpResolve(_ host: String) -> Result<[String], ResolveError> { HostResolver.ipv4(host) }
}
