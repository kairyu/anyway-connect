#!/bin/sh
#
# Tests the release pipeline's in-app update scripts and release.yml's structure.
#
# Those scripts run for real only in the approval-gated publish-tap job, after a
# release has been built and notarized, so a defect found there leaves a version stuck
# as a prerelease. Everything here runs on a plain macOS machine with no secrets:
#
#   - release.yml / ci.yml, parsed: the signing secret is named in exactly one step of
#     the approval-gated job, the gate reads only a variable, Latest moves only in
#     publish-tap, every release is created as a prerelease, step order;
#   - the gate's "Find the previous release" step, extracted from the YAML and run
#     against a stub gh;
#   - require-sparkle-keys.sh's refusal table;
#   - sparkle-key.swift;
#   - make-appcast.sh on fake release zips: what it accepts, what it refuses, and that
#     a re-run is byte-identical;
#   - publish-appcast.sh against a recording stub gh, for every row of its re-run
#     matrix: which mutating calls (upload, edit) happen, and that Latest never moves
#     backwards;
#   - sparkle_version_gt.
#
# NOTHING LIVE IS TOUCHED. Keys are throwaway pairs made by sparkle-key.swift in a
# temporary directory that is removed on exit; every sign_update call passes
# --ed-key-file - (without it, sign_update reads the login keychain); gh is a stub that
# models one release in a temporary directory; nothing talks to GitHub except the
# download of the pinned Sparkle archive, which the build cache usually already holds.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
cd "$ROOT" || exit 1
# shellcheck source=scripts/sparkle.sh
. "$ROOT/scripts/sparkle.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/anyway-sparkle-release-test.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT TERM

pass=0; fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); printf 'FAIL: %s\n' "$1"; }
note() { printf -- '--- %s ---\n' "$1"; }
# check <description> <command…>
check() {
    _d="$1"; shift
    if "$@"; then ok; else bad "$_d"; fi
}
contains() { grep -qF -- "$2" "$1"; }
lacks()    { ! grep -qF -- "$2" "$1"; }

# --- Tools and throwaway keys ---------------------------------------------------
note "setup"
if ! sparkle_extract_to "$WORK/sparkle"; then
    echo "error: could not extract the pinned Sparkle tree" >&2
    exit 1
fi
SPARKLE_TREE="$WORK/sparkle"
SIGN="$SPARKLE_TREE/bin/sign_update"
KEYTOOL="$ROOT/scripts/sparkle-key.swift"
if ! swift "$KEYTOOL" generate "$WORK/k1.seed" "$WORK/k1.pub" ||
   ! swift "$KEYTOOL" generate "$WORK/k2.seed" "$WORK/k2.pub"; then
    echo "error: could not generate throwaway keys" >&2
    exit 1
fi
K1=$(cat "$WORK/k1.seed"); K1PUB=$(cat "$WORK/k1.pub")
K2=$(cat "$WORK/k2.seed")

# --- Workflow structure (parsed YAML) -------------------------------------------
note "workflow structure"
cat > "$WORK/yaml-check.rb" <<'RUBY'
require "yaml"
rel = YAML.load_file(ARGV[0])
ci = YAML.load_file(ARGV[1])
prev_out = ARGV[2]

def check(name, cond)
  puts "#{cond ? 'PASS' : 'FAIL'}: #{name}"
end

# Every string value with its path. Comments are gone after parsing, so they may name
# the secret freely; what matters is where an expression would be evaluated.
def strings(node, path = [], acc = [])
  case node
  when Hash then node.each { |k, v| strings(v, path + [k.to_s], acc) }
  when Array then node.each_with_index { |v, i| strings(v, path + [i], acc) }
  when String then acc << [path, node]
  end
  acc
end

def step(steps, name)
  (steps || []).index { |s| s["name"] == name }
end

