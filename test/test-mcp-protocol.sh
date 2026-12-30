#!/bin/sh
#
# Protocol test for the bundled MCP helper, over real stdio JSON-RPC.
#
#   sh test/test-mcp-protocol.sh [AnywayConnect.app]
#
# Runs in CI and locally, needs no secrets and touches no app, socket or config.
#
# The bundle's helper is copied to one fixed path and re-signed AD-HOC with the test
# identifier me.kairyu.anywayconnect.mcpproto. An ad-hoc copy has no Team ID, so it can
# never derive a socket path or pass the app's requirement: every tools/call takes the
# fail-closed "isn't signed" path, whatever build or machine this runs on. The copy's
# identity is asserted before it is spawned; if the re-sign did not take, the test
# stops rather than running a binary that still carries the production identity.
#
# What it checks (test/mcp-driver.py protocol): the legacy handshake, the 2026-07-28
# per-request flow, the era-routing rule and its ambiguous cases, the twelve tools'
# schemas and annotations, each tool's permission category (_meta and the description's
# last sentence) and the instructions naming the levels, JSON-RPC errors, notifications
# getting no reply, argument validation, an oversized line, and a clean exit on stdin EOF.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/AnywayConnect.app}"
SRC="$APP/Contents/MacOS/anyway-mcp"
DIR=/tmp/anyway-scratch/mcp-proto
COPY="$DIR/anyway-mcp"
TEST_ID=me.kairyu.anywayconnect.mcpproto

[ -x "$SRC" ] || { echo "error: no helper at $SRC (build first)" >&2; exit 1; }
trap 'rm -rf "$DIR"' EXIT INT TERM
mkdir -p "$DIR"
rm -f "$COPY"
cp "$SRC" "$COPY"
codesign -f -s - --identifier "$TEST_ID" "$COPY" 2>/dev/null

# Identity gate: exactly ad-hoc, no team, the test identifier. Anything else stops here.
INFO=$(codesign -dvv "$COPY" 2>&1)
for want in "Identifier=$TEST_ID" "Signature=adhoc" "TeamIdentifier=not set"; do
    if ! printf '%s\n' "$INFO" | grep -qx "$want"; then
        echo "error: $COPY does not carry '$want'; refusing to run it:" >&2
        printf '%s\n' "$INFO" >&2
        exit 1
    fi
done
echo "test copy: $COPY ($TEST_ID, ad-hoc, no team)"

/usr/bin/python3 "$ROOT/test/mcp-driver.py" protocol "$COPY"
