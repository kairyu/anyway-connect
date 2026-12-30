#!/bin/sh
#
# End-to-end test of the MCP helper against a stub host app, over real stdio
# JSON-RPC and the real Unix socket with both-way signature checks.
#
#   sh test/mcp-e2e/run.sh [AnywayConnect.app]
#
# LOCAL ONLY, not run in CI: it needs a "Developer ID Application" identity in the
# keychain (codesign reads it; nothing is written to the keychain), because the
# signature checks are the thing under test and an ad-hoc pair fails closed.
#
# Why a stub host rather than AnywayConnect.app: the real app reads
# ~/.config/anyway-connect/config.json, polls the tunnel and talks to the privileged
# daemon. The host, /tmp/anyway-scratch/mcp-e2e/Host.app (bundle id
# me.kairyu.anywayconnect.mcpe2e), is MCPServer.swift and its dependencies plus
# test/mcp-e2e/host.swift, whose MCPAppControl is an in-memory state machine: connect
# and disconnect go to stubs and no tunnel is ever started. The helper inside it is
# the built bundle's anyway-mcp, the same Mach-O, re-signed with the TEST identifier
# me.kairyu.anywayconnect.mcpe2e.mcp.
#
# Isolation without any override: both ends derive the socket path from their own
# signing identifier, so these identities use
#   ~/Library/Application Support/me.kairyu.anywayconnect.mcpe2e/mcp/mcp.sock
# and never the real app's path; the real app would also reject a helper with this
# identifier. Every copy's identity is asserted before anything is spawned.
#
# Covered (test/mcp-driver.py e2e): setting off -> no socket and the "turn it on"
# error; on -> 700 directory and 600 socket; the legacy and 2026-07-28 flows for all
# twelve tools against the stub, with schema checks; nc -U, a python3 client and an
# ad-hoc helper copy all rejected; no TCP listener (lsof); off again -> socket gone;
# the helper replaced on disk while running -> refused with -67034, then recovers;
# a modified resource -> still served; get_logs redaction; the rate limit; latency.
#
# Approval (the helper's parent is the host that gets asked about): helpers are
# started through test/mcp-e2e/launcher.swift copies signed with test identifiers
# (bin/launcher, launcher-b, launcher-p: Developer ID; launcher-adhoc: ad-hoc). The
# stub host's prompt is driven through a control file (SIGUSR2), its approvals store
# is $E2E/state/mcp-permissions.json (v2) with approved-hosts.json beside it as the v1
# mirror, it waits 3 s for an answer instead of 25, and its out-of-level cooldown is
# 2 s instead of 60. Suites: first-use prompt shared by concurrent calls, persistence
# across a host restart, decline, all twelve tools gated, a stored level changed in
# place, same path with a different signature, unsigned hosts by path, a parent that
# went away, an Apple shell parent, off/on keeping the answers, and P: permission
# levels (a Read only client, Allow Once / Deny / cooldown / unanswered / Always Allow
# on an out-of-level tool, the Custom record and the v1 mirror, a Full control client,
# and a level chosen at first use that does not cover the first call).
#
# Never runs launchctl, defaults, sudo or open, and never computes a path without
# "mcpe2e" in it. On exit (also INT/TERM): stops the host and any helper it started
# (each pid checked with ps first) and removes /tmp/anyway-scratch/mcp-e2e,
# /tmp/anyway-scratch/mcp-proto and the mcpe2e Application Support folder.
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="${1:-$ROOT/AnywayConnect.app}"
E2E=/tmp/anyway-scratch/mcp-e2e
HOSTAPP="$E2E/Host.app"
HOST_ID=me.kairyu.anywayconnect.mcpe2e
HELPER_ID=$HOST_ID.mcp
PROTO_DIR=/tmp/anyway-scratch/mcp-proto
ADHOC="$PROTO_DIR/anyway-mcp"
ADHOC_ID=me.kairyu.anywayconnect.mcpproto
HOST_PID=
BIN="$E2E/bin"
STATE="$E2E/state"
STORE="$STATE/approved-hosts.json"
CTL="$E2E/ctl"
LAUNCH_ID=$HOST_ID.launcher

die() { echo "error: $1" >&2; exit 1; }

# The home the code itself uses (the password database), not $HOME.
PWHOME=$(/usr/bin/python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
SUPPORT="$PWHOME/Library/Application Support/$HOST_ID"
SOCK="$SUPPORT/mcp/mcp.sock"
case "$SUPPORT" in
    */me.kairyu.anywayconnect.mcpe2e) ;;
    *) die "refusing a support path without the test identity: $SUPPORT" ;;
esac

# kill_if <pid> <case pattern for its command line>
kill_if() {
    case "${1:-}" in '' | *[!0-9]*) return 1 ;; esac
    _c=$(ps -o command= -p "$1" 2>/dev/null) || return 1
    # shellcheck disable=SC2254
    case "$_c" in
        $2) kill "$1" 2>/dev/null && printf '  stopped %s (%s)\n' "$1" "$_c"; return 0 ;;
    esac
    return 1
}