secret = /secrets\s*(\.\s*SPARKLE_ED_PRIVATE_KEY\b|\[\s*['"]SPARKLE_ED_PRIVATE_KEY['"]\s*\])/
rel_s = strings(rel)
ci_s = strings(ci)
jobs = rel["jobs"] || {}
gate = jobs["gate"] || {}
release = jobs["release"] || {}
tap = jobs["publish-tap"] || {}
tsteps = tap["steps"] || []

sign_i = step(tsteps, "Sign and publish the appcast")
hits = rel_s.select { |_, s| s =~ secret }
check "secrets.SPARKLE_ED_PRIVATE_KEY occurs exactly once in release.yml", hits.size == 1
check "...as the env of publish-tap's 'Sign and publish the appcast'",
      hits.size == 1 && hits[0][0] == ["jobs", "publish-tap", "steps", sign_i, "env", "SPARKLE_ED_PRIVATE_KEY"] &&
      hits[0][1].strip == "${{ secrets.SPARKLE_ED_PRIVATE_KEY }}"
check "ci.yml never names SPARKLE_ED_PRIVATE_KEY", ci_s.none? { |_, s| s.include?("SPARKLE_ED_PRIVATE_KEY") }
check "no workflow hands out the whole secrets context",
      (rel_s + ci_s).none? { |_, s| s =~ /toJSON\(\s*secrets\s*\)/ }
check "nothing under jobs.gate references secrets", strings(gate).none? { |_, s| s =~ /secrets\s*[.\[]/ }

gsteps = gate["steps"] || []
dec_i = gsteps.index { |s| s["id"] == "decide" }
req_i = step(gsteps, "Require Sparkle signing keys")
prev_i = step(gsteps, "Find the previous release")
req = req_i && gsteps[req_i]
check "gate: 'Require Sparkle signing keys' reads vars.SPARKLE_SIGNING_CONFIGURED and runs require-sparkle-keys.sh",
      req && (req["env"] || {})["SPARKLE_SIGNING_CONFIGURED"].to_s.strip == "${{ vars.SPARKLE_SIGNING_CONFIGURED }}" &&
      req["run"].to_s.include?("sh scripts/require-sparkle-keys.sh") &&
      req["if"].to_s.include?("steps.decide.outputs.release == 'yes'")
prev = prev_i && gsteps[prev_i]
check "gate: 'Find the previous release' has id prev and feeds outputs.prev_tag",
      prev && prev["id"] == "prev" && prev["if"].to_s.include?("steps.decide.outputs.release == 'yes'") &&
      (gate["outputs"] || {})["prev_tag"].to_s.strip == "${{ steps.prev.outputs.prev_tag }}"
check "gate: Decide, then the key check, then the previous release",
      dec_i && req_i && prev_i && dec_i < req_i && req_i < prev_i
File.write(prev_out, prev ? prev["run"].to_s : "exit 99\n")

# Latest moves only in publish-tap: publish-appcast.sh is its only caller, and is the
# only script with --latest (checked by the shell half of this test).
outside = ->(re) { (rel_s.reject { |p, _| p[0, 2] == ["jobs", "publish-tap"] } + ci_s).none? { |_, s| s =~ re } }
check "publish-appcast.sh is invoked only in publish-tap",
      outside.(/publish-appcast\.sh/) && tsteps.any? { |s| s["run"].to_s.include?("publish-appcast.sh") }
check "make-appcast.sh is invoked only in publish-tap", outside.(/make-appcast\.sh/)
check "--latest appears only in publish-tap", outside.(/--latest\b/)

co_i = tsteps.index { |s| s["uses"].to_s.start_with?("actions/checkout@") }
tools_i = step(tsteps, "Fetch the pinned Sparkle tools")
live_i = step(tsteps, "Confirm the live feed")
tap_i = step(tsteps, "Update the Homebrew tap")
order = [co_i, tools_i, sign_i, live_i, tap_i]
check "publish-tap: checkout -> Sparkle tools -> appcast -> live check -> tap",
      order.none?(&:nil?) && order.each_cons(2).all? { |a, b| a < b }
co = co_i && tsteps[co_i]
check "publish-tap: checkout into src without persisted credentials",
      co && (co["with"] || {})["path"] == "src" && (co["with"] || {})["persist-credentials"] == false
check "publish-tap runs on macos-15", tap["runs-on"] == "macos-15"
check "publish-tap names the homebrew-tap environment", tap["environment"] == "homebrew-tap"
check "publish-tap has contents: write", (tap["permissions"] || {})["contents"] == "write"
check "publish-tap keeps its notarized / no-hyphen guard",
      tap["if"].to_s.include?("needs.release.outputs.notarized == 'true'") &&
      tap["if"].to_s.include?("!contains(needs.release.outputs.version, '-')")
check "publish-tap: the appcast step has id appcast",
      sign_i && tsteps[sign_i]["id"] == "appcast"
superseded = "steps.appcast.outputs.outcome != 'superseded'"
check "publish-tap: live check and tap step are skipped when superseded",
      live_i && tap_i && tsteps[live_i]["if"].to_s.include?(superseded) && tsteps[tap_i]["if"].to_s.include?(superseded)
fs_i = step(tsteps, "Run summary (publish-tap failed)")
fs = fs_i && tsteps[fs_i]
check "publish-tap: failure summary reads appcast_uploaded, promoted and the tap outcome",
      fs && fs["if"].to_s.include?("failure()") &&
      %w[steps.appcast.outputs.appcast_uploaded steps.appcast.outputs.promoted steps.tap.outcome].all? { |e|
        (fs["env"] || {}).values.any? { |v| v.to_s.include?(e) } }

rsteps = release["steps"] || []
cr = rsteps[step(rsteps, "Create release") || rsteps.size] || {}
run = cr["run"].to_s.gsub(/\\\n/, " ")
creates = run.lines.select { |l| l =~ /\bgh release create\b/ }
check "release: Create release reads PREV_TAG from needs.gate.outputs.prev_tag",
      (cr["env"] || {})["PREV_TAG"].to_s.strip == "${{ needs.gate.outputs.prev_tag }}"
check "release: every gh release create passes --prerelease unconditionally",
      creates.size == 2 && creates.all? { |l| l =~ /(^|\s)--prerelease(\s|$)/ } && !run.include?("PRERELEASE")
check "release: the notarized gh release create passes --notes-start-tag \"$PREV_TAG\"",
      creates.size == 2 && creates[0].include?('${PREV_TAG:+--notes-start-tag "$PREV_TAG"}') &&
      creates[0].include?("--generate-notes")
vb = rsteps[step(rsteps, "Verify bundle invariants") || rsteps.size] || {}
check "release: Verify bundle invariants sets EXPECT_UPDATES for final tags",
      (vb["env"] || {})["EXPECT_UPDATES"].to_s.strip == "${{ !contains(needs.gate.outputs.tag, '-') }}"

bsteps = ((ci["jobs"] || {})["build"] || {})["steps"] || []
g = step(bsteps, "Test cask uninstall guard")
t = step(bsteps, "Test Sparkle release scripts")
check "ci.yml build runs test-sparkle-release.sh right after the cask guard test",
      g && t && t == g + 1 && bsteps[t]["run"].to_s.strip == "sh test/test-sparkle-release.sh"
RUBY
if ruby "$WORK/yaml-check.rb" "$ROOT/.github/workflows/release.yml" "$ROOT/.github/workflows/ci.yml" \
        "$WORK/prev-step.sh" > "$WORK/yaml.out" 2>&1; then
    while IFS= read -r line; do
        case "$line" in
            PASS:*) ok ;;
            FAIL:*) bad "${line#FAIL: }" ;;
            *) bad "yaml check: $line" ;;
        esac
    done < "$WORK/yaml.out"
else
    bad "the YAML check itself failed: $(cat "$WORK/yaml.out")"
fi
check "--latest is used by publish-appcast.sh and by no other script" \
    test "$(grep -l -e '--latest' "$ROOT"/scripts/*.sh | sed 's#.*/##')" = publish-appcast.sh
# Without --ed-key-file, sign_update falls back to the login keychain. make-appcast.sh
# runs it as `"$SIGN" …`; every such call must be fed the key on stdin.
# shellcheck disable=SC2016
check "make-appcast.sh runs sign_update four times, each with the key on stdin" \
    test "$(grep -cE '\| "\$SIGN" (--verify )?--ed-key-file - ' "$ROOT/scripts/make-appcast.sh")" = 4
# shellcheck disable=SC2016
check "...and runs it nowhere else" \
    test "$(grep -c '"\$SIGN" -' "$ROOT/scripts/make-appcast.sh")" = 4

# --- A stub gh modelling one repository's releases -------------------------------
# State lives in $GH_STATE: tag (the one release), exists, draft, prerelease, latest
# (empty = no Latest, answered with HTTP 404), api_error, edit_noop, assets/. Every
# invocation is appended to $GH_STATE/calls.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/bin/sh
S="${GH_STATE:?}"
printf '%s\n' "$*" >> "$S/calls"
die() { echo "$1" >&2; exit 1; }
TAG=$(cat "$S/tag" 2>/dev/null)
have() { [ -f "$S/exists" ] && [ "$1" = "$TAG" ]; }
case "$1 $2" in
    "api repos/"*)
        case "$2" in repos/*/*/releases/latest) ;; *) die "stub: unsupported api $2" ;; esac
        [ ! -f "$S/api_error" ] || die "HTTP 500: Internal Server Error (https://api.github.com/$2)"
        L=$(cat "$S/latest" 2>/dev/null)
        [ -n "$L" ] || die "gh: Not Found (HTTP 404)"
        printf '%s\n' "$L" ;;
    "release view")
        have "$3" || die "release not found"
        case "$*" in
            *isDraft,isPrerelease*) printf '%s %s\n' "$(cat "$S/draft")" "$(cat "$S/prerelease")" ;;
            *--json\ assets*) ls "$S/assets" ;;
            *) die "stub: unsupported release view $*" ;;
        esac ;;
    "release download")
        have "$3" || die "release not found"
        shift 3; D=.; P=
        while [ $# -gt 0 ]; do
            case "$1" in
                --pattern) P="$P
