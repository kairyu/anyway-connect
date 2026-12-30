#!/bin/sh
#
# AppKit harness for the app's window keys and menu rows (test/window-keys/main.swift):
# ⌘W closes the Status and Settings windows through the hidden main menu's File ▸
# Close, the menu's Status… shortcut and its uniqueness, and the public IP rows (one,
# or two with split routing) retitled in place, the Gateway row, General's collapsed
# helper detail line, Reconnect (menu rows, Overview button, plan and sequencing),
# and Profiles ▸ Proxy (rules, reordering, port, pop-up, Copy, remembered tool).
#
# Builds every app source except main.swift with the harness's own main.swift into
# /tmp/anyway-scratch/a, the workspace's one scratch binary, linking the Sparkle
# framework from the built bundle given as $1 (default AnywayConnect.app). Shows its
# windows with orderFrontRegardless and never activates the app; never reads or writes
# the live config, and never starts the privileged helper's poll.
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
mkdir -p "$D"
rm -f "$D"/*.swift
for f in "$ROOT"/AnywayConnect/*.swift; do
    [ "$(basename "$f")" = "main.swift" ] || cp "$f" "$D/" || exit 1
done
cp "$ROOT/test/window-keys/main.swift" "$D/main.swift" || exit 1
if ! (cd "$D" && /usr/bin/swiftc -O -target "$(uname -m)-apple-macos14.0" \
        -framework AppKit -framework Foundation -framework ServiceManagement \
        -framework SystemConfiguration -framework Security \
        -F "$FW" -framework Sparkle -Xlinker -rpath -Xlinker "$FW" \
        -suppress-warnings *.swift -o a); then
    echo "== RESULT: compile failed =="
    rm -f "$D"/*.swift
    exit 1
fi
SRC="$ROOT/AnywayConnect/AppDelegate.swift"
# The harness builds real panes, and a pane that writes would hit the user's live
# config (it once switched off "Show public IP" and auto-reconnect on every run).
LIVE="$HOME/.config/anyway-connect/config.json"
live_sum() { if [ -f "$LIVE" ]; then shasum "$LIVE" | cut -d' ' -f1; else echo absent; fi; }
before="$(live_sum)"
if command -v timeout >/dev/null 2>&1; then
    (cd "$D" && ANYWAY_SINGLE_INSTANCE=0 timeout 60 ./a "$SRC")
else
    (cd "$D" && ANYWAY_SINGLE_INSTANCE=0 perl -e 'alarm shift; exec @ARGV' 60 ./a "$SRC")
fi
status=$?
rm -f "$D"/*.swift
if [ "$(live_sum)" != "$before" ]; then
    echo "FAIL: the harness changed the live config ($LIVE)"
    echo "== RESULT: the live config was written =="
    exit 1
fi
exit "$status"