cleanup() {
    set +e
    # Every host it may have left: the first, the restarted one in host.pid, any other.
    for p in "$HOST_PID" "$(cat "$E2E/host.pid" 2>/dev/null)" \
             $(pgrep -f 'anyway-scratch/mcp-e2e/Host.app/Contents/MacOS/host' 2>/dev/null); do
        kill_if "$p" "*anyway-scratch/mcp-e2e/Host.app/Contents/MacOS/host*"
    done
    sleep 0.5
    for p in $(pgrep -f 'anyway-scratch/mcp-e2e/Host.app/Contents/MacOS/anyway-mcp' 2>/dev/null); do
        kill_if "$p" "*anyway-scratch/mcp-e2e/Host.app/Contents/MacOS/anyway-mcp*"
    done
    for p in $(pgrep -f 'anyway-scratch/mcp-e2e/bin/launcher' 2>/dev/null); do
        kill_if "$p" "*anyway-scratch/mcp-e2e/bin/launcher*"
    done
    if [ -n "${KEEP_EVIDENCE:-}" ] && [ -f "$E2E/host.log" ]; then
        mkdir -p "$KEEP_EVIDENCE" && cp "$E2E/host.log" "$KEEP_EVIDENCE/host.log"
    fi
    rm -rf "$E2E" "$PROTO_DIR" "$SUPPORT"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# --- Preconditions -------------------------------------------------------------
avail_kb=$(df -k / | awk 'NR == 2 { print $4 }')
[ "${avail_kb:-0}" -ge 3145728 ] || die "less than 3 GiB free on /; free some space first"
if pgrep -f 'anyway-scratch/mcp-e2e/' >/dev/null 2>&1; then
    die "something from a previous run is still running under /tmp/anyway-scratch/mcp-e2e/"
fi
SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application" |
          head -1 | sed 's/.*"\(.*\)".*/\1/')
[ -n "$SIGN_ID" ] || die "needs a 'Developer ID Application' identity in the keychain"
[ -x "$APP/Contents/MacOS/anyway-mcp" ] || die "no helper in $APP (build first)"
[ -d "$APP/Contents/Frameworks/Sparkle.framework" ] || die "no Sparkle.framework in $APP"

# --- Build Host.app ------------------------------------------------------------
echo "--- building $HOSTAPP ---"
rm -rf "$E2E" "$SUPPORT"
mkdir -p "$HOSTAPP/Contents/MacOS" "$HOSTAPP/Contents/Resources" "$HOSTAPP/Contents/Frameworks"
cat > "$HOSTAPP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>$HOST_ID</string>
    <key>CFBundleExecutable</key><string>host</string>
    <key>CFBundleName</key><string>MCPE2EHost</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>9.9.9</string>
    <key>CFBundleVersion</key><string>999</string>
</dict>
</plist>
PLIST
/usr/bin/swiftc -O -target "$(uname -m)-apple-macos14.0" \
    -framework Foundation -framework Security \
    -o "$HOSTAPP/Contents/MacOS/host" \
    "$ROOT/AnywayConnect/PrivilegedProtocol.swift" \
    "$ROOT/AnywayConnect/MCPWire.swift" \
    "$ROOT/AnywayConnect/MCPHostIdentity.swift" \
    "$ROOT/AnywayConnect/MCPHostApprovals.swift" \
    "$ROOT/AnywayConnect/MCPPermissions.swift" \
    "$ROOT/AnywayConnect/MCPServer.swift" \
    "$ROOT/AnywayConnect/MCPLogRedactor.swift" \
    "$ROOT/AnywayConnect/HelperLog.swift" \
    "$ROOT/AnywayConnect/PrivilegedRoute.swift" \
    "$ROOT/AnywayConnect/SplitTunnelRules.swift" \
    "$ROOT/AnywayConnect/ProxyRules.swift" \
    "$ROOT/AnywayConnect/MCPRouting.swift" \
    "$ROOT/test/mcp-e2e/host.swift"
cp "$APP/Contents/MacOS/anyway-mcp" "$HOSTAPP/Contents/MacOS/anyway-mcp"
ditto "$APP/Contents/Frameworks/Sparkle.framework" "$HOSTAPP/Contents/Frameworks/Sparkle.framework"
echo "resource" > "$HOSTAPP/Contents/Resources/x.txt"
# Inner to outer, as build-app.sh does. --timestamp=none: no request to Apple's TSA.
codesign -f -s "$SIGN_ID" --timestamp=none --options runtime --identifier "$HELPER_ID" \
    "$HOSTAPP/Contents/MacOS/anyway-mcp" 2>/dev/null
codesign -f -s "$SIGN_ID" --timestamp=none --options runtime --identifier "$HOST_ID" \
    "$HOSTAPP" 2>/dev/null
codesign --verify --deep --strict "$HOSTAPP" || die "Host.app does not verify"

# --- Launchers: stand-in AI assistant hosts with known signatures ----------------
mkdir -p "$BIN"
/usr/bin/swiftc -O -target "$(uname -m)-apple-macos14.0" -o "$E2E/launcher.build" \
    "$ROOT/test/mcp-e2e/launcher.swift"
