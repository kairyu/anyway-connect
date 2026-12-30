#!/bin/sh
#
# anyway-root-helper.sh — the ONLY thing granted passwordless sudo.
#
# THREAT MODEL
# ------------
# The sudoers rule lets the desktop user run this script as root with no
# password. Anything running as that user — including malware — can therefore
# invoke it. So the grant is only as narrow as this script's argument handling:
# every path it hands to a program that runs as root, and every file it
# executes, must be fixed and root-owned, never caller-supplied.
#
# Previously this script accepted the --script path, the vpnc-script path and
# the pid-file path as arguments. Each was a straight privilege escalation:
#     sudo anyway-root-helper.sh tunnel anyconnect - - /tmp/evil.sh host ...
# would have run /tmp/evil.sh as root. They are now hardcoded below, and
# verified to be root-owned and not group/other-writable before use.
#
# Note this is also why the vpnc-script is used from LIBEXEC rather than from
# Homebrew: /opt/homebrew is owned by the desktop user, so executing anything
# from there as root would hand the same hole straight back.
#
# Subcommands:
#   tunnel <protocol> <fp|-> <resolve|-> <host> <auto_subnet 0|1> <cidr,csv|->
#          <mode exclude|include> <domain,csv|-> <proxy 0|1>
#          (cookie on stdin; the last three default to exclude, - and 0)
#   update-split <mode exclude|include> <cidr,csv|-> <domain,csv|-> <proxy 0|1>
#          (applies a changed list to the running tunnel: runs the route wrapper
#          with reason=update; its exit status is this script's)
#   stop <pid> [pid...]
#   restore-default <gateway> [interface]
#
# Install with scripts/install-privileged.sh. Keep root-owned, mode 0755.

set -u

LIBEXEC="/usr/local/libexec/anyway-connect"
ROUTE_WRAPPER="$LIBEXEC/route-wrapper.sh"
VPNC_SCRIPT="$LIBEXEC/vpnc-script"
DNSROUTE="$LIBEXEC/anyway-dnsroute"
PIDFILE="/var/run/anyway-connect.pid"

die() { echo "anyway-root-helper: $*" >&2; exit 2; }

# --- openconnect, from a fixed allowlist and never from an argument ----------
OPENCONNECT=""
for _c in /opt/homebrew/bin/openconnect /usr/local/bin/openconnect /usr/bin/openconnect; do
    [ -x "$_c" ] && { OPENCONNECT="$_c"; break; }
done
[ -n "$OPENCONNECT" ] || die "openconnect not found in /opt/homebrew/bin, /usr/local/bin, /usr/bin"

# --- Refuse to run anything a non-root user could have tampered with --------
# root_owned_problem sets RO_PROBLEM and fails; assert_root_owned dies with it.
# Split in two because the forwarder check degrades in Exclude mode instead of
# dying.
root_owned_problem() {
    _f="$1"; RO_PROBLEM=""
    [ -e "$_f" ] || { RO_PROBLEM="missing $_f — run scripts/install-privileged.sh"; return 1; }
    _owner="$(stat -f '%u' "$_f" 2>/dev/null)" || { RO_PROBLEM="cannot stat $_f"; return 1; }
    [ "$_owner" = "0" ] || { RO_PROBLEM="$_f must be owned by root (owner uid $_owner)"; return 1; }
    # Low 3 permission digits; group and other must not carry the write bit.
    _perm="$(stat -f '%Lp' "$_f" 2>/dev/null)"
    _perm="$(printf '%03d' "$_perm" 2>/dev/null || echo "$_perm")"
    _g="$(printf '%s' "$_perm" | cut -c2)"
    _o="$(printf '%s' "$_perm" | cut -c3)"
    case "$_g" in 2|3|6|7) RO_PROBLEM="$_f is group-writable (mode $_perm)"; return 1 ;; esac
    case "$_o" in 2|3|6|7) RO_PROBLEM="$_f is world-writable (mode $_perm)"; return 1 ;; esac
    return 0
}
assert_root_owned() { root_owned_problem "$1" || die "$RO_PROBLEM"; }

