#!/bin/sh
#
# End-to-end test of in-app updates against a local feed, with a stand-in app.
#
#   sh test/sparkle-e2e/run.sh
#
# LOCAL ONLY, not run in CI. It needs a "Developer ID Application" identity in the
# keychain (codesign reads it; nothing is written to the keychain) and a logged-in GUI
# session, because Sparkle shows real windows and relaunches the app through
# LaunchServices.
#
# Why a separate host app rather than AnywayConnect.app itself: the real app reads
# ~/.config/anyway-connect/config.json, registers with the privileged daemon and polls
# the tunnel as soon as it launches, and an update relaunches it outside any test
# harness. The host, AnywayE2E.app (bundle id me.kairyu.anywayconnect.e2e, its own
# defaults domain), is AnywayConnect/Updater.swift (the real updater configuration)
# plus test/sparkle-e2e/host.swift and nothing else, embedded and signed with
# scripts/sparkle.sh exactly as build-app.sh does it. Its feed is
# http://127.0.0.1:8743/appcast.xml; plain http is allowed (NSAllowsLocalNetworking)
# in this host's Info.plist only, never in the real app.
#
# Scenarios (the host starts at 1.0.0 unless noted):
#   E1  1.0.1 offered by the real make-appcast.sh, signed with K1 -> installed and
#       relaunched; a detached child survives; the old process is gone first.
#   E2  feed and archive signed with K2 (not the app's key) -> rejected, no offer.
#   E3  feed signed with K1, archive signature from K2 -> offered, then refused at
#       install; Sparkle's Developer ID fallback fails because a zip is not code signed.
#   E4  rc items: rc only -> none; rc + 1.0.1 -> 1.0.1; only 1.0.0 -> none;
#       rc + 1.0.0 -> none (the updater's own "strictly newer" rule).
#   E5  a 1.0.1-dev build -> no updater, no request.
#   E6  1.0.0 with the placeholder key -> no updater, no request.
#   E7  busy for 5 s after "Install and Relaunch" -> the relaunch waits.
#
# Everything lives under /tmp/anyway-scratch/e2e. On exit (also on INT/TERM) the
# cleanup stops the feed server, the host, any sentinel and any Sparkle installer it
# started (each pid checked with ps first), unregisters the bundle from LaunchServices,
# deletes the host's defaults, caches and HTTP storage, and removes
# /tmp/anyway-scratch/e2e and /tmp/anyway-scratch/sparkle. Throwaway keys K1 and K2 are
# made by scripts/sparkle-key.swift under /tmp/anyway-scratch/e2e/keys (mode 0600).
#
#   E2E_EVIDENCE_DIR=<dir>  copy results, logs and screenshots there before cleanup.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
cd "$ROOT" || exit 1
# shellcheck source=scripts/sparkle.sh
. "$ROOT/scripts/sparkle.sh"

E2E=/tmp/anyway-scratch/e2e
SPARKLE_DIR=/tmp/anyway-scratch/sparkle
BUNDLE_ID=me.kairyu.anywayconnect.e2e
BUNDLE_RE='me\.kairyu\.anywayconnect\.e2e'
APP="$E2E/app/AnywayE2E.app"
EXE="$APP/Contents/MacOS/AnywayE2E"
PORT=8743
BASE="http://127.0.0.1:$PORT"
ZIP_NAME=AnywayE2E-1.0.1.zip
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
SERVER_PID=

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf 'PASS: %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf 'FAIL: %s\n' "$1"; }
note() { printf -- '--- %s ---\n' "$1"; }
die()  { echo "error: $1" >&2; exit 1; }
check() {
    _d="$1"; shift
    if "$@"; then ok "$_d"; else bad "$_d"; fi
}

# kill_if <pid> <case pattern for its command line>: never signals a pid that has been
# reused by something else.
kill_if() {
    case "${1:-}" in '' | *[!0-9]*) return 1 ;; esac
    _c=$(ps -o command= -p "$1" 2>/dev/null) || return 1
    # shellcheck disable=SC2254 # the pattern is meant to glob
    case "$_c" in
        $2) kill "$1" 2>/dev/null && printf '  stopped %s (%s)\n' "$1" "$_c"; return 0 ;;
    esac
    return 1
}

