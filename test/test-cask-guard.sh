#!/bin/sh
#
# Tests the Homebrew cask's refusal to uninstall while a tunnel is up.
#
# The cask's `uninstall` stanza unregisters the privileged daemon and then deletes
# /usr/local/libexec/anyway-connect, where route-wrapper.sh lives: the `--script`
# openconnect was given when the tunnel was built, and what it runs at disconnect to put
# the routing table and the resolvers back. `brew upgrade` runs that uninstall too. The
# guard, scripts/cask-uninstall-guard.sh inlined as the stanza's `early_script`, is what
# stands in the way.
#
# Two layers. The rendered cask: valid Ruby, the guard is the first directive and carries
# the escape hatch under a HOMEBREW_ name (brew drops any other variable), and no
# deprecated flight block is left. Then the guard itself, extracted from the RENDERED
# cask exactly as brew will feed it to `/bin/sh -s`, run against real processes: a
# sleeping child stands in for openconnect, started with the --pid-file= argument the
# scan looks for, under a scratch pid file.
#
# NOTHING LIVE IS TOUCHED. No cask is installed, brew is never invoked, and the seams
# point the guard at scratch files, so a real tunnel on this machine doesn't count.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
WORK="${TMPDIR:-/tmp}/anyway-cask-guard-test"
CASK="$WORK/anyway-connect.rb"
GUARD="$WORK/guard.sh"
TEARDOWN="$WORK/teardown.sh"
rm -rf "$WORK"
mkdir -p "$WORK" || exit 1
pass=0; fail=0
note() { printf '%s\n' "$1"; }
ok()   { pass=$((pass + 1)); }
bad()  { fail=$((fail + 1)); printf 'FAIL: %s\n' "$1"; }
# Arbitrary but well-formed: the guard does not depend on either value.
if sh "$ROOT/scripts/make-cask.sh" 1.0.0 \
      0000000000000000000000000000000000000000000000000000000000000000 > "$CASK" 2>"$WORK/err"
then ok
else bad "make-cask.sh exited non-zero: $(cat "$WORK/err")"
fi
if [ -s "$CASK" ]; then ok; else bad "make-cask.sh rendered an empty cask"; fi
# The gate the release and CI workflows both apply before a cask is uploaded.
if ruby -c "$CASK" >/dev/null 2>"$WORK/err"
then ok
else bad "rendered cask is not valid Ruby: $(cat "$WORK/err")"
fi
# Homebrew 7 warns about the flight blocks on every command that loads the cask.
if grep -qE '^  (uninstall_)?(pre|post)flight' "$CASK"
then bad "the cask still has a flight block, which Homebrew deprecates"
else ok
fi
if grep -q '^  uninstall early_script: {$' "$CASK"
then ok
else bad "the guard is not the uninstall stanza's first directive (early_script)"
fi
# An upgrade must keep the daemon and the support files, so brew's own launchctl: and
# delete: directives (which also run on upgrade) must be gone; the teardown script,
# which tells an upgrade from an uninstall, does that work, with sudo.
if grep -qE '^ +(launchctl|delete): ' "$CASK"
then bad "the uninstall stanza still has launchctl: or delete:, which also run on upgrade"
else ok
fi
# Not sudo: true, which brew applies before the script runs, so an upgrade would ask for
# a password to remove nothing; the script asks sudo itself on uninstall.
if grep -q '^            script:       {$' "$CASK" && ! grep -qE '^ +sudo: +true' "$CASK"
then ok
else bad "the uninstall stanza needs a teardown script that isn't run with sudo: true"
fi
if grep -q 'ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN' "$CASK" \
   && ! grep -E 'ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN' "$CASK" | grep -qv 'HOMEBREW_ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN'
then ok
else bad "the escape hatch must be HOMEBREW_ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN: brew drops other names"
fi
if grep -q '^  auto_updates true$' "$CASK"
then ok
else bad "rendered cask lacks auto_updates true"
fi
# What brew will run: Ruby evaluates the stanza's heredoc, so evaluate it the same way
# and check it is exactly the guard's code (its non-comment lines). An unquoted heredoc
# interpolates #{...}, #$x and #@x and eats backslashes; this is what would catch that.
if ruby -e '
    src = File.read(ARGV[0])
    body = src[/input:\s*<<~GUARD,\n(.*?\n)\s*GUARD\n/m, 1] or abort "no guard heredoc"
    File.write(ARGV[1], eval("<<~GUARD\n" + body + "GUARD\n"))
  ' "$CASK" "$GUARD" 2>"$WORK/err"
