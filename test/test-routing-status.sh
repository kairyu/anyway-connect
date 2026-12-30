#!/bin/sh
#
# Swift harness for the routing status model (AnywayConnect/RoutingStatus.swift): the
# netstat, route-owner ack and pre-route log parsers, the status of each list entry in
# both modes and their priority, the Split tunnel line's notice and badge (Local network
# included), the Removing… state of an entry removed while connected, the Status
# window's summary, route rows and server-routes texts, and the public IP model: the
# plan for one or both addresses, the reading, the monitor's menu rows and the HTTP body;
# Settings ▸ General's Privileged helper detail (PrivilegedRoute.swift) per state, and
# the Local VPN proxy's per-tool examples (LocalProxyClientConfig.swift).
#
# Builds the Foundation-only sources together with test/routing-status/main.swift into
# /tmp/anyway-scratch/a, the workspace's one scratch binary. Every input is a literal
# fixture: netstat isn't run, nothing under /var/run is read, and the live config is
# never read or written.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
D=/tmp/anyway-scratch
mkdir -p "$D"
rm -f "$D"/*.swift
for f in PrivilegedProtocol.swift SplitTunnelRules.swift ProxyRules.swift Config.swift ServerRoutes.swift SplitPayload.swift MCPWire.swift \
         MCPRouting.swift RoutingStatus.swift HelperLog.swift PublicIP.swift PrivilegedRoute.swift \
         LocalProxyClientConfig.swift; do
    cp "$ROOT/AnywayConnect/$f" "$D/" || exit 1
done
cp "$ROOT/test/routing-status/main.swift" "$D/main.swift" || exit 1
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
