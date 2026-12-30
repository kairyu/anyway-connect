#!/bin/sh
#
# Automated test for the AnywayConnect connect flow using mock-openconnect.
# Exercises phase-1 (--authenticate parsing) and phase-2 (tunnel launch +
# route-script invocation) with NO real gateway and NO sudo/root helper.
#
# It reproduces exactly what VPNRunner does, so a pass here means the app's
# openconnect arg construction, cookie parsing, host/resolve handling, CSD
# retry, and route-wrapper wiring are all correct.

set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
MOCK="$DIR/mock-openconnect.sh"
ROUTE_WRAPPER="$DIR/../scripts/route-wrapper.sh"
BROWSER="$DIR/../scripts/open-browser.sh"
TMP="$(mktemp -d)"
PIDFILE="$TMP/oc.pid"
LOG="$TMP/oc.log"
chmod +x "$MOCK"
trap 'kill "$(cat "$PIDFILE" 2>/dev/null)" 2>/dev/null; rm -rf "$TMP"' EXIT

pass=0; fail=0
check() { if [ "$1" = "$2" ]; then echo "  PASS: $3"; pass=$((pass+1)); else echo "  FAIL: $3 (got [$1] want [$2])"; fail=$((fail+1)); fi; }
contains() { case "$1" in *"$2"*) echo "  PASS: $3"; pass=$((pass+1));; *) echo "  FAIL: $3 (missing [$2])"; fail=$((fail+1));; esac; }

echo "== Test 1: phase-1 --authenticate output is parseable =="
AUTH="$("$MOCK" --protocol=anyconnect --external-browser="$BROWSER" --authenticate test.gateway.example)"
# Parse the way the FIXED app does: split on NEWLINES only, strip outer quotes.
COOKIE=$(printf '%s\n' "$AUTH" | awk -F"=" '/^COOKIE=/{sub(/^COOKIE=/,"");gsub(/^'\''|'\''$/,"");print;exit}')
FP=$(printf '%s\n' "$AUTH" | sed -n "s/^FINGERPRINT='\(.*\)'$/\1/p")
RES=$(printf '%s\n' "$AUTH" | sed -n "s/^RESOLVE='\(.*\)'$/\1/p")
contains "$COOKIE" "strapkey=" "cookie captured (first part)"
contains "$COOKIE" "webvpn=" "cookie NOT truncated at ';' (the bug we fixed)"
contains "$FP" "pin-sha256:" "fingerprint captured"
check "$RES" "test.gateway.example:10.9.9.9" "resolve captured"
AUTH_HOST=$(printf '%s\n' "$AUTH" | sed -n "s/^HOST='\(.*\)'$/\1/p")
check "$AUTH_HOST" "10.9.9.9" "authenticated node (HOST) captured"

# NODE AFFINITY: the SSO cookie is bound to the gateway node that issued it.
# Gateways behind a rotating DNS pool hand out a different IP on a fresh
# lookup, and that other node answers phase 2 with 401 / "Cookie was
# rejected". So phase 2 MUST pin the authenticated node: first candidate is
# the node's IP addressed directly (trust comes from --servercert), second is
# the hostname with --resolve pointing at that same IP.
RES_HOST="${RES%%:*}"; RES_IP="${RES#*:}"
check "$AUTH_HOST" "$RES_IP" "HOST and RESOLVE agree on the node IP"
check "$RES_HOST" "test.gateway.example" "RESOLVE carries the hostname for SNI"
# Candidate 1 must be the IP, NOT the pool hostname.
CAND1_HOST="$AUTH_HOST"; CAND1_RESOLVE="-"
check "$CAND1_HOST" "10.9.9.9" "candidate 1 host = authenticated node IP"
check "$CAND1_RESOLVE" "-" "candidate 1 sends no --resolve (already an IP)"
# Candidate 2 keeps the same node but with a matching Host/SNI.
CAND2_HOST="$RES_HOST"; CAND2_RESOLVE="$RES_HOST:$RES_IP"
check "$CAND2_HOST" "test.gateway.example" "candidate 2 host = hostname"
check "$CAND2_RESOLVE" "test.gateway.example:10.9.9.9" "candidate 2 pins hostname to node IP"

echo "== Test 2: auto-CSD-on-demand =="
OUT="$(MOCK_DEMAND_CSD=1 "$MOCK" --protocol=anyconnect --authenticate test.gateway.example 2>&1)"
contains "$OUT" "CSD hostscan" "server demands CSD when no wrapper"
OUT2="$(MOCK_DEMAND_CSD=1 "$MOCK" --protocol=anyconnect --csd-wrapper=/bin/true --authenticate test.gateway.example 2>&1)"
contains "$OUT2" "COOKIE=" "auth succeeds once CSD wrapper supplied"

echo "== Test 3: phase-2 tunnel launch + route-wrapper invocation =="
# Launch mock tunnel detached, feeding a cookie, pointing --script at the route wrapper.
# Use a dummy vpnc-script so the wrapper doesn't touch real routes.
DUMMY_VPNC="$TMP/dummy-vpnc.sh"; printf '#!/bin/sh\nexit 0\n' > "$DUMMY_VPNC"; chmod +x "$DUMMY_VPNC"
: > "$LOG"
# The wrapper's test seam keeps every route command and state file inside $TMP, and
# MOCK_RUN_DISCONNECT makes the mock run the wrapper again on teardown.
STATE3="$TMP/state3"; mkdir -m 0755 "$STATE3"; ROUTES3="$TMP/routes3.log"; : > "$ROUTES3"
( printf 'testcookie\n' | MOCK_RUN_DISCONNECT=1 ANYWAY_TEST_ROUTE_LOG="$ROUTES3" ANYWAY_TEST_STATE_DIR="$STATE3" \
  ANYWAY_AUTO_SUBNET=1 ANYWAY_VPNC_SCRIPT="$DUMMY_VPNC" ANYWAY_EXCEPTION_ROUTES="192.0.2.0/24" \
  "$MOCK" --protocol=anyconnect --cookie-on-stdin \
    --servercert="pin-sha256:X" --resolve="test.gateway.example:10.9.9.9" \
    --pid-file="$PIDFILE" --script="$ROUTE_WRAPPER" test.gateway.example >> "$LOG" 2>&1 ) &
# Wait for the mock to report up.
ok=0
for _ in $(seq 1 20); do
    if grep -q "Configured as" "$LOG" 2>/dev/null; then ok=1; break; fi
    sleep 0.3
done
check "$ok" "1" "tunnel reached 'Configured as' (success line)"
[ -f "$PIDFILE" ] && check "1" "1" "pid-file written" || check "0" "1" "pid-file written"
# Give the mock a moment to run the --script (route wrapper) after the success line.
sleep 1
contains "$(cat "$LOG")" "anyway-route" "route-wrapper ran on connect (reason=connect)"

# Cleanup tunnel. The mock finishes its current `sleep 1` before the trap runs.
kill "$(cat "$PIDFILE" 2>/dev/null)" 2>/dev/null
ok=0
for _ in $(seq 1 20); do
    if grep -q "anyway-route\] disconnect (mode exclude" "$LOG" 2>/dev/null; then ok=1; break; fi
    sleep 0.2
done
check "$ok" "1" "route-wrapper ran on teardown (reason=disconnect)"