$2" ;;
                --dir) D="$2" ;;
                *) die "stub: unsupported download option $1" ;;
            esac
            shift 2
        done
        n=0
        for f in $(printf '%s\n' "$P" | grep .); do
            if [ -f "$S/assets/$f" ]; then cp "$S/assets/$f" "$D/" || exit 1; n=$((n + 1)); fi
        done
        [ "$n" -gt 0 ] || die "no assets match the file pattern" ;;
    "release upload")
        have "$3" || die "release not found"
        N=$(basename "$4")
        if [ -f "$S/assets/$N" ] && [ "${5:-}" != --clobber ]; then
            die "asset under the same name already exists: [$N]"
        fi
        cp "$4" "$S/assets/$N" ;;
    "release edit")
        have "$3" || die "release not found"
        [ "$4 ${5:-}" = "--prerelease=false --latest" ] || die "stub: unsupported edit $*"
        echo false > "$S/prerelease"
        [ -f "$S/edit_noop" ] || echo "$3" > "$S/latest" ;;
    *) die "stub: unsupported gh $*" ;;
esac
STUB
chmod +x "$WORK/bin/gh"

# --- The gate's "Find the previous release" ---------------------------------------
note "gate: find the previous release"
S="$WORK/gate-state"
prev_case() { # <description> <latest or ''> <api_error yes/no> <expected exit> <expected prev_tag>
    rm -rf "$S" "$WORK/rt"; mkdir -p "$S" "$WORK/rt"
    printf '%s\n' "$2" > "$S/latest"
    [ "$3" = no ] || : > "$S/api_error"
    : > "$WORK/gate.out"
    env PATH="$WORK/bin:$PATH" GH_STATE="$S" GITHUB_REPOSITORY=kairyu/anyway-connect \
        RUNNER_TEMP="$WORK/rt" GITHUB_OUTPUT="$WORK/gate.out" GH_TOKEN=unused \
        sh "$WORK/prev-step.sh" > "$WORK/gate.log" 2>&1
    _rc=$?
    if [ "$_rc" != "$4" ]; then bad "$1: exit $_rc, expected $4 ($(cat "$WORK/gate.log"))"; return; fi
    if [ "$4" = 0 ]; then
        check "$1: prev_tag" test "$(cat "$WORK/gate.out")" = "prev_tag=$5"
    else
        check "$1: refuses with ::error" contains "$WORK/gate.log" "::error title=Release refused::"
        check "$1: writes no output" test ! -s "$WORK/gate.out"
    fi
}
prev_case "Latest v1.0.4" v1.0.4 no 0 v1.0.4
prev_case "no Latest (404)" "" no 0 ""
prev_case "malformed Latest v1.0.5-rc.1" v1.0.5-rc.1 no 1 ""
prev_case "malformed Latest 'main'" main no 1 ""
prev_case "API error" v1.0.4 yes 1 ""

