#!/bin/sh
#
# AnywayConnect route wrapper (--script for openconnect).
# openconnect execs this as root on connect/disconnect. It rewrites the server's
# split lists for the mode, runs the real vpnc-script, and hands the user's lists to
# the session's route owner (anyway-dnsroute), which installs and removes every
# user-list route: the exception or include routes, the LAN kept on-link, the Local
# VPN proxy's scoped default and the listed domains' answers. This script runs no
# route command for them.
#
# Configuration is passed via environment variables (set by the caller), so
# this script has NO dependencies beyond POSIX sh + route/ifconfig:
#   ANYWAY_VPNC_SCRIPT       path to the real vpnc-script
#   ANYWAY_AUTO_SUBNET       "1" to keep the physical local subnet on-link
#   ANYWAY_EXCEPTION_ROUTES  space-separated CIDRs to keep via physical gw
#                            (Exclude mode only; same name as before Include mode
#                            existed, so an old wrapper keeps working with a new app)
#   ANYWAY_SPLIT_MODE        "exclude" (the default when unset) or "include". Anything
#                            else is logged and treated as exclude.
#   ANYWAY_INCLUDE_ROUTES    Include mode only: space-separated CIDRs (or bare
#                            addresses) to send through the tunnel
#   ANYWAY_SPLIT_DOMAINS     space-separated domains routed by DNS through the
#                            route owner's forwarder; unset when there are none
#   ANYWAY_LOCAL_PROXY       "1" when the Local VPN proxy is on, which needs a scoped
#                            default route on the utun (see NEED_SCOPED_DEFAULT; Include
#                            mode holds that route anyway, see SCOPED_WANTED)
#
# The route owner runs for the whole session, from connect to disconnect, with or
# without domains. Its only input is dnsroute.conf (root-only, 0600): the session
# context and the whole desired list, with a fresh token. This script writes it and
# sends SIGHUP to the running owner, or starts one, and the owner answers in
# dnsroute.ack with the same token: "accepted", then the final status. Disconnect
# sends SIGTERM, and the owner deletes exactly the routes its ledger
# (routes.ledger) names.
#
# reason=update is the live list update, and openconnect never runs it: the daemon or
# the shell helper does, as root, while a session is up. Its environment holds only
# PATH, reason and the ANYWAY_* split variables above (the mode, the new list for that
# mode, the domains and the proxy flag). Everything about the session itself — vpnpid,
# utun, tunnel address, VPN gateway and DNS, the server's includes — comes from
# $STATE_DIR/split.state, never from that environment. It hands the new list to the
# route owner and waits for its answer; it never runs vpnc-script or signals
# openconnect. Exit codes, which both backends and the app map to text:
#    0  applied
#   10  no live session (no or invalid split.state, openconnect gone, or the session
#       is reconnecting or ending: update.abort exists), or the route owner refused
#       the change as belonging to another session
#   11  the mode differs from the session's; a mode change needs a reconnect
#   12  busy: another update held update.lock for 5 seconds
#   13  unsafe state directory
#   14  interrupted by a reconnect, disconnect or SIGTERM
#   15  the route owner applied the routes, but DNS forwarding for the listed domains
#       failed, so listed domains are not routed
#   16  no physical gateway (Exclude) or interface (either mode) was found, so
#       nothing was handed over
#   17  the route owner didn't confirm the change: it is not running and could not
#       be started, or it sent no "accepted" within 5 s or no final answer within 25 s
#
# split.state (root-only, 0600) is written on connect, reconnect and every update:
# the session context an update needs and the user lists last handed to the route
# owner (written before the hand-over). Reconnect uses its lists instead of the
# connect-time environment openconnect hands it, so a live edit survives a network
# change.
#
# NOTE: keeping local/other networks reachable while on a corporate VPN may
# violate that network's acceptable-use policy. Generic tool; user is
# responsible for compliant use.

# The split-tunnel protocol of this file. The daemon, the shell helper and
# scripts/verify-bundle.sh read the next line with
#   sed -n 's/^ANYWAY_WRAPPER_PROTOCOL=\([0-9][0-9]*\)$/\1/p'
# so it must stay at column 0 with nothing after the digits — not even a comment.
# They refuse Include mode, domains and live updates unless it is at least
# kRouteWrapperProtocol (PrivilegedProtocol.swift), because a wrapper that predates
# Include mode ignores ANYWAY_SPLIT_MODE and installs the server's full tunnel
# without a word. Every released wrapper (1.0.8 and earlier) has no line at all,
# which reads as 0. Version 1 adds Include mode, the server-routes and session
# files, domain routing, the proxy's scoped default, split.state and reason=update
# (the live list update), and makes anyway-dnsroute the single owner of user-list
# routes (dnsroute.conf, the ack, exit 17). Only ever bump it.
ANYWAY_WRAPPER_PROTOCOL=1
STATE_DIR=/var/run/anyway-connect
DNSROUTE=/usr/local/libexec/anyway-connect/anyway-dnsroute

REAL_VPNC_SCRIPT="${ANYWAY_VPNC_SCRIPT:-/opt/homebrew/etc/vpnc/vpnc-script}"

log() { printf '[%s] [anyway-route] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

# No pathname expansion anywhere in this script. Every list it walks
# (ANYWAY_*_ROUTES, ANYWAY_SPLIT_DOMAINS, INTERNAL_IP4_DNS) is split unquoted on
# purpose, and a stray "*" in one must stay a word, not become a directory listing.
set -f

# ── Test seam ───────────────────────────────────────────────────────────────
#
# test/test-connect-flow.sh drives this file without root. Two variables redirect
# its side effects, and both are honoured ONLY when the caller is not root, so a
# root run — the only kind openconnect makes — can never be pointed somewhere else
# by an inherited environment:
#   ANYWAY_TEST_ROUTE_LOG  every route command, the route owner's start and every
#                          signal are appended to this file instead of being run
#   ANYWAY_TEST_STATE_DIR  replaces $STATE_DIR; its owner check then expects the
#                          current uid instead of root
# The rest are read only together with ANYWAY_TEST_ROUTE_LOG:
#   ANYWAY_TEST_LOCK_WAIT  how long an update waits for update.lock, in tenths of a
#                          second
#   ANYWAY_TEST_ACK_WAIT   the longest any wait for dnsroute.ack lasts, in tenths
#   ANYWAY_TEST_OWNER_ACK  how the fake route owner answers a conf: ok (the default),
#                          dns-failed, refused, stopping, or none (never answers)
#   ANYWAY_TEST_STOP_AT    handoff (just before the conf is written), split-write
#                          (just before split.state is written), signal (just before
#                          an update's last disconnect check before the owner is
#                          signalled or started) or owner-start (after that check, just
#                          before the HUP or start): an update is interrupted there the
#                          way ANYWAY_TEST_STOP_BY says: abort (a reconnect's
#                          update.abort), term (the daemon's SIGTERM), disconnect (what
#                          disconnect does to the state directory) or teardown
#                          (disconnect part-way: update.abort written and the owner
#                          TERMed, dnsroute.conf and split.state not yet removed)
#   ANYWAY_TEST_LAN        1 makes the seam's ifconfig print en0 as 10.0.1.23/24, so
#                          the LAN paths run
#   ANYWAY_TEST_NO_GW      1 makes the seam's "route -n get" print an interface and
#                          no gateway, as on a link with no router
# As root both are ignored outright: id -u is 0, so TEST_MODE stays 0 and STATE_DIR
# keeps its fixed path. (CI cannot run as root, so that half is checked by reading
# this block, not by a test.)
TEST_MODE=0
STATE_OWNER=0
MY_UID="$(id -u)"
if [ "$MY_UID" != 0 ]; then
    [ -n "${ANYWAY_TEST_ROUTE_LOG:-}" ] && TEST_MODE=1
    if [ -n "${ANYWAY_TEST_STATE_DIR:-}" ]; then
        STATE_DIR="$ANYWAY_TEST_STATE_DIR"
        STATE_OWNER="$MY_UID"
    fi
fi
# How long a live update waits for another one to finish, in 0.1 s steps.
LOCK_WAIT=50
TEST_ACK_WAIT=""; TEST_STOP_AT=""; TEST_STOP_BY=""
if [ "$TEST_MODE" = 1 ]; then
    case "${ANYWAY_TEST_LOCK_WAIT:-}" in
        ''|*[!0-9]*|????*) ;;
        *) LOCK_WAIT="$ANYWAY_TEST_LOCK_WAIT" ;;
    esac
    case "${ANYWAY_TEST_ACK_WAIT:-}" in
        ''|*[!0-9]*|????*) ;;
        *) TEST_ACK_WAIT="$ANYWAY_TEST_ACK_WAIT" ;;
    esac
    TEST_STOP_AT="${ANYWAY_TEST_STOP_AT:-}"
    TEST_STOP_BY="${ANYWAY_TEST_STOP_BY:-}"
fi

# The ONLY place this script runs /sbin/route. Every user-list route belongs to the
# route owner; what is left here is the physical-path lookup ("get") and Exclude's
# "your entries win" resync of the server's own includes. In test mode a "get"
# answers with a fixed physical path (en0 via 10.0.1.1) so the run is hermetic.
rt() {
    if [ "$TEST_MODE" = 1 ]; then
        printf 'route %s\n' "$*" >> "$ANYWAY_TEST_ROUTE_LOG"
        if [ "${1:-} ${2:-}" = "-n get" ]; then
            if [ "${ANYWAY_TEST_NO_GW:-}" = 1 ]; then
                printf '  interface: en0\n'
            else
                printf '   gateway: 10.0.1.1\n  interface: en0\n'
            fi
        fi
        return 0
    fi
    /sbin/route "$@"
}

# An update interrupted at point $1 (handoff, split-write) the way the test asks.
test_stop() {
    [ "$TEST_MODE" = 1 ] && [ "$TEST_STOP_AT" = "$1" ] || return 0
    case "$TEST_STOP_BY" in
        term) kill -TERM "$$" ;;
        disconnect)
            printf 'disconnect\n' > "$STATE_DIR/update.abort"
            rm -f "$STATE_DIR/split.state" "$STATE_DIR/session" "$STATE_DIR/server-routes" \
                "$STATE_DIR/dnsroute.conf"
            ;;
        teardown)
            printf 'disconnect\n' > "$STATE_DIR/update.abort"
            rm -f "$STATE_DIR/dnsroute.pid" "$STATE_DIR/dnsroute.ready" "$STATE_DIR/dnsroute.ack" \
                "$STATE_DIR/routes.ledger"
            ;;
        *) printf 'reconnect\n' > "$STATE_DIR/update.abort" ;;
    esac
}