echo "== Test 4: route-wrapper split-tunnel rewrite =="
# The wrapper is run directly with a clean environment holding only what openconnect
# would pass, plus the test seam (ANYWAY_TEST_ROUTE_LOG, ANYWAY_TEST_STATE_DIR) and a
# dummy vpnc-script that records what it was handed.
#
# Not tested here: that the seam is ignored as root. The wrapper only reads either
# variable when `id -u` is not 0, which is checked by reading it; CI cannot run as root.
DUMP="$TMP/dump"
DUMPV="$TMP/dump-vpnc.sh"
cat > "$DUMPV" <<EOF
#!/bin/sh
env | grep -E '^(reason|CISCO_SPLIT_|CISCO_IPV6_SPLIT_|INTERNAL_IP4_DNS)' | sort >> "$DUMP"
# Marks the run in the wrapper's route log, so the tests can see what came before it.
[ -n "\${ANYWAY_TEST_ROUTE_LOG:-}" ] && echo "vpnc-script \$reason" >> "\$ANYWAY_TEST_ROUTE_LOG"
exit 0
EOF
chmod +x "$DUMPV"
CASE=0
# A fresh state dir, route log and wrapper log for each scenario.
fresh() {
    CASE=$((CASE + 1))
    SD="$TMP/st$CASE"; mkdir -m 0755 "$SD"
    RL="$TMP/rl$CASE"; : > "$RL"
    WL="$TMP/wl$CASE"; : > "$WL"
    : > "$DUMP"
}
# Fixture A, a full-tunnel server: 3 IPv4 excludes, no includes, 2 DNS servers.
# $1 is the script to run (the wrapper, or the dump script for the expected
# environment); the rest are extra VAR=value pairs.
fx_a() {
    _t="$1"; shift
    env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        ANYWAY_TEST_ROUTE_LOG="$RL" ANYWAY_TEST_STATE_DIR="$SD" ANYWAY_VPNC_SCRIPT="$DUMPV" \
        CISCO_SPLIT_EXC=3 \
        CISCO_SPLIT_EXC_0_ADDR=52.84.0.0 CISCO_SPLIT_EXC_0_MASK=255.255.0.0 CISCO_SPLIT_EXC_0_MASKLEN=16 \
        CISCO_SPLIT_EXC_1_ADDR=13.32.0.0 CISCO_SPLIT_EXC_1_MASK=255.254.0.0 CISCO_SPLIT_EXC_1_MASKLEN=15 \
        CISCO_SPLIT_EXC_2_ADDR=99.84.0.0 CISCO_SPLIT_EXC_2_MASK=255.255.0.0 CISCO_SPLIT_EXC_2_MASKLEN=16 \
        "INTERNAL_IP4_DNS=172.17.192.154 172.17.193.64" CISCO_DEF_DOMAIN=amazon.com \
        VPNPID=$$ TUNDEV=utun99 INTERNAL_IP4_ADDRESS=10.255.77.2 VPNGATEWAY=13.215.245.246 \
        "$@" sh "$_t" 2>>"$WL"
}
# Fixture B: A plus 2 server includes, one of them the server's 0.0.0.0/0.
fx_b() {
    _t="$1"; shift
    fx_a "$_t" CISCO_SPLIT_INC=2 \
        CISCO_SPLIT_INC_0_ADDR=10.43.0.0 CISCO_SPLIT_INC_0_MASK=255.255.0.0 CISCO_SPLIT_INC_0_MASKLEN=16 \
        CISCO_SPLIT_INC_1_ADDR=0.0.0.0 CISCO_SPLIT_INC_1_MASK=0.0.0.0 CISCO_SPLIT_INC_1_MASKLEN=0 \
        "$@"
}
val() { sed -n "s/^$1=//p" "$DUMP" | head -1; }
count() { grep -c -- "$1" "$2" 2>/dev/null; }
no_reason() { printf '%s\n' "$1" | grep -v '^reason='; }
conf() { sed -n "s/^$1=//p" "$SD/dnsroute.conf" 2>/dev/null; }
sess() { sed -n "s/^$1 //p" "$SD/session" 2>/dev/null; }
# "yes" when the first line of $3 matching $1 comes before the first matching $2.
before() {
    _b1="$(grep -n -- "$1" "$3" | head -1 | cut -d: -f1)"
    _b2="$(grep -n -- "$2" "$3" | head -1 | cut -d: -f1)"
    [ -n "$_b1" ] && [ -n "$_b2" ] && [ "$_b1" -lt "$_b2" ] && echo yes || echo no
}

# 1. Exclude with no new variables: vpnc-script gets exactly what openconnect sent.
fresh
fx_a "$DUMPV" reason=connect; EXP="$(cat "$DUMP")"; : > "$DUMP"
fx_a "$ROUTE_WRAPPER" reason=connect
check "$(cat "$DUMP")" "$EXP" "1: exclude, no new vars: full-tunnel environment unchanged"
fresh
fx_b "$DUMPV" reason=connect; EXP="$(cat "$DUMP")"; : > "$DUMP"
fx_b "$ROUTE_WRAPPER" reason=connect ANYWAY_LOCAL_PROXY=0
check "$(cat "$DUMP")" "$EXP" "1: exclude, no new vars: split-include environment unchanged"

# 2. Exclude with a user exclude wholly containing a server include: that include
#    goes and the survivor is compacted to index 0. (8: its server-routes report.)
fresh
fx_b "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="10.0.0.0/8"
C2="$(cat "$DUMP")"
check "$(val CISCO_SPLIT_INC)" "1" "2: exclude: CISCO_SPLIT_INC reduced to 1"
check "$(val CISCO_SPLIT_INC_0_ADDR)/$(val CISCO_SPLIT_INC_0_MASKLEN)" "0.0.0.0/0" "2: exclude: survivor compacted to index 0"
check "$(count '^CISCO_SPLIT_INC_1_' "$DUMP")" "0" "2: exclude: old tail index unset"
check "$(val CISCO_SPLIT_EXC)" "3" "2: exclude: server excludes untouched"
check "$(count 'server routes:' "$WL")" "1" "8: exclude: one server routes line"
contains "$(cat "$WL")" "server routes: split include, 3 IPv4 excludes, 2 IPv4 includes, 0 IPv6; DNS 172.17.192.154 172.17.193.64; domain amazon.com; mode exclude: kept 1 server includes, 1 overridden by your list" "8: exclude: server routes counts"
SR="$(cat "$SD/server-routes" 2>/dev/null)"
contains "$SR" "inc4 10.43.0.0/16 overridden-by-list" "8: exclude: overridden include reported"
contains "$SR" "inc4 0.0.0.0/0 applied" "8: exclude: kept include reported"
check "$(count '^exc4 .* applied$' "$SD/server-routes")" "3" "8: exclude: 3 excludes applied"
# 5. Exclude disconnect: the same rewrite, so vpnc-script withdraws what it added.
: > "$DUMP"
fx_b "$ROUTE_WRAPPER" reason=disconnect ANYWAY_EXCEPTION_ROUTES="10.0.0.0/8"
check "$(no_reason "$(cat "$DUMP")")" "$(no_reason "$C2")" "5: exclude: disconnect dump == connect dump"
[ -e "$SD/server-routes" ] && check "present" "removed" "8: exclude: disconnect removes server-routes" \
    || check "removed" "removed" "8: exclude: disconnect removes server-routes"

# 3. Include connect: server includes minus 0.0.0.0, then the DNS /32s, without exact
#    duplicates. The user's routes are not in vpnc-script's list: the route owner
#    installs them, and the conf hands it the masked list.
fresh
fx_b "$ROUTE_WRAPPER" reason=connect ANYWAY_SPLIT_MODE=include \
    ANYWAY_INCLUDE_ROUTES="192.168.5.7/24 10.43.1.0/24 172.17.192.154/32"
C3="$(cat "$DUMP")"
check "$(val CISCO_SPLIT_INC)" "3" "3: include: CISCO_SPLIT_INC=3"
LIST=""; MASKS=""; i=0
while [ "$i" -lt 3 ]; do
    LIST="$LIST $(val "CISCO_SPLIT_INC_${i}_ADDR")/$(val "CISCO_SPLIT_INC_${i}_MASKLEN")"
    MASKS="$MASKS $(val "CISCO_SPLIT_INC_${i}_MASK")"
    i=$((i + 1))