# Processes this test started that may outlive a scenario: the host, the sentinel and
# Sparkle's installer and progress app, which run from the host's bundle or caches.
stop_strays() {
    [ -f "$E2E/host.pid" ] && kill_if "$(cat "$E2E/host.pid")" "*AnywayE2E.app/Contents/MacOS/AnywayE2E*"
    [ -f "$E2E/sentinel.pid" ] && kill_if "$(cut -d' ' -f1 "$E2E/sentinel.pid")" "/bin/sleep 300"
    for _p in $(pgrep -U "$(id -u)" -f "$BUNDLE_RE|anyway-scratch/e2e/app/" 2>/dev/null); do
        kill_if "$_p" "*AnywayE2E*" || kill_if "$_p" "*$BUNDLE_ID*"
    done
    for _l in $(launchctl list 2>/dev/null | awk '{print $3}' | grep "^$BUNDLE_RE"); do
        launchctl remove "$_l" 2>/dev/null && printf '  removed launchd job %s\n' "$_l"
    done
    return 0
}

reset_host_state() {
    defaults delete "$BUNDLE_ID" >/dev/null 2>&1
    # cfprefsd can leave the file behind as an empty dictionary, which `defaults read`
    # still reports as a domain. Only this test's own domain, and only once emptied.
    _plist="${HOME:?}/Library/Preferences/$BUNDLE_ID.plist"
    [ "$(plutil -convert json -o - "$_plist" 2>/dev/null)" = "{}" ] && rm -f "$_plist"
    rm -rf "${HOME:?}/Library/Caches/$BUNDLE_ID" \
           "$HOME/Library/HTTPStorages/$BUNDLE_ID" \
           "$HOME/Library/HTTPStorages/$BUNDLE_ID.binarycookies" \
           "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState"
}

cleanup() {
    _status=$?
    trap - EXIT INT TERM
    note "cleanup"
    stop_strays
    kill_if "$SERVER_PID" "*http.server*" >/dev/null
    for _i in 1 2 3 4 5 6 7 8 9 10; do
        lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1 || break
        sleep 0.5
    done
    for _a in "$APP" "$E2E"/build/*/AnywayE2E.app; do
        [ -d "$_a" ] && "$LSREGISTER" -u "$_a" >/dev/null 2>&1
    done
    reset_host_state
    if [ -n "${E2E_EVIDENCE_DIR:-}" ] && [ -d "$E2E" ]; then
        mkdir -p "$E2E_EVIDENCE_DIR" &&
            for _f in "$E2E"/report.txt "$E2E"/result-*.txt "$E2E"/host-*.log "$E2E"/server.log \
                      "$E2E"/lsof-listen.txt "$E2E"/E3-log.txt "$E2E"/feeds/*.xml "$E2E"/*.png; do
                [ -f "$_f" ] && cp "$_f" "$E2E_EVIDENCE_DIR/e2e-$(basename "$_f")"
            done
        echo "  evidence copied to $E2E_EVIDENCE_DIR"
    fi
    rm -rf "$E2E" "$SPARKLE_DIR"
    # What must be true afterwards, shown rather than assumed.
    printf '  listener on %s: %s\n' "$PORT" "$(lsof -nP -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | tail -n +2 | grep -c .)"
    printf '  /bin/sleep 300 sentinels: %s\n' "$(pgrep -U "$(id -u)" -f '^/bin/sleep 300$' | grep -c .)"
    printf '  host processes: %s\n' "$(pgrep -U "$(id -u)" -f "$BUNDLE_RE|anyway-scratch/e2e/" | grep -c .)"
    printf '  %s exists: %s\n' "$E2E" "$([ -e "$E2E" ] && echo yes || echo no)"
    printf '  %s exists: %s\n' "$SPARKLE_DIR" "$([ -e "$SPARKLE_DIR" ] && echo yes || echo no)"
    printf '  defaults domain %s: %s\n' "$BUNDLE_ID" \
        "$(defaults read "$BUNDLE_ID" >/dev/null 2>&1 && echo present || echo absent)"
    exit "$_status"
}

# --- Preconditions ------------------------------------------------------------------
[ "$(uname)" = Darwin ] || die "macOS only"
SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null |
          grep "Developer ID Application" | head -1 | sed 's/.*"\(.*\)".*/\1/')
[ -n "$SIGN_ID" ] || die "needs a 'Developer ID Application' identity in the keychain"
command -v timeout >/dev/null || die "needs timeout(1) (brew install coreutils)"
command -v python3 >/dev/null || die "needs python3 for the local feed server"
if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
    die "port $PORT is already in use"
fi
if pgrep -U "$(id -u)" -f "$BUNDLE_RE|anyway-scratch/e2e/" >/dev/null 2>&1; then
    die "a previous run's processes are still alive (pgrep -fl anyway-scratch/e2e)"
fi
EXISTING_SENTINELS=$(pgrep -U "$(id -u)" -f '^/bin/sleep 300$' | grep -c .)

trap cleanup EXIT
trap 'exit 130' INT TERM

rm -rf "$E2E"
mkdir -p "$E2E/build" "$E2E/app" "$E2E/feed" "$E2E/feeds" || die "could not create $E2E"
mkdir -m 700 "$E2E/keys" || die "could not create $E2E/keys"

# --- Build the host -----------------------------------------------------------------
note "build"
sparkle_extract_to "$SPARKLE_DIR" || die "could not extract the pinned Sparkle tree"
SIGN="$SPARKLE_DIR/bin/sign_update"
KEYTOOL="$ROOT/scripts/sparkle-key.swift"
swift "$KEYTOOL" generate "$E2E/keys/k1.seed" "$E2E/keys/k1.pub" &&
    swift "$KEYTOOL" generate "$E2E/keys/k2.seed" "$E2E/keys/k2.pub" || die "could not generate throwaway keys"
K1=$(cat "$E2E/keys/k1.seed"); K1PUB=$(cat "$E2E/keys/k1.pub")
K2=$(cat "$E2E/keys/k2.seed")
keyof() {
    case "$1" in
        K1) printf '%s' "$K1" ;;
        K2) printf '%s' "$K2" ;;
    esac
}
PLACEHOLDER=$(sparkle_public_key) || die "could not read $SPARKLE_KEY_FILE"
sparkle_key_is_real "$PLACEHOLDER" && die "$SPARKLE_KEY_FILE holds a real key; E6 needs the placeholder"