for spec in "launcher:$LAUNCH_ID" "launcher-b:${LAUNCH_ID}b" "launcher-p:${LAUNCH_ID}p"; do
    cp "$E2E/launcher.build" "$BIN/${spec%%:*}"
    codesign -f -s "$SIGN_ID" --timestamp=none --options runtime --identifier "${spec#*:}" \
        "$BIN/${spec%%:*}" 2>/dev/null
done
cp "$E2E/launcher.build" "$BIN/launcher-adhoc"
codesign -f -s - --identifier "${LAUNCH_ID}adhoc" "$BIN/launcher-adhoc" 2>/dev/null
mkdir -m 700 "$STATE"

# --- Identity gate ---------------------------------------------------------------
# Nothing is spawned unless each copy carries exactly the test identity it should.
gate() {  # <path> <line>...
    _p="$1"; shift
    _info=$(codesign -dvv "$_p" 2>&1)
    for _w in "$@"; do
        printf '%s\n' "$_info" | grep -qx "$_w" || { printf '%s\n' "$_info" >&2; die "$_p lacks '$_w'"; }
    done
}
TEAM=$(codesign -dvv "$HOSTAPP" 2>&1 | sed -n 's/^TeamIdentifier=//p')
case "$TEAM" in '' | 'not set') die "Host.app has no Team ID" ;; esac
gate "$HOSTAPP/Contents/MacOS/anyway-mcp" "Identifier=$HELPER_ID" "TeamIdentifier=$TEAM"
gate "$HOSTAPP" "Identifier=$HOST_ID" "TeamIdentifier=$TEAM"
mkdir -p "$PROTO_DIR"
rm -f "$ADHOC"
cp "$APP/Contents/MacOS/anyway-mcp" "$ADHOC"
codesign -f -s - --identifier "$ADHOC_ID" "$ADHOC" 2>/dev/null
gate "$ADHOC" "Identifier=$ADHOC_ID" "Signature=adhoc" "TeamIdentifier=not set"
gate "$BIN/launcher" "Identifier=$LAUNCH_ID" "TeamIdentifier=$TEAM"
gate "$BIN/launcher-b" "Identifier=${LAUNCH_ID}b" "TeamIdentifier=$TEAM"
gate "$BIN/launcher-p" "Identifier=${LAUNCH_ID}p" "TeamIdentifier=$TEAM"
gate "$BIN/launcher-adhoc" "Identifier=${LAUNCH_ID}adhoc" "Signature=adhoc" "TeamIdentifier=not set"
echo "identities: helper $HELPER_ID, host $HOST_ID (team $TEAM); ad-hoc copy $ADHOC_ID; launchers $LAUNCH_ID{,b,p,adhoc}"

# --- Run -------------------------------------------------------------------------
"$HOSTAPP/Contents/MacOS/host" --log "$ROOT/test/mcp-e2e/fixture.log" \
    --helper-log "$ROOT/test/mcp-e2e/fixture-helper.log" \
    --store "$STORE" --approval-wait 3 --escalation-cooldown 2 --ctl "$CTL" --disabled \
    > "$E2E/host.out" 2> "$E2E/host.log" &
HOST_PID=$!
sleep 1
kill -0 "$HOST_PID" 2>/dev/null || { cat "$E2E/host.log" >&2; die "the host did not start"; }
grep -q "host: started" "$E2E/host.log" || { cat "$E2E/host.log" >&2; die "the host did not report starting"; }
# The restart command: the same argv without --disabled, so the restarted host is on.
HOST_CMD=$(/usr/bin/python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' \
    "$HOSTAPP/Contents/MacOS/host" --log "$ROOT/test/mcp-e2e/fixture.log" \
    --helper-log "$ROOT/test/mcp-e2e/fixture-helper.log" \
    --store "$STORE" --approval-wait 3 --escalation-cooldown 2 --ctl "$CTL")

if /usr/bin/python3 "$ROOT/test/mcp-driver.py" e2e \
        --helper "$HOSTAPP/Contents/MacOS/anyway-mcp" \
        --sock "$SOCK" \
        --host-log "$E2E/host.log" \
        --host-pid "$HOST_PID" \
        --adhoc-helper "$ADHOC" \
        --resource "$HOSTAPP/Contents/Resources/x.txt" \
        --sign-id "$SIGN_ID" \
        --work "$E2E" \
        --helper-err "$E2E/helper.err" \
        --bin "$BIN" \
        --launcher-build "$E2E/launcher.build" \
        --team "$TEAM" \
        --store "$STORE" \
        --ctl "$CTL" \
        --host-pid-file "$E2E/host.pid" \
        --host-cmd "$HOST_CMD"; then
    rc=0
else
    rc=$?
fi
echo "--- host.log (MCP lines) ---"
grep -E "MCP|host:|stub-prompt" "$E2E/host.log" | sed 's/^/  /' | tail -n 60
exit "$rc"