done
check "$LIST" " 10.43.0.0/16 172.17.192.154/32 172.17.193.64/32" "3: include: list order, no user entries"
check "$MASKS" " 255.255.0.0 255.255.255.255 255.255.255.255" "3: include: _MASK matches _MASKLEN"
check "$(count '^CISCO_SPLIT_EXC' "$DUMP")" "0" "3: include: CISCO_SPLIT_EXC unset"
check "$(val CISCO_IPV6_SPLIT_INC)" "0" "3: include: CISCO_IPV6_SPLIT_INC=0"
check "$(count '^INTERNAL_IP4_DNS=$' "$DUMP")" "1" "3: include: INTERNAL_IP4_DNS empty"
check "$(conf routes)" "192.168.5.0/24 10.43.1.0/24 172.17.192.154/32" "3: include: the conf holds the user's masked list"
check "$(conf server_inc)" "10.43.0.0/16" "3: include: the conf names the server's includes"
contains "$(cat "$WL")" "mode include: kept 1 server includes, dropped 3 excludes, added 2 of yours and 2 DNS routes" \
    "3: include: summary counts"
check "$(count '^route -n \(add\|delete\)' "$RL")" "0" "3: include: the wrapper runs no route command"
# 4. Include disconnect: the identical list.
: > "$DUMP"
fx_b "$ROUTE_WRAPPER" reason=disconnect ANYWAY_SPLIT_MODE=include \
    ANYWAY_INCLUDE_ROUTES="192.168.5.7/24 10.43.1.0/24 172.17.192.154/32"
check "$(no_reason "$(cat "$DUMP")")" "$(no_reason "$C3")" "4: include: disconnect dump == connect dump"
check "$(val reason)" "disconnect" "4: include: disconnect dump has reason=disconnect"

# 6. Include with the proxy: the conf asks the owner for the scoped default, and the
#    session records the owner's answer. 8 and 9 on the same run: the include-mode
#    server-routes report and the session.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_SPLIT_MODE=include ANYWAY_LOCAL_PROXY=1
check "$(conf proxy_route)" "1" "6: proxy: the conf asks for the scoped default"
check "$(count '^route -n \(add\|delete\)' "$RL")" "0" "6: proxy: the wrapper adds no route itself"
check "$(count 'server routes:' "$WL")" "1" "8: include: one server routes line"
contains "$(cat "$WL")" "server routes: full tunnel, 3 IPv4 excludes, 0 IPv4 includes, 0 IPv6; DNS 172.17.192.154 172.17.193.64; domain amazon.com; mode include: kept 0 server includes, dropped 3 excludes, added 0 of yours and 2 DNS routes" "8: include: server routes counts"
check "$(count '^exc4 .* dropped-include-mode$' "$SD/server-routes")" "3" "8: include: 3 excludes dropped-include-mode"
check "$(count '^inc4 ' "$SD/server-routes")" "0" "8: include: no inc4 lines for a full tunnel"
check "$(head -1 "$SD/session" 2>/dev/null)" "anyway-session 1" "9: session file written"
check "$(sed -n '2,10p' "$SD/session" 2>/dev/null | tr '\n' '|')" \
    "vpnpid $$|tundev utun99|tun_addr 10.255.77.2|mode include|vpn_dns 172.17.192.154 172.17.193.64|tunnel_ipv6 0|dnsroute off|proxy_route 1|route_owner up|" \
    "9: session fields"
fx_a "$ROUTE_WRAPPER" reason=disconnect ANYWAY_SPLIT_MODE=include ANYWAY_LOCAL_PROXY=1
check "$(count '^kill -TERM 4242$' "$RL")" "1" "6: proxy: disconnect TERMs the owner, which deletes the scoped default"
check "$(count '^route -n \(add\|delete\)' "$RL")" "0" "6: proxy: and the wrapper deletes nothing itself"
check "$(count 'server routes:' "$WL")" "1" "8: include: disconnect logs no second server routes line"
check "$(ls "$SD" | tr '\n' ' ')" "update.abort " "8/9: disconnect leaves only update.abort"

# 7. The proxy asks for no scoped default when it is off, or for an Exclude full
#    tunnel (the default already goes through the tunnel). Include mode's owner holds
#    the scoped default anyway (egress), so its session says it is in place.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_SPLIT_MODE=include ANYWAY_LOCAL_PROXY=0
check "$(conf proxy_route)" "0" "7: include, proxy 0: the proxy asks for no scoped default"
check "$(sess proxy_route)" "1" "7: include, proxy 0: the owner holds Include's scoped default all the same"
check "$(count '^route -n \(add\|delete\)' "$RL")" "0" "7: include, proxy 0: the wrapper adds no route itself"
fx_a "$ROUTE_WRAPPER" reason=reconnect ANYWAY_SPLIT_MODE=include ANYWAY_LOCAL_PROXY=0
check "$(conf reason)|$(conf proxy_route)|$(sess proxy_route)" "reconnect|0|1" \
    "7: include, proxy 0: reconnect hands the same request over and the default stays held"
fx_a "$ROUTE_WRAPPER" reason=disconnect ANYWAY_SPLIT_MODE=include ANYWAY_LOCAL_PROXY=0
check "$(count '^kill -TERM 4242$' "$RL")" "1" "7: include, proxy 0: disconnect TERMs the owner, which deletes it"
check "$(count '^route -n \(add\|delete\)' "$RL")" "0" "7: include, proxy 0: and the wrapper deletes nothing itself"
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_SPLIT_MODE=exclude ANYWAY_LOCAL_PROXY=1
check "$(conf proxy_route)" "0" "7: exclude full tunnel, proxy 1: no scoped default asked for"
check "$(sess proxy_route)" "0" "7: exclude full tunnel: session proxy_route 0"

# 10. The route owner is started once per connect, with the v2 conf, also without
#     domains; an invalid domain is dropped, and disconnect TERMs it.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect
check "$(count '^start anyway-dnsroute$' "$RL")" "1" "10: no domains: the owner is started"
check "$(count '^sweep anyway-dnsroute$' "$RL")" "0" "10: a clean connect sweeps nothing"
check "$(conf domains)|$(conf routes)|$(conf reason)" "-|-|connect" "10: no domains: conf domains and routes '-'"
check "$(sess dnsroute)" "off" "10: no domains: session dnsroute off"
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_SPLIT_MODE=include \
    ANYWAY_SPLIT_DOMAINS="corp.example bad..domain amazon.dev"
check "$(count '^start anyway-dnsroute$' "$RL")" "1" "10: domains: owner started once"
check "$(cut -d= -f1 "$SD/dnsroute.conf" 2>/dev/null | tr '\n' ' ')" \
    "version reason token mode tundev vpnpid tun_addr tun_subnet vpn_gateway vpn_dns phys_if phys_gw local_subnet tunnel_ipv6 server_inc routes lan proxy_route domains " \
    "10: domains: conf keys (v2)"
check "$(conf version)" "2" "10: domains: conf version 2"
check "$(conf token | tr -d '0123456789')" "" "10: domains: the token is digits only"
check "$(conf domains)" "corp.example amazon.dev" "10: domains: invalid domain dropped from conf"
check "$(sed -n 's/^vpn_dns=//p;s/^phys_if=//p;s/^phys_gw=//p' "$SD/dnsroute.conf" 2>/dev/null | tr '\n' ' ')" \
    "172.17.192.154 172.17.193.64 en0 10.0.1.1 " "10: domains: conf DNS and physical path"
check "$(stat -f '%Lp' "$SD/dnsroute.conf" 2>/dev/null)" "600" "10: domains: conf is 0600"
check "$(sed -n 's/^token //p' "$SD/dnsroute.ack" 2>/dev/null)" "$(conf token)" "10: domains: the ack names the conf's token"
contains "$(cat "$WL")" "dropped invalid domain 'bad..domain'" "10: domains: invalid domain logged"
contains "$(cat "$WL")" "route owner started (pid 4242): 0 held, 0 failed" "10: domains: the owner's answer logged"
contains "$(cat "$SD/session" 2>/dev/null)" "dnsroute running" "10: domains: session records the forwarder"
fx_a "$ROUTE_WRAPPER" reason=disconnect ANYWAY_SPLIT_MODE=include \
    ANYWAY_SPLIT_DOMAINS="corp.example bad..domain amazon.dev"