mkdir -p "$E2E/build/src"
cp "$ROOT/AnywayConnect/Updater.swift" "$E2E/build/src/Updater.swift"
cp "$DIR/host.swift" "$E2E/build/src/main.swift"
/usr/bin/swiftc -O -target "$(uname -m)-apple-macos14.0" \
    -framework AppKit -framework Foundation \
    -F "$SPARKLE_DIR" -framework Sparkle \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "$E2E/build/AnywayE2E" \
    "$E2E/build/src/Updater.swift" "$E2E/build/src/main.swift" || die "could not compile the host"

# make_bundle <name> <version> <public key>: $E2E/build/<name>/AnywayE2E.app
make_bundle() {
    _app="$E2E/build/$1/AnywayE2E.app"
    _short=$(printf '%s' "$2" | sed -n 's/^\([0-9][0-9.]*\)\(-.*\)\{0,1\}$/\1/p')
    mkdir -p "$_app/Contents/MacOS" || return 1
    cp "$E2E/build/AnywayE2E" "$_app/Contents/MacOS/AnywayE2E" || return 1
    cat > "$_app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>AnywayE2E</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleVersion</key><string>$2</string>
    <key>CFBundleShortVersionString</key><string>${_short}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleExecutable</key><string>AnywayE2E</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
$(sparkle_plist_keys "$BASE/appcast.xml" "$3")
    <key>NSAppTransportSecurity</key>
    <dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
PLIST
    sparkle_embed "$_app" "$SPARKLE_DIR" >/dev/null || return 1
    sparkle_sign "$_app" "$SIGN_ID" >/dev/null || return 1
    codesign --force --timestamp --options runtime --identifier "$BUNDLE_ID" \
        --sign "$SIGN_ID" "$_app" 2>/dev/null || return 1
    codesign --verify --deep --strict "$_app" || return 1
    echo "  built $1: $2"
}
make_bundle A 1.0.0 "$K1PUB" || die "could not build the 1.0.0 host"
make_bundle B 1.0.1 "$K1PUB" || die "could not build the 1.0.1 host"
make_bundle dev 1.0.1-dev "$K1PUB" || die "could not build the 1.0.1-dev host"
make_bundle placeholder 1.0.0 "$PLACEHOLDER" || die "could not build the placeholder-key host"

