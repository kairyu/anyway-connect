import Foundation

// ── MCP over stdio: the protocol engine ──────────────────────────────────────
//
// A small hand-written JSON-RPC 2.0 / MCP server, dual-era per the 2026-07-28
// specification (https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning,
// "Backward Compatibility with Initialization-Based Versions"):
//
//  - Modern, 2026-07-28: every request carries _meta protocolVersion and
//    clientCapabilities; server/discover, tools/list and tools/call are served
//    statelessly.
//  - Legacy, 2025-11-25 and 2025-06-18: initialize / notifications/initialized /
//    ping, then tools/list and tools/call (2025-11-25 basic/lifecycle).
//
// Pure: the IPC call to the app is injected, so the unit harness drives this without
// a socket. It holds the tool definitions and the one piece of session state, whether
// initialize has been seen.
//
// ERA ROUTING — the one rule, applied to every request after the JSON-RPC checks:
//
//   A request is MODERN if and only if `params` is an object, `params._meta` is an
//   object, and `params._meta` has the key "io.modelcontextprotocol/protocolVersion".
//   Everything else is LEGACY.
//
//   Modern: the version must be the string "2026-07-28" (a non-string is -32602; any
//   other string is -32022 listing the supported versions — the legacy ones are
//   reached through initialize). clientCapabilities must be an object (-32602).
//   Methods: server/discover, tools/list, tools/call; anything else, ping and
//   initialize included, is -32601. The legacy session flag is neither read nor
//   changed, so a modern request after initialize is still modern.
//
//   Legacy: initialize (allowed more than once, answered the same way each time; sets
//   the session flag); ping (answered with or without initialize); tools/list and
//   tools/call (need a prior initialize, else -32602); server/discover (-32602: it
//   needs the _meta version); anything else -32601. Other _meta keys — progressToken
//   above all — and a _meta that is not an object are ignored, so they never turn a
//   legacy request into a malformed modern one.

let kMCPModernVersion = "2026-07-28"
let kMCPLegacyVersions = ["2025-11-25", "2025-06-18"]
let kMCPSupportedVersions = [kMCPModernVersion] + kMCPLegacyVersions
let kMCPMetaVersionKey = "io.modelcontextprotocol/protocolVersion"
let kMCPMetaCapabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
let kMCPMetaServerInfoKey = "io.modelcontextprotocol/serverInfo"
/// stdin lines beyond this are refused with -32600.
let kMCPMaxLineBytes = 64 * 1024

/// What a tool call came back with.
enum MCPToolOutcome {
    case result([String: Any])
    /// An isError result with this text and no structuredContent.
    case toolError(String)
}

final class MCPCore {
    static let instructions =
        "Controls the AnywayConnect VPN menu-bar app on this Mac. connect starts a browser "
        + "sign-in (SSO) that the user completes; poll get_status until state is connected. "
        + "disconnect, and connect while connected, drop the current tunnel. connect only "
        + "reaches the active profile's endpoints; switch_profile changes the active profile "
        + "and leaves the tunnel alone. get_routing reads a profile's split-tunnel settings; "
        + "add_routing_entries, remove_routing_entries, set_routing_mode and set_local_vpn_proxy "
        + "change them as Settings does, and report whether the connected VPN took the change "
        + "(live_update). Only the list of a profile's current mode routes anything. To send a "
        + "host or network through the VPN: in include mode add it to the include list; in "
        + "exclude mode it already goes through the VPN unless an exclude entry covers it, so "
        + "remove that entry. To send it direct: in exclude mode add it to the exclude list; in "
        + "include mode remove the include entry that covers it. An entry covers a domain and "
        + "all its subdomains, with no exceptions inside it, so removing a broad entry changes "
        + "every host under it; tell the user when it does. Call get_routing first for the "
        + "mode and both lists, and check_route to see where one host goes now and why, "
        + "before and after a change. get_proxy_rules reads a profile's Local VPN proxy rules; add_proxy_rules, "
        + "remove_proxy_rules, move_proxy_rule and set_proxy_default_action change them, new "
        + "connections through the proxy follow the change at once, and these never touch the tunnel. AnywayConnect gives each app a permission level (Read only, Read "
        + "and change settings, Full control, or Custom per tool); each tool's category is in its "
        + "description. The first call asks the user to choose a level, and a call outside the "
        + "level asks again; if a tool reports that it is waiting for approval, ask the user to "
        + "answer the prompt in AnywayConnect, then retry. A permission error names the level needed."

    let serverInfo: [String: Any]
    private let ipc: (MCPCall) -> MCPToolOutcome
    private let log: (String) -> Void
    private(set) var sawInitialize = false

    init(version: String, ipc: @escaping (MCPCall) -> MCPToolOutcome,
         log: @escaping (String) -> Void = { _ in }) {
        serverInfo = ["name": "anyway-connect", "title": "AnywayConnect", "version": version]
        self.ipc = ipc
        self.log = log
    }

    // MARK: - Dispatch