# The fake route owner's answer to the conf in the state directory, as the real one
# writes it: the conf's token, the status ANYWAY_TEST_OWNER_ACK asks for, the DNS
# service running while domains are listed, and whether the scoped default is held:
# the conf's proxy_route, or always in Include mode (the owner's egress owner). Like
# the real one (StartGate), it takes no update conf once disconnect has begun.
test_gate() {
    [ "$(sed -n 's/^reason=//p' "$STATE_DIR/dnsroute.conf")" = update ] && abort_is_disconnect
}
test_ack() {
    [ -f "$STATE_DIR/dnsroute.conf" ] || return 0
    if test_gate; then
        printf 'refused anyway-dnsroute\n' >> "$ANYWAY_TEST_ROUTE_LOG"
        return 0
    fi
    _ta_tok="$(sed -n 's/^token=//p' "$STATE_DIR/dnsroute.conf")"
    _ta_dom="$(sed -n 's/^domains=//p' "$STATE_DIR/dnsroute.conf")"
    _ta_px="$(sed -n 's/^proxy_route=//p' "$STATE_DIR/dnsroute.conf")"
    [ "$(sed -n 's/^mode=//p' "$STATE_DIR/dnsroute.conf")" = include ] && _ta_px=1
    _ta_st=ok; _ta_dns=off
    [ "$_ta_dom" = - ] || _ta_dns=running
    case "${ANYWAY_TEST_OWNER_ACK:-ok}" in
        none) return 0 ;;
        dns-failed) [ "$_ta_dom" = - ] || _ta_dns=failed ;;
        refused) _ta_st=refused ;;
        stopping) _ta_st=stopping ;;
    esac
    printf 'anyway-ack 1\ntoken %s\nstatus %s\ndns %s\nproxy_route %s\nroutes 0 0\n' \
        "$_ta_tok" "$_ta_st" "$_ta_dns" "$_ta_px" > "$STATE_DIR/dnsroute.ack"
}

# Every other external action that the test seam has to intercept: starting the
# route owner, signalling it, asking ps what a pid is, reading ifconfig, and asking
# whether openconnect is still running. In test mode the start writes the pid and
# ready files and the ack the real owner would (or, with no conf, logs the sweep the
# real one would run and exit), a TERM removes what the real owner's shutdown
# removes, ps vouches for the pid, ifconfig prints nothing (so no LAN subnet is found)
# unless ANYWAY_TEST_LAN=1, and oc_alive only asks kill -0 (the test's VPNPID is its
# own shell, not an openconnect).
DNS_CHILD=""
run_ext() {
    _what="$1"; shift
    if [ "$TEST_MODE" = 1 ]; then
        case "$_what" in
            start)
                DNS_CHILD=""
                if [ ! -f "$STATE_DIR/dnsroute.conf" ]; then
                    printf 'sweep anyway-dnsroute\n' >> "$ANYWAY_TEST_ROUTE_LOG"
                    rm -f "$STATE_DIR/routes.ledger" "$STATE_DIR/dnsroute.pid" "$STATE_DIR/dnsroute.ready"
                    return 0
                fi
                if test_gate; then
                    printf 'refused anyway-dnsroute\n' >> "$ANYWAY_TEST_ROUTE_LOG"
                    return 0
                fi
                printf 'start anyway-dnsroute\n' >> "$ANYWAY_TEST_ROUTE_LOG"
                echo 4242 > "$STATE_DIR/dnsroute.pid"
                echo 4242 > "$STATE_DIR/dnsroute.ready"
                DNS_CHILD=4242
                test_ack
                ;;
            kill)
                printf 'kill %s\n' "$*" >> "$ANYWAY_TEST_ROUTE_LOG"
                case "$1" in
                    -HUP) test_ack ;;
                    -TERM)
                        rm -f "$STATE_DIR/dnsroute.pid" "$STATE_DIR/dnsroute.ready" \
                            "$STATE_DIR/dnsroute.ack" "$STATE_DIR/routes.ledger"
                        ;;
                esac
                ;;
            comm) echo anyway-dnsroute ;;
            ifconfig)
                [ "${ANYWAY_TEST_LAN:-}" = 1 ] && \
                    printf 'en0: flags=8863<UP,BROADCAST,RUNNING> mtu 1500\n\tinet 10.0.1.23 netmask 0xffffff00 broadcast 10.0.1.255\n'
                ;;
            oc_alive) kill -0 "$1" 2>/dev/null; return ;;
        esac
        return 0
    fi
    case "$_what" in
        start)
            # No arguments and an empty environment: the owner takes all of its input
            # from the root-owned dnsroute.conf. stderr is inherited, so it logs into
            # openconnect.log through the descriptor the helper opened.
            env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin "$DNSROUTE" </dev/null &
            DNS_CHILD=$!
            ;;
        kill)     kill "$@" 2>/dev/null ;;
        comm)     ps -p "$1" -o comm= 2>/dev/null ;;
        alive)    kill -0 "$1" 2>/dev/null ;;
        ifconfig) /sbin/ifconfig "$@" ;;
        oc_alive)
            # The pid split.state recorded, and still an openconnect: a pid reused
            # by something else after openconnect died is not a live session.
            kill -0 "$1" 2>/dev/null || return 1
            _oa_comm="$(ps -p "$1" -o comm= 2>/dev/null)"
            _oa_comm="${_oa_comm%"${_oa_comm##*[! ]}"}"
            case "$_oa_comm" in *openconnect) return 0 ;; esac
            return 1
            ;;
    esac
}

# ── Validators ──────────────────────────────────────────────────────────────
#
# Everything openconnect hands over (CISCO_*, INTERNAL_IP4_*) comes from the VPN
# server, and everything ANYWAY_* from the caller, so both are checked before use.
# These run on disconnect as well, inside openconnect's 10s budget, so they are
# builtins only: no command substitution, no pipes, nothing that forks per entry.
# Letters are spelled out rather than written as ranges, because a bracket range
# follows the locale's collation order in some shells and openconnect passes its
# own locale through.

# A route count: decimal, no leading zero, at most 4096.
is_count() {
    case "$1" in ''|*[!0-9]*|0?*) return 1 ;; esac
    [ "${#1}" -le 4 ] && [ "$1" -le 4096 ]
}

# A strict dotted quad. Leading zeros are refused because shell arithmetic reads
# "010" as octal, which would make the masking below lie.
valid_ipv4() {
    case "$1" in ''|*[!0-9.]*|.*|*.|*..*) return 1 ;; esac
    _vi_ifs="$IFS"; IFS=.
    set -- $1
    IFS="$_vi_ifs"
    [ "$#" -eq 4 ] || return 1
    for _vi_o in "$@"; do
        case "$_vi_o" in 0?*|????*) return 1 ;; esac
        [ "$_vi_o" -le 255 ] || return 1
    done
    return 0
}

valid_len4() { case "$1" in ''|*[!0-9]*|0?*|???*) return 1 ;; esac; [ "$1" -le 32 ]; }
valid_len6() { case "$1" in ''|*[!0-9]*|0?*|????*) return 1 ;; esac; [ "$1" -le 128 ]; }

# Only the characters an IPv6 literal can contain; the server-routes reader in the
# app applies the same rule.
valid_ipv6() {
    case "$1" in ''|*[!0123456789abcdefABCDEF:]*) return 1 ;; esac
    case "$1" in *:*) ;; *) return 1 ;; esac
    [ "${#1}" -ge 2 ] && [ "${#1}" -le 39 ]
}

valid_pid() {
    case "$1" in ''|*[!0-9]*|0*|??????*) return 1 ;; esac
    [ "$1" -ge 2 ]
}

# utun plus 1-4 digits, which is also what dnsroute.conf accepts.
valid_tundev() {
    case "$1" in utun[0-9]|utun[0-9][0-9]|utun[0-9][0-9][0-9]|utun[0-9][0-9][0-9][0-9]) return 0 ;; esac
    return 1
}

# A domain as the app normalises it: lowercase letters, digits, "." and "-", at
# least two labels, labels of 1-63 characters that neither start nor end with "-",
# 253 characters at most. anyway-root-helper.sh carries an identical copy, and
# SplitTunnelRules.isValidNormalizedDomain is the same rule in Swift — the
# route owner rejects its whole config over one name that fails it, so these must
# not drift apart. Connect and reconnect only, so the awk spawn is affordable.
valid_domain() {
    _vd="$1"
    [ -n "$_vd" ] && [ "${#_vd}" -le 253 ] || return 1
    case "$_vd" in *[!abcdefghijklmnopqrstuvwxyz0123456789.-]*) return 1 ;; esac
    case "$_vd" in .*|*.|*..*|-*|*-|*.-*|*-.*) return 1 ;; esac
    case "$_vd" in *.*) ;; *) return 1 ;; esac
    printf '%s\n' "$_vd" | awk -F. '{ for (i = 1; i <= NF; i++) if (length($i) > 63) exit 1 }' || return 1
    return 0
}

# What a rejected value looked like, safe to put in a log line.
shown() { printf '%s' "$1" | tr -cd 'A-Za-z0-9_.:/*-' | cut -c1-64; }

# Read the variable named $1 into GV. The name is always a literal prefix, an index
# this script counted itself, and a literal suffix — never anything from outside.
getv() { eval "GV=\${$1-}"; }

# Prefix length -> dotted mask, into LM. Builtins only, because this runs on
# disconnect too.
len_to_mask() {
    _lm_r="$1"; LM=""
    for _lm_oct in 1 2 3 4; do
        if [ "$_lm_r" -ge 8 ]; then _lm_v=255; _lm_r=$((_lm_r - 8))
        else
            case "$_lm_r" in
                0) _lm_v=0;;   1) _lm_v=128;; 2) _lm_v=192;; 3) _lm_v=224;;
                4) _lm_v=240;; 5) _lm_v=248;; 6) _lm_v=252;; 7) _lm_v=254;;
            esac
            _lm_r=0
        fi
        LM="${LM:+$LM.}$_lm_v"
    done
}

# Dotted mask -> prefix length, into ML. Fails on a non-contiguous mask.
mask_len() {
    valid_ipv4 "$1" || return 1
    _ml_ifs="$IFS"; IFS=.
    set -- $1
    IFS="$_ml_ifs"
    ML=0; _ml_end=0
    for _ml_o in "$@"; do
        case "$_ml_o" in
            255) _ml_b=8;; 254) _ml_b=7;; 252) _ml_b=6;; 248) _ml_b=5;; 240) _ml_b=4;;
            224) _ml_b=3;; 192) _ml_b=2;; 128) _ml_b=1;; 0) _ml_b=0;; *) return 1;;
        esac
        [ "$_ml_end" = 1 ] && [ "$_ml_b" != 0 ] && return 1
        [ "$_ml_b" != 8 ] && _ml_end=1
        ML=$((ML + _ml_b))
    done
    return 0
}

# Network address of $1 at prefix length $2, into M4. Both already validated.
mask4() {
    len_to_mask "$2"
    _m4_ifs="$IFS"; IFS=.
    set -- $1 $LM
    IFS="$_m4_ifs"
    M4="$(($1 & $5)).$(($2 & $6)).$(($3 & $7)).$(($4 & $8))"
}

# "a.b.c.d/len" or a bare "a.b.c.d" (taken as /32) -> masked "net/len" in PC.
parse_cidr() {
    case "$1" in
        */*) _pc_a="${1%%/*}"; _pc_l="${1#*/}" ;;
        *)   _pc_a="$1"; _pc_l=32 ;;
    esac
    valid_ipv4 "$_pc_a" && valid_len4 "$_pc_l" || return 1
    mask4 "$_pc_a" "$_pc_l"
    PC="$M4/$_pc_l"
}

# The value of count variable $1 in CNT: 0 when unset or empty. Fails, and logs,
# when it is set to something that is not a count.
count_of() {
    getv "$1"; CNT=0
    [ -n "$GV" ] || return 0
    if is_count "$GV"; then CNT="$GV"; return 0; fi
    log "ignoring invalid $1 from the server"
    return 1
}

# Remove the indexed fields of a route list from 0 to $2-1.
unset_list() {
    _ul_i=0
    while [ "$_ul_i" -lt "$2" ]; do
        unset "$1_${_ul_i}_ADDR" "$1_${_ul_i}_MASK" "$1_${_ul_i}_MASKLEN"
        _ul_i=$((_ul_i + 1))
    done
}