# --- Argument validation ----------------------------------------------------
valid_proto() {
    case "$1" in anyconnect|nc|gp|pulse|f5|fortinet|array) return 0 ;; *) return 1 ;; esac
}
# Reject anything that could be read as an option, plus shell/path metacharacters.
valid_host() {
    [ -n "$1" ] || return 1
    case "$1" in -*) return 1 ;; esac
    case "$1" in *[!A-Za-z0-9.:_-]*) return 1 ;; esac
    return 0
}
valid_fp() {
    [ "$1" = "-" ] && return 0
    case "$1" in -*) return 1 ;; esac
    case "$1" in
        pin-sha256:*) case "${1#pin-sha256:}" in *[!A-Za-z0-9+/=]*) return 1 ;; esac ;;
        *)            case "$1" in *[!A-Fa-f0-9:]*) return 1 ;; esac ;;
    esac
    return 0
}
valid_resolve() {
    [ "$1" = "-" ] && return 0
    case "$1" in -*) return 1 ;; esac
    case "$1" in *:*) ;; *) return 1 ;; esac
    case "$1" in *[!A-Za-z0-9.:_-]*) return 1 ;; esac
    return 0
}
# Four numeric octets of at most 255 and a prefix length of at most 32, the same
# rule as PrivilegedValidation.isValidCIDR. It used to reject only characters, so
# 10.0.0.0/33 reached `route` as root. Fork-free: parameter expansion only.
valid_octet() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "${#1}" -le 3 ] && [ "$1" -le 255 ]
}
valid_cidr() {
    case "$1" in *[!0-9./]*|'') return 1 ;; esac
    case "$1" in */*/*) return 1 ;; */*) ;; *) return 1 ;; esac
    _vc_a="${1%/*}"; _vc_l="${1#*/}"
    case "$_vc_l" in ''|*[!0-9]*) return 1 ;; esac
    [ "${#_vc_l}" -le 2 ] && [ "$_vc_l" -le 32 ] || return 1
    case "$_vc_a" in *.*.*.*.*) return 1 ;; *.*.*.*) ;; *) return 1 ;; esac
    _vc_r="$_vc_a"
    for _vc_i in 1 2 3; do
        valid_octet "${_vc_r%%.*}" || return 1
        _vc_r="${_vc_r#*.}"
    done
    valid_octet "$_vc_r"
}
valid_mode() {
    case "$1" in exclude|include) return 0 ;; *) return 1 ;; esac
}
# A domain as the app normalises it: lowercase letters, digits, "." and "-", at
# least two labels, labels of 1-63 characters that neither start nor end with "-",
# 253 characters at most. An identical copy of route-wrapper.sh's valid_domain,
# and the same rule as SplitTunnelRules.isValidNormalizedDomain: the forwarder
# rejects its whole config over one name that fails it, so these must not drift
# apart. The letter class is spelled out because bracket ranges follow the locale's
# collation in some shells.
valid_domain() {
    _vd="$1"
    [ -n "$_vd" ] && [ "${#_vd}" -le 253 ] || return 1
    case "$_vd" in *[!abcdefghijklmnopqrstuvwxyz0123456789.-]*) return 1 ;; esac
    case "$_vd" in .*|*.|*..*|-*|*-|*.-*|*-.*) return 1 ;; esac
    case "$_vd" in *.*) ;; *) return 1 ;; esac
    printf '%s\n' "$_vd" | awk -F. '{ for (i = 1; i <= NF; i++) if (length($i) > 63) exit 1 }' || return 1
    return 0
}
valid_ipv4() {
    case "$1" in *[!0-9.]*|'') return 1 ;; esac
    return 0
}
valid_iface() {
    case "$1" in *[!a-z0-9]*|'') return 1 ;; esac
    return 0
}

# The comma-separated lists, shared by `tunnel` and `update-split` so the two
# accept exactly the same entries. They set _routes (space-led) and _doms. Split
# unquoted, so call only under set -f: a "*" must reach the validator as itself,
# not as the names in the caller's directory.
parse_routes_csv() {
    _routes=""; _nr=0
    if [ "$1" != "-" ] && [ -n "$1" ]; then
        _oldifs="$IFS"
        IFS=','
        for _c in $1; do
            IFS="$_oldifs"
            _c="$(printf '%s' "$_c" | tr -d '[:space:]')"
            if [ -n "$_c" ]; then
                valid_cidr "$_c" || die "bad exception route '$_c'"
                _nr=$((_nr + 1))
                [ "$_nr" -le 512 ] || die "too many routes"
                _routes="$_routes $_c"
            fi
            IFS=','
        done
        IFS="$_oldifs"
    fi
}
parse_domains_csv() {
    _doms=""; _nd=0
    if [ "$1" != "-" ] && [ -n "$1" ]; then
        _oldifs="$IFS"
        IFS=','
        for _d in $1; do
            IFS="$_oldifs"
            if [ -n "$_d" ]; then
                valid_domain "$_d" || die "bad domain '$_d'"
                _nd=$((_nd + 1))
                [ "$_nd" -le 256 ] || die "too many domains"
                _doms="$_doms $_d"
            fi
            IFS=','
        done
        IFS="$_oldifs"
    fi
    _doms="${_doms# }"
}