    /// One stdin line in, zero or one stdout lines out.
    func handle(line: Data) -> [Data] {
        // 0. Size, checked here too so the engine is safe on its own.
        if line.count > kMCPMaxLineBytes {
            return [error(nil, -32600, "Message exceeds \(kMCPMaxLineBytes) bytes")]
        }
        // 1. Not JSON.
        guard let parsed = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed]) else {
            log("parse error")
            return [error(nil, -32700, "Parse error")]
        }
        // 2. Not an object (a batch array included; batches were removed in 2025-06-18).
        guard let msg = parsed as? [String: Any] else {
            log("not an object")
            return [error(nil, -32600, "Invalid Request: expected a JSON object")]
        }
        // 3. A notification: never answered, whatever it holds.
        if msg["method"] != nil, msg["id"] == nil {
            if msg["method"] as? String != "notifications/initialized" {
                log("ignored notification \(msg["method"] as? String ?? "?")")
            }
            return []
        }
        // 4. A response from the client. We send no requests, so it is unsolicited.
        if msg["id"] != nil, msg["method"] == nil, msg["result"] != nil || msg["error"] != nil {
            log("ignored client response")
            return []
        }
        // 5. Request shape.
        let id: Any? = msg["id"].flatMap { v -> Any? in
            if v is String { return v }
            return jsonInt(v) != nil ? v : nil
        }
        guard let id else {
            log("bad id")
            return [error(nil, -32600, "Invalid Request: id must be a string or an integer")]
        }
        guard msg["jsonrpc"] as? String == "2.0" else {
            return [error(id, -32600, "Invalid Request: jsonrpc must be \"2.0\"")]
        }
        guard let method = msg["method"] as? String else {
            return [error(id, -32600, "Invalid Request: method must be a string")]
        }
        var params: [String: Any] = [:]
        if let p = msg["params"] {
            guard let obj = p as? [String: Any] else {
                return [error(id, -32602, "Invalid params: params must be an object")]
            }
            params = obj
        }
        // 6. Era routing (see the rule at the top of this file), then the method.
        if let meta = params["_meta"] as? [String: Any], meta[kMCPMetaVersionKey] != nil {
            return [modern(id, method, params, meta)]
        }
        return [legacy(id, method, params)]
    }

    private func modern(_ id: Any, _ method: String, _ params: [String: Any],
                        _ meta: [String: Any]) -> Data {
        guard let version = meta[kMCPMetaVersionKey] as? String else {
            return error(id, -32602, "Invalid params: _meta \(kMCPMetaVersionKey) must be a string")
        }
        guard version == kMCPModernVersion else {
            return error(id, -32022, "Unsupported protocol version",
                         data: ["supported": kMCPSupportedVersions, "requested": version])
        }
        guard meta[kMCPMetaCapabilitiesKey] is [String: Any] else {
            return error(id, -32602, "Invalid params: _meta \(kMCPMetaCapabilitiesKey) is required and must be an object")
        }
        switch method {
        case "server/discover":
            return result(id, [
                "resultType": "complete",
                "supportedVersions": kMCPSupportedVersions,
                "capabilities": ["tools": [String: Any]()],
                "instructions": Self.instructions,
                "ttlMs": 3_600_000,
                "cacheScope": "private",
                "_meta": [kMCPMetaServerInfoKey: serverInfo],
            ])
        case "tools/list":
            return toolsList(id, params, modern: true)
        case "tools/call":
            return toolsCall(id, params, modern: true)
        default:
            return error(id, -32601, "Method not found: \(method)")
        }
    }

    private func legacy(_ id: Any, _ method: String, _ params: [String: Any]) -> Data {
        switch method {
        case "initialize":
            guard let requested = params["protocolVersion"] as? String else {
                return error(id, -32602, "Invalid params: protocolVersion must be a string")
            }
            sawInitialize = true
            // initialize selects legacy semantics, so a modern or unknown version is
            // answered with the newest legacy one.
            let chosen = kMCPLegacyVersions.contains(requested) ? requested : kMCPLegacyVersions[0]
            return result(id, [
                "protocolVersion": chosen,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": serverInfo,
                "instructions": Self.instructions,
            ])
        case "ping":
            return result(id, [:])
        case "tools/list", "tools/call":
            guard sawInitialize else {
                return error(id, -32602, "Send initialize first, or include _meta \(kMCPMetaVersionKey)")
            }
            return method == "tools/list" ? toolsList(id, params, modern: false)
                                          : toolsCall(id, params, modern: false)
        case "server/discover":
            return error(id, -32602, "Invalid params: server/discover requires _meta \(kMCPMetaVersionKey)")
        default:
            return error(id, -32601, "Method not found: \(method)")
        }
    }

    private func toolsList(_ id: Any, _ params: [String: Any], modern: Bool) -> Data {
        if params["cursor"] != nil {
            return error(id, -32602, "Invalid params: no cursors are issued")
        }
        var r: [String: Any] = ["tools": Self.tools]
        if modern {
            r["resultType"] = "complete"
            r["ttlMs"] = 3_600_000
            r["cacheScope"] = "private"
            r["_meta"] = [kMCPMetaServerInfoKey: serverInfo]
        }
        return result(id, r)
    }

    /// Order: unknown tool, then the arguments' type, then MCPArgs, then the IPC call
    /// (whose first step is our own signing identity).
    private func toolsCall(_ id: Any, _ params: [String: Any], modern: Bool) -> Data {
        guard let name = params["name"] as? String else {
            return error(id, -32602, "Invalid params: name must be a string")
        }
        guard let op = MCPOp(rawValue: name) else {
            return error(id, -32602, "Unknown tool: \(name)")
        }
        var args: [String: Any] = [:]
        if let a = params["arguments"] {
            guard let obj = a as? [String: Any] else {
                return error(id, -32602, "Invalid params: arguments must be an object")
            }
            args = obj
        }
        let outcome: MCPToolOutcome
        switch MCPArgs.validate(op: op, args: args) {
        case .failure(let e):
            outcome = .toolError("Invalid argument '\(e.field)': \(e.message)")
        case .success(let call):
            outcome = ipc(call)
        }
        var r: [String: Any]
        switch outcome {
        case .result(let structured):
            r = ["content": [["type": "text", "text": Self.text(for: op, structured)]],
                 "structuredContent": structured, "isError": false]
        case .toolError(let text):
            r = ["content": [["type": "text", "text": text]], "isError": true]
        }
        if modern {
            r["resultType"] = "complete"
            r["_meta"] = [kMCPMetaServerInfoKey: serverInfo]
        }
        return result(id, r)
    }

    /// The text copy of a result: the log lines themselves for get_logs, the JSON for
    /// everything else (the spec's advice for tools that return structuredContent).
    static func text(for op: MCPOp, _ structured: [String: Any]) -> String {
        if op == .getLogs, let lines = structured["lines"] as? [String] {
            if lines.isEmpty { return structured["message"] as? String ?? "(no log lines)" }
            return lines.joined(separator: "\n")
        }
        guard let d = try? JSONSerialization.data(withJSONObject: structured,
                                                  options: [.sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: d, encoding: .utf8) else { return "" }
        return s
    }

    // MARK: - Envelopes

    private func result(_ id: Any, _ r: [String: Any]) -> Data {
        encode(["jsonrpc": "2.0", "id": id, "result": r])
            ?? error(id, -32603, "Internal error: could not encode the result")
    }

    private func error(_ id: Any?, _ code: Int, _ message: String, data: Any? = nil) -> Data {
        var e: [String: Any] = ["code": code, "message": message]
        if let data { e["data"] = data }
        var m: [String: Any] = ["jsonrpc": "2.0", "error": e]
        if let id { m["id"] = id }
        return encode(m) ?? Data("{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}\n".utf8)
    }

    private func encode(_ obj: [String: Any]) -> Data? {
        MCPWire.line(obj)
    }

    // MARK: - Tools

    private static let empty: [String: Any] = [
        "type": "object", "properties": [String: Any](), "additionalProperties": false,
    ]

    private static func object(_ props: [String: Any], required: [String]) -> [String: Any] {
        ["type": "object", "properties": props, "required": required, "additionalProperties": false]
    }

    private static let profileProperties: [String: Any] = [
        "id": ["type": "string"], "name": ["type": "string"], "endpoint_count": ["type": "integer"],
    ]

    private static let publicIPSchema = object([
        "status": ["type": "string", "enum": ["off", "checking", "known", "unavailable"],
                   "description": "off: the lookup is turned off in Settings, by choice. "
                       + "unavailable: the last lookup failed."],
        "ip": ["type": "string"],
        "country": ["type": "string", "description": "ISO 3166 alpha-2"],
    ], required: ["status"])
    /// One side of `public_ips`.
    private static let publicIPSideSchema = object([
        "status": ["type": "string", "enum": ["checking", "known", "unavailable", "not_measured"],
                   "description": "unavailable: the request failed. not_measured: no route to ask over "
                       + "(the VPN side in Include mode without the Local VPN proxy); see reason."],
        "ip": ["type": "string"],
        "country": ["type": "string", "description": "ISO 3166 alpha-2"],
        "reason": ["type": "string", "description": "Only with not_measured"],
    ], required: ["status"])
    private static let publicIPsSchema: [String: Any] = {
        var o = object(["direct": publicIPSideSchema, "vpn": publicIPSideSchema], required: ["direct", "vpn"])
        o["description"] = "Only with split routing (Include mode, or Exclude with a list): the address "
            + "destinations that bypass the VPN see (direct) and the one destinations through it see (vpn), "
            + "each asked over its own interface. public_ip stays the address a request to 1.1.1.1 gets."
        return o
    }()

    private static func annotations(readOnly: Bool, destructive: Bool, idempotent: Bool,
                                    openWorld: Bool) -> [String: Any] {
        ["readOnlyHint": readOnly, "destructiveHint": destructive,
         "idempotentHint": idempotent, "openWorldHint": openWorld]
    }

    /// One tools/list entry. name, title and the permission category come from the
    /// op, so the helper's list and the app's gate cannot disagree.
    static func tool(_ op: MCPOp, description: String, input: [String: Any], output: [String: Any],
                     annotations: [String: Any]) -> [String: Any] {
        ["name": op.rawValue, "title": op.title,
         "description": description + " AnywayConnect permission: \(op.category.rawValue).",
         "inputSchema": input, "outputSchema": output, "annotations": annotations,
         "_meta": [kMCPMetaCategoryKey: op.category.rawValue]]
    }

    /// Fixed order. Each outputSchema mirrors what MCPServer.swift returns.
    static let tools: [[String: Any]] = [
        tool(.getStatus,
             description: "Connection state (disconnected, connecting, connected, disconnecting), "
                + "the current endpoint, the active profile, the public IP if known (both addresses, direct "
                + "and through the VPN, in public_ips with split routing), the "
                + "privileged method connects use and whether it is ready, and the app version. "
                + "privileged_helper.detail is present only when connects would fall back to a "
                + "sudo prompt, and says what to do in Settings.",
             input: empty,
             output: object([
                "state": ["type": "string", "enum": ["disconnected", "connecting", "connected", "disconnecting"]],
                "endpoint": ["type": ["object", "null"],
                             "properties": ["key": ["type": "string"], "label": ["type": "string"],
                                            "host": ["type": "string"]],
                             "required": ["key", "label", "host"], "additionalProperties": false],
                "profile": ["type": ["string", "null"]],
                "public_ip": publicIPSchema,
                "public_ips": publicIPsSchema,
                "privileged_helper": object([
                    "method": ["type": "string", "enum": ["daemon", "root_helper", "none"],
                               "description": "How connects get root now. none: no method is "
                                   + "usable and connects fall back to a sudo prompt."],
                    "ready": ["type": "boolean", "description": "false only when method is none"],
                    "detail": ["type": "string",
                               "description": "Only when not ready: what is wrong and what to do"],
                ], required: ["method", "ready"]),
                "app_version": ["type": "string"],
                "app_build": ["type": "string"],
            ], required: ["state", "endpoint", "profile", "public_ip", "privileged_helper",
                          "app_version", "app_build"]),
             annotations: annotations(readOnly: true, destructive: false, idempotent: true, openWorld: false)),
        tool(.listEndpoints,
             description: "Endpoints of the active profile (key, label, favourite, whether "
                + "the tunnel is on it), plus every profile (id, name, whether it is the active "
                + "one, how many endpoints it has). Hosts are left out; get_status shows the "
                + "current one. Use switch_profile to reach another profile's endpoints.",
             input: empty,
             output: object([
                "profile": ["type": ["string", "null"]],
                "profiles": ["type": "array", "items": object(
                    profileProperties.merging(["active": ["type": "boolean"]]) { a, _ in a },
                    required: ["id", "name", "active", "endpoint_count"])],
                "endpoints": ["type": "array", "items": object([
                    "key": ["type": "string"], "label": ["type": "string"],
                    "favorite": ["type": "boolean"], "current": ["type": "boolean"],
                ], required: ["key", "label", "favorite", "current"])],
            ], required: ["profile", "profiles", "endpoints"]),
             annotations: annotations(readOnly: true, destructive: false, idempotent: true, openWorld: false)),
        tool(.switchProfile,
             description: "Make another profile the active one, by id or exact name, as the "
                + "menu's Profile item does. The tunnel is not touched: a connection stays up "
                + "on its endpoint, and the next connect uses the new profile's endpoints. "
                + "Switching to the profile that is already active changes nothing.",
             input: object([
                "profile": ["type": "string", "minLength": 1, "maxLength": MCPArgs.endpointMaxCharacters,
                            "description": "Profile id or exact name, as listed by list_endpoints"],
            ], required: ["profile"]),
             output: object([
                "changed": ["type": "boolean"],
                "profile": object(profileProperties, required: ["id", "name", "endpoint_count"]),
                "message": ["type": "string"],
            ], required: ["changed", "profile", "message"]),
             annotations: annotations(readOnly: false, destructive: false, idempotent: true, openWorld: false)),
        tool(.connect,
             description: "Connect to an endpoint of the active profile, by key or exact label. "
                + "If already connected elsewhere, the current tunnel is dropped and the app "
                + "switches. Returns at once: sign-in (SSO) happens in the user's browser, so "
                + "poll get_status until state is connected. Refused while busy.",
             input: object([
                "endpoint": ["type": "string", "minLength": 1, "maxLength": MCPArgs.endpointMaxCharacters,
                             "description": "Endpoint key or exact label, as listed by list_endpoints"],
            ], required: ["endpoint"]),
             output: object([
                "started": ["type": "boolean"],
                "already_connected": ["type": "boolean"],
                "action": ["type": "string", "enum": ["connect", "switch"]],
                "endpoint": object(["key": ["type": "string"], "label": ["type": "string"]],
                                   required: ["key", "label"]),
                "message": ["type": "string"],
            ], required: ["started", "endpoint", "message"]),
             annotations: annotations(readOnly: false, destructive: true, idempotent: false, openWorld: true)),
        tool(.disconnect,
             description: "Disconnect the current tunnel. Refused while busy.",
             input: empty,
             output: object([
                "stopping": ["type": "boolean"],
                "message": ["type": "string"],
            ], required: ["stopping", "message"]),
             annotations: annotations(readOnly: false, destructive: true, idempotent: true, openWorld: false)),
        tool(.refreshPublicIP,
             description: "Look the public IP up again, as the menu's Refresh status does "
                + "(a request to Cloudflare, 1.1.1.1; with split routing one over each interface, "
                + "reported in public_ips). Does nothing when the public IP "
                + "setting is off.",
             input: empty,
             output: object([
                "public_ip": publicIPSchema,
                "public_ips": publicIPsSchema,
                "message": ["type": "string"],
            ], required: ["public_ip"]),
             annotations: annotations(readOnly: true, destructive: false, idempotent: true, openWorld: true)),
        tool(.getLogs,
             description: "The last lines of a log, oldest first, with cookies, tokens, "
                + "passwords and URL query strings redacted. Internal host names and "
                + "addresses are kept. source \"connection\" (the default) is the tunnel log; "
                + "\"helper\" is the privileged helper's log. Each keeps one file per session: "
                + "session \"current\" (the default) is this or the last session, \"1\" and \"2\" "
                + "the two before; a session's start time in ISO 8601, as listed under sessions, "
                + "also picks it. \"helper_previous\" is deprecated: the same as source helper "
                + "with session 1.",
             input: object([
                "lines": ["type": "integer", "minimum": MCPArgs.linesRange.lowerBound,
                          "maximum": MCPArgs.linesRange.upperBound, "default": MCPArgs.linesDefault,
                          "description": "How many lines to return"],
                "source": ["type": "string", "enum": MCPArgs.logSources, "default": MCPArgs.logSources[0],
                           "description": "Which log: connection (the tunnel's) or helper (the privileged "
                            + "helper's). helper_previous is deprecated; use helper with session 1."],
                "session": ["type": "string", "default": MCPArgs.logSessions[0], "maxLength": MCPArgs.sessionMaxCharacters,
                            "description": "Which session's file: current, 1, 2, or a session's start "
                            + "time in ISO 8601 (from sessions)"],
            ], required: []),
             output: object([
                "lines": ["type": "array", "items": ["type": "string"]],
                "returned": ["type": "integer"],
                "redactions": ["type": "integer"],
                "truncated": ["type": "boolean"],
                "message": ["type": "string"],
                "source": ["type": "string", "enum": MCPArgs.logSources],
                "session": ["type": "string", "enum": MCPArgs.logSessions],
                "session_start": ["type": ["string", "null"],
                                  "description": "When the session's file started, ISO 8601 in UTC"],
                "sessions": ["type": "array", "items": object([
                    "session": ["type": "string", "enum": MCPArgs.logSessions],
                    "start": ["type": ["string", "null"]],
                    "endpoint": ["type": "string"],
                ], required: ["session", "start"])],
            ], required: ["lines", "returned", "redactions", "truncated"]),
             annotations: annotations(readOnly: true, destructive: false, idempotent: true, openWorld: false)),
        tool(.getRouting,
             description: "A profile's split-tunnel settings, as Settings ▸ Profiles ▸ Routing shows "
                + "them: the mode (exclude: everything through the VPN except the Exclude list; "
                + "include: only the Include list through the VPN), the Exclude and Include lists, "
                + "\"Local network: Always direct\", "
                + "the Local VPN proxy and its port, whether the connected VPN has the saved "
                + "settings (live_update), a summary of the routes the server pushed for the "
                + "running session, and the routes the running session put in place for this "
                + "profile (session_routes, as Status ▸ Routes lists them, with when each was added "
                + "and, for a listed domain's, the last DNS answer that confirmed it). Defaults to "
                + "the active profile.",
             input: object([
                "profile": profileArg,
                "include_server_routes": ["type": "boolean", "default": false,
                                          "description": "Also list every server-pushed route, not just the counts"],
                "include_session_routes": ["type": "boolean", "default": false,
                                           "description": "Also list every route of the running session, not just "
                                               + "the count"],
            ], required: []),
             output: object([
                "profile": routingProfileSchema,
                "mode": modeSchema,
                "exclude": ["type": "array", "items": ["type": "string"],
                            "description": "The Exclude list: direct (outside the VPN), used in exclude mode"],
                "include": ["type": "array", "items": ["type": "string"],
                            "description": "The Include list: through the VPN, used in include mode"],
                "local_network": ["type": "boolean",
                                  "description": "Local network: Always direct. The local subnet stays reachable directly. "
                                      + "Applies on the next connect."],
                "local_proxy": localProxySchema,
                "max_entries_per_list": ["type": "integer"],
                "live_update": liveUpdateSchema,
                "server_routes": object([
                    "available": ["type": "boolean", "description": "false without a running session"],
                    "session_mode": modeSchema,
                    "gateway": ["type": "string"],
                    "dns": ["type": "array", "items": ["type": "string"]],
                    "domains": ["type": "array", "items": ["type": "string"]],
                    "counts": object([
                        "ipv4_vpn": ["type": "integer"], "ipv4_direct": ["type": "integer"],
                        "ipv6_vpn": ["type": "integer"], "ipv6_direct": ["type": "integer"],
                        "applied": ["type": "integer"], "dropped_include_mode": ["type": "integer"],
                        "overridden_by_list": ["type": "integer"], "invalid": ["type": "integer"],
                    ], required: ["ipv4_vpn", "ipv4_direct", "ipv6_vpn", "ipv6_direct", "applied",
                                  "dropped_include_mode", "overridden_by_list", "invalid"]),
                    "entries": ["type": "array", "items": object([
                        "direction": ["type": "string", "enum": ["vpn", "direct"]],
                        "family": ["type": "string", "enum": ["ipv4", "ipv6"]],
                        "range": ["type": "string"],
                        "status": ["type": "string", "enum": ["applied", "dropped-include-mode", "overridden-by-list"]],
                    ], required: ["direction", "family", "range", "status"])],
                ], required: ["available"]),
                "session_routes": object([
                    "available": ["type": "boolean",
                                  "description": "false without a running session, or when it uses another profile"],
                    "count": ["type": "integer"],
                    "entries": ["type": "array", "items": object([
                        "destination": ["type": "string", "description": "a.b.c.d/len"],
                        "path": ["type": "string", "enum": ["vpn", "direct"]],
                        "owner": ["type": "string",
                                  "description": "Who asked for it: the list entry as written (with the names looked "
                                      + "up under a domain), Server, VPN DNS, VPN gateway, Local network, Scoped default"],
                        "state": ["type": "string", "enum": ["in_place", "missing", "unknown"],
                                  "description": "Whether the routing table has it on that path"],
                        "added": ["type": ["string", "null"],
                                  "description": "When it was added, ISO 8601 (UTC); null when not recorded"],
                        "added_source": ["type": "string",
                                         "enum": ["first_answer", "installed", "adopted", "session_start", "unrecorded"],
                                         "description": "first_answer: a listed domain's first routed answer; "
                                             + "installed: a list entry's install; adopted: the route owner restarted "
                                             + "and had no recorded time, so this is when it took the route over; "
                                             + "session_start: the VPN's own routes and the scoped default"],
                        "last_answer": ["type": ["string", "null"],
                                        "description": "A listed domain's route: the last DNS answer that confirmed "
                                            + "it, ISO 8601 (UTC); null otherwise or when none since the route owner "
                                            + "started"],
                    ], required: ["destination", "path", "owner", "state", "added", "added_source", "last_answer"])],
                ], required: ["available"]),
            ], required: ["profile", "mode", "exclude", "include", "local_network", "local_proxy",
                          "max_entries_per_list", "live_update", "server_routes", "session_routes"]),
             annotations: annotations(readOnly: true, destructive: false, idempotent: true, openWorld: false)),
        tool(.addRoutingEntries,
             description: "Add entries to a profile's exclude or include list (default: the list of "
                + "its current mode), checked exactly as Settings checks a typed entry: an IPv4 "
                + "address, an IPv4 network such as 10.0.0.0/8, or a domain (corp.example, "
                + "*.corp.example and .corp.example all mean the domain and its subdomains). One "
                + "invalid entry refuses the whole call. Entries already listed are reported, not "
                + "added twice. Only the list of the profile's current mode routes anything: "
                + "list_active is false when this call changed the other one. While connected on "
                + "that profile the change is applied live; live_update says whether it was.",
             input: object([
                "profile": profileArg,
                "mode": modeArg,
                "entries": entriesArg,
            ], required: ["entries"]),
             output: object([
                "changed": ["type": "boolean"],
                "profile": routingProfileSchema,
                "mode": modeSchema,
                "added": ["type": "array", "items": ["type": "string"]],
                "already_listed": ["type": "array", "items": ["type": "string"]],
                "list": ["type": "array", "items": ["type": "string"]],
                "list_active": ["type": "boolean",
                                "description": "Whether this list is the one the profile's current mode uses"],
                "live_update": liveUpdateSchema,
                "message": ["type": "string"],
            ], required: ["changed", "profile", "mode", "added", "already_listed", "list", "list_active", "live_update", "message"]),
             annotations: annotations(readOnly: false, destructive: false, idempotent: true, openWorld: false)),
        tool(.removeRoutingEntries,
             description: "Remove entries from a profile's exclude or include list (default: the "
                + "list of its current mode). An entry matches its exact text, or the same address, "
                + "network or domain written another way (GitHub.com, *.github.com). Entries not "
                + "listed are reported in not_found. Only the list of the profile's current mode "
                + "routes anything: list_active is false when this call changed the other one. While "
                + "connected on that profile the change is applied live; live_update says whether it was.",
             input: object([
                "profile": profileArg,
                "mode": modeArg,
                "entries": entriesArg,
            ], required: ["entries"]),
             output: object([
                "changed": ["type": "boolean"],
                "profile": routingProfileSchema,
                "mode": modeSchema,
                "removed": ["type": "array", "items": ["type": "string"]],
                "not_found": ["type": "array", "items": ["type": "string"]],
                "list": ["type": "array", "items": ["type": "string"]],
                "list_active": ["type": "boolean",
                                "description": "Whether this list is the one the profile's current mode uses"],
                "live_update": liveUpdateSchema,
                "message": ["type": "string"],
            ], required: ["changed", "profile", "mode", "removed", "not_found", "list", "list_active", "live_update", "message"]),
             annotations: annotations(readOnly: false, destructive: true, idempotent: true, openWorld: false)),
        tool(.setRoutingMode,
             description: "Switch a profile between exclude mode (everything through the VPN except "
                + "the exclude list) and include mode (only the include list through the VPN). "
                + "Each mode keeps its own list. A connected session keeps the mode it started "
                + "with: live_update.reconnect_required is true until the user reconnects.",
             input: object([
                "profile": profileArg,
                "mode": ["type": "string", "enum": MCPArgs.modes],
            ], required: ["mode"]),
             output: object([
                "changed": ["type": "boolean"],
                "profile": routingProfileSchema,
                "mode": modeSchema,
                "previous_mode": modeSchema,
                "live_update": liveUpdateSchema,
                "message": ["type": "string"],
            ], required: ["changed", "profile", "mode", "previous_mode", "live_update", "message"]),
             annotations: annotations(readOnly: false, destructive: true, idempotent: true, openWorld: false)),
        tool(.setLocalVPNProxy,
             description: "Turn a profile's Local VPN proxy (SOCKS5 on 127.0.0.1, sending each "
                + "connection through the tunnel or directly by the proxy rules) on or off. The listener follows the active "
                + "profile. While connected on that profile the tunnel side is applied live; "
                + "live_update says whether it was or a reconnect is needed. The port is changed "
                + "in Settings only.",
             input: object([
                "profile": profileArg,
                "enabled": ["type": "boolean"],
            ], required: ["enabled"]),
             output: object([
                "changed": ["type": "boolean"],
                "profile": routingProfileSchema,
                "local_proxy": localProxySchema,
                "live_update": liveUpdateSchema,
                "message": ["type": "string"],
            ], required: ["changed", "profile", "local_proxy", "live_update", "message"]),
             annotations: annotations(readOnly: false, destructive: false, idempotent: true, openWorld: false)),
        tool(.getProxyRules,
             description: "A profile's Local VPN proxy rules, as Settings ▸ Profiles ▸ Proxy shows them: "
                + "an ordered list, checked top to bottom, where the first rule matching a request "
                + "decides, and default_action covers everything else. proxy sends the connection "
                + "through the VPN, and refuses it while the VPN is down; direct sends it out over "
                + "the physical network. A pattern uses the routing lists' syntax: an IPv4 address, "
                + "an IPv4 network (CIDR, matched only when the app sends an address) or a domain "
                + "(x, *.x and .x all cover its subdomains); names without a dot always go direct. "
                + "The proxy applies them to every app that uses it. They are separate from the "
                + "Exclude/Include lists. Defaults to the active profile.",
             input: object(["profile": profileArg], required: []),
             output: object([
                "profile": routingProfileSchema,
                "local_proxy": localProxySchema,
                "rules": proxyRulesSchema,
                "default_action": proxyActionSchema,
                "max_rules": ["type": "integer"],
            ], required: ["profile", "local_proxy", "rules", "default_action", "max_rules"]),
             annotations: annotations(readOnly: true, destructive: false, idempotent: true, openWorld: false)),
        tool(.addProxyRules,
             description: "Append rules to a profile's Local VPN proxy rules, above the Default. "
                + "Patterns use the routing lists' syntax (an IPv4 address, an IPv4 network such as "
                + "10.0.0.0/8, or a domain: corp.example, *.corp.example and .corp.example all cover "
                + "the domain and its subdomains); one invalid pattern refuses the whole call. Rules "
                + "are checked in order and the first match decides. proxy means through the VPN, "
                + "refused while it is down. A pattern already listed is reported in already_listed "
                + "with its stored rule and not added again; to change its action, remove it and add "
                + "it again. New connections through the proxy follow the change at once. Separate "
                + "from the Exclude/Include lists.",
             input: object([
                "profile": profileArg,
                "rules": ["type": "array", "minItems": MCPArgs.entriesRange.lowerBound,
                          "maxItems": MCPArgs.entriesRange.upperBound, "items": proxyRuleArgSchema],
            ], required: ["rules"]),
             output: object([
                "changed": ["type": "boolean"],
                "profile": routingProfileSchema,
                "rules": proxyRulesSchema,
                "default_action": proxyActionSchema,
                "added": proxyRulesSchema,
                "already_listed": proxyRulesSchema,
                "message": ["type": "string"],
            ], required: ["changed", "profile", "rules", "default_action", "added", "already_listed", "message"]),
             annotations: annotations(readOnly: false, destructive: false, idempotent: true, openWorld: false)),
        tool(.removeProxyRules,
             description: "Remove rules from a profile's Local VPN proxy rules. A pattern matches a "
                + "rule with its exact text, or the same address, network or domain written another "
                + "way (corp.example, *.corp.example). Patterns not listed are reported in not_found. "
                + "New connections through the proxy follow the change at once. Separate from the "
                + "Exclude/Include lists.",
             input: object([
                "profile": profileArg,
                "patterns": patternsArg,
            ], required: ["patterns"]),
             output: object([
                "changed": ["type": "boolean"],
                "profile": routingProfileSchema,
                "rules": proxyRulesSchema,
                "default_action": proxyActionSchema,
                "removed": proxyRulesSchema,
                "not_found": ["type": "array", "items": ["type": "string"]],
                "message": ["type": "string"],
            ], required: ["changed", "profile", "rules", "default_action", "removed", "not_found", "message"]),
             annotations: annotations(readOnly: false, destructive: true, idempotent: true, openWorld: false)),
        tool(.moveProxyRule,
             description: "Move one of a profile's Local VPN proxy rules to another position. Rules "
                + "are checked in order and the first match decides, so a rule moved up wins over "
                + "the ones below it. pattern finds the first rule with that text or the same "
                + "address, network or domain; to is the 0-based index in the resulting list. New "
                + "connections through the proxy follow the change at once.",
             input: object([
                "profile": profileArg,
                "pattern": ["type": "string", "minLength": 1, "maxLength": MCPArgs.entryMaxCharacters],
                "to": ["type": "integer", "minimum": MCPArgs.proxyRulePositionRange.lowerBound,
                       "maximum": MCPArgs.proxyRulePositionRange.upperBound,
                       "description": "0-based index in the resulting list"],
            ], required: ["pattern", "to"]),
             output: object([
                "changed": ["type": "boolean"],
                "profile": routingProfileSchema,
                "rules": proxyRulesSchema,
                "default_action": proxyActionSchema,
                "from": ["type": "integer"],
                "to": ["type": "integer"],
                "message": ["type": "string"],
            ], required: ["changed", "profile", "rules", "default_action", "from", "to", "message"]),
             annotations: annotations(readOnly: false, destructive: false, idempotent: true, openWorld: false)),
        tool(.setProxyDefaultAction,
             description: "Set what a profile's Local VPN proxy does with a request no rule matches: "
                + "proxy (through the VPN, refused while it is down) or direct (out over the physical "
                + "network). New connections through the proxy follow the change at once.",
             input: object([
                "profile": profileArg,
                "action": proxyActionSchema,
            ], required: ["action"]),
             output: object([
                "changed": ["type": "boolean"],
                "profile": routingProfileSchema,
                "rules": proxyRulesSchema,
                "default_action": proxyActionSchema,
                "previous_default_action": proxyActionSchema,
                "message": ["type": "string"],
            ], required: ["changed", "profile", "rules", "default_action", "previous_default_action", "message"]),
             annotations: annotations(readOnly: false, destructive: true, idempotent: true, openWorld: false)),
        tool(.checkRoute,
             description: "Where one host's traffic goes and why: through the VPN or direct, for "
                + "each IPv4 address the name resolves to. While connected on that profile the "
                + "answer is the routing table's (path, with the route that carries it), and "
                + "decided_by says why: list (an entry of the current mode's list, named in entry), "
                + "server (a route the server pushed), vpn_dns, vpn_gateway, local_network, or "
                + "default (no entry covers it: direct in include mode, through the VPN in exclude "
                + "mode). expected_path is what the settings alone say. Not connected on that "
                + "profile, it is what the saved settings would do, without the server's routes. "
                + "The name is looked up as an app would, so a listed domain gets its route then. "
                + "local_proxy says what the Local VPN proxy's rules decide for the same host, which "
                + "only applies to apps set to use the proxy.",
             input: object([
                "profile": profileArg,
                "host": ["type": "string", "minLength": 1, "maxLength": MCPArgs.hostMaxCharacters,
                         "description": "One host name or IPv4 address, e.g. git.corp.example or 10.1.2.3; not a pattern or a network"],
            ], required: ["host"]),
             output: object([
                "host": ["type": "string"],
                "profile": routingProfileSchema,
                "mode": modeSchema,
                "connected": ["type": "boolean",
                              "description": "Whether the answer comes from the connected session's routing table"],
                "path": ["type": "string", "enum": ["vpn", "direct", "mixed"]],
                "name_entry": ["type": ["string", "null"],
                               "description": "The current mode's list entry covering the name, if any"],
                "addresses": ["type": "array", "items": object([
                    "address": ["type": "string"],
                    "path": ["type": "string", "enum": ["vpn", "direct"]],
                    "expected_path": ["type": "string", "enum": ["vpn", "direct"]],
                    "decided_by": ["type": "string",
                                   "enum": ["list", "server", "vpn_dns", "vpn_gateway", "local_network", "default"]],
                    "entry": ["type": ["string", "null"]],
                    "route": ["type": ["string", "null"]],
                ], required: ["address", "path", "expected_path", "decided_by", "entry", "route"])],
                "local_proxy": object([
                    "enabled": ["type": "boolean"],
                    "action": ["type": "string", "enum": ["proxy", "direct"]],
                    "reason": ["type": "string"],
                    "rule": ["type": "string"],
                ], required: ["enabled", "action", "reason"]),
                "resolve_error": ["type": "string"],
                "message": ["type": "string"],
            ], required: ["host", "profile", "mode", "connected", "path", "name_entry", "addresses",
                          "local_proxy", "message"]),
             annotations: annotations(readOnly: true, destructive: false, idempotent: true, openWorld: true)),
    ]

    // MARK: - Routing schemas

    private static let profileArg: [String: Any] = [
        "type": "string", "minLength": 1, "maxLength": MCPArgs.endpointMaxCharacters,
        "description": "Profile id or exact name, as listed by list_endpoints. Default: the active profile",
    ]
    private static let modeArg: [String: Any] = [
        "type": "string", "enum": MCPArgs.modes,
        "description": "Which list. Default: the list of the profile's current mode",
    ]
    private static let entriesArg: [String: Any] = [
        "type": "array", "minItems": MCPArgs.entriesRange.lowerBound, "maxItems": MCPArgs.entriesRange.upperBound,
        "items": ["type": "string", "minLength": 1, "maxLength": MCPArgs.entryMaxCharacters],
        "description": "IPv4 addresses, IPv4 networks (CIDR) or domains",
    ]
    private static let modeSchema: [String: Any] = ["type": "string", "enum": MCPArgs.modes]
    private static let proxyActionSchema: [String: Any] = ["type": "string", "enum": MCPArgs.proxyActions]
    private static let proxyRuleSchema = object([
        "pattern": ["type": "string"],
        "action": proxyActionSchema,
        "valid": ["type": "boolean"],
        "problem": ["type": "string", "description": "Only when the pattern is invalid: why"],
    ], required: ["pattern", "action", "valid"])
    private static let proxyRulesSchema: [String: Any] = ["type": "array", "items": proxyRuleSchema]
    private static let proxyRuleArgSchema = object([
        "pattern": ["type": "string", "minLength": 1, "maxLength": MCPArgs.entryMaxCharacters,
                    "description": "An IPv4 address, an IPv4 network (CIDR) or a domain"],
        "action": proxyActionSchema,
    ], required: ["pattern", "action"])
    private static let patternsArg: [String: Any] = [
        "type": "array", "minItems": MCPArgs.entriesRange.lowerBound, "maxItems": MCPArgs.entriesRange.upperBound,
        "items": ["type": "string", "minLength": 1, "maxLength": MCPArgs.entryMaxCharacters],
        "description": "Rule patterns: IPv4 addresses, IPv4 networks (CIDR) or domains",
    ]
    private static let routingProfileSchema = object([
        "id": ["type": "string"], "name": ["type": "string"],
        "active": ["type": "boolean", "description": "Whether it is the active profile"],
    ], required: ["id", "name", "active"])
    private static let localProxySchema = object([
        "enabled": ["type": "boolean"], "port": ["type": "integer"],
    ], required: ["enabled", "port"])
    private static let liveUpdateSchema = object([
        "state": ["type": "string",
                  "enum": ["not_connected", "pending", "applied", "up_to_date", "needs_reconnect", "refused",
                           "other_profile"],
                  "description": "not_connected: saved, used on the next connect. pending: not evaluated "
                      + "yet (a write landing while an earlier update runs waits for it); call "
                      + "get_routing again in a few seconds. applied: the connected VPN took the change. "
                      + "up_to_date: it already had these settings, or the change routes nothing in the "
                      + "session's mode. needs_reconnect: saved, but the "
                      + "running session can't take it (message says why). refused: the privileged "
                      + "side refused the update (message says why). other_profile: the VPN is "
                      + "connected on another profile."],
        "message": ["type": "string"],
        "reconnect_required": ["type": "boolean"],
        "will_retry": ["type": "boolean", "description": "refused, and the app tries once more in about 5 s"],
        "session_profile_id": ["type": ["string", "null"]],
    ], required: ["state", "message", "reconnect_required", "will_retry", "session_profile_id"])
}