# Copy field $3 of entry $1 to entry $2 within list $4, keeping "unset" unset.
copy_field() {
    eval "_cf_set=\${$4_$1_$3+x}"
    if [ -n "$_cf_set" ]; then
        getv "$4_$1_$3"
        eval "export $4_$2_$3=\"\$GV\""
    else
        unset "$4_$2_$3"
    fi
}

# ── State directory ─────────────────────────────────────────────────────────

# True when the permission digits in $1 carry no group or other write bit. Reads
# the last two digits, so a leading setuid/sticky digit cannot shift the test.
no_gw_write() {
    _nw_o="${1#"${1%?}"}"
    _nw_rest="${1%?}"
    _nw_g="${_nw_rest#"${_nw_rest%?}"}"
    case "$_nw_g" in 2|3|6|7) return 1 ;; esac
    case "$_nw_o" in 2|3|6|7) return 1 ;; esac
    return 0
}

# $STATE_DIR must be a real directory owned by root (the current uid under the test
# seam) that nobody else can write. /var/run is root:daemon 0775, so only root and
# the daemon group can create entries there in the first place.
ensure_state_dir() {
    [ -L "$STATE_DIR" ] && return 1
    if [ ! -e "$STATE_DIR" ]; then
        mkdir -m 0755 "$STATE_DIR" 2>/dev/null || return 1
    fi
    [ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ] || return 1
    _sd_owner="$(stat -f '%u' "$STATE_DIR" 2>/dev/null)" || return 1
    [ "$_sd_owner" = "$STATE_OWNER" ] || return 1
    _sd_perm="$(stat -f '%Lp' "$STATE_DIR" 2>/dev/null)" || return 1
    no_gw_write "$_sd_perm"
}

# Write stdin to $STATE_DIR/$1 with mode $2: a mktemp file in the same directory,
# then a rename, so a reader never sees half a file and a planted name is replaced
# rather than followed. umask 077 for the 0600 dnsroute.conf, 022 otherwise; a
# subshell, so the umask stays local.
write_state() (
    if [ "$2" = 0600 ]; then umask 077; else umask 022; fi
    _ws_tmp="$(mktemp "$STATE_DIR/.$1.XXXXXX" 2>/dev/null)" || { log "could not write $STATE_DIR/$1"; exit 1; }
    if cat > "$_ws_tmp" && chmod "$2" "$_ws_tmp" && mv -f "$_ws_tmp" "$STATE_DIR/$1"; then
        exit 0
    fi
    rm -f "$_ws_tmp"
    log "could not write $STATE_DIR/$1"
    exit 1
)

# ── Live list (split.state) ─────────────────────────────────────────────────
#
# split.state is one "key value…" line per key, after an "anyway-split 2" line:
#   vpnpid tundev tun_addr tun_masklen vpn_gateway vpn_dns tunnel_ipv6 mode
#                  the session, as connect saw it (tun_masklen is "-" when unknown)
#   server_inc     the server's IPv4 includes before any rewrite, masked, without its
#                  default (0.0.0.0 or length 0): what Exclude's "your entries win"
#                  override may delete and re-add, and what Include's route owner
#                  must leave to vpnc-script
#   scoped_default_ok  1 when the rewritten split list allows the proxy's scoped
#                  default (NEED_SCOPED_DEFAULT without the proxy term)
#   lan            1 when the session keeps the local subnet on-link
#   routes domains proxy proxy_route
#                  what was last HANDED TO THE ROUTE OWNER: the user's routes for the
#                  mode (normalised, bad entries and the VPN gateway dropped), the
#                  domains, the proxy flag and whether the scoped default was asked
#                  for. Written before the hand-over, so it is the intent the owner
#                  is applying; the owner's ledger says what is installed.
# The reader runs on disconnect, inside openconnect's 10 s budget, so it is builtins
# only: one `while read`, the validators above, no awk. Domains get a character check
# here; the update validates them fully with valid_domain.

SS_KEYS=" vpnpid tundev tun_addr tun_masklen vpn_gateway vpn_dns tunnel_ipv6 mode server_inc scoped_default_ok lan routes domains proxy proxy_route "

# Count the words of $1 into WN.
words() { WN=0; for _wd in $1; do WN=$((WN + 1)); done; }

# True when word $1 is one of the words in $2.
in_list() { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }

# The words of $1 that are not in $2, in $1's order, into MINUS.
minus() {
    MINUS=""
    for _mi in $1; do
        in_list "$_mi" "$2" || MINUS="${MINUS:+$MINUS }$_mi"
    done
}

# Validate value $2 of split.state key $1, normalising its spacing, into SV.
ss_valid() {
    SV=""
    case "$1" in
        vpnpid) valid_pid "$2" || return 1; SV="$2" ;;
        tundev) valid_tundev "$2" || return 1; SV="$2" ;;
        tun_addr|vpn_gateway) valid_ipv4 "$2" || return 1; SV="$2" ;;
        tun_masklen) [ "$2" = - ] || valid_len4 "$2" || return 1; SV="$2" ;;
        tunnel_ipv6|scoped_default_ok|lan|proxy|proxy_route)
            case "$2" in 0|1) SV="$2" ;; *) return 1 ;; esac ;;
        mode) case "$2" in exclude|include) SV="$2" ;; *) return 1 ;; esac ;;
        vpn_dns)
            for _sv in $2; do
                valid_ipv4 "$_sv" || return 1
                SV="${SV:+$SV }$_sv"
            done ;;
        server_inc|routes)
            _sv_n=0
            for _sv in $2; do
                parse_cidr "$_sv" && [ "$PC" = "$_sv" ] || return 1
                _sv_n=$((_sv_n + 1))
                [ "$_sv_n" -le 4096 ] || return 1
                SV="${SV:+$SV }$_sv"
            done ;;
        domains)
            _sv_n=0
            for _sv in $2; do
                [ "${#_sv}" -le 253 ] || return 1
                case "$_sv" in *[!abcdefghijklmnopqrstuvwxyz0123456789.-]*) return 1 ;; esac
                _sv_n=$((_sv_n + 1))
                [ "$_sv_n" -le 256 ] || return 1
                SV="${SV:+$SV }$_sv"
            done ;;
        *) return 1 ;;
    esac
    return 0
}

# Read split.state into SS_<key>. Fails on a symlink, a non-regular file, a file not
# owned by STATE_OWNER, a wrong first line, an unknown, duplicate or missing key, or
# any value failing its validator. STATE_OWNER is the effective uid whenever the
# file can be trusted at all (root, or the test seam's own uid), so -O is the owner
# check without a stat fork.
load_split_state() {
    _ls_f="$STATE_DIR/split.state"
    [ -f "$_ls_f" ] && [ ! -L "$_ls_f" ] || return 1
    if [ "$STATE_OWNER" != "$MY_UID" ] || [ ! -O "$_ls_f" ]; then
        log "$_ls_f is not owned by uid $STATE_OWNER; ignoring it"
        return 1
    fi
    _ls_seen=" "; _ls_first=1
    while read -r _ls_k _ls_v; do
        if [ "$_ls_first" = 1 ]; then
            [ "$_ls_k $_ls_v" = "anyway-split 2" ] || return 1
            _ls_first=0
            continue
        fi
        in_list "$_ls_k" "$SS_KEYS" || return 1
        in_list "$_ls_k" "$_ls_seen" && return 1
        _ls_seen="$_ls_seen$_ls_k "
        ss_valid "$_ls_k" "$_ls_v" || return 1
        eval "SS_$_ls_k=\$SV"
    done < "$_ls_f"
    # Every key once and only known keys, so equal length means none is missing.
    [ "${#_ls_seen}" = "${#SS_KEYS}" ]
}

# Write split.state from the session variables, with routes $1, domains $2, proxy $3,
# proxy_route $4 and lan $5: the lists handed to the route owner.
write_split_state() {
    _ss_len=-
    if valid_len4 "${INTERNAL_IP4_NETMASKLEN:-}"; then
        _ss_len="$INTERNAL_IP4_NETMASKLEN"
    elif mask_len "${INTERNAL_IP4_NETMASK:-}"; then
        _ss_len="$ML"
    fi
    {
        printf 'anyway-split 2\n'
        printf 'vpnpid %s\n' "$VPNPID"
        printf 'tundev %s\n' "$TUN_OK"
        printf 'tun_addr %s\n' "$INTERNAL_IP4_ADDRESS"
        printf 'tun_masklen %s\n' "$_ss_len"
        printf 'vpn_gateway %s\n' "$VPNGATEWAY"
        printf 'vpn_dns%s\n' "${VPN_DNS:+ $VPN_DNS}"
        printf 'tunnel_ipv6 %s\n' "$TUN6"
        printf 'mode %s\n' "$MODE"
        printf 'server_inc%s\n' "${SERVER_INC:+ $SERVER_INC}"
        printf 'scoped_default_ok %s\n' "$SCOPED_OK"
        printf 'lan %s\n' "$5"
        printf 'routes%s\n' "${1:+ $1}"
        printf 'domains%s\n' "${2:+ $2}"
        printf 'proxy %s\n' "$3"
        printf 'proxy_route %s\n' "$4"
    } | write_state split.state 0600
}

# Reconnect and disconnect first stop any live update: update.abort makes a running
# one stop before its next write or hand-over, and refuses new ones. It names who set
# it ("reconnect" or "disconnect"): a reconnect removes it when it is done, while
# disconnect leaves it until the next connect, so every update after a disconnect is
# refused, and an update whose write landed after disconnect's cleanup removes that
# write again. Then up to 2 s, in 0.1 s steps, for the lock to clear — and never
# longer, because disconnect has openconnect's 10 s budget to share with everything
# else. With no update running this is one small file and a test.
quiesce_updates() {
    printf '%s\n' "$reason" 2>/dev/null > "$STATE_DIR/update.abort"
    _qu_n=0
    while [ "$_qu_n" -lt 20 ] && [ -f "$STATE_DIR/update.lock" ]; do
        _qu_p=""
        read -r _qu_p 2>/dev/null < "$STATE_DIR/update.lock"
        valid_pid "$_qu_p" && kill -0 "$_qu_p" 2>/dev/null || break
        sleep 0.1
        _qu_n=$((_qu_n + 1))
    done
}

# The user's routes in $1 for MODE into UR: through parse_cidr, so masked and with
# bare addresses as /32; deduplicated; at most 512, as the daemon and the helper
# allow. A bad entry, a length-0 Include entry and the VPN gateway's own /32 are
# logged and skipped: routing the gateway outside the tunnel's pinned host route
# would take the tunnel down. A range that merely contains the gateway is left
# alone, because vpnc-script's host route to it is more specific. Builtins only,
# because disconnect runs it too.
user_routes() {
    UR=""; _ur_n=0
    for _ur_c in $1; do
        if ! parse_cidr "$_ur_c" || { [ "$MODE" = include ] && [ "${PC#*/}" = 0 ]; }; then
            log "ignored route '$(shown "$_ur_c")'"
            continue
        fi
        if [ "$PC" = "${VPNGATEWAY:-}/32" ]; then
            log "ignored route $PC: the VPN gateway"
            continue
        fi
        in_list "$PC" "$UR" && continue
        if [ "$_ur_n" -ge 512 ]; then
            log "more than 512 routes; dropped $PC"
            continue
        fi
        UR="${UR:+$UR }$PC"; _ur_n=$((_ur_n + 1))
    done
}