# --- require-sparkle-keys.sh -----------------------------------------------------
note "require-sparkle-keys.sh"
FAKE="$WORK/repo"
mkdir -p "$FAKE/scripts" "$FAKE/config"
cp "$ROOT/scripts/sparkle.sh" "$ROOT/scripts/require-sparkle-keys.sh" "$FAKE/scripts/"
for kind in placeholder malformed real; do
    case "$kind" in
        placeholder) K=PLACEHOLDER-sparkle-public-ed-key-not-yet-generated ;;
        malformed)   K=$(printf '%s' "$K1PUB" | cut -c1-43) ;;
        real)        K=$K1PUB ;;
    esac
    printf '# comment\n%s\n' "$K" > "$FAKE/config/sparkle-public-ed-key.txt"
    for conf in true false unset; do
        for tag in v1.0.5 v1.0.5-rc.1; do
            d="$kind key, SPARKLE_SIGNING_CONFIGURED=$conf, $tag"
            if [ "$conf" = unset ]; then
                env -u SPARKLE_SIGNING_CONFIGURED sh "$FAKE/scripts/require-sparkle-keys.sh" "$tag" > "$WORK/req.out" 2>&1
            else
                env SPARKLE_SIGNING_CONFIGURED="$conf" sh "$FAKE/scripts/require-sparkle-keys.sh" "$tag" > "$WORK/req.out" 2>&1
            fi
            rc=$?
            case "$tag" in
                *-*)
                    check "$d: passes" test "$rc" = 0
                    check "$d: says keys are not required" contains "$WORK/req.out" "::notice" ;;
                *)
                    if [ "$kind" = real ] && [ "$conf" = true ]; then
                        check "$d: passes" test "$rc" = 0
                        check "$d: no error" lacks "$WORK/req.out" "::error"
                    else
                        check "$d: refuses" test "$rc" = 1
                        check "$d: ::error title=Release refused::" contains "$WORK/req.out" "::error title=Release refused::"
                        check "$d: names SPARKLE_ED_PRIVATE_KEY" contains "$WORK/req.out" "SPARKLE_ED_PRIVATE_KEY"
                        if [ "$kind" != real ]; then
                            check "$d: names the key file" contains "$WORK/req.out" "config/sparkle-public-ed-key.txt still holds the placeholder"
                        fi
                        if [ "$conf" != true ]; then
                            check "$d: names SPARKLE_SIGNING_CONFIGURED" contains "$WORK/req.out" "SPARKLE_SIGNING_CONFIGURED is not 'true'"
                        fi
                    fi ;;
            esac
        done
    done
