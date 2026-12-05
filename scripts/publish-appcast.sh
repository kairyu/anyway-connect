#!/bin/sh
#
# publish-appcast.sh <version>
#
# The approval-gated half of a release's in-app update: sign the appcast for v<version>,
# attach it to the release, and make that release GitHub's Latest, which is what moves
# every installed copy's feed (…/releases/latest/download/appcast.xml) to it.
#
# Until this runs, the release job has left v<version> as a prerelease: Latest, and so
# the feed, still point at the previous release, whose own appcast offers the previous
# version. A rejected or expired approval therefore reaches nobody, and the feed is
# never a 404.
#
# Environment:
#   GH_REPO                 owner/repo (required; gh runs outside a checkout)
#   SPARKLE_TREE            extracted pinned Sparkle tree with bin/sign_update (required)
#   SPARKLE_ED_PRIVATE_KEY  base64 of the 32-byte Ed25519 seed (required)
#   GH                      gh binary (default gh; the test suite passes a recording stub)
#   APPCAST_COPY            optional path to keep a copy of the published appcast, for
#                           the workflow's live-feed check
#   GITHUB_OUTPUT, GITHUB_STEP_SUMMARY  written to when set
#
# Every step is safe to re-run, because a failed publish-tap job is retried by
# re-running it. Outputs are written as soon as each fact is true, so a failure summary
# can say how far a failed run got:
#   appcast_uploaded=yes  the release carries exactly this appcast
#   promoted=yes          the release is non-prerelease and Latest
#   outcome=published | already-published | superseded
set -eu
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/sparkle.sh
. "$DIR/sparkle.sh"
GH="${GH:-gh}"

die() { echo "error: $1" >&2; exit 1; }
output() {
    if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s\n' "$1" >> "$GITHUB_OUTPUT"; fi
}
summary() {
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"; fi
}

# 1. Inputs, all before the first gh call.
V="${1:-}"
sparkle_version_is_release "$V" \
    || die "refusing to publish a prerelease or malformed version: '$V'"
TAG="v$V"
[ -n "${GH_REPO:-}" ] || die "GH_REPO must be set (owner/repo)"
[ -n "${SPARKLE_TREE:-}" ] || die "SPARKLE_TREE must point at an extracted Sparkle tree"
if [ -z "${SPARKLE_ED_PRIVATE_KEY:-}" ]; then
    echo "::error title=Appcast not signed::SPARKLE_ED_PRIVATE_KEY is empty in this job although the repository variable SPARKLE_SIGNING_CONFIGURED is true. Store the private key as the secret SPARKLE_ED_PRIVATE_KEY (environment homebrew-tap) and re-run this job. $TAG is still a prerelease: no appcast was published and the Homebrew tap was not touched."
    exit 1
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/anyway-publish.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# 2. The release must exist and be published (a draft has no public assets).
FLAGS=$("$GH" release view "$TAG" --json isDraft,isPrerelease --jq '"\(.isDraft) \(.isPrerelease)"') \
    || die "could not read release $TAG"
case "$FLAGS" in
    "false true")  PRERELEASE=true ;;
    "false false") PRERELEASE=false ;;
    "true "*)      die "$TAG is a draft release; refusing to publish its appcast" ;;
    *)             die "unexpected answer about $TAG: $FLAGS" ;;
esac
ASSETS=$("$GH" release view "$TAG" --json assets --jq '.assets[].name') \
    || die "could not list the assets of $TAG"

# 3. Never move Latest backwards. A 404 means there is no Latest release yet.
latest() {
    if _l=$("$GH" api "repos/$GH_REPO/releases/latest" --jq .tag_name 2>"$WORK/latest.err"); then
        printf '%s\n' "$_l"
    elif grep -q 'HTTP 404' "$WORK/latest.err"; then
        printf '\n'
    else
        cat "$WORK/latest.err" >&2
        return 1
    fi
}
LATEST=$(latest) || die "could not read the current Latest release"
if [ -n "$LATEST" ] && [ "$LATEST" != "$TAG" ]; then
    _rc=0
    sparkle_version_gt "${LATEST#v}" "$V" || _rc=$?
    case "$_rc" in
        0)
            echo "::notice title=Superseded::$LATEST is already Latest and is newer than $TAG. Nothing was changed: this is a re-run of an older release, and promoting it would move every installed copy's feed backwards."
            output "outcome=superseded"
            summary "**In-app updates: superseded.** \`$LATEST\` is already Latest and newer than \`$TAG\`, so nothing was changed and the Homebrew tap is left alone."
            exit 0 ;;
        1) ;;
        *) die "the current Latest release has a malformed tag: '$LATEST'" ;;
    esac
