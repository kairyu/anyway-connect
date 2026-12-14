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

        let info = Bundle.main.infoDictionary ?? [:]
        return MCPSnapshot(
            phase: phase, busy: busy,
            connectedKey: connectedKey, connectedHost: connectedHost,
            connectingKey: connectingKey,
            profiles: profiles, activeProfileIndex: activeIndex,
            publicIP: ip,
            appVersion: info["CFBundleShortVersionString"] as? String ?? "0.0.0",
            appBuild: info["CFBundleVersion"] as? String ?? "0")
    }

    var mcpPrivilegedRoute: PrivilegedRoute { GeneralPane.currentPrivilegedRoute() }

    func mcpRequestConnect(key: String) { requestConnect(key) }
    func mcpRequestDisconnect() { disconnectMenu() }
    func mcpSwitchProfile(id: String) { activateProfile(id) }
    func mcpRefreshStatus() { doRefresh() }
    var mcpPublicIPInFlight: Bool { publicIP.inFlight }
    var mcpLogURL: URL { VPNRunner.shared.logFile }
}
