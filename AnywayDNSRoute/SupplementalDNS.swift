import Foundation
import SystemConfiguration
// ── The dynamic store: physical DNS in, the supplemental entry out ───────────

/// The physical network's DNS servers, read from the dynamic store whenever they are
/// needed rather than captured by the wrapper before the tunnel came up. No mode
/// writes that service's DNS any more (Include hides INTERNAL_IP4_DNS from
/// vpnc-script; Exclude only has vpnc-script's prepend for a split-include server,
/// which the vpn_dns filter removes), so this gives the pre-tunnel set, and it also
/// works on a reconnect after a network change.
enum PhysicalDNS {
    static func discover(physIF: String, excluding vpnDNS: [String]) -> [String] {
        guard let store = SCDynamicStoreCreate(nil, "anyway-dnsroute" as CFString, nil, nil) else { return [] }
        let pattern = "State:/Network/Service/[^/]+/IPv4" as CFString
        guard let keys = SCDynamicStoreCopyKeyList(store, pattern) as? [String] else { return [] }
        // Sorted, so two services on one interface always give the same answer.
        for key in keys.sorted() {
            guard let v = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                  v["InterfaceName"] as? String == physIF else { continue }
            let parts = key.split(separator: "/")
            guard parts.count == 5 else { continue }
            let id = parts[3]
            // Setup: holds manually configured DNS, which wins; State: what DHCP gave.
            let servers = addresses(store, "Setup:/Network/Service/\(id)/DNS")
                ?? addresses(store, "State:/Network/Service/\(id)/DNS") ?? []
            var out: [String] = []
            for s in servers where PrivilegedValidation.isValidIPv4(s) && !vpnDNS.contains(s) && !out.contains(s) {
                out.append(s)
                if out.count == 3 { break }
            }
            return out
        }
        return []
    }

    private static func addresses(_ store: SCDynamicStore, _ key: String) -> [String]? {
        guard let v = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
              let a = v["ServerAddresses"] as? [String], !a.isEmpty else { return nil }
        return a
    }
}

/// State:/Network/Service/anyway-dnsroute/DNS, which sends the listed domains to the
/// forwarder. A temporary value: configd removes it when this session ends, so the
/// entry dies with the process even on SIGKILL and a listed domain can't stay pointed
/// at a dead listener. The session (`store`) therefore lives as long as the process.
///
/// Order 100 beats vpnc-script's entry for the same domain (104000 in live check 1);
/// NoSearch keeps the listed domains out of the search list. Setting the key does not
/// reliably flush mDNSResponder's cache (a newly listed name was still answered from
/// it, unrouted, for up to 2 min in the live run), so the owner flushes explicitly
/// after publishing (DNSCacheFlush.swift).
final class SupplementalDNS {
    static let key = "State:/Network/Service/anyway-dnsroute/DNS"
    private let store: SCDynamicStore

    init?() {
        guard let s = SCDynamicStoreCreate(nil, "anyway-dnsroute" as CFString, nil, nil) else { return nil }
        store = s
    }

    func publish(domains: [String], port: UInt16) -> Bool {
        var v: [String: Any] = [
            "ServerAddresses": ["127.0.0.1"],
            "SupplementalMatchDomains": domains,
            "SupplementalMatchOrders": domains.map { _ in 100 },
            "SupplementalMatchDomainsNoSearch": 1,
        ]
        if port != 53 { v["ServerPort"] = Int(port) }
        if SCDynamicStoreAddTemporaryValue(store, Self.key as CFString, v as CFDictionary) { return true }
        // Add refuses an existing key. One left by anything but a live session of ours
        // is stale by definition (the single-instance step has already ended the old
        // forwarder), so replace it once.
        SCDynamicStoreRemoveValue(store, Self.key as CFString)
        return SCDynamicStoreAddTemporaryValue(store, Self.key as CFString, v as CFDictionary)
    }

    func remove() {
        SCDynamicStoreRemoveValue(store, Self.key as CFString)
    }

    static func lastError() -> String { String(cString: SCErrorString(SCError())) }
}