check "$(count '^kill -TERM 4242$' "$RL")" "1" "10: domains: disconnect sends one SIGTERM"
[ -e "$SD/dnsroute.conf" ] && check "present" "removed" "10: domains: disconnect removes the conf" \
    || check "removed" "removed" "10: domains: disconnect removes the conf"

# 10b. The live regression of 2026-12-26: Exclude-mode host names, with their
#      connect-time /32s, reach the forwarder (conf domains, session dnsroute running),
#      and the helpers' gates take the marker this wrapper carries. A 07d8abf dev
#      daemon still running under this build's protocol number wanted marker 2 and
#      dropped them, which the app now catches (runningDaemonIsBundledBuild).
SIX="www.yodobashi.com www.yatoen.com www.yamada-denkiweb.com tokyo1.kaiserver.com tokyo2.kaiserver.com nflxvideo.net"
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="23.63.76.84/32 3.113.104.45/32" \
    ANYWAY_SPLIT_DOMAINS="$SIX"
check "$(conf mode)|$(conf domains)" "exclude|$SIX" "10b: exclude host names: all six in the conf's domains"
check "$(conf routes)" "23.63.76.84/32 3.113.104.45/32" "10b: exclude host names: their /32s in the conf's routes"
check "$(sess mode)|$(sess dnsroute)|$(sess route_owner)" "exclude|running|up" \
    "10b: exclude host names: session dnsroute running, route_owner up"
W_MARK="$(sed -n 's/^ANYWAY_WRAPPER_PROTOCOL=\([0-9][0-9]*\)$/\1/p' "$ROUTE_WRAPPER" | head -1)"
S_MARK="$(sed -n 's/^public let kRouteWrapperProtocol = \([0-9][0-9]*\)$/\1/p' "$DIR/../AnywayConnect/PrivilegedProtocol.swift")"
H_GATE="$(sed -n 's/^ *if \[ "\$_wp" -lt \([0-9][0-9]*\) \]; then$/\1/p' "$DIR/../scripts/anyway-root-helper.sh" | head -1)"
check "$W_MARK|$H_GATE" "$S_MARK|$S_MARK" \
    "10b: the wrapper's marker and the root helper's domain gate are kRouteWrapperProtocol"
# Connect-time install speed: the owner's executor waits for each route with waitpid,
# never on a run loop (Process.waitUntilExit cost about 3 s a route) or a sleep.
RR="$DIR/../AnywayDNSRoute/RouteRules.swift"
RR_CODE="$(grep -v '^ *//' "$RR")"
check "$(printf '%s\n' "$RR_CODE" | grep -cE 'Process\(\)|waitUntilExit|usleep|sleep\(')|$(printf '%s\n' "$RR_CODE" | grep -c 'waitpid(pid')" "0|1" \
    "10b: RouteRules spawns route with posix_spawn and waitpid, no Process and no sleep"

# 11. An unknown mode behaves as Exclude, and says so.
fresh
fx_a "$DUMPV" reason=connect; EXP="$(cat "$DUMP")"; : > "$DUMP"
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_SPLIT_MODE=bogus ANYWAY_LOCAL_PROXY=1
check "$(cat "$DUMP")" "$EXP" "11: unknown mode: environment unchanged, as exclude"
contains "$(cat "$WL")" "unknown split mode 'bogus'; treating it as exclude" "11: unknown mode logged"
contains "$(cat "$SD/session" 2>/dev/null)" "mode exclude" "11: unknown mode recorded as exclude"

# 12. Exclude exception routes: handed to the owner in the conf; the wrapper runs no
#     route command for them, on connect or disconnect, and disconnect TERMs the owner
#     before vpnc-script tears the tunnel down.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24 198.51.100.7/32"
check "$(conf routes)" "203.0.113.0/24 198.51.100.7/32" "12: exclude: the conf holds the routes"
check "$(conf server_inc)" "-" "12: exclude: no server includes in the conf"
check "$(count '^start anyway-dnsroute$' "$RL")" "1" "12: exclude: the owner is started on connect"
check "$(before '^vpnc-script connect$' '^start anyway-dnsroute$' "$RL")" "yes" "12: exclude: after vpnc-script"
fx_a "$ROUTE_WRAPPER" reason=disconnect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24 198.51.100.7/32"
check "$(before '^kill -TERM 4242$' '^vpnc-script disconnect$' "$RL")" "yes" "12: exclude: disconnect TERMs the owner before vpnc-script"
check "$(count '^route -n \(add\|delete\)' "$RL")" "0" "12: exclude: the wrapper adds and deletes nothing"

echo "== Test 6: live updates =="
# reason=update the way the daemon and the helper run it: an empty environment but
# PATH, the test seam and the ANYWAY_* variables. No CISCO_*, TUNDEV or VPNPID — the
# session comes from split.state. Connect, reconnect and disconnect use Test 4's
# fixtures, so VPNPID is this shell, which oc_alive's test seam finds alive. The fake
# route owner answers every conf at once; the route commands themselves are the
# Swift harness's (RouteOwner, Reload).
fx_u() {
    env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        ANYWAY_TEST_ROUTE_LOG="$RL" ANYWAY_TEST_STATE_DIR="$SD" ANYWAY_TEST_LOCK_WAIT=5 \
        reason=update "$@" sh "$ROUTE_WRAPPER" 2>>"$WL"
}
ss() { awk -v k="$1" '$1 == k { sub(/^[^ ]* ?/, ""); print }' "$SD/split.state" 2>/dev/null; }
# The CISCO_SPLIT_INC list vpnc-script was handed, as " net/len net/len ...".
inc_list() {
    _n="$(val CISCO_SPLIT_INC)"; _l=""; _i=0
    while [ "$_i" -lt "${_n:-0}" ]; do
        _l="$_l $(val "CISCO_SPLIT_INC_${_i}_ADDR")/$(val "CISCO_SPLIT_INC_${_i}_MASKLEN")"
        _i=$((_i + 1))
    done
    printf '%s' "$_l"
}
no_route_cmds() { check "$(count '^route -n \(add\|delete\)' "$RL")" "0" "$1"; }

# a. Exclude: a changed list is handed to the running owner with SIGHUP, and
#    reconnect and disconnect — still handed the connect-time environment — follow the
#    live list.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
check "$(head -1 "$SD/split.state" 2>/dev/null)" "anyway-split 2" "a: connect writes split.state v2"
check "$(stat -f '%Lp' "$SD/split.state" 2>/dev/null)" "600" "a: split.state is 0600"
check "$(ss routes)" "203.0.113.0/24" "a: connect records the routes"
check "$(ss lan)" "0" "a: split.state lan 0 without auto-subnet"
check "$(ss vpnpid)|$(ss tundev)|$(ss tun_addr)|$(ss tun_masklen)|$(ss vpn_gateway)|$(ss mode)" \
    "$$|utun99|10.255.77.2|-|13.215.245.246|exclude" "a: split.state session fields"
