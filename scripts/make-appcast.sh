#!/bin/sh
#
# make-appcast.sh --zip <path> --version <v> --url <enclosure URL> --out <appcast.xml>
#
# Writes a signed Sparkle appcast with exactly one item: the release in <zip>.
#
# Environment:
#   SPARKLE_ED_PRIVATE_KEY  base64 of the 32-byte Ed25519 seed (required)
#   SPARKLE_TREE            an extracted, pinned Sparkle tree: bin/sign_update (required;
#                           sparkle_fetch or sparkle_extract_to in scripts/sparkle.sh)
#
# Used by the approval-gated publish-tap job (through publish-appcast.sh) and by the
# local end-to-end host. It refuses anything an installed copy should never be offered:
# a prerelease or malformed version, a zip whose app disagrees with that version, a
# private key that does not match the app's SUPublicEDKey, a URL that is not https
# (http://127.0.0.1 is allowed for the local end-to-end host only). On any failure the
# --out file is deleted, so a half-written feed can never be uploaded.
#
# The key reaches sign_update only on stdin (`--ed-key-file -`), never in argv, a file
# or a log. Without --ed-key-file, sign_update reads the login keychain instead.
#
# The output is reproducible: Ed25519 signatures are deterministic and the XML has no
# pubDate or other timestamp, so a re-run of the release job produces the same bytes
# and publish-appcast.sh can tell "already published" from "changed".
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/sparkle.sh
. "$DIR/sparkle.sh"

usage() {
    echo "usage: make-appcast.sh --zip <path> --version <v> --url <url> --out <appcast.xml>" >&2
    exit 2
}
ZIP='' VERSION='' URL='' OUT=''
while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || usage
    case "$1" in
        --zip)     ZIP="$2" ;;
        --version) VERSION="$2" ;;
        --url)     URL="$2" ;;
        --out)     OUT="$2" ;;
        *) echo "error: unknown argument: $1" >&2; usage ;;
    esac
    shift 2
done
[ -n "$OUT" ] || usage

WORK=
cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }
trap cleanup EXIT
die() {
    rm -f "$OUT"
    echo "error: $1" >&2
    exit 1
}
# Remove any previous output now, so even an early refusal cannot leave a stale feed.
rm -f "$OUT"

[ -n "$ZIP" ] && [ -f "$ZIP" ] || die "--zip must name an existing file"
sparkle_version_is_release "$VERSION" \
    || die "refusing to publish a prerelease or malformed version into the appcast: '$VERSION'"
case "$URL" in
    https://*) ;;
    http://127.0.0.1:[0-9]*/*)
        _port=${URL#http://127.0.0.1:}; _port=${_port%%/*}
        case "$_port" in *[!0-9]*) die "enclosure URL has a malformed port: $URL" ;; esac ;;
    *) die "enclosure URL must be https (or http://127.0.0.1:<port>/ for the local test host): $URL" ;;
esac
# The URL is printed into XML, so it may only contain characters that need no escaping.
case "$URL" in
    *[!A-Za-z0-9._~:/%+-]*) die "enclosure URL contains characters this script does not allow: $URL" ;;
esac
[ -n "${SPARKLE_ED_PRIVATE_KEY:-}" ] || die "SPARKLE_ED_PRIVATE_KEY is empty"
SIGN="${SPARKLE_TREE:-}/bin/sign_update"
[ -n "${SPARKLE_TREE:-}" ] && [ -x "$SIGN" ] \
    || die "SPARKLE_TREE must point at an extracted Sparkle ${SPARKLE_VERSION} tree with bin/sign_update"
KEY="$SPARKLE_ED_PRIVATE_KEY"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/anyway-appcast.XXXXXX") || die "could not create a temporary directory"

# Exactly one top-level entry, an .app, as Sparkle asks. __MACOSX/ is ignored: that is
# where `ditto -c -k --sequesterRsrc` (what notarize.sh uses) stores extended
# attributes, and Sparkle's `ditto -x -k` folds them back in. `grep -c .` rather than
# `wc -l`, so an empty listing counts as 0 rather than 1.
zipinfo -1 "$ZIP" > "$WORK/listing" 2>/dev/null || : > "$WORK/listing"
tops=$(grep -v '^__MACOSX/' "$WORK/listing" | cut -d/ -f1 | sort -u)
if [ "$(printf '%s\n' "$tops" | grep -c .)" != 1 ]; then
    die "zip must contain exactly one top-level .app (ignoring __MACOSX/), found: $(printf '%s' "$tops" | tr '\n' ' ')"
fi
case "$tops" in
    *.app) ;;
    *) die "zip must contain exactly one top-level .app (ignoring __MACOSX/), found: $tops" ;;
esac
APP_NAME=${tops%.app}
case "$APP_NAME" in
    '' | *[!A-Za-z0-9._-]*) die "unexpected app name in the zip: $tops" ;;
esac

