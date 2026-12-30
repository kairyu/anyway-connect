#!/bin/sh
#
# AppKit harness for MCP permission levels (test/mcp-permissions-ui/main.swift): the
# first prompt's Access popup (Read only by default) and Don't Allow, the out-of-level
# prompt's Allow Once / Always Allow This Tool / Deny, their keys and the one-second
# arming, and Settings ▸ AI Assistants' Access popups, confirmation, Custom… checklist,
# context menu, Remove and Remove All, driven through the real gate, and a level change
# or Remove in Settings closing an open out-of-level prompt.
#
# Builds every app source except main.swift with the harness's own main.swift into
# /tmp/anyway-scratch/a, the workspace's one scratch binary, linking the Sparkle
# framework from the built bundle given as $1 (default AnywayConnect.app). Stores live
# under /tmp/anyway-scratch/mcp-ui; the live config is never read or written, and the
# app never activates itself. Screenshots (shot-first-use.png, shot-escalation.png,
# shot-pane-levels.png, shot-pane-custom.png) are copied to $SHOTS_DIR when it is set,
# then deleted from the scratch directory.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/AnywayConnect.app}"
case "$APP" in /*) ;; *) APP="$ROOT/$APP" ;; esac
FW="$APP/Contents/Frameworks"
if [ ! -d "$FW/Sparkle.framework" ]; then
    echo "== RESULT: no $FW/Sparkle.framework; run ./build-app.sh first =="
    exit 1
fi
D=/tmp/anyway-scratch
SHOTS="shot-first-use.png shot-escalation.png shot-pane-levels.png shot-pane-custom.png"
mkdir -p "$D"
rm -f "$D"/*.swift
for f in "$ROOT"/AnywayConnect/*.swift; do
    [ "$(basename "$f")" = "main.swift" ] || cp "$f" "$D/" || exit 1
done
cp "$ROOT/test/mcp-permissions-ui/main.swift" "$D/main.swift" || exit 1
if ! (cd "$D" && /usr/bin/swiftc -O -target "$(uname -m)-apple-macos14.0" \
        -framework AppKit -framework Foundation -framework ServiceManagement \
        -framework SystemConfiguration -framework Security \
        -F "$FW" -framework Sparkle -Xlinker -rpath -Xlinker "$FW" \
        -suppress-warnings *.swift -o a); then
    echo "== RESULT: compile failed =="
    rm -f "$D"/*.swift
    exit 1
fi
if command -v timeout >/dev/null 2>&1; then
    (cd "$D" && ANYWAY_SINGLE_INSTANCE=0 timeout 90 ./a)
else
    (cd "$D" && ANYWAY_SINGLE_INSTANCE=0 perl -e 'alarm shift; exec @ARGV' 90 ./a)
fi
status=$?
rm -f "$D"/*.swift
for s in $SHOTS; do
    if [ -f "$D/$s" ]; then
        if [ -n "${SHOTS_DIR:-}" ]; then
            mkdir -p "$SHOTS_DIR" && cp "$D/$s" "$SHOTS_DIR/$s"
        fi
        rm -f "$D/$s"
    elif [ "$status" -eq 0 ]; then
        echo "FAIL: no screenshot $s"
        status=1
    fi
done
exit "$status"
