import Foundation

// The config snippets Settings ▸ AI Assistants ▸ Show Config… offers, one per MCP
// client. Foundation only and pure (client + helper path → text), so the unit harness
// can check every snippet without AppKit. Formats follow each client's own docs:
//
//   Kiro            https://kiro.dev/docs/mcp/configuration/
//   Claude Desktop  https://modelcontextprotocol.io/docs/develop/connect-local-servers
//   Claude Code     https://code.claude.com/docs/en/mcp
//   Cursor          https://docs.grok.com/build/agents-window/mcp (cursor.com/docs/context/mcp)
//   VS Code         https://code.visualstudio.com/docs/copilot/reference/mcp-configuration
//   Codex CLI       https://learn.chatgpt.com/docs/extend/mcp?surface=cli

enum MCPClient: String, CaseIterable {
    case kiro, claudeDesktop, claudeCode, cursor, vsCode, codex

    static let defaultClient: MCPClient = .kiro

    var title: String {
        switch self {
        case .kiro:          return "Kiro"
        case .claudeDesktop: return "Claude Desktop"
        case .claudeCode:    return "Claude Code"
        case .cursor:        return "Cursor"
        case .vsCode:        return "VS Code"
        case .codex:         return "Codex CLI"
        }
    }

    /// One line saying where the snippet goes.
    var destination: String {
        switch self {
        case .kiro:          return "Add to ~/.kiro/settings/mcp.json"
        case .claudeDesktop: return "Add to ~/Library/Application Support/Claude/claude_desktop_config.json"
        case .claudeCode:    return "Run in Terminal"
        case .cursor:        return "Add to ~/.cursor/mcp.json"
        // VS Code's own docs now send new Copilot servers here, in the portable format,
        // rather than to the deprecated `servers` format in .vscode/mcp.json.
        case .vsCode:        return "Add to ~/.copilot/mcp-config.json"
        case .codex:         return "Add to ~/.codex/config.toml"
        }
    }
}

enum MCPClientConfig {
    /// The server's name in every client's config.
    static let serverName = "anyway-connect"

    static func snippet(for client: MCPClient, helperPath: String) -> String {
        switch client {
        case .kiro, .claudeDesktop:
            // No "args": every client's docs list it as optional, and the helper takes none.
            return json(["mcpServers": [serverName: ["command": helperPath]]])
        case .cursor:
            return json(["mcpServers": [serverName: ["type": "stdio", "command": helperPath]]])
        case .vsCode:
            // "tools": ["*"] makes all of the server's tools available, as in the
            // docs' portable example; each call is still approved in Copilot.
            return json(["mcpServers": [serverName: ["type": "stdio", "command": helperPath,
                                                     "tools": ["*"]]]])
        case .claudeCode:
            // User scope, so the server is there in every project. The path goes after
            // `--`, which ends Claude Code's own options.
            return "claude mcp add --transport stdio --scope user \(serverName) \\\n"
                + "  -- \(shellQuote(helperPath))"
        case .codex:
            return "[mcp_servers.\(serverName)]\ncommand = \(tomlString(helperPath))"
        }
    }

    /// Pretty-printed, sorted, and built by JSONSerialization, so any path is escaped
    /// correctly and the result always parses.
    static func json(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(
                withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: data, encoding: .utf8) else { return "" }
        return s
    }

    /// A TOML basic string: backslash, quote and control characters escaped.
    static func tomlString(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if u.value < 0x20 || u.value == 0x7F {
                    out += String(format: "\\u%04X", u.value)
                } else {
                    out.unicodeScalars.append(u)
                }
            }
        }
        return out + "\""
    }

    /// The path as one shell word: bare when it holds only characters no shell treats
    /// specially, otherwise single-quoted with each `'` written as `'\''`.
    static func shellQuote(_ s: String) -> String {
        let safe = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+:@%,=")
        if !s.isEmpty, s.unicodeScalars.allSatisfy({ safe.contains($0) }) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
