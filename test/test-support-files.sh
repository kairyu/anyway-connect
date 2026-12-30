#!/bin/sh
#
# Whether an installed root file counts as this build's, as
# PrivilegedInstaller.supportFilesMatchBundle() decides it (SupportFileIdentity):
#
# - The DNS forwarder, built from the real AnywayDNSRoute sources with build-app.sh's
#   flags and signed as build-app.sh signs it. The same code signed twice is current
#   even though the signatures differ (the bug: a timestamped signature changes with
#   every build). A changed source, another identifier, an unsigned bundled copy, a
#   tampered or missing installed copy are stale.
# - The cached answer: repeats are answered without a full check, and a change to
#   either file (touched, written in place, replaced) is checked again at once.
# - The route wrapper: a verbatim copy is current, a one-line change is stale.
#
# With a Developer ID identity in the keychain the copies are signed with it and
# --timestamp, which is what makes their bytes differ. Without one (CI) they are
# signed ad hoc, whose signature has no timestamp, so the "same code, different
# bytes" case cannot be produced and is reported as skipped.
#
# The check binary is /tmp/anyway-scratch/a, the workspace's one scratch binary; the
# fixtures live in /tmp/anyway-scratch/sf and are never executed. Nothing under
# /usr/local is read or written except one informational comparison against the
# installed forwarder, which is printed and not counted.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
D=/tmp/anyway-scratch
W="$D/sf"
TARGET="$(uname -m)-apple-macos14.0"
APP_ID="${ANYWAY_BUNDLE_ID:-me.kairyu.anywayconnect}"
mkdir -p "$D" "$W"
rm -f "$D"/*.swift
# Each compile gets its own directory, because the output's file name is the module
# name and so part of the binary: build-app.sh always writes anyway-dnsroute.
for d in b1 b2 bc src; do mkdir -p "$W/$d"; rm -f "$W/$d"/*; done
rm -f "$W"/dr* "$W"/*.sh
cp "$ROOT/AnywayConnect/SupportFileIdentity.swift" "$D/" || exit 1
cp "$ROOT/test/support-files/main.swift" "$D/main.swift" || exit 1
if ! (cd "$D" && /usr/bin/swiftc -O -target "$TARGET" -framework Foundation -framework Security \
        SupportFileIdentity.swift main.swift -o a); then
    echo "== RESULT: compile failed =="
    rm -f "$D"/*.swift
    exit 1
fi
rm -f "$D"/*.swift
passed=0
failed=0
pass() { echo "  PASS: $1"; passed=$((passed + 1)); }
fail() { echo "  FAIL: $1"; failed=$((failed + 1)); }
expect() { # expect <want> <name> <a args...>
    _want=$1; _name=$2; shift 2
    _got=$("$D/a" "$@")
    [ "$_got" = "$_want" ] && pass "$_name" || fail "$_name (got $_got, want $_want)"
}
# The forwarder, compiled by build-app.sh's own definition (scripts/dnsroute-build.sh).
. "$ROOT/scripts/dnsroute-build.sh"
build_forwarder() { # build_forwarder <out dir> <forwarder source dir>
    compile_dnsroute "$TARGET" "$1/anyway-dnsroute" "$ROOT/AnywayConnect" "$2"
}
SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application" | head -1 |
          sed 's/.*"\(.*\)".*/\1/')
if [ -n "$SIGN_ID" ]; then
    echo "signing with a Developer ID identity and --timestamp, as build-app.sh does"
else
    echo "no Developer ID identity: signing ad hoc (no timestamp)"