# ── Mode setup ──────────────────────────────────────────────────────────────

MODE="${ANYWAY_SPLIT_MODE:-exclude}"
case "$MODE" in
    exclude|include) ;;
    *)
        log "unknown split mode '$(shown "$MODE")'; treating it as exclude"
        MODE=exclude
        ;;
esac
PROXY=0
[ "${ANYWAY_LOCAL_PROXY:-0}" = 1 ] && PROXY=1
# Keep the LAN on-link. An update takes it from split.state instead.
LAN=0
[ "${ANYWAY_AUTO_SUBNET:-0}" = 1 ] && LAN=1
TUN_OK=""
valid_tundev "${TUNDEV:-}" && TUN_OK="$TUNDEV"
TUN6=0
[ -n "${INTERNAL_IP6_ADDRESS:-}${INTERNAL_IP6_NETMASK:-}" ] && TUN6=1

case "$reason" in
    reconnect|disconnect) log "$reason (mode $MODE, ${TUN_OK:-unknown device})" ;;
esac

STATE_OK=0
case "$reason" in
    connect|reconnect|disconnect|update)
        if ensure_state_dir; then
            STATE_OK=1
        else
            log "unsafe $STATE_DIR; skipping session files and domain routing"
        fi
        ;;
esac

# A new session starts with no live list and no update in flight.
[ "$reason" = connect ] && [ "$STATE_OK" = 1 ] && \
    rm -f "$STATE_DIR/split.state" "$STATE_DIR/update.lock" "$STATE_DIR/update.abort"

# Reconnect and disconnect use the live list when split.state describes this very
# session (same openconnect, utun and mode). Before planning anything, so the
# rewrite and the conf handed to the route owner see the list last handed over
# rather than the one the session started with.
SERVER_INC=""
case "$reason" in
    reconnect|disconnect)
        if [ "$STATE_OK" = 1 ]; then
            quiesce_updates
            if load_split_state && [ "$SS_vpnpid" = "${VPNPID:-}" ] && [ "$SS_tundev" = "$TUN_OK" ] \
                    && [ "$SS_mode" = "$MODE" ]; then
                if [ "$MODE" = include ]; then
                    ANYWAY_INCLUDE_ROUTES="$SS_routes"
                else
                    ANYWAY_EXCEPTION_ROUTES="$SS_routes"
                fi
                if [ -n "$SS_domains" ]; then
                    ANYWAY_SPLIT_DOMAINS="$SS_domains"
                else
                    unset ANYWAY_SPLIT_DOMAINS
                fi
                PROXY="$SS_proxy"
                words "$SS_routes"; _lv_r="$WN"
                words "$SS_domains"
                log "using the live list ($_lv_r routes, $WN domains)"
            fi
        fi
        ;;
esac

# ── Live update: refusals and the session context ───────────────────────────
#
# Everything an update may refuse over is decided here, before anything is written
# or handed over. The session's own variables are then set from split.state, so the
# rest of the script (PHYS_IF/PHYS_GW, write_dnsroute_conf, the session writer) works
# as it does on connect; whatever the environment says about them is ignored.
UPD_TERM=0
release_update_lock() {
    _rl_p=""
    read -r _rl_p 2>/dev/null < "$STATE_DIR/update.lock"
    [ "$_rl_p" = "$$" ] && rm -f "$STATE_DIR/update.lock"
}
if [ "$reason" = update ]; then
    [ "$STATE_OK" = 1 ] || exit 13
    if [ -e "$STATE_DIR/update.abort" ]; then
        log "live update refused: the session is reconnecting or ending"
        exit 10
    fi
    # set -C makes the redirection fail when the lock exists. The subshell's $$ is
    # this script's pid. A lock naming a dead pid is stale; an empty one is being
    # written right now and counts as held.
    _ul_n=0
    while ! ( set -C; echo "$$" > "$STATE_DIR/update.lock" ) 2>/dev/null; do
        _ul_p=""
        read -r _ul_p 2>/dev/null < "$STATE_DIR/update.lock"
        if [ -n "$_ul_p" ] && { ! valid_pid "$_ul_p" || ! kill -0 "$_ul_p" 2>/dev/null; }; then
            rm -f "$STATE_DIR/update.lock"
        elif [ "$_ul_n" -ge "$LOCK_WAIT" ]; then
            log "live update refused: another update is still running"
            exit 12
        else
            sleep 0.1
        fi
        _ul_n=$((_ul_n + 1))
    done
    trap release_update_lock EXIT
    # A TERM only sets a flag: the update stops before its next write or hand-over,
    # or while it waits for the route owner, rather than dying half-way.
    trap 'UPD_TERM=1' TERM
    if ! load_split_state; then
        log "live update refused: no live session record"
        exit 10
    fi
    if ! run_ext oc_alive "$SS_vpnpid"; then
        log "live update refused: openconnect (pid $SS_vpnpid) is not running"
        exit 10
    fi
    if [ "$MODE" != "$SS_mode" ]; then
        log "live update refused: the session runs in $SS_mode mode; a mode change needs a reconnect"
        exit 11
    fi
    unset CISCO_SPLIT_INC CISCO_SPLIT_EXC CISCO_IPV6_SPLIT_INC CISCO_IPV6_SPLIT_EXC \
        INTERNAL_IP4_NETMASK INTERNAL_IP6_ADDRESS INTERNAL_IP6_NETMASK
    TUN_OK="$SS_tundev"
    VPNPID="$SS_vpnpid"
    INTERNAL_IP4_ADDRESS="$SS_tun_addr"
    if [ "$SS_tun_masklen" = - ]; then
        unset INTERNAL_IP4_NETMASKLEN
    else
        INTERNAL_IP4_NETMASKLEN="$SS_tun_masklen"
    fi
    VPNGATEWAY="$SS_vpn_gateway"
    INTERNAL_IP4_DNS="$SS_vpn_dns"
    TUN6="$SS_tunnel_ipv6"
    SERVER_INC="$SS_server_inc"
    LAN="$SS_lan"
fi

# ── Plan the rewrite ────────────────────────────────────────────────────────
#
# openconnect hands this script the SAME environment for connect, reconnect and
# disconnect. Everything below reads only that environment — the server's CISCO_*
# and INTERNAL_IP4_* and the caller's ANYWAY_* — and never the routing table, the
# LAN or DNS state. The one exception is the user's lists: on reconnect and
# disconnect they come from split.state when it matches the session (see above),
# because a live update may have changed them since connect. So connect and
# disconnect still compute identical lists for whatever is installed at the time,
# and vpnc-script withdraws exactly what it, or the last update, installed.

INC4_OK=1; count_of CISCO_SPLIT_INC || INC4_OK=0; N_INC4="$CNT"
count_of CISCO_SPLIT_EXC; N_EXC4="$CNT"
INC6_OK=1; count_of CISCO_IPV6_SPLIT_INC || INC6_OK=0; N_INC6="$CNT"
count_of CISCO_IPV6_SPLIT_EXC; N_EXC6="$CNT"

# The VPN's DNS servers, strict dotted quads only.
VPN_DNS=""
for D in ${INTERNAL_IP4_DNS:-}; do
    valid_ipv4 "$D" && VPN_DNS="${VPN_DNS:+$VPN_DNS }$D"
done

# The server's own IPv4 includes for split.state, from the list as openconnect sent
# it, before anything below rewrites it. Only connect and reconnect write split.state.
case "$reason" in
    connect|reconnect)
        I=0
        while [ "$INC4_OK" = 1 ] && [ "$I" -lt "$N_INC4" ]; do
            getv "CISCO_SPLIT_INC_${I}_ADDR"; A="$GV"
            getv "CISCO_SPLIT_INC_${I}_MASKLEN"; L="$GV"
            if valid_ipv4 "$A" && valid_len4 "$L" && [ "$A" != 0.0.0.0 ] && [ "$L" != 0 ]; then
                mask4 "$A" "$L"
                in_list "$M4/$L" "$SERVER_INC" || SERVER_INC="${SERVER_INC:+$SERVER_INC }$M4/$L"
            fi
            I=$((I + 1))
        done
        ;;
esac

# The user's routes for the mode, validated once for every use below: the rewrite,
# dnsroute.conf, split.state, and an update's new list.
if [ "$MODE" = include ]; then
    user_routes "${ANYWAY_INCLUDE_ROUTES:-}"
else
    user_routes "${ANYWAY_EXCEPTION_ROUTES:-}"
fi
USER_ROUTES="$UR"

# Exclude mode: "your entries win on conflict". A server include lying wholly
# inside one of the user's exclude ranges is dropped, so the broader exclude is not
# beaten by the server's more specific include. With no user routes, or nothing
# overlapping, nothing at all is touched and CISCO_* reaches vpnc-script exactly as
# openconnect sent it — which is what keeps every existing config routing as before.
EX_DROP=" "; EX_DROPPED=0
if [ "$MODE" = exclude ] && [ -n "$USER_ROUTES" ] && [ "$INC4_OK" = 1 ] && [ "$N_INC4" -gt 0 ]; then
    USER_NETS="$USER_ROUTES"
    I=0
    while [ -n "$USER_NETS" ] && [ "$I" -lt "$N_INC4" ]; do
        getv "CISCO_SPLIT_INC_${I}_ADDR"; A="$GV"
        getv "CISCO_SPLIT_INC_${I}_MASKLEN"; L="$GV"
        if valid_ipv4 "$A" && valid_len4 "$L"; then
            for U in $USER_NETS; do
                UL="${U#*/}"
                [ "$L" -ge "$UL" ] || continue
                mask4 "$A" "$UL"
                if [ "$M4" = "${U%/*}" ]; then
                    EX_DROP="$EX_DROP$I "; EX_DROPPED=$((EX_DROPPED + 1))
                    break
                fi
            done
        fi
        I=$((I + 1))
    done
fi

# Include mode: the default route stays physical and only the listed ranges go
# through the tunnel. The new include list is, in this order and without exact
# duplicates: the server's own includes minus its default (0.0.0.0, any length),
# and a /32 for each VPN DNS server (the forwarder and the proxy reach them through
# the tunnel). The user's include routes are not in it: the route owner installs
# them in its own form (-interface utunN), so a live edit and a hand-over between
# the static list and a listed domain never touch vpnc-script's routes. IN_USER
# counts the ones not already in this list, which is what the owner adds.
IN_LIST=" "; IN_N=0; IN_KEPT=0; IN_USER=0; IN_DNS=0; IN_DROP4=" "
IN6_LIST=""; IN6_N=0; IN6_DROP=" "
add_inc() {
    case "$IN_LIST" in *" $1 "*) return 1 ;; esac
    IN_LIST="$IN_LIST$1 "; IN_N=$((IN_N + 1))
}
if [ "$MODE" = include ] && [ "$reason" != update ]; then
    I=0
    while [ "$I" -lt "$N_INC4" ]; do
        getv "CISCO_SPLIT_INC_${I}_ADDR"; A="$GV"
        getv "CISCO_SPLIT_INC_${I}_MASKLEN"; L="$GV"
        if valid_ipv4 "$A" && valid_len4 "$L" && [ "$A" != 0.0.0.0 ] && [ "$L" != 0 ]; then
            mask4 "$A" "$L"
            add_inc "$M4/$L" && IN_KEPT=$((IN_KEPT + 1))
        else
            IN_DROP4="$IN_DROP4$I "
        fi
        I=$((I + 1))
    done
    for D in $VPN_DNS; do
        add_inc "$D/32" && IN_DNS=$((IN_DNS + 1))
    done
    for C in $USER_ROUTES; do
        in_list "$C" "$IN_LIST" || IN_USER=$((IN_USER + 1))
    done
    # IPv6: keep the server's v6 includes except its default (length 0). An explicit
    # count, even 0, is what stops vpnc-script from sending all IPv6 into the tunnel.
    I=0
    while [ "$INC6_OK" = 1 ] && [ "$I" -lt "$N_INC6" ]; do
        getv "CISCO_IPV6_SPLIT_INC_${I}_ADDR"; A="$GV"
        getv "CISCO_IPV6_SPLIT_INC_${I}_MASKLEN"; L="$GV"
        if valid_ipv6 "$A" && valid_len6 "$L" && [ "$L" != 0 ]; then
            IN6_LIST="$IN6_LIST $A/$L"; IN6_N=$((IN6_N + 1))
        else
            IN6_DROP="$IN6_DROP$I "
        fi
        I=$((I + 1))
    done
