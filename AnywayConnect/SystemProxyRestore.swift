import Foundation
import Security
import SystemConfiguration

// ── Putting back the old "System proxy" setting, once ────────────────────────
//
// Earlier builds had an opt-in "Use for this Mac's automatic proxy configuration"
// checkbox on the Proxy tab. It pointed the primary network service's automatic proxy
// configuration at the proxy's PAC URL, and saved the values it replaced under the
// UserDefaults key SystemProxyRestore. The PAC file and the checkbox are gone, so a
// Mac that still has that saved state gets its own values back at the next launch,
// exactly as unticking the checkbox did: behind macOS's administrator prompt
// (system.services.systemconfiguration.network), touching only the two PAC keys, on
// every service it was applied to. Then the state is deleted.
//
// Nothing saved: no prompt, nothing done. The prompt cancelled, or the write failed:
// the state is kept, so the next launch tries again, and the app says why in a
// notification.
enum SystemProxyRestore {
    /// service ID -> ["enable": Int?, "url": String?, "name": String], the values from
    /// before the old checkbox was ticked.
    static let restoreKey = "SystemProxyRestore"

    enum Failure: Error {
        /// The user dismissed the administrator prompt.
        case cancelled
        case failed(String)
    }

    enum Outcome: Equatable {
        /// Nothing was saved: nothing asked, nothing done.
        case nothingSaved
        case restored
        /// Kept for the next launch, with the reason.
        case kept(String)
    }

    /// Run once at launch, off the main thread (the prompt blocks its caller).
    /// `restore` is the test seam; the app passes the real one.
    static func run(defaults: UserDefaults = .standard,
                    restore: ([String: Any]) throws -> Void = restoreSaved) -> Outcome {
        guard let saved = defaults.dictionary(forKey: restoreKey) else { return .nothingSaved }
        guard !saved.isEmpty else {
            defaults.removeObject(forKey: restoreKey)
            return .nothingSaved
        }
        do {
            try restore(saved)
        } catch Failure.cancelled {
            return .kept("the administrator prompt was cancelled")
        } catch Failure.failed(let message) {
            return .kept(message)
        } catch {
            return .kept(error.localizedDescription)
        }
        defaults.removeObject(forKey: restoreKey)
        return .restored
    }

    /// The notification for a kept state.
    static func keptText(_ reason: String) -> String {
        "Your Mac's proxy settings still point at AnywayConnect's old PAC file, because "
            + reason + ". AnywayConnect will ask again at the next launch."
    }

    /// Put back the saved values on every service they came from.
    static func restoreSaved(_ saved: [String: Any]) throws {
        let (prefs, auth) = try open()
        defer { AuthorizationFree(auth, []) }
        guard SCPreferencesLock(prefs, true) else { throw scFailure("lock the network settings") }
        defer { SCPreferencesUnlock(prefs) }
        for (serviceID, value) in saved {
            let previous = value as? [String: Any] ?? [:]
            // A service deleted since has nothing to restore.
            guard let proto = proxies(prefs, serviceID) else { continue }
            var config = (SCNetworkProtocolGetConfiguration(proto) as? [String: Any]) ?? [:]
            config[kSCPropNetProxiesProxyAutoConfigEnable as String] =
                (previous["enable"] as? Int).map { NSNumber(value: $0) }
            config[kSCPropNetProxiesProxyAutoConfigURLString as String] = previous["url"] as? String
            try write(prefs, proto, config)
        }
    }

    // ── Helpers ──────────────────────────────────────────────────────────────

    /// The administrator prompt, then preferences that carry its authorization.
    private static func open() throws -> (SCPreferences, AuthorizationRef) {
        var auth: AuthorizationRef?
        let flags: AuthorizationFlags = [.interactionAllowed, .extendRights, .preAuthorize]
        let status: OSStatus = "system.services.systemconfiguration.network".withCString { right in
            var item = AuthorizationItem(name: right, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { items in
                var rights = AuthorizationRights(count: 1, items: items)
                return AuthorizationCreate(&rights, nil, flags, &auth)
            }
        }
        if status == errAuthorizationCanceled { throw Failure.cancelled }
        guard status == errAuthorizationSuccess, let auth else {
            let text = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
            throw Failure.failed("authorization failed: \(text)")
        }
        guard let prefs = SCPreferencesCreateWithAuthorization(nil, "AnywayConnect" as CFString, nil, auth) else {
            AuthorizationFree(auth, [])
            throw scFailure("open the network settings")
        }
        return (prefs, auth)
    }

    private static func proxies(_ prefs: SCPreferences, _ serviceID: String) -> SCNetworkProtocol? {
        guard let service = SCNetworkServiceCopy(prefs, serviceID as CFString) else { return nil }
        return SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies)
    }

    private static func write(_ prefs: SCPreferences, _ proto: SCNetworkProtocol, _ config: [String: Any]) throws {
        guard SCNetworkProtocolSetConfiguration(proto, config as CFDictionary) else {
            throw scFailure("change the proxy settings")
        }
        guard SCPreferencesCommitChanges(prefs) else { throw scFailure("save the network settings") }
        guard SCPreferencesApplyChanges(prefs) else { throw scFailure("apply the network settings") }
    }

    private static func scFailure(_ what: String) -> Failure {
        let reason = String(cString: SCErrorString(SCError()))
        NSLog("AnywayConnect: system proxy restore: couldn't \(what): \(reason)")
        return .failed("the settings couldn't be changed (\(what): \(reason))")
    }
}
