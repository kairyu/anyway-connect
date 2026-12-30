#!/bin/sh
#
# Swift harness for the MCP routing tools and for AI assistants' permission levels:
# the new tools' argument rules (MCPArgs) and schemas (MCPCore), the routing edits
# against Settings' own entry check, the round trip through the saved config's model
# (AppConfig decoded from literal JSON, never ConfigStore.shared), how Settings ▸
# Profiles merges a routing change saved elsewhere, the live-update outcome and its
# view, the live-update timing a write waits on (LiveSplitScheduler, LiveOutcomeLog and
# the real decide/outcome on a fake clock), the server-routes summary, and the
# permission levels: tool categories and the annotated tools/list, each level against
# each tool, Custom, the v2 file (mcp-permissions.json) and its rejections, migration
# from and the downgrade mirror to approved-hosts.json, the new-tool rule, the gate's
# first and out-of-level prompts (stub prompt, fake clock), setAccess, Remove and
# Remove All closing an open out-of-level prompt, and the exact
# permission messages. Every file is a scratch one under /tmp/anyway-scratch/mcp-unit.
#
# Builds the Foundation-only sources together with test/mcp-unit/main.swift into
# /tmp/anyway-scratch/a, the workspace's one scratch binary. No AppKit file is
# compiled, nothing listens, and the live config is never read or written.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
D=/tmp/anyway-scratch
mkdir -p "$D"
rm -f "$D"/*.swift
for f in PrivilegedProtocol.swift SplitTunnelRules.swift ProxyRules.swift DNSWire.swift Config.swift ServerRoutes.swift \
         SplitPayload.swift MCPWire.swift MCPHostIdentity.swift MCPHostApprovals.swift MCPPermissions.swift \
         MCPRouting.swift MCPRoutingConfig.swift MCPServer.swift MCPLogRedactor.swift HelperLog.swift \
         PrivilegedRoute.swift; do
    cp "$ROOT/AnywayConnect/$f" "$D/" || exit 1
done
cp "$ROOT/AnywayConnectMCP/MCPCore.swift" "$D/" || exit 1
cp "$ROOT/test/mcp-unit/main.swift" "$D/main.swift" || exit 1
if ! (cd "$D" && /usr/bin/swiftc -O -target "$(uname -m)-apple-macos14.0" \
        -framework Foundation -framework Security *.swift -o a); then
    echo "== RESULT: compile failed =="
    rm -f "$D"/*.swift
    exit 1
fi
if command -v timeout >/dev/null 2>&1; then
    (cd "$D" && ANYWAY_SINGLE_INSTANCE=0 timeout 60 ./a)
else
    (cd "$D" && ANYWAY_SINGLE_INSTANCE=0 perl -e 'alarm shift; exec @ARGV' 60 ./a)
fi
status=$?
rm -f "$D"/*.swift
exit "$status"
