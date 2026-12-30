import Darwin
import Foundation

// ── anyway-mcp: the stdio MCP server an AI client launches ───────────────────
//
// Contents/MacOS/anyway-mcp in AnywayConnect.app, signed "<app id>.mcp". A thin
// bridge: it reads no config and runs no VPN logic, and never launches the app. Each
// tools/call becomes one request over the app's Unix socket; initialize,
// server/discover, tools/list and ping never contact the app, so a client can always
// list the tools.
//
// stdout carries only protocol messages, one per line. Diagnostics go to stderr.

signal(SIGPIPE, SIG_IGN)

func logErr(_ s: String) {
    FileHandle.standardError.write(Data("anyway-mcp: \(s)\n".utf8))
}

enum AppLink {
    static let cantReach = "Can't reach AnywayConnect. Make sure it is running, and that "
        + "Settings ▸ AI Assistants ▸ “Allow AI assistants to control AnywayConnect (MCP)” is turned on."
    static let unsigned = "This copy of AnywayConnect isn't signed with a Developer ID, "
        + "so AI assistant control is unavailable."
    static let restart = "AnywayConnect was updated or its helper changed. "
        + "Restart the MCP server in your AI client."
    static let serverRejected = "The AnywayConnect app on the socket failed its signature check, "
        + "so the helper refused to talk to it. If AnywayConnect was just updated, quit and "
        + "reopen it, then restart the MCP server in your AI client."
    static let noPeerToken = "Peer verification is unavailable on this macOS version, "
        + "so the helper refused to talk to AnywayConnect."
    static let closed = "AnywayConnect closed the connection before replying."

    /// One request to the running app, authenticated both ways.
    static func call(_ call: MCPCall) -> MCPToolOutcome {
        // Our own identity first: without a team there is nothing to authenticate with,
        // and the socket path is derived from it.
        guard let me = MCPIdentity.helperSide(currentCodeIdentity()) else {
            logErr("own signing identity unavailable or without the \(kMCPHelperIdentifierSuffix) suffix")
            return .toolError(unsigned)
        }
        guard let home = MCPPaths.passwdHome() else {
            logErr("no home directory in the password database")
            return .toolError(cantReach)
        }
        let path = MCPPaths.socketPath(appIdentifier: me.base, home: home)
        guard MCPPaths.fits(path) else {
            return .toolError("The socket path \(path) is too long for a Unix socket.")
        }
        let fd: Int32
        switch MCPSocket.connect(path: path) {
        case .success(let f):
            fd = f
        case .failure(let e):
            if e.code != ENOENT && e.code != ECONNREFUSED { logErr("connect errno \(e.code)") }
            return .toolError(cantReach)
        }
        defer { close(fd) }

        let peer = MCPPeer.verify(fd: fd, requirement: mcpAppRequirement(team: me.team, base: me.base))
        if case .failure(let e) = peer.result {
            logErr("refused the app on the socket: step=\(e.step) status=\(e.status)"
                + (peer.tokenErrno != 0 ? " errno=\(peer.tokenErrno)" : ""))
            if case .tokenUnavailable = e, peer.tokenErrno == ENOPROTOOPT || peer.tokenErrno == EINVAL {
                return .toolError(noPeerToken)
            }
            return .toolError(serverRejected)
        }

        guard let request = MCPWire.encodeRequest(call) else {
            return .toolError("internal: could not encode the request")
        }
        // A refusal is written straight after accept, so a failed write may still have
        // a reply waiting: read regardless.
        let wrote = MCPSocket.writeAll(fd: fd, request)
        let reply: Data
        switch MCPSocket.readLine(fd: fd, max: kMCPMaxReplyBytes, timeout: kMCPReplyReadTimeout,
                                  eofEndsLine: true) {
        case .success(let d):
            reply = d
        case .failure(.timeout):
            return .toolError("AnywayConnect did not reply within \(Int(kMCPReplyReadTimeout)) seconds.")
        case .failure(.tooLong):
            return .toolError("AnywayConnect's reply exceeded \(kMCPMaxReplyBytes) bytes.")
        case .failure(let e):
            if wrote { logErr("read failed: \(e)") }
            return .toolError(closed)
        }
        switch MCPWire.parseResponse(reply) {
        case .success(let result):
            return .result(result)
        case .failure(let e):
            switch e.code {
            case "unauthorized", "unsupported_version":
                return .toolError(restart)
            case "disabled":
                return .toolError(cantReach)
            case "approval_pending", "approval_declined", "host_unknown", "permission_required":
                // The app's own sentence says what to do; no "code:" prefix.
                return .toolError(e.message)
            case "malformed":
                logErr("malformed reply")
                return .toolError("AnywayConnect sent a malformed reply.")
            default:
                return .toolError("\(e.code): \(e.message)")
            }
        }
    }
}

let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
let core = MCPCore(version: version, ipc: AppLink.call, log: logErr)

func emit(_ lines: [Data]) {
    for d in lines where !MCPSocket.writeAll(fd: STDOUT_FILENO, d) {
        exit(0)  // the client has gone
    }
}

/// Process one complete line. Blank lines (and a lone CR) are skipped.
func process(_ bytes: ArraySlice<UInt8>) {
    var line = bytes
    if line.last == 0x0D { line = line.dropLast() }
    if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { return }
    emit(core.handle(line: Data(line)))
}

var buffer: [UInt8] = []
var discarding = false
var chunk = [UInt8](repeating: 0, count: 65536)
while true {
    let n = read(STDIN_FILENO, &chunk, chunk.count)
    if n < 0 {
        if errno == EINTR { continue }
        exit(0)
    }
    if n == 0 {
        if !discarding, !buffer.isEmpty { process(buffer[...]) }
        exit(0)
    }
    buffer.append(contentsOf: chunk[0..<n])
    var start = 0
    while let nl = buffer[start...].firstIndex(of: 0x0A) {
        if discarding {
            discarding = false
        } else if nl - start > kMCPMaxLineBytes {
            emit(core.handle(line: Data(count: kMCPMaxLineBytes + 1)))
        } else {
            process(buffer[start..<nl])
        }
        start = nl + 1
    }
    buffer.removeFirst(start)
    if buffer.count > kMCPMaxLineBytes {
        // Over the limit with no newline yet: answer once, drop it up to the next one.
        if !discarding {
            logErr("line over \(kMCPMaxLineBytes) bytes")
            emit(core.handle(line: Data(count: kMCPMaxLineBytes + 1)))
            discarding = true
        }
        buffer.removeAll(keepingCapacity: true)
    }
}