# --- Feeds --------------------------------------------------------------------------
note "feeds"
ZIP="$E2E/feed/$ZIP_NAME"
# The command notarize.sh uses, so __MACOSX/ entries (if any) go through make-appcast.sh
# and Sparkle's own extraction.
ditto -c -k --sequesterRsrc --keepParent "$E2E/build/B/AnywayE2E.app" "$ZIP" || die "could not zip 1.0.1"
MACOSX=$(zipinfo -1 "$ZIP" | grep -c '^__MACOSX/')
echo "  $ZIP_NAME: $(zipinfo -1 "$ZIP" | grep -c .) entries, $MACOSX under __MACOSX/"

SPARKLE_ED_PRIVATE_KEY="$K1" SPARKLE_TREE="$SPARKLE_DIR" sh "$ROOT/scripts/make-appcast.sh" \
    --zip "$ZIP" --version 1.0.1 --url "$BASE/$ZIP_NAME" --out "$E2E/feeds/E1.xml" ||
    die "make-appcast.sh refused the 1.0.1 zip"

# render_feed <out> <feed key> <version:enclosure key>…: the item shape of
# make-appcast.sh, for what it refuses by design (rc versions, foreign keys). Every
# enclosure is the 1.0.1 zip; only the versions the feed claims differ.
render_feed() {
    _out="$E2E/feeds/$1.xml"; _fkey=$2; shift 2
    _len=$(stat -f %z "$ZIP")
    {
        printf '<?xml version="1.0" encoding="utf-8"?>\n'
        printf '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
        printf '  <channel>\n'
        printf '    <title>AnywayE2E</title>\n'
        for _it in "$@"; do
            _v=${_it%%:*}
            _sig=$(keyof "${_it#*:}" | "$SIGN" --ed-key-file - -p "$ZIP") || return 1
            printf '    <item>\n'
            printf '      <title>AnywayE2E %s</title>\n' "$_v"
            printf '      <sparkle:version>%s</sparkle:version>\n' "$_v"
            printf '      <sparkle:shortVersionString>%s</sparkle:shortVersionString>\n' "$_v"
            printf '      <sparkle:minimumSystemVersion>14.0.0</sparkle:minimumSystemVersion>\n'
            printf '      <enclosure url="%s" length="%s" type="application/octet-stream" sparkle:edSignature="%s"/>\n' \
                "$BASE/$ZIP_NAME" "$_len" "$_sig"
            printf '    </item>\n'
        done
        printf '  </channel>\n'
        printf '</rss>\n'
    } > "$_out" || return 1
    keyof "$_fkey" | "$SIGN" --ed-key-file - "$_out" >/dev/null || return 1
    xmllint --noout "$_out"
}
render_feed E2 K2 1.0.1:K2 &&
    render_feed E3 K1 1.0.1:K2 &&
    render_feed E4-rc-only K1 1.0.2-rc.1:K1 &&
    render_feed E4-mixed K1 1.0.2-rc.1:K1 1.0.1:K1 &&
    render_feed E4-equal K1 1.0.0:K1 &&
    render_feed E4-equal-rc K1 1.0.2-rc.1:K1 1.0.0:K1 || die "could not render the test feeds"
echo "  feeds: $(cd "$E2E/feeds" && ls | tr '\n' ' ')"

# --- Feed server, loopback only -----------------------------------------------------
note "server"
python3 -u -m http.server --bind 127.0.0.1 "$PORT" --directory "$E2E/feed" > "$E2E/server.log" 2>&1 &
SERVER_PID=$!
for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1 && break
    sleep 0.25
done
lsof -nP -iTCP:"$PORT" -sTCP:LISTEN > "$E2E/lsof-listen.txt" 2>&1
cat "$E2E/lsof-listen.txt"
LISTENERS=$(tail -n +2 "$E2E/lsof-listen.txt" | grep -c .)
check "the feed server listens on 127.0.0.1:$PORT and nowhere else" \
    test "$LISTENERS" -ge 1 -a "$(tail -n +2 "$E2E/lsof-listen.txt" | grep -c "127\.0\.0\.1:$PORT (LISTEN)")" = "$LISTENERS"