done
# The committed key file now holds the real key, so it must let a configured final
# release through. The placeholder refusal is covered by the matrix above.
SPARKLE_SIGNING_CONFIGURED=true sh "$ROOT/scripts/require-sparkle-keys.sh" v9.9.9 > "$WORK/req.out" 2>&1
check "the committed key file lets a configured final release through" test $? = 0
check "the committed key is a real 44-character base64 key" \
    test -n "$(grep -vE '^[[:space:]]*(#|$)' "$ROOT/config/sparkle-public-ed-key.txt" | head -1 | grep -E '^[A-Za-z0-9+/]{43}=$')"

# --- sparkle-key.swift -----------------------------------------------------------
note "sparkle-key.swift"
check "generate writes both files mode 0600" \
    test "$(stat -f %Lp "$WORK/k1.seed")$(stat -f %Lp "$WORK/k1.pub")" = 600600
check "generate writes a 32-byte public key" sparkle_key_is_real "$K1PUB"
GOT=$(printf '  %s\n\n' "$K1" | swift "$KEYTOOL" public-key 2>&1)
check "public-key derives the generated public key (whitespace trimmed)" test "$GOT" = "$K1PUB"
printf 'not base64!!' | swift "$KEYTOOL" public-key > "$WORK/sk.out" 2>&1
check "public-key refuses non-base64 input" test $? = 1
check "...saying it is not base64" contains "$WORK/sk.out" "error: SPARKLE_ED_PRIVATE_KEY is not base64"
check "...without echoing it" lacks "$WORK/sk.out" "not base64!!"
LONG=$(head -c 64 /dev/urandom | base64 | tr -d '\n')
printf '%s' "$LONG" | swift "$KEYTOOL" public-key > "$WORK/sk.out" 2>&1
check "public-key refuses a 64-byte value" test $? = 1
check "...naming the expected format and the size" contains "$WORK/sk.out" \
    "error: expected base64 of a 32-byte Ed25519 seed (the format generate_keys -x exports for new keys), got 64 bytes"
check "...without echoing it" lacks "$WORK/sk.out" "$LONG"

# --- make-appcast.sh -------------------------------------------------------------
note "make-appcast.sh"
# make_app <dir> <name> <version> <public key> <minimum macOS>
make_app() {
    mkdir -p "$1/$2.app/Contents/MacOS" || return 1
    printf '#!/bin/sh\n' > "$1/$2.app/Contents/MacOS/$2"
    cat > "$1/$2.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>$2</string>
    <key>CFBundleShortVersionString</key><string>$3</string>
    <key>CFBundleVersion</key><string>$3</string>
    <key>LSMinimumSystemVersion</key><string>$5</string>
    <key>SUPublicEDKey</key><string>$4</string>
</dict>
</plist>
PLIST
}
Z="$WORK/zips"; mkdir -p "$Z"
make_app "$Z/one" AnywayConnect 1.0.5 "$K1PUB" 14.0
(cd "$Z/one" && zip -qry "$Z/good.zip" AnywayConnect.app)
# The shape `ditto -c -k --sequesterRsrc` produces for files with extended attributes.
mkdir -p "$Z/one/__MACOSX/AnywayConnect.app/Contents"
printf 'AppleDouble' > "$Z/one/__MACOSX/AnywayConnect.app/Contents/._Info.plist"
(cd "$Z/one" && zip -qry "$Z/macosx.zip" AnywayConnect.app __MACOSX)
make_app "$Z/two" A 1.0.5 "$K1PUB" 14.0
make_app "$Z/two" B 1.0.5 "$K1PUB" 14.0
(cd "$Z/two" && zip -qry "$Z/two-apps.zip" A.app B.app)
mkdir -p "$Z/extra"; cp -R "$Z/one/AnywayConnect.app" "$Z/extra/"; printf 'hi\n' > "$Z/extra/README.txt"
(cd "$Z/extra" && zip -qry "$Z/extra.zip" AnywayConnect.app README.txt)
(cd "$Z/one" && zip -qry "$Z/only-macosx.zip" __MACOSX)
# An empty zip is just its end-of-central-directory record.
printf 'PK\005\006\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000' > "$Z/empty.zip"
make_app "$Z/wide" AnywayConnect 1.0.5 "$K1PUB" 14
(cd "$Z/wide" && zip -qry "$Z/minos14.zip" AnywayConnect.app)