# The installed wrapper's ANYWAY_WRAPPER_PROTOCOL, 0 when it has none (every
# released wrapper), in _wp. Include mode, domains and update-split need at least
# kRouteWrapperProtocol (PrivilegedProtocol.swift), which is 1. Call only after
# assert_root_owned "$ROUTE_WRAPPER".
wrapper_protocol() {
    _wp=$(sed -n 's/^ANYWAY_WRAPPER_PROTOCOL=\([0-9][0-9]*\)$/\1/p' "$ROUTE_WRAPPER" | head -1)
    case "$_wp" in ''|???????*) _wp=0 ;; esac
}

# Argument-protocol version. Bump whenever a subcommand's arguments change, so
# an app paired with an older installed helper can detect the mismatch instead
# of invoking it with arguments that mean something else.
#
# Version 3 (1.0.1-1.0.2) read `restore-default <interface>` and added
# `reconcile`. Version 4 (1.0.3) returns to version 2's subcommands and
# arguments. It is numbered above 3 rather than reusing 2 because the app
# accepts any helper at or above the version it requires, so a 2 would accept
# a 1.0.2 helper whose `restore-default` means something else.
#
# Version 5 (this branch, one step above 1.0.8's 4) adds split tunnelling:
# `tunnel`'s mode, domains and local-proxy arguments, and `update-split`, the live
# list update. `update-split` needs the installed wrapper at kRouteWrapperProtocol
# (anyway-dnsroute owns every user-list route and the wrapper hands the list over
# to it) and the owner binary root-owned and executable even with no domains, and
# the wrapper may exit 17 ("the route owner didn't confirm the change"). A
# version-4 helper would ignore the new `tunnel` arguments and start the server's
# full tunnel for an Include-mode profile, and die with "unknown subcommand" on
# `update-split`, so the app requires 5 and leaves an older helper unused.
HELPER_VERSION=5