then ok
else bad "could not extract the guard from the cask: $(cat "$WORK/err")"
fi
if ruby -e '
    src = File.read(ARGV[0])
    body = src[/input:\s*<<~TEARDOWN,\n(.*?\n)\s*TEARDOWN\n/m, 1] or abort "no teardown heredoc"
    File.write(ARGV[1], eval("<<~TEARDOWN\n" + body + "TEARDOWN\n"))
  ' "$CASK" "$TEARDOWN" 2>"$WORK/err"
then ok
else bad "could not extract the teardown from the cask: $(cat "$WORK/err")"
fi
grep -v '^ *#' "$ROOT/scripts/cask-uninstall-teardown.sh" | grep -v '^$' > "$WORK/want-teardown.sh"
if cmp -s "$WORK/want-teardown.sh" "$TEARDOWN"
then ok
else bad "the cask's teardown differs from scripts/cask-uninstall-teardown.sh"
fi
if sh -n "$TEARDOWN" 2>"$WORK/err"; then ok; else bad "the inlined teardown is not valid sh: $(cat "$WORK/err")"; fi
grep -v '^ *#' "$ROOT/scripts/cask-uninstall-guard.sh" | grep -v '^$' > "$WORK/want.sh"
if cmp -s "$WORK/want.sh" "$GUARD"
then ok
else bad "the cask's guard differs from scripts/cask-uninstall-guard.sh: $(diff "$WORK/want.sh" "$GUARD" | head -5)"
fi
if sh -n "$GUARD" 2>"$WORK/err"; then ok; else bad "the inlined guard is not valid sh: $(cat "$WORK/err")"; fi
note "--- guard behaviour ---"
PIDF="$WORK/openconnect.pid"
FLAGF="$WORK/flag.pid"
# Runs the guard as brew does, on stdin; prints its exit status, keeps stdout and stderr.
run() { env ANYWAY_GUARD_PID_FILE="$PIDF" ANYWAY_GUARD_FLAG_FILE="$FLAGF" "$@" /bin/sh -s < "$GUARD" >"$WORK/stdout" 2>"$WORK/stderr"; echo $?; }
expect() { # name, want status, got status
    if [ "$3" = "$2" ]; then ok; else bad "$1: exit $3, want $2 ($(cat "$WORK/stderr"))"; fi
}
expect "no pid file, no tunnel: proceeds" 0 "$(run)"
echo 999999 > "$PIDF"
expect "a stale pid file: proceeds" 0 "$(run)"
printf 'garbage\n' > "$PIDF"
expect "a garbled pid file: proceeds" 0 "$(run)"
echo 1 > "$PIDF"
expect "pid 1 is never a tunnel" 0 "$(run)"
# A stand-in tunnel, by the pid file only.
sleep 60 & live=$!
echo "$live" > "$PIDF"
expect "a live pid in the pid file: refuses" 1 "$(run)"
if grep -q "pid $live" "$WORK/stderr" && grep -q "HOMEBREW_ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN=1" "$WORK/stderr"
then ok
else bad "the refusal names the pid and the escape hatch: $(cat "$WORK/stderr")"
fi
expect "the escape hatch lets it through" 0 "$(run HOMEBREW_ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN=1)"
# On stdout: brew always prints a script's stdout, and the cask turns off its stderr.
if grep -q "continuing because HOMEBREW_ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN=1" "$WORK/stdout"
then ok
else bad "the escape hatch says it is proceeding, on stdout: $(cat "$WORK/stdout")"
fi
expect "the hatch needs exactly 1" 1 "$(run HOMEBREW_ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN=yes)"
expect "1.1.0's unprefixed name is not a hatch" 1 "$(run ANYWAY_CONNECT_ALLOW_LIVE_TEARDOWN=1)"
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
# Found by the scan alone: the pid file is gone, the process carries the argument.
rm -f "$PIDF"
# perl renames its process to the argv openconnect would have.
perl -e '$0 = "openconnect --pid-file=$ARGV[0]"; sleep 60' "$FLAGF" &
scan=$!
sleep 0.3
expect "no pid file, but the scan finds the tunnel: refuses" 1 "$(run)"
if grep -q "pid $scan" "$WORK/stderr"; then ok; else bad "the scan's pid is named: $(cat "$WORK/stderr")"; fi
# Two sources, one process: named once.
echo "$scan" > "$PIDF"
run >/dev/null
if [ "$(grep -o "$scan" "$WORK/stderr" | head -1)" = "$scan" ] && ! grep -q "$scan, $scan" "$WORK/stderr"
then ok
else bad "a pid found twice is named once: $(cat "$WORK/stderr")"
fi
kill "$scan" 2>/dev/null; wait "$scan" 2>/dev/null
rm -f "$PIDF"
expect "after the tunnel exits: proceeds" 0 "$(run)"
# A process this user may not signal still counts: ps sees every owner. launchd (pid 1)
# is excluded on purpose, so use any other root process.
rootpid=$(ps -axo pid=,uid= | awk '$2 == 0 && $1 > 1 { print $1; exit }')
if [ -n "$rootpid" ]; then
    echo "$rootpid" > "$PIDF"
    expect "a root-owned live pid refuses (kill -0 would say EPERM)" 1 "$(run)"
    rm -f "$PIDF"