[ "$LISTENERS" -ge 1 ] || die "the feed server did not start (see $E2E/server.log)"

# --- Scenario driver ----------------------------------------------------------------
R="$E2E/result"
val()   { sed -n "s/^$1=//p" "$R" | head -n 1; }
has()   { grep -q "^$1=" "$R"; }
hasnt() { ! has "$1"; }
disk_version() { plutil -extract CFBundleVersion raw -o - "$APP/Contents/Info.plist" 2>/dev/null; }
slice_has()  { printf '%s\n' "$SLICE" | grep -q "\"GET $1 "; }
slice_lacks() { ! slice_has "$1"; }
requests()   { printf '%s\n' "$SLICE" | grep -c '"GET '; }
# ge <a> <b>: a >= b, as decimals
ge() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 >= b + 0) }'; }

# scenario <name> <bundle> <feed> <mode> <new version|none> <busy seconds> <sentinel 0|1>
scenario() {
    SC=$1
    note "$SC"
    stop_strays
    rm -rf "$APP" && ditto "$E2E/build/$2/AnywayE2E.app" "$APP" || die "could not install the $2 host"
    cp "$E2E/feeds/$3.xml" "$E2E/feed/appcast.xml" || die "no feed $3"
    rm -f "$R" "$E2E/host.pid" "$E2E/sentinel.pid"
    reset_host_state
    printf 'scenario=%s\nmode=%s\nnew_version=%s\nbusy_seconds=%s\nsentinel=%s\nidle_seconds=15\n' \
        "$SC" "$4" "$5" "$6" "$7" > "$E2E/control"
    _from=$(($(wc -l < "$E2E/server.log") + 1))
    LOG_START=$(date '+%Y-%m-%d %H:%M:%S')
    # Run directly, not through `open`: the host then inherits this session's screen
    # capture permission for its screenshots. -AppleLanguages is an argument-domain
    # setting for this process only, so Sparkle's button titles are the English ones.
    timeout 120 "$EXE" -AppleLanguages '(en)' > "$E2E/host-$SC.log" 2>&1
    HOST_RC=$?
    if has install_clicked; then
        # Sparkle's installer replaces the bundle and relaunches it on its own.
        for _i in $(seq 1 120); do
            has b_done && break
            sleep 0.5
        done
    else
        sleep 3
    fi
    LOG_END=$(date '+%Y-%m-%d %H:%M:%S')
    SLICE=$(tail -n +"$_from" "$E2E/server.log")
    touch "$R"
    cp "$R" "$E2E/result-$SC.txt"
    echo "  host exit $HOST_RC; result:"
    sed 's/^/    /' "$R"
    echo "  requests:"
    printf '%s\n' "$SLICE" | grep '"GET ' | sed 's/^/    /'
}

# --- E1 -----------------------------------------------------------------------------
scenario E1 A E1 install 1.0.1 0 1
check "E1 the update prompt appeared" has prompt_shown
check "E1 Sparkle found 1.0.1" test "$(val found)" = 1.0.1
check "E1 Install and Relaunch was clicked" has install_clicked
check "E1 1.0.1 relaunched by itself" test "$(val b_version)" = 1.0.1
check "E1 the bundle on disk is 1.0.1" test "$(disk_version)" = 1.0.1
check "E1 the updated bundle verifies (codesign --deep --strict)" codesign --verify --deep --strict "$APP"
check "E1 the detached sentinel survived the update" test "$(val sentinel_alive)" = 1
check "E1 the old process was gone before 1.0.1 started" test "$(val old_pid_gone)" = 1
check "E1 the relaunched app ran from the same path" test "$(val b_path)" = "$APP" -o "$(val b_path)" = "/private$APP"
check "E1 the server saw the appcast request" slice_has /appcast.xml
check "E1 the server saw the zip request" slice_has "/$ZIP_NAME"
check "E1 prompt screenshot taken" test -s "$E2E/shot-E1-prompt.png"
check "E1 no abort" hasnt abort