fi

# ── Server-route capture (connect only, before anything is rewritten) ───────
#
# One summary line in openconnect.log and the server-routes file the app's Server
# Routes sheet reads. CISCO_CSTP_OPTIONS is deliberately not read: nobody has
# checked that it is free of session-sensitive data.

# The comma- and space-separated domains of the named variables, lowercased.
domains_of() {
    for _do_v in "$@"; do
        getv "$_do_v"
        [ -n "$GV" ] || continue
        printf '%s\n' "$GV" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ,' 'abcdefghijklmnopqrstuvwxyz '
    done
}
domain_text_ok() {
    [ -n "$1" ] && [ "${#1}" -le 253 ] || return 1
    case "$1" in *[!abcdefghijklmnopqrstuvwxyz0123456789.-]*) return 1 ;; esac
    return 0
}
status_inc4() {
    if [ "$MODE" = include ]; then
        case "$IN_DROP4" in *" $1 "*) echo dropped-include-mode; return ;; esac
    else
        case "$EX_DROP" in *" $1 "*) echo overridden-by-list; return ;; esac
    fi
    echo applied
}

# Print "inc4 net/len status" lines for list $1 (CISCO_SPLIT_INC, ...), kind $2,
# count $3, family $4 (4|6), stopping at the entry cap.
entry_lines() {
    _el_i=0
    while [ "$_el_i" -lt "$3" ] && [ "$ENTRIES" -lt 4000 ]; do
        getv "$1_${_el_i}_ADDR"; _el_a="$GV"
        getv "$1_${_el_i}_MASKLEN"; _el_l="$GV"
        _el_r=invalid
        if [ "$4" = 4 ]; then
            valid_ipv4 "$_el_a" && valid_len4 "$_el_l" && _el_r="$_el_a/$_el_l"
        else
            valid_ipv6 "$_el_a" && valid_len6 "$_el_l" && _el_r="$_el_a/$_el_l"
        fi
        case "$2:$MODE" in
            inc4:*)         _el_s="$(status_inc4 "$_el_i")" ;;
            inc6:include)   case "$IN6_DROP" in *" $_el_i "*) _el_s=dropped-include-mode ;; *) _el_s=applied ;; esac ;;
            *:include)      _el_s=dropped-include-mode ;;
            *)              _el_s=applied ;;
        esac
        printf '%s %s %s\n' "$2" "$_el_r" "$_el_s"
        ENTRIES=$((ENTRIES + 1))
        _el_i=$((_el_i + 1))
    done
}

if [ "$reason" = connect ]; then
    KIND="full tunnel"
    I=0
    while [ "$I" -lt "$N_INC4" ]; do
        getv "CISCO_SPLIT_INC_${I}_ADDR"; A="$GV"
        getv "CISCO_SPLIT_INC_${I}_MASKLEN"; L="$GV"
        if valid_ipv4 "$A" && valid_len4 "$L" && [ "$A" != 0.0.0.0 ] && [ "$L" != 0 ]; then
            KIND="split include"; break
        fi
        I=$((I + 1))
    done
    DNS_TEXT=""
    for D in ${INTERNAL_IP4_DNS:-}; do
        valid_ipv4 "$D" || D=invalid
        DNS_TEXT="${DNS_TEXT:+$DNS_TEXT }$D"
    done
    DEF_DOMAINS=""
    for D in $(domains_of CISCO_DEF_DOMAIN); do
        domain_text_ok "$D" || D=invalid
        DEF_DOMAINS="${DEF_DOMAINS:+$DEF_DOMAINS }$D"
    done
    SPLIT_DOMAINS=""
    for D in $(domains_of CISCO_SPLIT_DNS); do
        domain_text_ok "$D" || D=invalid
        SPLIT_DOMAINS="${SPLIT_DOMAINS:+$SPLIT_DOMAINS,}$D"
    done
    if [ "$MODE" = include ]; then
        TAIL="kept $IN_KEPT server includes, dropped $((N_EXC4 + N_EXC6)) excludes, added $IN_USER of yours and $IN_DNS DNS routes"
    else
        TAIL="kept $((N_INC4 - EX_DROPPED)) server includes, $EX_DROPPED overridden by your list"
    fi
    log "server routes: $KIND, $N_EXC4 IPv4 excludes, $N_INC4 IPv4 includes, $((N_INC6 + N_EXC6)) IPv6; DNS ${DNS_TEXT:-none}; domain ${DEF_DOMAINS:-none}${SPLIT_DOMAINS:+; split DNS $SPLIT_DOMAINS}; mode $MODE: $TAIL"

    if [ "$STATE_OK" = 1 ]; then
        if valid_pid "${VPNPID:-}" && [ -n "$TUN_OK" ]; then
            GW_TEXT=invalid
            valid_ipv4 "${VPNGATEWAY:-}" && GW_TEXT="$VPNGATEWAY"
            ENTRIES=0
            {
                printf 'anyway-server-routes 1\n'
                printf 'session %s %s %s %s\n' "$VPNPID" "$TUN_OK" "$MODE" "$(date +%s)"
                printf 'gateway %s\n' "$GW_TEXT"
                for D in $DNS_TEXT; do printf 'dns %s\n' "$D"; done
                for D in $DEF_DOMAINS $(printf '%s' "$SPLIT_DOMAINS" | tr ',' ' '); do
                    printf 'domain %s\n' "$D"
                done
                entry_lines CISCO_SPLIT_INC inc4 "$N_INC4" 4
                entry_lines CISCO_SPLIT_EXC exc4 "$N_EXC4" 4
                entry_lines CISCO_IPV6_SPLIT_INC inc6 "$N_INC6" 6
                entry_lines CISCO_IPV6_SPLIT_EXC exc6 "$N_EXC6" 6
            } | write_state server-routes 0644
        else
            log "no valid VPNPID/TUNDEV; server-routes not written"
        fi
    fi
fi

# ── Rewrite (every reason, before vpnc-script) ──────────────────────────────

if [ "$MODE" = exclude ] && [ "$EX_DROPPED" -gt 0 ]; then
    # Compact the surviving server includes to 0..k-1. k never exceeds the index
    # being read, so copying upwards never overwrites an entry still to be read.
    K=0; I=0
    while [ "$I" -lt "$N_INC4" ]; do
        case "$EX_DROP" in
            *" $I "*) ;;
            *)
                if [ "$K" != "$I" ]; then
                    for F in ADDR MASK MASKLEN; do copy_field "$I" "$K" "$F" CISCO_SPLIT_INC; done
                fi
                K=$((K + 1))
                ;;
        esac
        I=$((I + 1))
    done
    I="$K"
    while [ "$I" -lt "$N_INC4" ]; do
        unset "CISCO_SPLIT_INC_${I}_ADDR" "CISCO_SPLIT_INC_${I}_MASK" "CISCO_SPLIT_INC_${I}_MASKLEN"
        I=$((I + 1))
    done
    # k == 0 still exports 0, which keeps the default physical, as the server asked:
    # vpnc-script loops zero times over the includes and adds no default.
    export CISCO_SPLIT_INC="$K"
    log "dropped $EX_DROPPED server includes inside your exclude list"
fi

if [ "$MODE" = include ] && [ "$reason" != update ]; then
    unset_list CISCO_SPLIT_INC "$N_INC4"
    K=0
    for E in $IN_LIST; do
        NET="${E%/*}"; LEN="${E#*/}"
        len_to_mask "$LEN"
        eval "export CISCO_SPLIT_INC_${K}_ADDR=\"\$NET\" CISCO_SPLIT_INC_${K}_MASK=\"\$LM\" CISCO_SPLIT_INC_${K}_MASKLEN=\"\$LEN\""
        K=$((K + 1))
    done
    export CISCO_SPLIT_INC="$K"
    # The default is physical, so the server's excludes are no-ops — except where one
    # would override a user include, which is exactly what must not happen.
    unset_list CISCO_SPLIT_EXC "$N_EXC4"
    unset CISCO_SPLIT_EXC

    unset_list CISCO_IPV6_SPLIT_INC "$N_INC6"
    K=0
    for E in $IN6_LIST; do
        NET="${E%/*}"; LEN="${E#*/}"
        eval "export CISCO_IPV6_SPLIT_INC_${K}_ADDR=\"\$NET\" CISCO_IPV6_SPLIT_INC_${K}_MASKLEN=\"\$LEN\""
        K=$((K + 1))
    done
    export CISCO_IPV6_SPLIT_INC="$K"
    unset_list CISCO_IPV6_SPLIT_EXC "$N_EXC6"
    unset CISCO_IPV6_SPLIT_EXC

    # Hide the VPN's DNS from vpnc-script. Its do_connect and do_disconnect only
    # touch DNS inside `if [ -n "$INTERNAL_IP4_DNS" ]`, so with it empty vpnc-script
    # skips $MODIFYRESOLVCONF on connect and $RESTORERESOLVCONF on disconnect: no
    # /etc/resolv.conf rewrite, no State:/Network/Service/$TUNDEV/{IPv4,DNS}, no
    # prepend to the physical service, and no `networksetup -setdnsservers` on either
    # side. The physical service keeps the system resolver, nothing in Setup: is
    # touched — which also avoids the `networksetup … Empty` that wiped a manual DNS
    # setting on disconnect — and names under the listed domains reach the VPN DNS
    # through the forwarder's supplemental entry instead. VPN_DNS above keeps the
    # servers for the /32 routes, the forwarder and the session file.
    export INTERNAL_IP4_DNS=""
fi

# The Local VPN proxy binds its sockets to the utun, and a socket bound to an
# interface only finds routes scoped to it. Once the default is physical (Include
# mode, or a server that pushes split includes), destinations outside the include
# list have no route on the utun at all and fail with ENETUNREACH — measured with a
# scratch utun: errno 51 until a scoped default was added, then the SYN left on the
# utun. Computed from the REWRITTEN environment. The route owner adds it (conf
# proxy_route) and deletes it at disconnect while the utun still exists. SCOPED_OK is
# the same test without the proxy term, recorded in split.state so an update can turn
# the proxy on or off; an update takes it from there.
#
# Include mode holds the same route for the whole session whatever the proxy says:
# the owner adds it as its `egress` owner (RouteLedger.desired), so a socket bound to
# the utun — the app's check of the VPN's public address — has a route with the proxy
# off too. The conf's proxy_route stays the proxy's own request, so turning the proxy
# on or off in Include mode only edits the owners column of that one ledger entry, and
# the route is withdrawn only when neither owner wants it. SCOPED_WANTED is what the
# owner will hold, for the ack this script assumes when the owner is still applying.
SCOPED_OK=0
if [ "$reason" = update ]; then
    SCOPED_OK="$SS_scoped_default_ok"