unzip -p "$ZIP" "$tops/Contents/Info.plist" > "$WORK/Info.plist" 2>/dev/null
[ -s "$WORK/Info.plist" ] || die "zip has no $tops/Contents/Info.plist"
plist() { plutil -extract "$1" raw -o - "$WORK/Info.plist" 2>/dev/null; }
BUNDLE_VERSION=$(plist CFBundleVersion) || BUNDLE_VERSION=
SHORT_VERSION=$(plist CFBundleShortVersionString) || SHORT_VERSION=
[ "$BUNDLE_VERSION" = "$VERSION" ] && [ "$SHORT_VERSION" = "$VERSION" ] \
    || die "the app in the zip is not version $VERSION (CFBundleVersion '$BUNDLE_VERSION', CFBundleShortVersionString '$SHORT_VERSION')"

# Sparkle's docs ask for three parts. An installed copy on an older macOS skips the item.
MIN_OS=$(plist LSMinimumSystemVersion) || MIN_OS=
_sparkle_is_dotted "$MIN_OS" || die "the app's LSMinimumSystemVersion is missing or malformed: '$MIN_OS'"
case "$MIN_OS" in
    *.*.*.*) die "the app's LSMinimumSystemVersion has more than three parts: $MIN_OS" ;;
    *.*.*) ;;
    *.*) MIN_OS="$MIN_OS.0" ;;
    *) MIN_OS="$MIN_OS.0.0" ;;
esac

APP_KEY=$(plist SUPublicEDKey) || APP_KEY=
sparkle_key_is_real "$APP_KEY" \
    || die "the app in the zip has no real SUPublicEDKey, so it could never accept this update"
DERIVED=$(printf '%s' "$KEY" | swift "$DIR/sparkle-key.swift" public-key) || die "SPARKLE_ED_PRIVATE_KEY is not usable (see above)"
[ "$DERIVED" = "$APP_KEY" ] || die "SPARKLE_ED_PRIVATE_KEY does not match the SUPublicEDKey in the released app"

SIG=$(printf '%s' "$KEY" | "$SIGN" --ed-key-file - -p "$ZIP") || die "sign_update could not sign $ZIP"
# 64 bytes of signature in canonical base64; anything else is not something to publish.
printf '%s\n' "$SIG" | grep -Eqx '[A-Za-z0-9+/]{86}==' || die "sign_update printed an unexpected signature"
LENGTH=$(stat -f %z "$ZIP") || die "could not read the size of $ZIP"

# A GitHub release asset's page, for Sparkle's "Version History" link. The local test
# host's http URL has no such page, so it gets none.
LINKS=
case "$URL" in
    https://github.com/*/releases/download/v"$VERSION"/*)
        PAGE="${URL%%/releases/download/*}/releases/tag/v$VERSION"
        LINKS=$(printf '      <link>%s</link>\n      <sparkle:fullReleaseNotesLink>%s</sparkle:fullReleaseNotesLink>' "$PAGE" "$PAGE") ;;
esac

# Every value below was validated above: digits and dots, base64, a name of
# [A-Za-z0-9._-], a URL of unreserved characters. Nothing needs escaping.
{
    printf '<?xml version="1.0" encoding="utf-8"?>\n'
    printf '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
    printf '  <channel>\n'
    printf '    <title>%s</title>\n' "$APP_NAME"
    printf '    <item>\n'
    printf '      <title>%s %s</title>\n' "$APP_NAME" "$VERSION"
    [ -z "$LINKS" ] || printf '%s\n' "$LINKS"
    printf '      <sparkle:version>%s</sparkle:version>\n' "$VERSION"
    printf '      <sparkle:shortVersionString>%s</sparkle:shortVersionString>\n' "$VERSION"
    printf '      <sparkle:minimumSystemVersion>%s</sparkle:minimumSystemVersion>\n' "$MIN_OS"
    printf '      <enclosure url="%s" length="%s" type="application/octet-stream" sparkle:edSignature="%s"/>\n' \
        "$URL" "$LENGTH" "$SIG"
    printf '    </item>\n'
    printf '  </channel>\n'
    printf '</rss>\n'
} > "$OUT" || die "could not write $OUT"

# The feed's own signature, embedded as a comment (SURequireSignedFeed).
printf '%s' "$KEY" | "$SIGN" --ed-key-file - "$OUT" >/dev/null || die "sign_update could not sign the appcast"

# Self-checks, so a broken feed is caught here rather than by every installed copy.
xmllint --noout "$OUT" 2>"$WORK/xmllint.err" || die "the appcast is not well-formed XML: $(cat "$WORK/xmllint.err")"
printf '%s' "$KEY" | "$SIGN" --verify --ed-key-file - "$OUT" >/dev/null 2>&1 \
    || die "the appcast's signature does not verify"
printf '%s' "$KEY" | "$SIGN" --verify --ed-key-file - "$ZIP" "$SIG" >/dev/null 2>&1 \
    || die "the archive's signature does not verify"
GOT_LENGTH=$(xmllint --xpath 'string(//enclosure/@length)' "$OUT" 2>/dev/null) || GOT_LENGTH=
[ "$GOT_LENGTH" = "$(stat -f %z "$ZIP")" ] || die "the enclosure length does not match the zip"

echo "appcast: $OUT ($APP_NAME $VERSION, minimum macOS $MIN_OS, $LENGTH bytes)"