URL=https://github.com/kairyu/anyway-connect/releases/download/v1.0.5/AnywayConnect-v1.0.5.zip
appcast() { # <key> <zip> <version> <url> <out>
    env SPARKLE_TREE="$SPARKLE_TREE" SPARKLE_ED_PRIVATE_KEY="$1" \
        sh "$ROOT/scripts/make-appcast.sh" --zip "$2" --version "$3" --url "$4" --out "$5" > "$WORK/mk.out" 2>&1
}
xp() { xmllint --xpath "$1" "$2" 2>/dev/null; }
# verifies <key> <file> [signature]: sign_update's check, with the key on stdin.
verifies() { printf '%s' "$1" | "$SIGN" --verify --ed-key-file - "$2" ${3:+"$3"} >/dev/null 2>&1; }
rejects() { ! verifies "$@"; }
accepted() { # <description> <zip> <url> <expected minimum macOS>
    _out="$WORK/accepted.xml"
    if ! appcast "$K1" "$2" 1.0.5 "$3" "$_out"; then bad "$1: refused ($(cat "$WORK/mk.out"))"; return; fi
    check "$1: well-formed XML" xmllint --noout "$_out"
    _sig=$(xp 'string(//enclosure/@*[local-name()="edSignature"])' "$_out")
    check "$1: enclosure has sparkle:edSignature" test -n "$_sig"
    check "$1: length equals the file size" \
        test "$(xp 'string(//enclosure/@length)' "$_out")" = "$(stat -f %z "$2")"
    check "$1: sparkle:version 1.0.5" test "$(xp 'string(//*[local-name()="version"])' "$_out")" = 1.0.5
    check "$1: sparkle:shortVersionString 1.0.5" \
        test "$(xp 'string(//*[local-name()="shortVersionString"])' "$_out")" = 1.0.5
    check "$1: sparkle:minimumSystemVersion $4" \
        test "$(xp 'string(//*[local-name()="minimumSystemVersion"])' "$_out")" = "$4"
    check "$1: exactly one item" test "$(xp 'count(//item)' "$_out")" = 1
    check "$1: no pubDate" lacks "$_out" "pubDate"
    check "$1: enclosure URL" test "$(xp 'string(//enclosure/@url)' "$_out")" = "$3"
    check "$1: feed signature verifies" verifies "$K1" "$_out"
    check "$1: archive signature verifies" verifies "$K1" "$2" "$_sig"
    check "$1: the feed does not verify under another key" rejects "$K2" "$_out"
}
accepted "plain zip" "$Z/good.zip" "$URL" 14.0.0
check "plain zip: links to the release page" \
    test "$(xp 'string(//item/link)' "$WORK/accepted.xml")" = https://github.com/kairyu/anyway-connect/releases/tag/v1.0.5
accepted "zip with __MACOSX/ entries" "$Z/macosx.zip" "$URL" 14.0.0
accepted "one-part LSMinimumSystemVersion" "$Z/minos14.zip" "$URL" 14.0.0
accepted "local test-host URL" "$Z/good.zip" http://127.0.0.1:8743/AnywayConnect-v1.0.5.zip 14.0.0
check "local test-host URL: no release-page link" test "$(xp 'count(//item/link)' "$WORK/accepted.xml")" = 0

appcast "$K1" "$Z/good.zip" 1.0.5 "$URL" "$WORK/run1.xml" &&
    appcast "$K1" "$Z/good.zip" 1.0.5 "$URL" "$WORK/run2.xml"
check "two runs produce byte-identical appcasts" cmp -s "$WORK/run1.xml" "$WORK/run2.xml"