fi

# 4. The zip the release job notarized, checked against its own published hash.
ZIP="AnywayConnect-$TAG.zip"
mkdir "$WORK/dl"
"$GH" release download "$TAG" --pattern "$ZIP" --pattern "$ZIP.sha256" --dir "$WORK/dl" \
    || die "could not download $ZIP from $TAG"
(cd "$WORK/dl" && shasum -a 256 -c "$ZIP.sha256" >/dev/null) \
    || die "$ZIP does not match $ZIP.sha256 on the release"

# 5. The appcast, signed and self-checked.
URL="https://github.com/$GH_REPO/releases/download/$TAG/$ZIP"
sh "$DIR/make-appcast.sh" --zip "$WORK/dl/$ZIP" --version "$V" --url "$URL" --out "$WORK/appcast.xml" \
    || die "could not make the appcast"

# 6. Upload unless the release already carries these exact bytes. After any upload,
# read the asset back, which catches a truncated upload.
CHANGED=no
if printf '%s\n' "$ASSETS" | grep -qx 'appcast.xml'; then
    mkdir "$WORK/existing"
    "$GH" release download "$TAG" --pattern appcast.xml --dir "$WORK/existing" \
        || die "could not download the existing appcast.xml of $TAG"
    if cmp -s "$WORK/appcast.xml" "$WORK/existing/appcast.xml"; then
        echo "appcast.xml already published on $TAG"
        UPLOAD=
    else
        echo "appcast.xml on $TAG differs from the one just made; replacing it"
        summary "Replaced a differing \`appcast.xml\` on \`$TAG\`."
        UPLOAD=--clobber
    fi
else
    UPLOAD=new
fi
if [ -n "$UPLOAD" ]; then
    if [ "$UPLOAD" = --clobber ]; then
        "$GH" release upload "$TAG" "$WORK/appcast.xml" --clobber || die "could not upload appcast.xml"
    else
        "$GH" release upload "$TAG" "$WORK/appcast.xml" || die "could not upload appcast.xml"
    fi
    mkdir "$WORK/check"
    "$GH" release download "$TAG" --pattern appcast.xml --dir "$WORK/check" \
        || die "could not read back the uploaded appcast.xml"
    cmp -s "$WORK/appcast.xml" "$WORK/check/appcast.xml" \
        || die "the uploaded appcast.xml differs from the one just made"
    CHANGED=yes
fi
output "appcast_uploaded=yes"
if [ -n "${APPCAST_COPY:-}" ]; then cp "$WORK/appcast.xml" "$APPCAST_COPY"; fi

# 7. Promote: the one place in the release pipeline that moves Latest.
if [ "$PRERELEASE" = false ] && [ "$LATEST" = "$TAG" ]; then
    echo "$TAG is already the Latest release"
else
    "$GH" release edit "$TAG" --prerelease=false --latest || die "could not make $TAG the Latest release"
    LATEST=$(latest) || die "could not re-read the Latest release"
    [ "$LATEST" = "$TAG" ] || die "$TAG was promoted but Latest is '$LATEST'"
    CHANGED=yes
fi
output "promoted=yes"

# 8.
if [ "$CHANGED" = yes ]; then
    output "outcome=published"
    summary "**In-app updates: published.** \`$TAG\` carries its signed \`appcast.xml\` and is now Latest, so installed copies are offered it."
else
    output "outcome=already-published"
    summary "**In-app updates: already published.** \`$TAG\` already carried this exact \`appcast.xml\` and was already Latest; nothing changed."
fi
echo "published the appcast for $TAG"