elif [ -n "$TUN_OK" ] && [ -n "${CISCO_SPLIT_INC:-}" ] && is_count "$CISCO_SPLIT_INC"; then
    SCOPED_OK=1
    I=0
    while [ "$I" -lt "$CISCO_SPLIT_INC" ]; do
        getv "CISCO_SPLIT_INC_${I}_ADDR"
        if [ "$GV" = 0.0.0.0 ]; then SCOPED_OK=0; break; fi
        I=$((I + 1))
    done
fi
NEED_SCOPED_DEFAULT=0
[ "$PROXY" = 1 ] && NEED_SCOPED_DEFAULT="$SCOPED_OK"
SCOPED_WANTED="$NEED_SCOPED_DEFAULT"
[ "$MODE" = include ] && [ -n "$TUN_OK" ] && SCOPED_WANTED=1

# ── Route owner (anyway-dnsroute) ───────────────────────────────────────────
#
# The single writer of the session's user-list routes, from connect to disconnect,
# with or without domains. This script never adds or deletes one of them: it writes
# the whole desired list into dnsroute.conf with a fresh token, sends SIGHUP to the
# running owner or starts one, and reads the owner's answer from dnsroute.ack. The
# owner keeps a ledger (routes.ledger) of every route it added, so its SIGTERM at
# disconnect, or the next start's sweep after a crash, deletes exactly those. It also
# watches openconnect's pid, which covers a disconnect that never runs this script.

DNSROUTE_STATE=off
ROUTE_OWNER_STATE=down
DOMAINS=""
TOKEN=""
OWNER_UP=0
DNS_DROPPED=0
ACK_STATUS=""; ACK_DNS=""; ACK_PROXY=""; ACK_ROUTES=""

# The pid in dnsroute.pid, into FPID, but only if it is a number and ps says it
# really is the route owner — never signal whatever process reused a stale pid.
forwarder_pid() {
    FPID=""
    [ -f "$STATE_DIR/dnsroute.pid" ] || return 1
    _fp=""
    read -r _fp 2>/dev/null < "$STATE_DIR/dnsroute.pid"
    valid_pid "$_fp" || return 1
    _fp_comm="$(run_ext comm "$_fp")"
    _fp_comm="${_fp_comm%"${_fp_comm##*[! ]}"}"
    case "$_fp_comm" in
        *anyway-dnsroute) FPID="$_fp"; return 0 ;;
    esac
    return 1
}

# The owner runs as root, so it must be a root-owned file nobody else can write.
dnsroute_ok() {
    if [ "$TEST_MODE" = 1 ]; then
        log "test mode: skipping the owner check on $DNSROUTE"
        return 0
    fi
    [ -f "$DNSROUTE" ] && [ ! -L "$DNSROUTE" ] && [ -x "$DNSROUTE" ] || { log "$DNSROUTE is missing"; return 1; }
    _dr_owner="$(stat -f '%u' "$DNSROUTE" 2>/dev/null)"
    [ "$_dr_owner" = 0 ] || { log "$DNSROUTE must be owned by root (owner uid $_dr_owner)"; return 1; }
    _dr_perm="$(stat -f '%Lp' "$DNSROUTE" 2>/dev/null)"
    no_gw_write "$_dr_perm" || { log "$DNSROUTE is group- or world-writable (mode $_dr_perm)"; return 1; }
    return 0
}

# Up to 3 s, in 0.1 s steps, for pid $1 to exit. Disconnect shares openconnect's 10 s
# budget, so whatever takes longer finishes in the setsid'd owner on its own, or in
# the next start's sweep. In test mode there is no process to wait for.
wait_exit() {
    [ "$TEST_MODE" = 1 ] && return 0
    _we_n=0
    while [ "$_we_n" -lt 30 ]; do
        run_ext alive "$1" || return 0
        sleep 0.1
        _we_n=$((_we_n + 1))
    done
    return 1
}

# Start the owner with no conf: it ends an owner still running, deletes exactly what
# the ledger names, and exits 6.
owner_sweep() {
    dnsroute_ok || return 1
    rm -f "$STATE_DIR/dnsroute.conf" "$STATE_DIR/dnsroute.ack"
    run_ext start
    if [ -n "$DNS_CHILD" ]; then
        wait_exit "$DNS_CHILD" || log "the route owner's sweep is still running; going on"
    fi
    DNS_CHILD=""
}

# Write dnsroute.conf v2 (0600, mktemp + rename) with a fresh TOKEN. Every value is
# checked here as well as in the owner, so a bad one is named in this log rather than
# as a bare "bad config" exit. Domains need the VPN DNS: when the server sent none,
# they are left out (domains=-), and DNS_DROPPED makes the session say failed.
write_dnsroute_conf() {
    valid_pid "${VPNPID:-}" || { log "no valid VPNPID for the route owner"; return 1; }
    [ -n "$TUN_OK" ] || { log "no valid TUNDEV for the route owner"; return 1; }
    valid_ipv4 "${INTERNAL_IP4_ADDRESS:-}" || { log "no valid tunnel address for the route owner"; return 1; }
    valid_ipv4 "${VPNGATEWAY:-}" || { log "no valid VPN gateway for the route owner"; return 1; }
    case "$PHYS_IF" in
        ''|*[!A-Za-z0-9]*) log "no physical interface for the route owner"; return 1 ;;
    esac
    _wc_gw="$PHYS_GW"
    if ! valid_ipv4 "$_wc_gw"; then
        # Include mode only needs the interface: its routes go into the tunnel.
        # Exclude mode routes everything of the list out through the physical gateway.
        if [ "$MODE" = include ]; then _wc_gw=-; else log "no physical gateway for the route owner"; return 1; fi
    fi
    _wc_tsub=-
    _wc_len=""
    if valid_len4 "${INTERNAL_IP4_NETMASKLEN:-}"; then
        _wc_len="$INTERNAL_IP4_NETMASKLEN"
    elif mask_len "${INTERNAL_IP4_NETMASK:-}"; then
        _wc_len="$ML"
    fi
    if [ -n "$_wc_len" ]; then mask4 "$INTERNAL_IP4_ADDRESS" "$_wc_len"; _wc_tsub="$M4/$_wc_len"; fi
    _wc_lsub="${LOCAL_SUBNET:-}"
    if [ -z "$_wc_lsub" ]; then
        _wc_lsub="$(local_subnet "$PHYS_IF" 2>/dev/null)" || _wc_lsub=""
    fi
    parse_cidr "$_wc_lsub" 2>/dev/null && [ "$PC" = "$_wc_lsub" ] || _wc_lsub=-
    _wc_dns=""; _wc_n=0
    for _wc_d in $VPN_DNS; do
        [ "$_wc_n" -lt 3 ] || break
        _wc_dns="${_wc_dns:+$_wc_dns }$_wc_d"; _wc_n=$((_wc_n + 1))
    done
    _wc_dom="$DOMAINS"
    DNS_DROPPED=0
    if [ -n "$_wc_dom" ] && [ -z "$_wc_dns" ]; then
        log "the server sent no DNS servers; the route owner has nothing to ask for the listed domains"
        DNS_DROPPED=1
        _wc_dom=""
    fi
    # The server's includes are vpnc-script's routes in Include mode, which the owner
    # leaves alone; Exclude has no such routes of the owner's kind.
    _wc_inc=-
    [ "$MODE" = include ] && [ -n "$SERVER_INC" ] && _wc_inc="$SERVER_INC"
    TOKEN="$(date +%s)$$"
    {
        printf 'version=2\n'
        printf 'reason=%s\n' "$reason"
        printf 'token=%s\n' "$TOKEN"
        printf 'mode=%s\n' "$MODE"
        printf 'tundev=%s\n' "$TUN_OK"
        printf 'vpnpid=%s\n' "$VPNPID"
        printf 'tun_addr=%s\n' "$INTERNAL_IP4_ADDRESS"
        printf 'tun_subnet=%s\n' "$_wc_tsub"
        printf 'vpn_gateway=%s\n' "$VPNGATEWAY"
        printf 'vpn_dns=%s\n' "${_wc_dns:--}"
        printf 'phys_if=%s\n' "$PHYS_IF"
        printf 'phys_gw=%s\n' "$_wc_gw"
        printf 'local_subnet=%s\n' "$_wc_lsub"
        printf 'tunnel_ipv6=%s\n' "$TUN6"
        printf 'server_inc=%s\n' "$_wc_inc"
        printf 'routes=%s\n' "${USER_ROUTES:--}"
        printf 'lan=%s\n' "$LAN"
        printf 'proxy_route=%s\n' "$NEED_SCOPED_DEFAULT"
        printf 'domains=%s\n' "${_wc_dom:--}"
    } | write_state dnsroute.conf 0600
}

# HUP the running owner for the conf just written, or start one. An update checks for
# a disconnect once more right here: one that stalled past its earlier checks while
# disconnect TERMed the owner would otherwise start a new one from the conf disconnect
# hasn't removed yet, and that owner would install the routes again after teardown.
# What can still slip between this check and the start is refused by the owner
# itself (StartGate in Reload.swift), which reads the same update.abort.
signal_owner() {
    if [ "$reason" = update ]; then
        test_stop signal
        if abort_is_disconnect; then
            rm -f "$STATE_DIR/dnsroute.conf"
            update_done "; interrupted" 14
        fi
    fi
    if [ "$reason" != connect ] && forwarder_pid; then
        test_stop owner-start
        run_ext kill -HUP "$FPID"
        OWNER_HOW="reloaded (pid $FPID)"
    else
        rm -f "$STATE_DIR/dnsroute.ready"
        test_stop owner-start
        run_ext start
        OWNER_HOW="started${DNS_CHILD:+ (pid $DNS_CHILD)}"
    fi
}

# dnsroute.ack into ACK_STATUS, ACK_DNS, ACK_PROXY and ACK_ROUTES, when it names
# token $1. Strict: a symlink, a file not ours, a wrong first line, an unknown key or
# value, or another token is no answer. Builtins only.
read_ack() {
    _ra_f="$STATE_DIR/dnsroute.ack"
    [ -f "$_ra_f" ] && [ ! -L "$_ra_f" ] && [ -O "$_ra_f" ] || return 1
    _ra_first=1; _ra_tok=""; _ra_st=""; _ra_dns=""; _ra_px=""; _ra_rt=""
    while read -r _ra_k _ra_v _ra_w; do
        if [ "$_ra_first" = 1 ]; then
            [ "$_ra_k $_ra_v" = "anyway-ack 1" ] || return 1
            _ra_first=0
            continue
        fi
        case "$_ra_k" in
            token) _ra_tok="$_ra_v" ;;
            status) case "$_ra_v" in accepted|ok|refused|stopping) _ra_st="$_ra_v" ;; *) return 1 ;; esac ;;
            dns) case "$_ra_v" in off|running|failed) _ra_dns="$_ra_v" ;; *) return 1 ;; esac ;;
            proxy_route) case "$_ra_v" in 0|1) _ra_px="$_ra_v" ;; *) return 1 ;; esac ;;
            routes) is_count "$_ra_v" || [ "$_ra_v" = 0 ] || return 1; _ra_rt="$_ra_v held, ${_ra_w:-0} failed" ;;
            *) return 1 ;;
        esac
    done < "$_ra_f"
    [ -n "$1" ] && [ "$_ra_tok" = "$1" ] && [ -n "$_ra_st" ] && [ -n "$_ra_dns" ] && [ -n "$_ra_px" ] || return 1
    ACK_STATUS="$_ra_st"; ACK_DNS="$_ra_dns"; ACK_PROXY="$_ra_px"; ACK_ROUTES="$_ra_rt"
    return 0
}