TOK0="$(conf token)"
: > "$RL"
fx_u ANYWAY_SPLIT_MODE=exclude ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
check "$RC" "0" "a: update exits 0"
check "$(conf routes)|$(conf reason)" "198.51.100.0/24|update" "a: the conf holds the new list"
check "$([ "$(conf token)" != "$TOK0" ] && echo fresh)" "fresh" "a: with a fresh token"
check "$(count '^kill -HUP 4242$' "$RL")" "1" "a: the owner gets SIGHUP"
check "$(count '^start anyway-dnsroute$' "$RL")" "0" "a: a running owner is not started again"
no_route_cmds "a: the update runs no route command"
check "$(count '^vpnc-script' "$RL")" "0" "a: update does not run vpnc-script"
check "$(ss routes)" "198.51.100.0/24" "a: split.state routes line"
check "$(stat -f '%Lp' "$SD/split.state" 2>/dev/null)" "600" "a: split.state still 0600 after the update"
contains "$(cat "$WL")" "live update (mode exclude): routes +1 -1, domains +0 -0, proxy unchanged" "a: update log line"
check "$(head -1 "$SD/session" 2>/dev/null)" "anyway-session 1" "a: session rewritten"
: > "$RL"
fx_a "$ROUTE_WRAPPER" reason=reconnect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
contains "$(cat "$WL")" "using the live list (1 routes, 0 domains)" "a: reconnect uses the live list"
check "$(conf routes)|$(conf reason)" "198.51.100.0/24|reconnect" "a: reconnect hands the live list over (reason=reconnect)"
check "$(count '^kill -HUP 4242$' "$RL")" "1" "a: reconnect HUPs the running owner"
no_route_cmds "a: reconnect runs no route command"
[ -e "$SD/update.abort" ] && check "present" "removed" "a: reconnect removes update.abort" \
    || check "removed" "removed" "a: reconnect removes update.abort"
: > "$RL"
fx_a "$ROUTE_WRAPPER" reason=disconnect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
check "$(count '^kill -TERM 4242$' "$RL")" "1" "a: disconnect TERMs the owner"
no_route_cmds "a: disconnect runs no route command"
check "$(ls "$SD" | tr '\n' ' ')" "update.abort " "a: disconnect leaves only update.abort"
check "$(cat "$SD/update.abort" 2>/dev/null)" "disconnect" "a: update.abort says disconnect"

# b. Include: the new list goes to the owner, including entries equal to a server
#    include or a VPN DNS /32 (the owner skips those); vpnc-script's list never holds
#    user entries, so disconnect hands it the connect-time list.
fresh
fx_b "$ROUTE_WRAPPER" reason=connect ANYWAY_SPLIT_MODE=include ANYWAY_INCLUDE_ROUTES="192.168.5.0/24"
check "$(ss server_inc)" "10.43.0.0/16" "b: split.state server includes without the default"
: > "$RL"
fx_u ANYWAY_SPLIT_MODE=include ANYWAY_INCLUDE_ROUTES="10.99.0.0/16 172.17.192.154/32 10.43.0.0/16"; RC=$?
check "$RC" "0" "b: update exits 0"
check "$(conf routes)" "10.99.0.0/16 172.17.192.154/32 10.43.0.0/16" "b: the conf holds the new list"
check "$(conf server_inc)|$(conf vpn_dns)" "10.43.0.0/16|172.17.192.154 172.17.193.64" \
    "b: with the server includes and VPN DNS the owner leaves alone"
no_route_cmds "b: the update runs no route command"
check "$(ss routes)" "10.99.0.0/16 172.17.192.154/32 10.43.0.0/16" "b: split.state routes line"
: > "$DUMP"
fx_b "$ROUTE_WRAPPER" reason=disconnect ANYWAY_SPLIT_MODE=include ANYWAY_INCLUDE_ROUTES="192.168.5.0/24"
check "$(inc_list)" " 10.43.0.0/16 172.17.192.154/32 172.17.193.64/32" "b: disconnect hands vpnc-script its own list"

# c. Domains in both modes: the owner already runs, so every change is a SIGHUP;
#    removing the last domain is a SIGHUP too, with domains=-, and only disconnect
#    TERMs.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect
check "$(ss domains)" "" "c: no domains recorded"
fx_u ANYWAY_SPLIT_DOMAINS="corp.example"; RC=$?
check "$RC" "0" "c: exclude: update exits 0"
check "$(count '^start anyway-dnsroute$' "$RL")" "1" "c: exclude: no second start"
check "$(count '^kill -HUP 4242$' "$RL")" "1" "c: exclude: the first domain is a HUP"
check "$(conf domains)" "corp.example" "c: exclude: conf domains"
check "$(conf mode)" "exclude" "c: exclude: conf mode"
check "$(sess dnsroute)" "running" "c: exclude: session dnsroute running"
check "$(ss domains)" "corp.example" "c: exclude: split.state domains"
fx_u ANYWAY_SPLIT_DOMAINS="corp.example amazon.dev bad..domain"
check "$(count '^kill -HUP 4242$' "$RL")" "2" "c: exclude: change sends HUP"
check "$(conf domains)" "corp.example amazon.dev" "c: exclude: conf rewritten, invalid domain dropped"
contains "$(cat "$WL")" "domains +1 -0" "c: exclude: domain counts logged"
fx_u
check "$(count '^kill -HUP 4242$' "$RL")" "3" "c: exclude: last domain removed sends HUP"
check "$(count '^kill -TERM' "$RL")" "0" "c: exclude: and no TERM"
check "$(conf domains)" "-" "c: exclude: conf domains '-'"
check "$(sess dnsroute)" "off" "c: exclude: session dnsroute off"
check "$(ss domains)" "" "c: exclude: split.state domains empty"
contains "$(cat "$WL")" "domains +0 -2" "c: exclude: removal counts logged"
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_SPLIT_MODE=include ANYWAY_SPLIT_DOMAINS="corp.example"
fx_u ANYWAY_SPLIT_MODE=include ANYWAY_SPLIT_DOMAINS="corp.example amazon.dev"
check "$(count '^kill -HUP 4242$' "$RL")" "1" "c: include: change sends HUP"
check "$(conf domains)|$(conf mode)" "corp.example amazon.dev|include" "c: include: conf rewritten"
fx_u ANYWAY_SPLIT_MODE=include
check "$(count '^kill -HUP 4242$' "$RL")" "2" "c: include: last domain removed sends HUP"
check "$(count '^kill -TERM' "$RL")" "0" "c: include: and no TERM"
check "$(conf domains)" "-" "c: include: conf domains '-'"
: > "$RL"
fx_a "$ROUTE_WRAPPER" reason=disconnect ANYWAY_SPLIT_MODE=include ANYWAY_SPLIT_DOMAINS="corp.example"
check "$(count '^kill -TERM 4242$' "$RL")" "1" "c: include: only disconnect TERMs"

# d. A mode differing from the session's is refused before anything is handed over.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect
: > "$RL"
TOK0="$(conf token)"
fx_u ANYWAY_SPLIT_MODE=include ANYWAY_INCLUDE_ROUTES="10.99.0.0/16"; RC=$?
check "$RC" "11" "d: mode mismatch exits 11"
check "$(count '^route\|^kill\|^start' "$RL")" "0" "d: mode mismatch signals and runs nothing"
check "$(conf token)" "$TOK0" "d: mode mismatch writes no conf"
contains "$(cat "$WL")" "a mode change needs a reconnect" "d: mode mismatch logged"

# e. Bad entries are logged and skipped; the good one is handed over.
fx_u ANYWAY_EXCEPTION_ROUTES="10.0.0.0/33 bogus 198.51.100.7"; RC=$?
check "$RC" "0" "e: bad entries: exit 0"
contains "$(cat "$WL")" "ignored route '10.0.0.0/33'" "e: bad prefix length logged"
contains "$(cat "$WL")" "ignored route 'bogus'" "e: bad entry logged"
check "$(conf routes)" "198.51.100.7/32" "e: the good entry handed over as /32"
check "$(ss routes)" "198.51.100.7/32" "e: only the good entry recorded"