refused() { # <description> <expected message> <key> <zip> <version> <url>
    _out="$WORK/refused.xml"
    printf 'stale\n' > "$_out"
    if appcast "$3" "$4" "$5" "$6" "$_out"; then bad "$1: accepted"; return; fi
    ok
    check "$1: says why" contains "$WORK/mk.out" "$2"
    check "$1: leaves no --out file" test ! -e "$_out"
    if [ -n "$3" ]; then check "$1: does not echo the key" lacks "$WORK/mk.out" "$3"; fi
}
refused "rc version" "refusing to publish a prerelease or malformed version" "$K1" "$Z/good.zip" 1.0.5-rc.1 "$URL"
refused "malformed version" "refusing to publish a prerelease or malformed version" "$K1" "$Z/good.zip" 1.0.5. "$URL"
refused "missing key" "SPARKLE_ED_PRIVATE_KEY is empty" "" "$Z/good.zip" 1.0.5 "$URL"
refused "mismatched key" "SPARKLE_ED_PRIVATE_KEY does not match the SUPublicEDKey in the released app" \
    "$K2" "$Z/good.zip" 1.0.5 "$URL"
refused "two apps" "exactly one top-level .app" "$K1" "$Z/two-apps.zip" 1.0.5 "$URL"
refused "an extra top-level entry" "exactly one top-level .app" "$K1" "$Z/extra.zip" 1.0.5 "$URL"
refused "empty zip" "exactly one top-level .app" "$K1" "$Z/empty.zip" 1.0.5 "$URL"
refused "only __MACOSX/ entries" "exactly one top-level .app" "$K1" "$Z/only-macosx.zip" 1.0.5 "$URL"
refused "version mismatch" "is not version 1.0.6" "$K1" "$Z/good.zip" 1.0.6 "$URL"
refused "plain http URL" "enclosure URL must be https" "$K1" "$Z/good.zip" 1.0.5 http://example.com/x.zip
refused "missing zip" "--zip must name an existing file" "$K1" "$Z/nope.zip" 1.0.5 "$URL"

# --- publish-appcast.sh against the stub gh --------------------------------------
note "publish-appcast.sh"
S="$WORK/state"
REL="$WORK/release"; mkdir -p "$REL"
cp "$Z/good.zip" "$REL/AnywayConnect-v1.0.5.zip"
(cd "$REL" && shasum -a 256 AnywayConnect-v1.0.5.zip > AnywayConnect-v1.0.5.zip.sha256)
printf 'cask "anyway-connect" do\nend\n' > "$REL/anyway-connect.rb"
# setup <latest tag or ''>: one release v1.0.5, published as a prerelease with the
# release job's three assets.
setup() {
    rm -rf "$S"; mkdir -p "$S/assets"
    echo v1.0.5 > "$S/tag"; : > "$S/exists"
    echo false > "$S/draft"; echo true > "$S/prerelease"
    printf '%s\n' "$1" > "$S/latest"
    cp "$REL"/* "$S/assets/"
}
publish() { # [version]; key from $PUBKEY (default K1)
    : > "$WORK/gho"; : > "$WORK/ghs"; rm -f "$WORK/copy.xml"
    env GH="$WORK/bin/gh" GH_STATE="$S" GH_REPO=kairyu/anyway-connect SPARKLE_TREE="$SPARKLE_TREE" \
        SPARKLE_ED_PRIVATE_KEY="${PUBKEY-$K1}" GITHUB_OUTPUT="$WORK/gho" GITHUB_STEP_SUMMARY="$WORK/ghs" \
        APPCAST_COPY="$WORK/copy.xml" sh "$ROOT/scripts/publish-appcast.sh" "${1:-1.0.5}" > "$WORK/pub.out" 2>&1
    rc=$?
}
mutations() {
    grep -E '^release (upload|edit) ' "$S/calls" 2>/dev/null | sed 's# [^ ]*/appcast\.xml# appcast.xml#' | tr '\n' ';'
}
UP='release upload v1.0.5 appcast.xml;'
UPC='release upload v1.0.5 appcast.xml --clobber;'
ED='release edit v1.0.5 --prerelease=false --latest;'
expect() { # <description> <exit> <mutating calls> <outcome or ''>
    printf '  %s: exit %s, mutating calls [%s], %s\n' "$1" "$rc" "$(mutations)" \
        "$(grep '^outcome=' "$WORK/gho" 2>/dev/null || echo 'no outcome')"
    if [ "$rc" != "$2" ]; then bad "$1: exit $rc, expected $2 ($(cat "$WORK/pub.out"))"; return; fi
    ok
    check "$1: mutating calls [$3]" test "$(mutations)" = "$3"
    if [ -n "$4" ]; then
        check "$1: outcome=$4" contains "$WORK/gho" "outcome=$4"
    else
        check "$1: no outcome" lacks "$WORK/gho" "outcome="
    fi
}
state_is() { # <latest> <prerelease>
    [ "$(cat "$S/latest")" = "$1" ] && [ "$(cat "$S/prerelease")" = "$2" ]
}

