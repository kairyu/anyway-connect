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
        + "and leaves the tunnel alone. The first tool call may ask the user to approve this "
        + "app in AnywayConnect; if a tool reports that it is waiting for approval, ask the "
        + "user to answer the prompt, then retry."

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

    private static func annotations(readOnly: Bool, destructive: Bool, idempotent: Bool,
                                    openWorld: Bool) -> [String: Any] {
        ["readOnlyHint": readOnly, "destructiveHint": destructive,
         "idempotentHint": idempotent, "openWorldHint": openWorld]
    }

    /// Fixed order. Each outputSchema mirrors what MCPServer.swift returns.
    static let tools: [[String: Any]] = [
        [
            "name": "get_status",
            "title": "Get VPN status",
            "description": "Connection state (disconnected, connecting, connected, disconnecting), "
                + "the current endpoint, the active profile, the public IP if known, the "
                + "privileged method connects use and whether it is ready, and the app version. "
                + "privileged_helper.detail is present only when connects would fall back to a "
                + "sudo prompt, and says what to do in Settings.",
            "inputSchema": empty,
            "outputSchema": object([
                "state": ["type": "string", "enum": ["disconnected", "connecting", "connected", "disconnecting"]],
                "endpoint": ["type": ["object", "null"],
                             "properties": ["key": ["type": "string"], "label": ["type": "string"],
                                            "host": ["type": "string"]],
                             "required": ["key", "label", "host"], "additionalProperties": false],
                "profile": ["type": ["string", "null"]],
                "public_ip": publicIPSchema,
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
            "annotations": annotations(readOnly: true, destructive: false, idempotent: true, openWorld: false),
        ],
        [
            "name": "list_endpoints",
            "title": "List VPN endpoints",
            "description": "Endpoints of the active profile (key, label, favourite, whether "
                + "the tunnel is on it), plus every profile (id, name, whether it is the active "
                + "one, how many endpoints it has). Hosts are left out; get_status shows the "
                + "current one. Use switch_profile to reach another profile's endpoints.",
            "inputSchema": empty,
            "outputSchema": object([
                "profile": ["type": ["string", "null"]],
                "profiles": ["type": "array", "items": object(
                    profileProperties.merging(["active": ["type": "boolean"]]) { a, _ in a },
                    required: ["id", "name", "active", "endpoint_count"])],
                "endpoints": ["type": "array", "items": object([
                    "key": ["type": "string"], "label": ["type": "string"],
                    "favorite": ["type": "boolean"], "current": ["type": "boolean"],
                ], required: ["key", "label", "favorite", "current"])],
            ], required: ["profile", "profiles", "endpoints"]),
            "annotations": annotations(readOnly: true, destructive: false, idempotent: true, openWorld: false),
        ],
        [
            "name": "switch_profile",
            "title": "Switch the active profile",
            "description": "Make another profile the active one, by id or exact name, as the "
                + "menu's Profile item does. The tunnel is not touched: a connection stays up "
                + "on its endpoint, and the next connect uses the new profile's endpoints. "
                + "Switching to the profile that is already active changes nothing.",
            "inputSchema": object([
                "profile": ["type": "string", "minLength": 1, "maxLength": MCPArgs.endpointMaxCharacters,
                            "description": "Profile id or exact name, as listed by list_endpoints"],
            ], required: ["profile"]),
            "outputSchema": object([
                "changed": ["type": "boolean"],
                "profile": object(profileProperties, required: ["id", "name", "endpoint_count"]),
                "message": ["type": "string"],
            ], required: ["changed", "profile", "message"]),
            "annotations": annotations(readOnly: false, destructive: false, idempotent: true, openWorld: false),
        ],
        [
            "name": "connect",
            "title": "Connect to a VPN endpoint",
            "description": "Connect to an endpoint of the active profile, by key or exact label. "
                + "If already connected elsewhere, the current tunnel is dropped and the app "
                + "switches. Returns at once: sign-in (SSO) happens in the user's browser, so "
                + "poll get_status until state is connected. Refused while busy.",
            "inputSchema": object([
                "endpoint": ["type": "string", "minLength": 1, "maxLength": MCPArgs.endpointMaxCharacters,
                             "description": "Endpoint key or exact label, as listed by list_endpoints"],
            ], required: ["endpoint"]),
            "outputSchema": object([
                "started": ["type": "boolean"],
                "already_connected": ["type": "boolean"],
                "action": ["type": "string", "enum": ["connect", "switch"]],
                "endpoint": object(["key": ["type": "string"], "label": ["type": "string"]],
                                   required: ["key", "label"]),
                "message": ["type": "string"],
            ], required: ["started", "endpoint", "message"]),
            "annotations": annotations(readOnly: false, destructive: true, idempotent: false, openWorld: true),
        ],
        [
            "name": "disconnect",
            "title": "Disconnect the VPN",
            "description": "Disconnect the current tunnel. Refused while busy.",
            "inputSchema": empty,
            "outputSchema": object([
                "stopping": ["type": "boolean"],
                "message": ["type": "string"],
            ], required: ["stopping", "message"]),
            "annotations": annotations(readOnly: false, destructive: true, idempotent: true, openWorld: false),
        ],
        [
            "name": "refresh_public_ip",
            "title": "Refresh the public IP",
            "description": "Look the public IP up again, as the menu's Refresh status does "
                + "(a request to Cloudflare, 1.1.1.1). Does nothing when the public IP "
                + "setting is off.",
            "inputSchema": empty,
            "outputSchema": object([
                "public_ip": publicIPSchema,
                "message": ["type": "string"],
            ], required: ["public_ip"]),
            "annotations": annotations(readOnly: true, destructive: false, idempotent: true, openWorld: true),
        ],
        [
            "name": "get_logs",
            "title": "Get recent tunnel log lines",
            "description": "The last lines of the tunnel log, oldest first, with cookies, tokens, "
                + "passwords and URL query strings redacted. Internal host names and "
                + "addresses are kept.",
            "inputSchema": object([
                "lines": ["type": "integer", "minimum": MCPArgs.linesRange.lowerBound,
                          "maximum": MCPArgs.linesRange.upperBound, "default": MCPArgs.linesDefault,
                          "description": "How many lines to return"],
            ], required: []),
            "outputSchema": object([
                "lines": ["type": "array", "items": ["type": "string"]],
                "returned": ["type": "integer"],
                "redactions": ["type": "integer"],
                "truncated": ["type": "boolean"],
                "message": ["type": "string"],
            ], required: ["lines", "returned", "redactions", "truncated"]),
            "annotations": annotations(readOnly: true, destructive: false, idempotent: true, openWorld: false),
        ],
    ]
}