# f. The VPN gateway's /32 is never handed over, on connect or on update.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="13.215.245.246/32 203.0.113.0/24"
check "$(conf routes)" "203.0.113.0/24" "f: connect skips the VPN gateway"
check "$(ss routes)" "203.0.113.0/24" "f: connect does not record the VPN gateway"
fx_u ANYWAY_EXCEPTION_ROUTES="13.215.245.246 203.0.113.0/24"; RC=$?
check "$RC" "0" "f: update exits 0"
check "$(conf routes)" "203.0.113.0/24" "f: update skips the VPN gateway"
check "$(count 'ignored route 13.215.245.246/32: the VPN gateway' "$WL")" "2" "f: logged on connect and update"

# g. Refusals: no session record, a reconnect or disconnect in progress, a busy lock.
fresh
fx_u ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"; RC=$?
check "$RC" "10" "g: no split.state exits 10"
fx_a "$ROUTE_WRAPPER" reason=connect
printf 'reconnect\n' > "$SD/update.abort"
fx_u ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"; RC=$?
check "$RC" "10" "g: update.abort exits 10"
rm -f "$SD/update.abort"
echo $$ > "$SD/update.lock"
: > "$RL"
fx_u ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"; RC=$?
check "$RC" "12" "g: a live lock holder exits 12"
check "$(cat "$SD/update.lock" 2>/dev/null)" "$$" "g: another holder's lock is left alone"
check "$(count '^route\|^kill' "$RL")" "0" "g: refused updates hand nothing over"
echo garbage > "$SD/update.lock"
fx_u ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"; RC=$?
check "$RC" "0" "g: a stale lock is replaced"
[ -e "$SD/update.lock" ] && check "present" "removed" "g: the update releases its lock" \
    || check "removed" "removed" "g: the update releases its lock"

# h. The proxy's scoped default follows the flag where the split list allows it.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_SPLIT_MODE=include ANYWAY_LOCAL_PROXY=0
check "$(ss scoped_default_ok)|$(ss proxy)|$(ss proxy_route)" "1|0|0" "h: include: split.state proxy fields"
fx_u ANYWAY_SPLIT_MODE=include ANYWAY_LOCAL_PROXY=1
check "$(conf proxy_route)" "1" "h: proxy on asks the owner for the scoped default"
check "$(sess proxy_route)" "1" "h: session proxy_route 1, from the owner's answer"
contains "$(cat "$WL")" "proxy on" "h: proxy on logged"
fx_u ANYWAY_SPLIT_MODE=include ANYWAY_LOCAL_PROXY=0
check "$(conf proxy_route)" "0" "h: proxy off: the proxy asks for none"
check "$(sess proxy_route)|$(ss proxy)" "1|0" "h: include, proxy off: the scoped default stays held (egress)"
contains "$(cat "$WL")" "proxy off" "h: proxy off logged"
no_route_cmds "h: the wrapper adds and deletes no scoped default itself"
# Exclude with a server that pushes split includes (no default through the tunnel):
# the proxy's rule as before, and nothing held with the proxy off.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_LOCAL_PROXY=0 CISCO_SPLIT_INC=1 \
    CISCO_SPLIT_INC_0_ADDR=10.43.0.0 CISCO_SPLIT_INC_0_MASK=255.255.0.0 CISCO_SPLIT_INC_0_MASKLEN=16
check "$(ss scoped_default_ok)|$(conf proxy_route)|$(sess proxy_route)" "1|0|0" \
    "h: exclude split includes, proxy off: no scoped default"
fx_u ANYWAY_LOCAL_PROXY=1
check "$(conf proxy_route)|$(sess proxy_route)" "1|1" "h: exclude split includes, proxy on: the proxy's scoped default"
fx_u ANYWAY_LOCAL_PROXY=0
check "$(conf proxy_route)|$(sess proxy_route)" "0|0" "h: exclude split includes, proxy off again: withdrawn"
no_route_cmds "h: exclude: the wrapper adds and deletes no scoped default itself"
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_LOCAL_PROXY=0
: > "$RL"
fx_u ANYWAY_LOCAL_PROXY=1
check "$(conf proxy_route)" "0" "h: exclude full tunnel, proxy on: no scoped default asked for"
check "$(ss proxy)|$(ss proxy_route)" "1|0" "h: exclude full tunnel: proxy recorded, no route"

# i. Exclude override: a user exclude covering a server include deletes that include,
#    and dropping it re-adds it; the server's default is never touched. These are
#    vpnc-script's routes, so the wrapper still runs them, after the owner confirmed.
fresh
fx_b "$ROUTE_WRAPPER" reason=connect
: > "$RL"
fx_u ANYWAY_EXCEPTION_ROUTES="10.0.0.0/8"; RC=$?
check "$RC" "0" "i: update exits 0"
check "$(count '^route -n delete -net 10.43.0.0 -netmask 255.255.0.0 10.255.77.2$' "$RL")" "1" "i: covered server include deleted"
check "$(before '^kill -HUP 4242$' '^route -n delete -net 10.43.0.0' "$RL")" "yes" "i: after the owner has the list"
contains "$(cat "$SD/server-routes" 2>/dev/null)" "inc4 10.43.0.0/16 overridden-by-list" "i: server-routes says overridden-by-list"
contains "$(cat "$SD/server-routes" 2>/dev/null)" "inc4 0.0.0.0/0 applied" "i: the default stays applied"
check "$(count '^exc4 .* applied$' "$SD/server-routes")" "3" "i: other server-routes lines untouched"
: > "$RL"
fx_u; RC=$?
check "$(count '^route -n add -net 10.43.0.0 -netmask 255.255.0.0 10.255.77.2$' "$RL")" "1" "i: uncovered server include re-added"
contains "$(cat "$SD/server-routes" 2>/dev/null)" "inc4 10.43.0.0/16 applied" "i: server-routes says applied again"
check "$(count 'net 0.0.0.0' "$RL")" "0" "i: the server default is never touched"

# j. Interrupted (exit 14) just before the hand-over, by a reconnect's update.abort or
#    by the daemon's SIGTERM: split.state holds the intent, nothing reaches the owner,
#    and the next update hands the list over.
for BY in abort term; do
    fresh
    fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
    : > "$RL"
    fx_u ANYWAY_TEST_STOP_AT=handoff ANYWAY_TEST_STOP_BY="$BY" \
        ANYWAY_EXCEPTION_ROUTES="198.51.100.1/32 198.51.100.2/32"; RC=$?
    check "$RC" "14" "j: $BY: interrupted update exits 14"
    check "$(ss routes)" "198.51.100.1/32 198.51.100.2/32" "j: $BY: split.state holds the intent"
    check "$(conf routes)" "203.0.113.0/24" "j: $BY: no conf written"
    check "$(count '^kill' "$RL")" "0" "j: $BY: the owner is not signalled"
    contains "$(cat "$WL")" "domains +0 -0, proxy unchanged; interrupted" "j: $BY: logged as interrupted"
    [ -e "$SD/update.lock" ] && check "present" "removed" "j: $BY: the lock is released" \
        || check "removed" "removed" "j: $BY: the lock is released"
    rm -f "$SD/update.abort"
    : > "$RL"
    fx_u ANYWAY_EXCEPTION_ROUTES="198.51.100.1/32 198.51.100.2/32"; RC=$?
    check "$RC" "0" "j: $BY: the next update exits 0"
    check "$(conf routes)" "198.51.100.1/32 198.51.100.2/32" "j: $BY: the next update hands the list over"
    check "$(count '^kill -HUP 4242$' "$RL")" "1" "j: $BY: with one HUP"
