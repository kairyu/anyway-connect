import Darwin

// ── A stand-in AI assistant host for the MCP end-to-end test ─────────────────
//
//   launcher <program> [args...]
//
// Spawns the program with inherited stdio (it does not exec, so it stays the
// program's parent, the way Kiro's extension host stays anyway-mcp's parent),
// forwards SIGTERM and SIGINT to it, waits, and exits with its status. run.sh signs
// copies of it with test identifiers (Developer ID and ad-hoc) so the approval gate
// can be exercised against hosts with known signatures.

let args = Array(CommandLine.arguments.dropFirst())
guard !args.isEmpty else {
    fputs("usage: launcher <program> [args...]\n", stderr)
    exit(2)
}

var child: pid_t = 0

var cargs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
let rc = posix_spawn(&child, args[0], nil, nil, &cargs, environ)
guard rc == 0 else {
    fputs("launcher: posix_spawn \(args[0]) failed: \(rc)\n", stderr)
    exit(127)
}

for sig in [SIGTERM, SIGINT] {
    signal(sig) { s in if child > 0 { kill(child, s) } }
}

var status: Int32 = 0
while waitpid(child, &status, 0) < 0 {
    if errno != EINTR { exit(1) }
}
// WIFEXITED / WEXITSTATUS / WTERMSIG, spelled out: the macros are not imported.
let termSig = status & 0x7f
if termSig == 0 { exit((status >> 8) & 0xff) }
exit(128 + termSig)
