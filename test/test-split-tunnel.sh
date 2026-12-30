#!/bin/sh
#
# Swift harness for split tunnelling: entry parsing and matching, the proxy rules, DNS
# wire parsing, config decode and v1 migration, the session and server-routes files,
# the connect payload, and the anyway-dnsroute forwarder: its config, upstream
# policy, route bookkeeping and request handling, with a recording route executor and
# a scripted transport (no port 53, no /sbin/route), and the Local VPN proxy: its
# SOCKS5 parser and rule decision, plus listeners on 127.0.0.1:11999 and 11997 (seams
# standing in for the utun and the physical interface), with no session file
# (never 11080, which the user's running app may hold, and never /var/run).
# The app's live-update timing (LiveSplitScheduler, on a fake clock), the route-owner
# probe (pid files in the scratch directory) and XPC message delivery through
# PrivilegedWork (an anonymous NSXPCListener in this process) are covered too.
# It also decodes config/config.sample.json, passed in ANYWAY_SAMPLE_CONFIG, and runs
# scripts/route-wrapper.sh (ANYWAY_ROUTE_WRAPPER) through its non-root test seam, so
# the dnsroute.conf it writes is parsed by the owner's DNSRouteConfig and AckState's
# text is read by the wrapper's own read_ack.
#
# Builds the Foundation-only sources together with test/split-tunnel/main.swift into
# /tmp/anyway-scratch/a. The fixed directory and binary name are the workspace rule:
# every distinct executable path costs a separate approval prompt locally. No AppKit
# file is compiled, and nothing touches ConfigStore.shared or the live config.
#
# Exits with the harness's status; a compile error exits non-zero.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
D=/tmp/anyway-scratch
mkdir -p "$D"
rm -f "$D"/*.swift
for f in PrivilegedProtocol.swift SplitTunnelRules.swift ProxyRules.swift DNSWire.swift Config.swift \
         ServerRoutes.swift SplitPayload.swift LocalProxy.swift; do
    cp "$ROOT/AnywayConnect/$f" "$D/" || exit 1
done
if [ -d "$ROOT/AnywayDNSRoute" ]; then
    for f in "$ROOT"/AnywayDNSRoute/*.swift; do
        [ -f "$f" ] || continue
        [ "$(basename "$f")" = "main.swift" ] || cp "$f" "$D/" || exit 1
    done
fi
cp "$ROOT/test/split-tunnel/main.swift" "$D/main.swift" || exit 1

if ! (cd "$D" && /usr/bin/swiftc -O -target "$(uname -m)-apple-macos14.0" \
        -framework Foundation -framework Security -framework SystemConfiguration \
        *.swift -o a); then
    echo "== RESULT: compile failed =="
    rm -f "$D"/*.swift
    exit 1
fi

# CI runners have no coreutils timeout; perl's alarm does the same job.
if command -v timeout >/dev/null 2>&1; then
    (cd "$D" && ANYWAY_SINGLE_INSTANCE=0 ANYWAY_SAMPLE_CONFIG="$ROOT/config/config.sample.json" \
        ANYWAY_ROUTE_WRAPPER="$ROOT/scripts/route-wrapper.sh" timeout 60 ./a)
else
    (cd "$D" && ANYWAY_SINGLE_INSTANCE=0 ANYWAY_SAMPLE_CONFIG="$ROOT/config/config.sample.json" \
        ANYWAY_ROUTE_WRAPPER="$ROOT/scripts/route-wrapper.sh" perl -e 'alarm shift; exec @ARGV' 60 ./a)
fi
status=$?
rm -f "$D"/*.swift
exit "$status"