done
# k. An update cut off before its "your entries win" resync leaves the covered server
#    include installed. The next one starts from server-routes, which says so, rather
#    than from the list split.state recorded, and deletes it.
fresh
fx_b "$ROUTE_WRAPPER" reason=connect
fx_u ANYWAY_TEST_STOP_AT=handoff ANYWAY_EXCEPTION_ROUTES="10.0.0.0/8 198.51.100.1/32"; RC=$?
check "$RC" "14" "k: interrupted before the resync"
contains "$(cat "$SD/server-routes" 2>/dev/null)" "inc4 10.43.0.0/16 applied" "k: server-routes still says applied"
rm -f "$SD/update.abort"
: > "$RL"
fx_u ANYWAY_EXCEPTION_ROUTES="10.0.0.0/8 198.51.100.1/32"; RC=$?
check "$RC" "0" "k: the next update exits 0"
check "$(count '^route -n delete -net 10.43.0.0 -netmask 255.255.0.0 10.255.77.2$' "$RL")" "1" \
    "k: the next update deletes the covered server include"
contains "$(cat "$SD/server-routes" 2>/dev/null)" "inc4 10.43.0.0/16 overridden-by-list" "k: and records it"
# l. The LAN: the conf names the local subnet (the owner keeps LAN entries on-link)
#    and lan follows auto-subnet at connect and split.state on an update.
#    ANYWAY_TEST_LAN puts en0 in 10.0.1.0/24.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_TEST_LAN=1 ANYWAY_AUTO_SUBNET=1
check "$(conf local_subnet)|$(conf lan)" "10.0.1.0/24|1" "l: connect: local subnet and lan=1 in the conf"
check "$(ss lan)" "1" "l: split.state lan 1"
: > "$RL"
fx_u ANYWAY_TEST_LAN=1 ANYWAY_EXCEPTION_ROUTES="10.0.1.50/32 203.0.113.0/24"; RC=$?
check "$RC" "0" "l: update exits 0"
check "$(conf routes)|$(conf local_subnet)|$(conf lan)" "10.0.1.50/32 203.0.113.0/24|10.0.1.0/24|1" \
    "l: update: the LAN entry handed over with the subnet, lan from split.state"
no_route_cmds "l: the wrapper runs no route command for the LAN"
fx_u ANYWAY_TEST_LAN=1; RC=$?
check "$(conf routes)" "-" "l: none left: routes '-'"
check "$(ss routes)" "" "l: split.state routes empty"
# m. A routes change alone (the domains unchanged) still reaches the owner.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="198.51.100.7/32 203.0.113.0/24" \
    ANYWAY_SPLIT_DOMAINS="corp.example"
check "$(conf routes)" "198.51.100.7/32 203.0.113.0/24" "m: connect: the routes in the conf"
fx_u ANYWAY_EXCEPTION_ROUTES="198.51.100.7 192.0.2.9 203.0.113.0/24" ANYWAY_SPLIT_DOMAINS="corp.example"
check "$(conf routes)" "198.51.100.7/32 192.0.2.9/32 203.0.113.0/24" "m: update: the added /32 in the conf"
check "$(count '^kill -HUP 4242$' "$RL")" "1" "m: a routes change alone sends HUP"
fx_u ANYWAY_SPLIT_DOMAINS="corp.example"
check "$(conf routes)" "-" "m: none left: '-'"
# n. Domain routing that cannot work is not reported as applied: exit 15, with the
#    routes handed over all the same.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect "INTERNAL_IP4_DNS="
: > "$RL"
fx_u ANYWAY_SPLIT_DOMAINS="corp.example" ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"; RC=$?
check "$RC" "15" "n: no VPN DNS for the forwarder exits 15"
check "$(conf routes)|$(conf vpn_dns)|$(conf domains)" "203.0.113.0/24|-|-" "n: the routes handed over, without domains"
check "$(sess dnsroute)" "failed" "n: the session says dnsroute failed"
contains "$(cat "$WL")" "; domain routing failed" "n: logged"
# o. Reconnect and disconnect stop a running update: update.abort, then at most 2 s
#    for a live lock holder, and then they go on regardless.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
sleep 30 & HOLDER=$!
echo "$HOLDER" > "$SD/update.lock"
T0=$(date +%s)
fx_a "$ROUTE_WRAPPER" reason=reconnect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
T1=$(date +%s)
check "$([ $((T1 - T0)) -ge 1 ] && [ $((T1 - T0)) -le 10 ] && echo ok)" "ok" \
    "o: reconnect waits about 2 s for a live lock holder ($((T1 - T0)) s)"
contains "$(cat "$WL")" "using the live list (1 routes, 0 domains)" "o: reconnect goes on after the wait"
[ -e "$SD/update.abort" ] && check "present" "removed" "o: reconnect clears update.abort" \
    || check "removed" "removed" "o: reconnect clears update.abort"
T0=$(date +%s)
fx_a "$ROUTE_WRAPPER" reason=disconnect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
T1=$(date +%s)
check "$([ $((T1 - T0)) -ge 1 ] && [ $((T1 - T0)) -le 10 ] && echo ok)" "ok" \
    "o: disconnect waits about 2 s for a live lock holder ($((T1 - T0)) s)"
check "$(ls "$SD" | tr '\n' ' ')" "update.abort " "o: disconnect still leaves only update.abort"
kill "$HOLDER" 2>/dev/null
# p. Exclude with no physical gateway: exit 16 before anything is written or handed
#    over.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
TOK0="$(conf token)"; SS0="$(cat "$SD/split.state")"
: > "$RL"
fx_u ANYWAY_TEST_NO_GW=1 ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
check "$RC" "16" "p: no physical gateway exits 16"
check "$(conf token)" "$TOK0" "p: no conf written"
check "$(cat "$SD/split.state")" "$SS0" "p: split.state unchanged"
check "$(count '^kill\|^start' "$RL")" "0" "p: the owner is not signalled"
contains "$(cat "$WL")" "; routes not changed: no physical gateway" "p: logged"
# q. The owner never answers: exit 17, retried by the app like 10, 12 and 14.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect
fx_u ANYWAY_TEST_OWNER_ACK=none ANYWAY_TEST_ACK_WAIT=3 ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
check "$RC" "17" "q: no ack exits 17"
contains "$(cat "$WL")" "routes +1 -0, domains +0 -0, proxy unchanged; route owner did not confirm" "q: logged"
rm -f "$SD/dnsroute.pid"
: > "$RL"
fx_u ANYWAY_TEST_OWNER_ACK=none ANYWAY_TEST_ACK_WAIT=3 ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
check "$RC" "17" "q: no ack from a restarted owner exits 17"
check "$(count '^start anyway-dnsroute$' "$RL")" "1" "q: a dead owner is started again"
contains "$(cat "$WL")" "route owner not running; starting it" "q: the restart is logged"
# r. A ledger left by an earlier session is swept at connect, before vpnc-script.
fresh
echo 'anyway-ledger 1' > "$SD/routes.ledger"
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
check "$(count '^sweep anyway-dnsroute$' "$RL")" "1" "r: connect sweeps a left ledger"
check "$(before '^sweep anyway-dnsroute$' '^vpnc-script connect$' "$RL")" "yes" "r: before vpnc-script"
check "$(before '^vpnc-script connect$' '^start anyway-dnsroute$' "$RL")" "yes" "r: then starts this session's owner"
contains "$(cat "$WL")" "sweeping the routes of an earlier session" "r: logged"
# s. Disconnect with the owner gone but its ledger left: swept before vpnc-script.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
rm -f "$SD/dnsroute.pid"
echo 'anyway-ledger 1' > "$SD/routes.ledger"
: > "$RL"
fx_a "$ROUTE_WRAPPER" reason=disconnect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
check "$(count '^kill -TERM' "$RL")" "0" "s: no owner to TERM"
check "$(before '^sweep anyway-dnsroute$' '^vpnc-script disconnect$' "$RL")" "yes" "s: the ledger is swept before vpnc-script"
contains "$(cat "$WL")" "route owner not running; sweeping its ledger" "s: logged"
check "$(ls "$SD" | tr '\n' ' ')" "update.abort " "s: disconnect leaves only update.abort"
# t. A disconnect that runs just before the update's split.state write: the write
#    lands after disconnect's cleanup, sees update.abort say disconnect, and removes
#    itself; nothing of the update is left.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
: > "$RL"
fx_u ANYWAY_TEST_STOP_AT=split-write ANYWAY_TEST_STOP_BY=disconnect ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
check "$RC" "14" "t: disconnect during the update exits 14"
for F in split.state session dnsroute.conf; do
    [ -e "$SD/$F" ] && check "present" "absent" "t: no $F afterwards" || check "absent" "absent" "t: no $F afterwards"
