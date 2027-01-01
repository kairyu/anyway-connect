#!/bin/sh
#
# The Homebrew cask's uninstall guard: exits 1, and says why, while AnywayConnect's
# tunnel is up. make-cask.sh inlines this file into the cask's `uninstall early_script:`,
# which brew runs before every other uninstall directive, on `brew uninstall` and on the
# uninstall half of `brew upgrade` and `brew reinstall`. A non-zero exit stops them; an
# upgrade or reinstall is let through at once, since it removes nothing privileged.
#
# Why it exists: an uninstall unregisters the privileged daemon and deletes
# /usr/local/libexec/anyway-connect, where openconnect's disconnect script lives. Under
# a live tunnel that leaves nothing to restore the routes and DNS at disconnect.
#
# Escape hatch: HOMEBREW_ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN=1. It has to start with
# HOMEBREW_: brew drops every other variable from the environment before running cask
# code, which is why 1.1.0's ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN never got through.
#
# brew feeds it to `/bin/sh -s` on stdin, so nothing here may read stdin: every command
# gets </dev/null, or it would swallow the rest of the script.
#
# Seams for test/test-cask-guard.sh, so it never sees a real tunnel:
# ANYWAY_GUARD_PID_FILE (the pid file to read) and ANYWAY_GUARD_FLAG_FILE (the path in
# the --pid-file= argument pgrep looks for). Both default to openconnect's real one.
# An upgrade or reinstall removes nothing privileged (see cask-uninstall-teardown.sh),
# so a live tunnel is safe and there is nothing to refuse. brew runs every command as
# ".../Homebrew/brew.rb <command>"; look for it among this script's ancestors. Not
# found (an uninstall, or a brew that runs differently) means the full checks below.
brew_command() {
    p=$PPID
    for _ in 1 2 3 4 5 6 7 8; do
        case "$p" in '' | *[!0-9]* | 0 | 1) return 0 ;; esac
        args=$(/bin/ps -o args= -p "$p" </dev/null 2>/dev/null)
        case "$args" in
            *"/Homebrew/brew.rb upgrade"* | *"/Homebrew/brew.rb reinstall"*)
                echo "${args#*/Homebrew/brew.rb }" | /usr/bin/awk '{print $1}'
                return 0 ;;
        esac
        p=$(/bin/ps -o ppid= -p "$p" </dev/null 2>/dev/null | /usr/bin/tr -d ' ')
    done
}
command=$(brew_command)
if [ -n "$command" ]; then
    echo "AnywayConnect: $command keeps the privileged helper and its files; the tunnel, if up, stays up."
    exit 0
fi
pid_file="${ANYWAY_GUARD_PID_FILE:-/var/run/anyway-connect.pid}"
flag_file="${ANYWAY_GUARD_FLAG_FILE:-/var/run/anyway-connect.pid}"
# A process exists whoever owns it: openconnect runs as root, so kill -0 from this user
# fails for a live tunnel. ps -p answers for any owner.
alive() {
    case "$1" in '' | *[!0-9]*) return 1 ;; esac
    [ "$1" -gt 1 ] || return 1
    [ "$1" -ne "$$" ] || return 1
    /bin/ps -p "$1" </dev/null >/dev/null 2>&1
}
pids=""
if [ -r "$pid_file" ]; then
    pids=$(/usr/bin/head -c 32 "$pid_file" </dev/null | /usr/bin/tr -cd '0-9')
fi
# The pid file alone misses a tunnel whose file was removed while it ran. The pattern is
# built from two pieces so that it never appears in the command line of whatever runs
# this script, which pgrep -f would otherwise match.
flag="--pid""-file=$flag_file"
pids="$pids $(/usr/bin/pgrep -f -- "$flag" </dev/null 2>/dev/null)"
live=""
for p in $pids; do
    if alive "$p"; then
        case " $live " in *" $p "*) ;; *) live="${live:+$live, }$p" ;; esac
    fi
done
[ -n "$live" ] || exit 0
# On stdout, which brew always prints; the refusal's stderr comes back in brew's error.
if [ "${HOMEBREW_ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN:-}" = 1 ]; then
    echo "AnywayConnect: tunnel still up (openconnect pid $live); continuing because HOMEBREW_ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN=1."
    exit 0
fi
cat >&2 <<EOM
AnywayConnect's tunnel is still up (openconnect pid $live).
Uninstalling now would unregister the privileged daemon and then delete
/usr/local/libexec/anyway-connect, where openconnect's disconnect script lives. The
tunnel's routes and DNS would have nothing left to restore them, and this Mac would
lose the network until they were cleaned up by hand.
Disconnect from the AnywayConnect menu, quit the app, then run this again.
To proceed regardless (only if those pids are not really a tunnel), run it with
HOMEBREW_ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN=1.
EOM
exit 1