fi
sign() { # sign <in> <out> [identifier]
    cp "$1" "$2" || return 1
    if [ -n "$SIGN_ID" ]; then
        codesign --force --timestamp --options runtime --identifier "${3:-$APP_ID.dnsroute}" \
            --sign "$SIGN_ID" "$2" 2>/dev/null
    else
        codesign --force --options runtime --identifier "${3:-$APP_ID.dnsroute}" --sign - "$2" 2>/dev/null
    fi
}
echo "== DNS forwarder =="
build_forwarder "$W/b1" "$ROOT/AnywayDNSRoute" || { echo "== RESULT: forwarder compile failed =="; exit 1; }
cp "$W/b1/anyway-dnsroute" "$W/dr"
cp "$ROOT/AnywayDNSRoute"/*.swift "$W/src/"
# One log message changed: a real source change, nothing else.
sed 's/dnsLog("not starting: /dnsLog("not starting (changed): /' "$ROOT/AnywayDNSRoute/main.swift" > "$W/src/main.swift"
if cmp -s "$ROOT/AnywayDNSRoute/main.swift" "$W/src/main.swift"; then
    fail "the source variant differs from main.swift (the sed pattern no longer matches)"
fi
build_forwarder "$W/bc" "$W/src" || { echo "== RESULT: variant compile failed =="; exit 1; }
cp "$W/bc/anyway-dnsroute" "$W/dr-changed"
build_forwarder "$W/b2" "$ROOT/AnywayDNSRoute" || exit 1
cp "$W/b2/anyway-dnsroute" "$W/dr-again"
cmp -s "$W/dr" "$W/dr-again" && pass "two compiles of unchanged sources give the same unsigned binary" \
    || fail "two compiles of unchanged sources give the same unsigned binary"
cmp -s "$W/dr" "$W/dr-changed" && fail "a source change changes the unsigned binary" \
    || pass "a source change changes the unsigned binary"

sign "$W/dr" "$W/dr-installed" || fail "sign the installed copy"
# A second signature of the same code. Signing times are kept to the second, so wait.
sleep 1
sign "$W/dr-again" "$W/dr-bundled" || fail "sign the bundled copy"
if [ -n "$SIGN_ID" ]; then
    n=$(cmp -l "$W/dr-installed" "$W/dr-bundled" 2>/dev/null | wc -l | tr -d ' ')
    [ "$n" -gt 0 ] && pass "re-signed with a timestamp: the bytes differ ($n bytes, all in the signature)" \
        || fail "re-signed with a timestamp: the bytes differ"
    off=$(otool -l "$W/dr-bundled" | awk '/LC_CODE_SIGNATURE/{f=1} f&&/dataoff/{print $2; exit}')
    first=$(cmp -l "$W/dr-installed" "$W/dr-bundled" 2>/dev/null | awk 'NR==1{print $1}')
    [ -n "$off" ] && [ -n "$first" ] && [ "$first" -gt "$off" ] \
        && pass "the first differing byte ($first) is inside the code signature (from $off)" \
        || fail "the first differing byte (${first:-?}) is inside the code signature (from ${off:-?})"
else
    echo "  SKIP: same code, different signature bytes (needs a timestamped Developer ID signature)"
fi
[ "$("$D/a" cdhash "$W/dr-installed")" = "$("$D/a" cdhash "$W/dr-bundled")" ] \
    && pass "and the cdhash is the same" || fail "and the cdhash is the same"
expect current "no forwarder source change, signed again -> current" exe "$W/dr-bundled" "$W/dr-installed"
cp "$W/dr-installed" "$W/dr-copy"
expect current "a byte-identical copy -> current" exe "$W/dr-copy" "$W/dr-installed"

sign "$W/dr-changed" "$W/dr-changed-signed" || fail "sign the changed forwarder"
[ "$("$D/a" cdhash "$W/dr-changed-signed")" != "$("$D/a" cdhash "$W/dr-installed")" ] \
    && pass "a forwarder source change changes the cdhash" || fail "a forwarder source change changes the cdhash"
expect stale "a forwarder source change -> stale" exe "$W/dr-changed-signed" "$W/dr-installed"
expect stale "an old installed forwarder serving a newer app -> stale" exe "$W/dr-installed" "$W/dr-changed-signed"

sign "$W/dr" "$W/dr-other-id" "$APP_ID.other" || fail "sign with another identifier"
expect stale "the same code under another identifier -> stale" exe "$W/dr-bundled" "$W/dr-other-id"

# One byte of code changed after signing: the installed copy claims the right cdhash
# but its pages no longer match it.
cp "$W/dr-installed" "$W/dr-tampered"
printf '\377' | dd of="$W/dr-tampered" bs=1 seek=20000 conv=notrunc 2>/dev/null
cmp -s "$W/dr-installed" "$W/dr-tampered" && fail "the tampered copy differs" || pass "the tampered copy differs"
[ "$("$D/a" cdhash "$W/dr-tampered")" = "$("$D/a" cdhash "$W/dr-installed")" ] \
    && pass "and still claims the same cdhash" || fail "and still claims the same cdhash"
expect stale "an installed forwarder whose code no longer matches its signature -> stale" \
    exe "$W/dr-bundled" "$W/dr-tampered"

expect stale "an unsigned bundled forwarder against a signed install -> stale" exe "$W/dr" "$W/dr-installed"
expect stale "no installed forwarder -> stale" exe "$W/dr-bundled" "$W/dr-missing"
expect stale "no bundled forwarder -> stale" exe "$W/dr-missing" "$W/dr-installed"

echo "== The cached answer (Settings asks every 2 s) =="
# One process, so the cache carries over. The pair starts as the slow case (same code,
# bytes differ when signed with a timestamp). Each "check" prints the answer and how
# many full checks have run so far: a repeat answers from the cache, and any change
# to either file, in place or by replacement, is checked again.
cp "$W/dr-bundled" "$W/dr-cb"
cp "$W/dr-installed" "$W/dr-ci"
got=$("$D/a" cache "$W/dr-cb" "$W/dr-ci" check check check | tr '\n' ' ')
[ "$got" = "current 1 current 1 current 1 " ] \
    && pass "three checks of an unchanged pair -> current, one full check" \
    || fail "three checks of an unchanged pair -> current, one full check (got $got)"
got=$("$D/a" cache "$W/dr-cb" "$W/dr-ci" check touch check | tr '\n' ' ')
[ "$got" = "current 1 current 2 " ] && pass "a touched installed file is checked again" \
    || fail "a touched installed file is checked again (got $got)"
# Same size and inode, one code byte different: only the times give it away.
got=$("$D/a" cache "$W/dr-cb" "$W/dr-ci" check "write:$W/dr-tampered" check check "write:$W/dr-installed" check \
      | tr '\n' ' ')
[ "$got" = "current 1 stale 2 stale 2 current 3 " ] \
    && pass "tampered in place (same size and inode) -> stale at once, cached, and current again when restored" \
    || fail "tampered in place (same size and inode) -> stale at once, cached, and current again when restored (got $got)"
got=$("$D/a" cache "$W/dr-cb" "$W/dr-ci" check "replace:$W/dr-changed-signed" check "replace:$W/dr-installed" check \
      | tr '\n' ' ')
[ "$got" = "current 1 stale 2 current 3 " ] \
    && pass "an installed forwarder replaced by changed code -> stale at once, current when put back" \
    || fail "an installed forwarder replaced by changed code -> stale at once, current when put back (got $got)"
got=$("$D/a" cache "$W/dr-cb" "$W/dr-ci" check "breplace:$W/dr-changed-signed" check "breplace:$W/dr-bundled" check \
      | tr '\n' ' ')
[ "$got" = "current 1 stale 2 current 3 " ] \
    && pass "a bundled forwarder replaced by changed code (a new app) -> stale at once" \
    || fail "a bundled forwarder replaced by changed code (a new app) -> stale at once (got $got)"
got=$("$D/a" cache "$W/dr-cb" "$W/dr-gone" check check | tr '\n' ' ')
[ "$got" = "stale 1 stale 2 " ] && pass "a missing installed file is never cached" \
    || fail "a missing installed file is never cached (got $got)"
echo "== Route wrapper =="
cp "$ROOT/scripts/route-wrapper.sh" "$W/wrapper-installed.sh"
expect current "no wrapper source change -> current" script "$ROOT/scripts/route-wrapper.sh" "$W/wrapper-installed.sh"
{ cat "$ROOT/scripts/route-wrapper.sh"; echo "# changed"; } > "$W/wrapper-changed.sh"
expect stale "a wrapper source change -> stale" script "$W/wrapper-changed.sh" "$W/wrapper-installed.sh"
expect stale "no installed wrapper -> stale" script "$ROOT/scripts/route-wrapper.sh" "$W/wrapper-missing.sh"

# Information only: this machine's install against the built bundle, if both exist.
B="$ROOT/AnywayConnect.app/Contents/MacOS/anyway-dnsroute"
I=/usr/local/libexec/anyway-connect/anyway-dnsroute
if [ -f "$B" ] && [ -f "$I" ]; then
    if cmp -s "$B" "$I"; then bytes=identical; else bytes="differ in $(cmp -l "$B" "$I" | wc -l | tr -d ' ') bytes"; fi
    echo "  info: the built bundle's forwarder against $I: $("$D/a" exe "$B" "$I") (bytes $bytes)"
fi

rm -f "$W"/dr* "$W"/*.sh "$W"/b1/* "$W"/b2/* "$W"/bc/* "$W/src"/*.swift
echo "== RESULT: $passed passed, $failed failed =="
[ "$failed" -eq 0 ]