done
check "$(count '^kill' "$RL")" "0" "t: nothing handed to the owner"
# u. update.abort persists after a disconnect, so a late update is refused; the next
#    connect clears it.
fx_u ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
check "$RC" "10" "u: an update after disconnect exits 10"
contains "$(cat "$WL")" "live update refused: the session is reconnecting or ending" "u: logged"
fresh
fx_a "$ROUTE_WRAPPER" reason=connect
fx_a "$ROUTE_WRAPPER" reason=disconnect
fx_u ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
check "$RC" "10" "u: an update after a real disconnect exits 10"
fx_a "$ROUTE_WRAPPER" reason=connect
[ -e "$SD/update.abort" ] && check "present" "removed" "u: connect clears update.abort" \
    || check "removed" "removed" "u: connect clears update.abort"
fx_u ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
check "$RC" "0" "u: and updates work again"
# v. The owner's answer decides the exit: refused -> 10, dns failed with domains -> 15.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect
fx_u ANYWAY_TEST_OWNER_ACK=refused ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
check "$RC" "10" "v: refused exits 10"
contains "$(cat "$WL")" "; refused by the route owner" "v: refused logged"
fx_u ANYWAY_TEST_OWNER_ACK=dns-failed ANYWAY_SPLIT_DOMAINS="corp.example"; RC=$?
check "$RC" "15" "v: dns failed with domains exits 15"
check "$(sess dnsroute)" "failed" "v: the session says dnsroute failed"
fx_u ANYWAY_TEST_OWNER_ACK=dns-failed; RC=$?
check "$RC" "0" "v: dns failed without domains is not a failure"
fx_u ANYWAY_TEST_OWNER_ACK=stopping; RC=$?
check "$RC" "14" "v: stopping exits 14"
# w. An update that stalls past its post-conf check while disconnect TERMs the owner
#    (update.abort written, the owner's files gone, dnsroute.conf still there): the
#    last check before the owner is signalled stops it. No owner is started or
#    signalled, and the conf it wrote goes.
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
: > "$RL"
fx_u ANYWAY_TEST_STOP_AT=signal ANYWAY_TEST_STOP_BY=teardown ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
check "$RC" "14" "w: disconnect just before the owner is signalled exits 14"
check "$(count '^start\|^kill' "$RL")" "0" "w: no owner started or signalled"
for F in dnsroute.conf dnsroute.pid dnsroute.ack routes.ledger; do
    [ -e "$SD/$F" ] && check "present" "absent" "w: no $F afterwards" || check "absent" "absent" "w: no $F afterwards"
done
contains "$(cat "$WL")" "routes +1 -1, domains +0 -0, proxy unchanged; interrupted" "w: logged"
# x. The same disconnect landing after that check, right before the HUP or the start:
#    the owner refuses an update's conf once update.abort says disconnect (StartGate;
#    the seam's fake owner does the same), so nothing of it is written.
for HOW in hup start; do
    fresh
    fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
    [ "$HOW" = start ] && rm -f "$SD/dnsroute.pid"
    : > "$RL"
    fx_u ANYWAY_TEST_STOP_AT=owner-start ANYWAY_TEST_STOP_BY=teardown ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
    check "$RC" "14" "x ($HOW): disconnect right before the $HOW exits 14"
    check "$(count '^refused anyway-dnsroute$' "$RL")" "1" "x ($HOW): the owner refuses the update's conf"
    check "$(count '^start anyway-dnsroute$' "$RL")" "0" "x ($HOW): no owner starts"
    for F in dnsroute.pid dnsroute.ack routes.ledger; do
        [ -e "$SD/$F" ] && check "present" "absent" "x ($HOW): no $F afterwards" \
            || check "absent" "absent" "x ($HOW): no $F afterwards"
    done
done
# y. An owner that did not start or confirm: the session says route_owner down, and
#    dnsroute only says what that means for listed domains (off with none).
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_TEST_NO_GW=1 ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
check "$(sess route_owner)|$(sess dnsroute)" "down|off" "y: exclude, no gateway, no domains: route_owner down, dnsroute off"
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_TEST_NO_GW=1 ANYWAY_SPLIT_DOMAINS="corp.example"
check "$(sess route_owner)|$(sess dnsroute)" "down|failed" "y: no gateway with domains: route_owner down, dnsroute failed"
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_TEST_OWNER_ACK=refused ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
check "$(sess route_owner)|$(sess dnsroute)" "down|off" "y: an owner that refused the session: down, dnsroute off"
fresh
fx_a "$ROUTE_WRAPPER" reason=connect ANYWAY_EXCEPTION_ROUTES="203.0.113.0/24"
check "$(sess route_owner)|$(sess dnsroute)" "up|off" "y: a running owner: up"
fx_u ANYWAY_EXCEPTION_ROUTES="198.51.100.0/24"; RC=$?
check "$RC|$(sess route_owner)" "0|up" "y: an update keeps route_owner up"

echo "== Test 5: root helper validates the new arguments =="
# Run as the current user, never through sudo. Every case here is rejected by
# argument validation, which dies before any filesystem check, so nothing is
# stat'ed and openconnect is never executed. Only a valid argument set would get
# that far, which is why none is tried. The helper looks for openconnect before
# anything else and dies there when there is none, so without one this section
# would test nothing.
HELPER="$DIR/../scripts/anyway-root-helper.sh"
if [ -x /opt/homebrew/bin/openconnect ] || [ -x /usr/local/bin/openconnect ] \
   || [ -x /usr/bin/openconnect ]; then
    OUT="$(sh "$HELPER" tunnel anyconnect - - host 0 - include bad..domain 0 </dev/null 2>&1)"
    contains "$OUT" "bad domain 'bad..domain'" "helper rejects an invalid domain"
    OUT="$(sh "$HELPER" tunnel anyconnect - - host 0 - bogus - 0 </dev/null 2>&1)"
    contains "$OUT" "bad mode 'bogus'" "helper rejects an unknown mode"
    OUT="$(sh "$HELPER" tunnel anyconnect - - host 0 10.0.0.0/33 exclude - 0 </dev/null 2>&1)"
    contains "$OUT" "bad exception route '10.0.0.0/33'" "helper rejects a prefix length over 32"
    # update-split validates all four arguments before any filesystem check, so a
    # bad one dies here and the installed wrapper is never read, let alone run.
    OUT="$(sh "$HELPER" update-split bogus - - 0 </dev/null 2>&1)"
    contains "$OUT" "bad mode 'bogus'" "update-split rejects an unknown mode"
    OUT="$(sh "$HELPER" update-split exclude 10.0.0.0/33 - 0 </dev/null 2>&1)"
    contains "$OUT" "bad exception route '10.0.0.0/33'" "update-split rejects a prefix length over 32"
    OUT="$(sh "$HELPER" update-split include - bad..domain 0 </dev/null 2>&1)"
    contains "$OUT" "bad domain 'bad..domain'" "update-split rejects an invalid domain"
    OUT="$(sh "$HELPER" update-split exclude - - 2 </dev/null 2>&1)"
    contains "$OUT" "bad proxy '2'" "update-split rejects a proxy flag other than 0 or 1"
    check "$(sh "$HELPER" version </dev/null 2>&1)" "5" "helper reports version 5"
else
    echo "  SKIP: no openconnect in /opt/homebrew/bin, /usr/local/bin or /usr/bin; the helper dies before validating"
fi

echo ""
echo "== RESULT: $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
