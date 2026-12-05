#!/bin/sh
#
# require-sparkle-keys.sh <tag>
#
# The release gate's refusal to cut a final release that could never update itself.
# Runs in release.yml's `gate` job, before any tag, notarization or release exists, so
# a refusal costs seconds and leaves VERSION unreleased.
#
# Two things must hold for a final (unhyphenated) tag:
#
#   - config/sparkle-public-ed-key.txt holds a real key, not the placeholder. Every
#     copy of this release would bake in that key, and an app whose key is the
#     placeholder has updates turned off for good.
#   - The repository variable SPARKLE_SIGNING_CONFIGURED is exactly "true". That is the
#     owner's assertion that the private key is stored as SPARKLE_ED_PRIVATE_KEY. The
#     gate cannot look at the secret itself: GITHUB_TOKEN has no permission to list
#     secrets, and naming the secret in this job's env would deliver its value to a
#     runner that has not been approved. The hard check is in the approval-gated
#     signing step (publish-appcast.sh, make-appcast.sh).
#
# A hyphenated tag (a release candidate pushed by hand) passes: updates are disabled in
# prereleases, so they need no keys.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
# shellcheck source=scripts/sparkle.sh
. "$ROOT/scripts/sparkle.sh"

TAG="${1:-}"
if [ -z "$TAG" ]; then
    echo "usage: require-sparkle-keys.sh <tag>" >&2
    exit 2
fi
case "$TAG" in
    *-*)
        echo "::notice title=Sparkle keys not required::$TAG is a prerelease. Updates are disabled in prereleases, so the Sparkle signing keys are not required."
        exit 0 ;;
esac

refused=0
KEY=$(sparkle_public_key 2>/dev/null) || KEY=
if ! sparkle_key_is_real "$KEY"; then
    echo "::error title=Release refused::$SPARKLE_KEY_FILE still holds the placeholder, so this release could never update itself. Generate the key pair (see docs/FEATURES.md#in-app-updates), commit the public key to that file, store the private key as the secret SPARKLE_ED_PRIVATE_KEY (environment homebrew-tap), set the repository variable SPARKLE_SIGNING_CONFIGURED to true, and push again. VERSION is still unreleased."
    refused=1
fi
if [ "${SPARKLE_SIGNING_CONFIGURED:-}" != true ]; then
    echo "::error title=Release refused::The repository variable SPARKLE_SIGNING_CONFIGURED is not 'true', so the appcast signing key is not known to be set up. Store the private key as the secret SPARKLE_ED_PRIVATE_KEY (environment homebrew-tap; base64 of the 32-byte private seed), then set SPARKLE_SIGNING_CONFIGURED=true and re-run. VERSION is still unreleased."
    refused=1
fi
[ "$refused" -eq 0 ] || exit 1
echo "Sparkle signing: public key present, SPARKLE_SIGNING_CONFIGURED=true"