CMD="${1:-}"; shift 2>/dev/null || true
case "$CMD" in
    version)
        echo "$HELPER_VERSION"
        exit 0
        ;;

    tunnel)
        PROTO="${1:-}"; FP="${2:-}"; RES="${3:-}"; HOST="${4:-}"
        AUTO="${5:-0}"; EXC="${6:--}"
        MODE="${7:-exclude}"; DOMS="${8:--}"; PROXY="${9:-0}"

        valid_proto "$PROTO"  || die "bad protocol '$PROTO'"
        valid_fp "$FP"        || die "bad fingerprint"
        valid_resolve "$RES"  || die "bad resolve '$RES'"
        valid_host "$HOST"    || die "bad host '$HOST'"
        case "$AUTO" in 0|1) ;; *) die "bad auto_subnet '$AUTO'" ;; esac
        valid_mode "$MODE"    || die "bad mode '$MODE'"
        case "$PROXY" in 0|1) ;; *) die "bad proxy '$PROXY'" ;; esac

        # Validate every argument before touching the filesystem, so a bad
        # argument is reported as such rather than as a missing install.
        # The lists are split unquoted, so no globbing: a "*" must reach the
        # validator as itself, not as the names in the caller's directory.
        set -f
        parse_routes_csv "$EXC"
        parse_domains_csv "$DOMS"

        assert_root_owned "$ROUTE_WRAPPER"
        assert_root_owned "$VPNC_SCRIPT"

        # An old wrapper ignores ANYWAY_SPLIT_MODE and installs the server's full
        # tunnel, silently, so Include mode must never reach one. Same gates and
        # texts as the daemon's, minus its "refused: " prefix: sudo is the end of
        # the line, there is no fallback to stop. Exclude mode with domains on an
        # old install degrades to today's behaviour instead.
        _stale="Include mode needs updated support files. Click Update in Settings ▸ General."
        if [ "$MODE" = "include" ] || [ -n "$_doms" ]; then
            wrapper_protocol
            if [ "$_wp" -lt 1 ]; then
                [ "$MODE" = "include" ] && die "$_stale"
                echo "anyway-root-helper: installed route wrapper predates domain routing; dropping domains" >&2
                _doms=""
            fi
        fi
        if [ -n "$_doms" ]; then
            if ! root_owned_problem "$DNSROUTE" || [ ! -x "$DNSROUTE" ]; then
                [ "$MODE" = "include" ] && die "$_stale"
                echo "anyway-root-helper: ${RO_PROBLEM:-$DNSROUTE is not executable}; dropping domains" >&2
                _doms=""
            fi
        fi

        # LAN config for the route wrapper. Paths are ours, not the caller's.
        # Each route list goes only under its own mode's name; Exclude keeps
        # today's name so an old wrapper still applies the routes.
        unset ANYWAY_EXCEPTION_ROUTES ANYWAY_INCLUDE_ROUTES ANYWAY_SPLIT_DOMAINS
        export ANYWAY_AUTO_SUBNET="$AUTO"
        export ANYWAY_VPNC_SCRIPT="$VPNC_SCRIPT"
        export ANYWAY_SPLIT_MODE="$MODE"
        export ANYWAY_LOCAL_PROXY="$PROXY"
        if [ -n "$_routes" ]; then
            if [ "$MODE" = "include" ]; then
                export ANYWAY_INCLUDE_ROUTES="${_routes# }"
            else
                export ANYWAY_EXCEPTION_ROUTES="${_routes# }"
            fi
        fi
        [ -n "$_doms" ] && export ANYWAY_SPLIT_DOMAINS="$_doms"

        set -- --protocol="$PROTO" --cookie-on-stdin --timestamp --pid-file="$PIDFILE"
        [ "$FP" != "-" ] && set -- "$@" --servercert="$FP"
        [ "$RES" != "-" ] && set -- "$@" --resolve="$RES"
        # "--" ends option parsing, so a host can never be read as a flag.
        set -- "$@" --script="$ROUTE_WRAPPER" -- "$HOST"
        exec "$OPENCONNECT" "$@"
        ;;

    update-split)
        MODE="${1:-}"; RTS="${2:-}"; DOMS="${3:-}"; PROXY="${4:-}"

        # Every argument before any filesystem check, with tunnel's rules and texts.
        valid_mode "$MODE"    || die "bad mode '$MODE'"
        set -f
        parse_routes_csv "$RTS"
        parse_domains_csv "$DOMS"
        case "$PROXY" in 0|1) ;; *) die "bad proxy '$PROXY'" ;; esac

        assert_root_owned "$ROUTE_WRAPPER"
        # The daemon's gates and text, minus its "refused: " prefix. A released
        # wrapper (no marker) has no live update at all. The owner binary is needed
        # with or without domains: it is the only process that adds or removes a
        # user-list route, so an update that cannot start it could not apply anything.
        _stale="Live updates need updated support files. Click Update in Settings ▸ General."
        wrapper_protocol
        [ "$_wp" -ge 1 ] || die "$_stale"
        if ! root_owned_problem "$DNSROUTE" || [ ! -x "$DNSROUTE" ]; then
            die "$_stale"
        fi

        # env -i: exactly this environment and nothing sudo let through. The wrapper
        # takes the session from its own split.state, never from here. exec, so the
        # wrapper's exit status (0 applied, 10-17 see LiveSplitExit) is ours.
        set -- PATH=/usr/bin:/bin:/usr/sbin:/sbin reason=update \
               ANYWAY_SPLIT_MODE="$MODE" ANYWAY_LOCAL_PROXY="$PROXY"
        if [ -n "$_routes" ]; then
            if [ "$MODE" = "include" ]; then
                set -- "$@" ANYWAY_INCLUDE_ROUTES="${_routes# }"
            else
                set -- "$@" ANYWAY_EXCEPTION_ROUTES="${_routes# }"
            fi
        fi
        [ -n "$_doms" ] && set -- "$@" ANYWAY_SPLIT_DOMAINS="$_doms"
        exec /usr/bin/env -i "$@" "$ROUTE_WRAPPER"
        ;;

    stop)
        [ "$#" -ge 1 ] || die "usage: stop PID..."
        for p in "$@"; do case "$p" in *[!0-9]*|'') die "bad pid '$p'" ;; esac; done
        # SIGINT asks openconnect to tear the tunnel down gracefully, which
        # includes running the --script for "disconnect" to remove its routes.
        # Escalating on a fixed 2s timer interrupted that mid-spawn ("Failed to
        # spawn script ... Interrupted system call"), so wait and only escalate
        # if it is genuinely stuck.
        kill -INT "$@" 2>/dev/null || true
        _n=0
        while [ "$_n" -lt 40 ]; do
            _alive=0
            for p in "$@"; do kill -0 "$p" 2>/dev/null && _alive=1; done
            [ "$_alive" = "0" ] && exit 0
            sleep 0.25
            _n=$((_n + 1))
        done
        echo "openconnect still alive after 10s; escalating to SIGTERM" >&2
        kill -TERM "$@" 2>/dev/null || true
        exit 0
        ;;

    restore-default)
        # Restore the physical default route after a failed tunnel left it
        # pointing at a dead utun (which blackholes the network).
        GW="${1:-}"; IFACE="${2:-}"
        valid_ipv4 "$GW" || die "bad gateway '$GW'"
        [ -z "$IFACE" ] || valid_iface "$IFACE" || die "bad interface '$IFACE'"
        route -n delete default >/dev/null 2>&1 || true
        if [ -n "$IFACE" ]; then
            route -n add default "$GW" -ifscope "$IFACE" >/dev/null 2>&1 || true
        fi
        route -n add default "$GW" >/dev/null 2>&1 || true
        echo "restored default via $GW ${IFACE:+($IFACE)}"
        exit 0
        ;;

    *) die "unknown subcommand '$CMD'" ;;
esac