setup v1.0.4; publish
expect "fresh prerelease" 0 "$UP$ED" published
check "fresh prerelease: appcast_uploaded=yes" contains "$WORK/gho" "appcast_uploaded=yes"
check "fresh prerelease: promoted=yes" contains "$WORK/gho" "promoted=yes"
check "fresh prerelease: now Latest and not a prerelease" state_is v1.0.5 false
check "fresh prerelease: the uploaded appcast is the kept copy" cmp -s "$S/assets/appcast.xml" "$WORK/copy.xml"
check "fresh prerelease: the uploaded appcast verifies" verifies "$K1" "$S/assets/appcast.xml"
check "fresh prerelease: enclosure points at the release asset" \
    test "$(xp 'string(//enclosure/@url)' "$S/assets/appcast.xml")" = "$URL"
check "fresh prerelease: step summary written" contains "$WORK/ghs" "In-app updates: published"

: > "$S/calls"; publish
expect "re-run after success (or after a failed tap push)" 0 "" already-published
check "re-run after success: promoted=yes" contains "$WORK/gho" "promoted=yes"

echo true > "$S/prerelease"; echo v1.0.4 > "$S/latest"; : > "$S/calls"; publish
expect "appcast uploaded, promotion failed" 0 "$ED" published
check "appcast uploaded, promotion failed: now Latest" state_is v1.0.5 false

setup v1.0.6; publish
expect "a newer release is Latest" 0 "" superseded
check "superseded: Latest unchanged" state_is v1.0.6 true
check "superseded: nothing downloaded" lacks "$S/calls" "release download"

setup v1.0.10; publish
expect "a newer release is Latest (1.0.10 > 1.0.5, numerically)" 0 "" superseded

setup v1.0.4; printf 'different\n' > "$S/assets/appcast.xml"; publish
expect "a differing appcast is already attached" 0 "$UPC$ED" published
check "differing appcast: replaced" cmp -s "$S/assets/appcast.xml" "$WORK/copy.xml"

setup ""; publish
expect "no Latest release yet (404)" 0 "$UP$ED" published

setup v1.0.4; rm -f "$S/exists"; publish
expect "release missing" 1 "" ""

setup v1.0.4; echo true > "$S/draft"; publish
expect "draft release" 1 "" ""
check "draft release: says so" contains "$WORK/pub.out" "is a draft release"

setup v1.0.4; : > "$S/api_error"; publish
expect "Latest cannot be read (API error)" 1 "" ""

setup v1.0.4; printf 'x' >> "$S/assets/AnywayConnect-v1.0.5.zip"; publish
expect "zip does not match its .sha256" 1 "" ""

setup v1.0.4; : > "$S/edit_noop"; publish
expect "Latest did not move after the edit" 1 "$UP$ED" ""
check "Latest did not move: appcast_uploaded=yes recorded" contains "$WORK/gho" "appcast_uploaded=yes"
check "Latest did not move: promoted not recorded" lacks "$WORK/gho" "promoted="

setup v1.0.4; PUBKEY=$K2; publish; unset PUBKEY
expect "key does not match the app" 1 "" ""

setup v1.0.4; PUBKEY=; publish; unset PUBKEY
expect "empty SPARKLE_ED_PRIVATE_KEY" 1 "" ""
check "empty key: 'Appcast not signed' error" contains "$WORK/pub.out" "::error title=Appcast not signed::"
check "empty key: no gh call at all" test ! -s "$S/calls"

setup v1.0.4; publish 1.0.5-rc.1
expect "rc version" 1 "" ""
check "rc version: no gh call at all" test ! -s "$S/calls"

# --- sparkle_version_gt ----------------------------------------------------------
note "sparkle_version_gt"
gt() { # <a> <b> <expected status>
    sparkle_version_gt "$1" "$2" 2>/dev/null
    check "sparkle_version_gt '$1' '$2' -> $3" test $? = "$3"
}
gt 1.0.10 1.0.9 0
gt 1.0.4 1.0.4 1
gt 1.0.4 1.0.5 1
gt 1.1 1.0.9 0
gt 1.0 1.0.0 1
gt 1.0.0.1 1.0 0
gt 2 10 1
gt 10 9.99.99 0
gt 1.0.5-rc.1 1.0.4 2
gt 1.0.5 "" 2

printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