# --- E2 -----------------------------------------------------------------------------
scenario E2 A E2 install none 0 0
check "E2 no update prompt" hasnt prompt_shown
check "E2 nothing found" hasnt found
check "E2 Sparkle aborted with an error" has abort
check "E2 the abort is not 'no update' (1001)" sh -c "! grep -q '^abort=.* code=1001 ' '$R'"
check "E2 the bundle on disk is still 1.0.0" test "$(disk_version)" = 1.0.0
check "E2 the zip was never downloaded" slice_lacks "/$ZIP_NAME"
check "E2 error alert screenshot taken" test -s "$E2E/shot-E2-alert.png"

# --- E3 -----------------------------------------------------------------------------
scenario E3 A E3 install none 0 0
check "E3 the update prompt appeared (the feed itself is valid)" has prompt_shown
check "E3 Install Update was clicked" test "$(val clicked)" = "Install Update"
check "E3 Sparkle aborted with an error" has abort
check "E3 never got to Install and Relaunch" hasnt install_clicked
check "E3 no new version started" hasnt b_started
check "E3 the bundle on disk is still 1.0.0" test "$(disk_version)" = 1.0.0
check "E3 the zip was downloaded (and then refused)" slice_has "/$ZIP_NAME"
sleep 2
log show --style compact --start "$LOG_START" --end "$LOG_END" \
    --predicate 'process == "Autoupdate" OR process == "AnywayE2E"' 2>/dev/null |
    grep -iE 'signature|code ?sign|EdDSA|validat' > "$E2E/E3-log.txt"
echo "  log lines:"
sed 's/^/    /' "$E2E/E3-log.txt"
check "E3 the log shows the failed Developer ID fallback" \
    grep -q "The download archive is not Apple code signed" "$E2E/E3-log.txt"

# --- E4 -----------------------------------------------------------------------------
scenario E4-rc-only A E4-rc-only dismiss none 0 0
check "E4 rc only: no update found" has not_found
check "E4 rc only: nothing offered" hasnt found
scenario E4-mixed A E4-mixed dismiss none 0 0
check "E4 rc + 1.0.1: 1.0.1 offered" test "$(val found)" = 1.0.1
scenario E4-equal A E4-equal dismiss none 0 0
check "E4 only 1.0.0: no update found" has not_found
check "E4 only 1.0.0: nothing offered" hasnt found
scenario E4-equal-rc A E4-equal-rc dismiss none 0 0
check "E4 rc + 1.0.0: no update found" has not_found
check "E4 rc + 1.0.0: nothing offered" hasnt found
check "E4 the bundle on disk is still 1.0.0" test "$(disk_version)" = 1.0.0

# --- E5, E6 -------------------------------------------------------------------------
scenario E5 dev E1 idle none 0 0
check "E5 a 1.0.1-dev build has no updater" sh -c "grep -q '^decision=disabled' '$R'"
check "E5 it ran for 15 s" has idle_done
check "E5 zero requests" test "$(requests)" = 0
scenario E6 placeholder E1 idle none 0 0
check "E6 the placeholder key disables the updater" sh -c "grep -q '^decision=disabled: This build has no update signing key' '$R'"
check "E6 it ran for 15 s" has idle_done
check "E6 zero requests" test "$(requests)" = 0

# --- E7 -----------------------------------------------------------------------------
scenario E7 A E1 install 1.0.1 5 0
check "E7 the relaunch was postponed while busy" test "$(val postponed)" = yes
check "E7 released no earlier than 5 s after the click" \
    ge "$(val relaunch_released)" "$(awk -v a="$(val install_clicked)" 'BEGIN { print a + 4.9 }')"
check "E7 1.0.1 started no earlier than 5 s after the click" \
    ge "$(val b_started)" "$(awk -v a="$(val install_clicked)" 'BEGIN { print a + 5 }')"
check "E7 the bundle on disk is 1.0.1" test "$(disk_version)" = 1.0.1
echo "  click -> relaunch: $(awk -v a="$(val install_clicked)" -v b="$(val b_started)" 'BEGIN { printf "%.1f s", b - a }')"

# --- Done ---------------------------------------------------------------------------
stop_strays
check "no sentinel left over from the run" \
    test "$(pgrep -U "$(id -u)" -f '^/bin/sleep 300$' | grep -c .)" = "$EXISTING_SENTINELS"
echo "$pass passed, $fail failed" | tee "$E2E/report.txt"
[ "$fail" -eq 0 ]