fi
note "--- upgrade versus uninstall ---"
# Runs a script on stdin as the child of a process whose command line reads like brew's
# ("…/Homebrew/brew.rb <command> …"), which is what both scripts look for.
under_brew() { # command, script, env...
    cmd=$1; script=$2; shift 2
    env "$@" perl -e '$0 = "/opt/homebrew/Library/Homebrew/vendor/portable-ruby/bin/ruby /opt/homebrew/Library/Homebrew/brew.rb $ARGV[0] --cask anyway-connect"; open(STDIN, "<", $ARGV[1]) or die; system("/bin/sh", "-s"); exit($? >> 8)' "$cmd" "$script" >"$WORK/stdout" 2>"$WORK/stderr"
    echo $?
}
sleep 60 & live=$!
echo "$live" > "$PIDF"
expect "upgrade with a tunnel up: the guard lets it through" 0 "$(under_brew upgrade "$GUARD" ANYWAY_GUARD_PID_FILE="$PIDF" ANYWAY_GUARD_FLAG_FILE="$FLAGF")"
if grep -q "upgrade keeps the privileged helper" "$WORK/stdout"; then ok; else bad "the guard says why it lets an upgrade through: $(cat "$WORK/stdout")"; fi
expect "reinstall with a tunnel up: let through too" 0 "$(under_brew reinstall "$GUARD" ANYWAY_GUARD_PID_FILE="$PIDF" ANYWAY_GUARD_FLAG_FILE="$FLAGF")"
expect "uninstall with a tunnel up: still refused" 1 "$(under_brew uninstall "$GUARD" ANYWAY_GUARD_PID_FILE="$PIDF" ANYWAY_GUARD_FLAG_FILE="$FLAGF")"
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
rm -f "$PIDF"
expect "teardown on upgrade: exits 0" 0 "$(under_brew upgrade "$TEARDOWN" ANYWAY_TEARDOWN_DRY_RUN=1)"
if grep -q "would run" "$WORK/stdout"; then bad "teardown on upgrade removes nothing: $(cat "$WORK/stdout")"; else ok; fi
expect "teardown on reinstall: exits 0" 0 "$(under_brew reinstall "$TEARDOWN" ANYWAY_TEARDOWN_DRY_RUN=1)"
if grep -q "would run" "$WORK/stdout"; then bad "teardown on reinstall removes nothing"; else ok; fi
expect "teardown on uninstall: exits 0" 0 "$(under_brew uninstall "$TEARDOWN" ANYWAY_TEARDOWN_DRY_RUN=1)"
for want in "launchctl bootout system/me.kairyu.anywayconnect.privhelper" "rm -f /etc/sudoers.d/anyway-connect" \
            "rm -rf /usr/local/libexec/anyway-connect" "rm -f /usr/local/sbin/anyway-root-helper.sh"; do
    if grep -q -- "$want" "$WORK/stdout"; then ok; else bad "teardown on uninstall runs '$want': $(cat "$WORK/stdout")"; fi
done
rm -rf "$WORK"
printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