# The ack waits, in 0.1 s steps, into WA_ACCEPT and WA_FINAL: $1 and $2, or the test
# seam's shorter ANYWAY_TEST_ACK_WAIT.
ack_limits() {
    WA_ACCEPT="$1"; WA_FINAL="$2"
    if [ -n "$TEST_ACK_WAIT" ]; then
        [ "$TEST_ACK_WAIT" -lt "$WA_ACCEPT" ] && WA_ACCEPT="$TEST_ACK_WAIT"
        [ "$TEST_ACK_WAIT" -lt "$WA_FINAL" ] && WA_FINAL="$TEST_ACK_WAIT"
    fi
}

# Wait for the owner's answer to TOKEN: "accepted" within WA_ACCEPT steps, then the
# final status within WA_FINAL more. 0 final answer (ACK_STATUS ok, refused or
# stopping), 1 not even accepted (or the owner we started died), 2 accepted but no
# final answer yet, 3 the update was interrupted while waiting.
wait_ack() {
    ACK_STATUS=""; ACK_DNS=""; ACK_PROXY=""; ACK_ROUTES=""
    _wa_n=0; _wa_phase=accept
    while :; do
        if read_ack "$TOKEN"; then
            [ "$ACK_STATUS" = accepted ] || return 0
            if [ "$_wa_phase" = accept ]; then _wa_phase=final; _wa_n=0; fi
        elif [ "$_wa_phase" = accept ] && [ -n "$DNS_CHILD" ] && [ "$TEST_MODE" != 1 ] \
                && ! run_ext alive "$DNS_CHILD"; then
            return 1
        fi
        if [ "$reason" = update ] && update_stopped; then return 3; fi
        if [ "$_wa_phase" = accept ]; then
            [ "$_wa_n" -ge "$WA_ACCEPT" ] && return 1
        else
            [ "$_wa_n" -ge "$WA_FINAL" ] && return 2
        fi
        sleep 0.1
        _wa_n=$((_wa_n + 1))
    done
}

# The session's route_owner and dnsroute. route_owner is down when the owner did not
# start or confirm: none of the user's routes are applied, which the app reports on its
# own rather than as a domain-routing failure. dnsroute is about the listed domains
# only: off with none listed, failed when they are listed and the owner is down or DNS
# forwarding failed, running otherwise.
owner_dns_state() {
    if [ "$OWNER_UP" = 1 ]; then ROUTE_OWNER_STATE=up; else ROUTE_OWNER_STATE=down; fi
    if [ -z "$DOMAINS" ]; then
        DNSROUTE_STATE=off
    elif [ "$OWNER_UP" != 1 ] || [ "$DNS_DROPPED" = 1 ] || [ "$ACK_DNS" = failed ]; then
        DNSROUTE_STATE=failed
    else
        DNSROUTE_STATE=running
    fi
}

# ANYWAY_SPLIT_DOMAINS validated into DOMAINS: valid_domain, no duplicates, at most
# 256. Connect, reconnect and update only, because valid_domain spawns awk.
collect_domains() {
    DOMAINS=""; _cd_n=0
    for D in ${ANYWAY_SPLIT_DOMAINS:-}; do
        if ! valid_domain "$D"; then
            log "dropped invalid domain '$(shown "$D")'"
            continue
        fi
        case " $DOMAINS " in *" $D "*) continue ;; esac
        if [ "$_cd_n" -ge 256 ]; then
            log "more than 256 domains; dropped '$D'"
            continue
        fi
        DOMAINS="${DOMAINS:+$DOMAINS }$D"; _cd_n=$((_cd_n + 1))
    done
}

# An update stops for a reconnect or disconnect (update.abort, or split.state gone
# because disconnect already ran) and for SIGTERM.
update_stopped() {
    [ "$UPD_TERM" = 1 ] || [ -e "$STATE_DIR/update.abort" ] || [ ! -f "$STATE_DIR/split.state" ]
}

# True when update.abort was written by disconnect, which leaves it in place.
abort_is_disconnect() {
    _ad=""
    [ -f "$STATE_DIR/update.abort" ] || return 1
    read -r _ad 2>/dev/null < "$STATE_DIR/update.abort"
    [ "$_ad" = disconnect ]
}

# Snapshot the default route BEFORE handing over to the real vpnc-script: once
# that has installed the tunnel routes, "route get default" answers with the
# utun, and every downstream lookup based on it is wrong.
PRE_IF=""; PRE_GW=""
case "$reason" in
    connect|reconnect)
        PRE_IF="$(rt -n get default 2>/dev/null | awk '/interface:/{print $2}')"
        PRE_GW="$(rt -n get default 2>/dev/null | awk '/gateway:/{print $2}')"
        ;;
esac

# Before vpnc-script. Connect: a ledger or a live owner left from an earlier session
# (a crash, or openconnect dying without a disconnect) is swept before this session's
# routes exist. Disconnect: the owner deletes its routes — the utun's scoped default
# (the proxy's, or Include mode's) among them, while the utun still exists — before vpnc-script tears the tunnel down,
# or, when the owner is already gone, a sweep deletes what its ledger names.
if [ "$STATE_OK" = 1 ]; then
    case "$reason" in
        connect)
            if [ -f "$STATE_DIR/routes.ledger" ] || forwarder_pid; then
                log "sweeping the routes of an earlier session"
                owner_sweep
            fi
            ;;
        disconnect)
            if forwarder_pid; then
                run_ext kill -TERM "$FPID"
                wait_exit "$FPID" || log "route owner (pid $FPID) still removing routes; it finishes on its own"
            elif [ -f "$STATE_DIR/routes.ledger" ]; then
                log "route owner not running; sweeping its ledger"
                owner_sweep
            fi
            ;;
    esac
fi

# An update never runs vpnc-script: it owns the default route, DNS and the server's
# routes, none of which a list edit changes.
if [ "$reason" = update ]; then
    RET=0
else
    "$REAL_VPNC_SCRIPT"
    RET=$?
fi

# Resolve the physical path out to the internet. The route to the VPN gateway is
# authoritative: vpnc-script pins it to the physical link, so it stays correct
# even after the tunnel has taken over the default route.
PHYS_IF=""; PHYS_GW=""
if [ -n "${VPNGATEWAY:-}" ]; then
    PHYS_IF="$(rt -n get "$VPNGATEWAY" 2>/dev/null | awk '/interface:/{print $2}')"
    PHYS_GW="$(rt -n get "$VPNGATEWAY" 2>/dev/null | awk '/gateway:/{print $2}')"
fi
# Fall back to what the default route looked like before the tunnel came up.
[ -z "$PHYS_IF" ] && PHYS_IF="$PRE_IF"
# A gateway on the same link has no "gateway:" line; borrow the pre-tunnel one.
[ -z "$PHYS_GW" ] && PHYS_GW="$PRE_GW"
# Never mistake a tunnel for the physical path.
case "$PHYS_IF" in
    utun*|ppp*|ipsec*) PHYS_IF=""; PHYS_GW="" ;;
esac

# Compute the local subnet CIDR of an interface, POSIX-only (no python). The route
# owner keeps it on-link (lan=1) and routes Exclude entries inside it on-link too.
local_subnet() {
    _if="$1"
    [ -n "$_if" ] || return 1
    # Point-to-point links have no local subnet, and their "inet" line carries
    # the peer address where a broadcast link puts the netmask — reading it
    # positionally is what produced "0x2.: invalid arithmetic operator".
    if run_ext ifconfig "$_if" 2>/dev/null | grep -q 'POINTOPOINT'; then
        log "$_if is point-to-point; no local subnet to keep"
        return 1
    fi
    _ip="$(run_ext ifconfig "$_if" 2>/dev/null | awk '/inet /{print $2; exit}')"
    # Find the netmask by keyword rather than field position.
    _mask="$(run_ext ifconfig "$_if" 2>/dev/null | awk '/inet /{for(i=1;i<=NF;i++) if($i=="netmask"){print $(i+1); exit}}')"
    [ -n "$_ip" ] || return 1
    [ -n "$_mask" ] || { log "no netmask found on $_if"; return 1; }
    # Only a hex mask (0xffffff00) is understood. Anything else means the line
    # was mis-read, and guessing would install a bogus route.
    case "$_mask" in
        0x[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) ;;
        *) log "unexpected netmask '$_mask' on $_if; skipping LAN route"; return 1 ;;
    esac
    _hex="${_mask#0x}"
    # Hex mask -> prefix length.
    _bits=0
    for _b in $(echo "$_hex" | sed 's/../& /g'); do
        case "$_b" in
            ff) _bits=$((_bits+8));; fe) _bits=$((_bits+7));; fc) _bits=$((_bits+6));;
            f8) _bits=$((_bits+5));; f0) _bits=$((_bits+4));; e0) _bits=$((_bits+3));;
            c0) _bits=$((_bits+2));; 80) _bits=$((_bits+1));; 00) ;;
        esac
    done
    # Network address = ip AND mask, per octet.
    _o1=$(echo "$_ip" | cut -d. -f1); _o2=$(echo "$_ip" | cut -d. -f2)
    _o3=$(echo "$_ip" | cut -d. -f3); _o4=$(echo "$_ip" | cut -d. -f4)
    _m1=$((0x$(echo "$_hex" | cut -c1-2))); _m2=$((0x$(echo "$_hex" | cut -c3-4)))
    _m3=$((0x$(echo "$_hex" | cut -c5-6))); _m4=$((0x$(echo "$_hex" | cut -c7-8)))
    echo "$((_o1&_m1)).$((_o2&_m2)).$((_o3&_m3)).$((_o4&_m4))/$_bits"
}

# Never inherited: write_dnsroute_conf falls back to it.
LOCAL_SUBNET=""
# Include mode only needs the interface (its routes go into the tunnel); Exclude
# routes the list out through the physical gateway, so without one the owner can't
# be handed the session at all.
case "$reason" in
    connect|reconnect)
        if [ -z "$PHYS_IF" ] || { [ "$MODE" = exclude ] && [ -z "$PHYS_GW" ]; }; then
            log "could not determine the physical gateway (if='$PHYS_IF' gw='$PHYS_GW'); your routes are not applied"
        else
            log "physical path: ${PHYS_GW:-on-link} via $PHYS_IF"
            LOCAL_SUBNET="$(local_subnet "$PHYS_IF" 2>/dev/null)" || LOCAL_SUBNET=""
        fi
        ;;
esac

# ── Hand the session to the route owner (connect, reconnect) ────────────────
#
# Connect starts a new owner; reconnect re-reads the conf in the running one (the
# physical pair may have moved: its pairs are re-pointed and its static routes
# re-asserted) or starts one, which re-adopts the ledger. Both wait at most 5 s for
# "accepted" and 5 s for the final answer, then go on; an owner still applying
# finishes alone.
PROXY_ROUTE=0
if [ "$STATE_OK" = 1 ]; then
    case "$reason" in
        connect|reconnect)
            collect_domains
            if ! dnsroute_ok || ! write_dnsroute_conf; then
                log "WARNING: the route owner did not start; your routes and listed domains are not applied"
            else
                signal_owner
                ack_limits 50 50
                wait_ack
                case $? in
                    0)
                        if [ "$ACK_STATUS" = ok ]; then
                            OWNER_UP=1
                            log "route owner $OWNER_HOW: $ACK_ROUTES"
                        else
                            log "WARNING: the route owner answered '$ACK_STATUS'; your routes are not applied"
                        fi
                        ;;
                    2)
                        OWNER_UP=1
                        ACK_PROXY="$SCOPED_WANTED"
                        log "route owner $OWNER_HOW; route owner still applying in the background"
                        ;;
                    *) log "WARNING: the route owner did not confirm the session; your routes and listed domains may not be applied" ;;
                esac
            fi
            owner_dns_state
            [ "$OWNER_UP" = 1 ] && PROXY_ROUTE="$ACK_PROXY"
            ;;
    esac
fi

# ── Session file ────────────────────────────────────────────────────────────
#
# What this tunnel is, for the app's menu and the Local VPN proxy. Nothing in it
# is secret: netstat -rn and ifconfig show the same to every user. The app's
# ServerRoutes.parseSession is strict about these keys and their order.
write_session() {
    {
        printf 'anyway-session 1\n'
        printf 'vpnpid %s\n' "$VPNPID"
        printf 'tundev %s\n' "$TUN_OK"
        printf 'tun_addr %s\n' "$INTERNAL_IP4_ADDRESS"
        printf 'mode %s\n' "$MODE"
        printf 'vpn_dns%s\n' "${VPN_DNS:+ $VPN_DNS}"
        printf 'tunnel_ipv6 %s\n' "$TUN6"
        printf 'dnsroute %s\n' "$DNSROUTE_STATE"
        printf 'proxy_route %s\n' "$PROXY_ROUTE"
        printf 'route_owner %s\n' "$ROUTE_OWNER_STATE"
    } | write_state session 0644
}

if [ "$STATE_OK" = 1 ]; then
    case "$reason" in
        connect|reconnect)
            if valid_pid "${VPNPID:-}" && [ -n "$TUN_OK" ] && valid_ipv4 "${INTERNAL_IP4_ADDRESS:-}"; then
                write_session
                if valid_ipv4 "${VPNGATEWAY:-}"; then
                    write_split_state "$USER_ROUTES" "$DOMAINS" "$PROXY" "$NEED_SCOPED_DEFAULT" "$LAN"
                else
                    log "no valid VPN gateway; live list updates are unavailable for this session"
                fi
            else
                log "no valid VPNPID/TUNDEV/tunnel address; session file not written"
            fi
            # quiesce_updates' marker; updates may run again.
            [ "$reason" = reconnect ] && rm -f "$STATE_DIR/update.abort"
            ;;
        disconnect)
            # update.abort stays, saying "disconnect", until the next connect: an update
            # still running sees it after any write it makes and removes that write.
            rm -f "$STATE_DIR/session" "$STATE_DIR/server-routes" "$STATE_DIR/split.state" \
                "$STATE_DIR/update.lock" "$STATE_DIR/dnsroute.conf" "$STATE_DIR/dnsroute.ack"
            ;;
    esac
fi

[ "$reason" = update ] || exit $RET

# ── Live update (reason=update) ─────────────────────────────────────────────
#
# The refusals and the session context were settled at the top. The update runs no
# route command for the user's lists: it records the new list in split.state, hands
# it to the route owner in dnsroute.conf with a fresh token, and waits for the
# owner's answer. The owner diffs the list against its ledger, and a destination
# that only changes owners (a listed domain's address added as a static entry, or
# the reverse) runs no command at all. Every write here is preceded by a check for a
# reconnect, a disconnect or SIGTERM (update_stopped) and followed by a check for a
# disconnect (update.abort says so and persists), which removes a write that landed
# after disconnect's cleanup. A bad entry was logged and skipped by user_routes.

OLD="$SS_routes"
NEW="$USER_ROUTES"
minus "$OLD" "$NEW"; words "$MINUS"; N_REMOVED="$WN"
minus "$NEW" "$OLD"; words "$MINUS"; N_ADDED="$WN"
collect_domains
minus "$DOMAINS" "$SS_domains"; words "$MINUS"; D_ADDED="$WN"
minus "$SS_domains" "$DOMAINS"; words "$MINUS"; D_REMOVED="$WN"
PROXY_DONE=unchanged
if [ "$NEED_SCOPED_DEFAULT" != "$SS_proxy_route" ]; then
    if [ "$NEED_SCOPED_DEFAULT" = 1 ]; then PROXY_DONE=on; else PROXY_DONE=off; fi
fi
# The summary line, with what went wrong (if anything) as $1, and the exit status $2.
update_done() {
    log "live update (mode $MODE): routes +$N_ADDED -$N_REMOVED, domains +$D_ADDED -$D_REMOVED, proxy $PROXY_DONE$1"
    exit "$2"
}

# Exclude routes the list through the physical gateway and both modes need the
# physical interface. Without them nothing is written or handed over: split.state
# keeps the old list, and exit 16 tells the app the edit is not applied.
if [ -z "$PHYS_IF" ] || { [ "$MODE" = exclude ] && [ -z "$PHYS_GW" ]; }; then
    log "could not determine the physical gateway (if='$PHYS_IF' gw='$PHYS_GW'); nothing handed to the route owner"
    update_done "; routes not changed: no physical gateway" 16
fi

# The intent, before the hand-over, so a reconnect that cuts in uses the new list.
update_stopped && update_done "; interrupted" 14
test_stop split-write
write_split_state "$NEW" "$DOMAINS" "$PROXY" "$NEED_SCOPED_DEFAULT" "$LAN"
if abort_is_disconnect; then
    rm -f "$STATE_DIR/split.state"
    update_done "; interrupted" 14
fi

# The hand-over.
test_stop handoff
update_stopped && update_done "; interrupted" 14
if ! dnsroute_ok || ! write_dnsroute_conf; then
    update_done "; route owner did not confirm" 17
fi
if abort_is_disconnect; then
    rm -f "$STATE_DIR/dnsroute.conf"
    update_done "; interrupted" 14
fi
forwarder_pid || log "route owner not running; starting it"
signal_owner
# 25 s for the final answer stays inside the daemon's 30 s for the whole update.
ack_limits 50 250
wait_ack
case $? in
    0) ;;
    3) update_done "; interrupted" 14 ;;
    *) update_done "; route owner did not confirm" 17 ;;
esac
case "$ACK_STATUS" in
    refused) update_done "; refused by the route owner" 10 ;;
    stopping) update_done "; interrupted" 14 ;;
esac
OWNER_UP=1
owner_dns_state
PROXY_ROUTE="$ACK_PROXY"

# Exclude's "your entries win": the server includes lying wholly inside a user
# exclude, the same test EX_DROP makes on connect, for the list the owner just
# confirmed. When that set changes, the newly covered ones are deleted and the
# uncovered ones re-added, in vpnc-script's include form; the server's default is not
# in SERVER_INC, so it is never touched. These are vpnc-script's routes, not the
# owner's, which is why this script still runs them.
covered_by() {
    COV=""
    for _cb_s in $SERVER_INC; do
        _cb_l="${_cb_s#*/}"
        for _cb_u in $1; do
            _cb_ul="${_cb_u#*/}"
            [ "$_cb_l" -ge "$_cb_ul" ] || continue
            mask4 "${_cb_s%/*}" "$_cb_ul"
            if [ "$M4" = "${_cb_u%/*}" ]; then
                COV="${COV:+$COV }$_cb_s"
                break
            fi
        done
    done
}
# The server includes deleted right now in favour of the list, into COV: what the
# server-routes status column says, which connect wrote from EX_DROP and every
# resync below rewrites to what it actually did. Not covered_by(split.state's list):
# an update cut off before its resync records its new list but leaves the overrides
# of the old one, and diffing against the list would then never repair them.
recorded_overrides() {
    COV=""
    [ -f "$STATE_DIR/server-routes" ] && [ ! -L "$STATE_DIR/server-routes" ] || return 1
    while read -r _ro_k _ro_n _ro_s; do
        [ "$_ro_k" = inc4 ] && [ "$_ro_s" = overridden-by-list ] || continue
        parse_cidr "$_ro_n" || continue
        in_list "$PC" "$SERVER_INC" || continue
        in_list "$PC" "$COV" || COV="${COV:+$COV }$PC"
    done < "$STATE_DIR/server-routes"
    return 0
}
if [ "$MODE" = exclude ] && [ -n "$SERVER_INC" ]; then
    STOPPED=0
    recorded_overrides || covered_by "$OLD"
    COV_OLD="$COV"
    covered_by "$NEW"; COV_NEW="$COV"
    COV_CUR="$COV_OLD"
    minus "$COV_NEW" "$COV_OLD"; COV_DEL="$MINUS"
    minus "$COV_OLD" "$COV_NEW"; COV_ADD="$MINUS"
    for E in $COV_DEL; do
        if update_stopped; then STOPPED=1; break; fi
        len_to_mask "${E#*/}"
        rt -n delete -net "${E%/*}" -netmask "$LM" "$INTERNAL_IP4_ADDRESS" >/dev/null 2>&1
        COV_CUR="${COV_CUR:+$COV_CUR }$E"
        log "server include $E now overridden by your list"
    done
    for E in $COV_ADD; do
        if [ "$STOPPED" = 1 ] || update_stopped; then STOPPED=1; break; fi
        len_to_mask "${E#*/}"
        rt -n add -net "${E%/*}" -netmask "$LM" "$INTERNAL_IP4_ADDRESS" >/dev/null 2>&1
        minus "$COV_CUR" "$E"; COV_CUR="$MINUS"
        log "server include $E applied again"
    done
    # The Server Routes sheet's status column, and the next update's starting point:
    # what was done, also when this stopped half-way. Only valid inc4 lines with a
    # non-zero length change; everything else is copied as it was. Not once
    # disconnect has removed split.state, which went with server-routes.
    if [ "$COV_CUR" != "$COV_OLD" ] && [ -f "$STATE_DIR/split.state" ] \
            && [ -f "$STATE_DIR/server-routes" ] && [ ! -L "$STATE_DIR/server-routes" ]; then
        while read -r _sr_k _sr_n _sr_s; do
            if [ "$_sr_k" = inc4 ] && { [ "$_sr_s" = applied ] || [ "$_sr_s" = overridden-by-list ]; } \
                    && parse_cidr "$_sr_n" && [ "${PC#*/}" != 0 ]; then
                if in_list "$PC" "$COV_CUR"; then _sr_s=overridden-by-list; else _sr_s=applied; fi
            fi
            printf '%s\n' "$_sr_k${_sr_n:+ $_sr_n}${_sr_s:+ $_sr_s}"
        done < "$STATE_DIR/server-routes" | write_state server-routes 0644
        abort_is_disconnect && rm -f "$STATE_DIR/server-routes"
    fi
    [ "$STOPPED" = 1 ] && update_done "; interrupted" 14
fi

# The session file, for the app's menu: the owner's DNS and proxy answer.
update_stopped && update_done "; interrupted" 14
write_session
if abort_is_disconnect; then
    rm -f "$STATE_DIR/session"
    update_done "; interrupted" 14
fi
[ "$DNSROUTE_STATE" = failed ] && update_done "; domain routing failed" 15
update_done "" 0
