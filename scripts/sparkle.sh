# shellcheck shell=sh
#
# Everything Sparkle-specific in the build, in one sourced POSIX library, so that
# build-app.sh, verify-bundle.sh, the release job, the committed tests and the local
# end-to-end host all run the same code against the same pin.
#
#   . scripts/sparkle.sh
#
# Sourcing only defines things; nothing runs. Every function prints its failures to
# stderr and returns non-zero rather than exiting, so it behaves the same under
# `set -e`, inside `$(…)` and on the left of `||` — where `set -e` is switched off and
# an unchecked failure would otherwise sail through. That is why every command below
# has its own status check. Locals are prefixed `_sp_` because POSIX sh has no `local`
# and these run in the caller's shell.

# --- The pin ----------------------------------------------------------------
# Assigned unconditionally, with no environment override: what the build trusts, and
# where the shipped app looks for updates, change only through a reviewed commit.
#
# The SHA-256 is of the release archive itself, computed locally and identical to the
# digest GitHub reports for the asset. A framework that runs inside the app and
# installs code on the user's machine is not something to take from whatever the URL
# happens to serve today.
SPARKLE_VERSION=2.10.1
SPARKLE_SHA256=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
# "latest" is whichever release GitHub currently marks Latest, so the feed moves to a
# new version exactly when that version is promoted. An https constant: the shipped
# app never fetches its feed over plain http.
SPARKLE_FEED_URL=https://github.com/kairyu/anyway-connect/releases/latest/download/appcast.xml
# Relative to the repository root, which is where every caller runs from.
SPARKLE_KEY_FILE=config/sparkle-public-ed-key.txt

_sparkle_sha256() {
    shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
}

# Prints the path of a cached archive that matches the pin, downloading it if needed.
#
# Cached outside the repository so every worktree shares one 16 MB download. Only the
# archive is cached, never an extracted tree, and it is re-hashed on every use, so a
# cache that was tampered with — or truncated by a full disk — cannot reach a build. A
# cached copy that does not match is replaced once; a fresh download that does not
# match is fatal, because downloading the same wrong bytes again proves nothing.
_sparkle_archive() {
    _sp_cache="${ANYWAY_BUILD_CACHE:-$HOME/Library/Caches/anyway-connect-build}"
    _sp_archive="$_sp_cache/Sparkle-${SPARKLE_VERSION}.tar.xz"
    if [ -f "$_sp_archive" ]; then
        if [ "$(_sparkle_sha256 "$_sp_archive")" = "$SPARKLE_SHA256" ]; then
            printf '%s\n' "$_sp_archive"
            return 0
        fi
        echo "  cached Sparkle archive did not match its pin; downloading again" >&2
        rm -f "$_sp_archive" || {
            echo "error: could not remove the mismatched cache $_sp_archive" >&2
            return 1
        }
    fi
    mkdir -p "$_sp_cache" || {
        echo "error: could not create the build cache $_sp_cache" >&2
        return 1
    }
    _sp_part="$_sp_archive.part.$$"
    echo "  downloading Sparkle ${SPARKLE_VERSION}" >&2
    # -L because GitHub redirects release downloads to its asset host, and
    # --proto-redir so that redirect cannot downgrade to plain http.
    if ! curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' --tlsv1.2 \
            -o "$_sp_part" "$SPARKLE_URL"; then
        rm -f "$_sp_part"
        echo "error: could not download Sparkle ${SPARKLE_VERSION} from ${SPARKLE_URL}" >&2
        return 1
    fi
    _sp_got=$(_sparkle_sha256 "$_sp_part")
    if [ "$_sp_got" != "$SPARKLE_SHA256" ]; then
        rm -f "$_sp_part"
        echo "error: Sparkle archive SHA-256 mismatch: expected ${SPARKLE_SHA256}, got ${_sp_got:-nothing}. Refusing to build with an unverified framework." >&2
        return 1
    fi
    mv -f "$_sp_part" "$_sp_archive" || {
        rm -f "$_sp_part"
        echo "error: could not move the Sparkle archive into $_sp_cache" >&2
        return 1
    }
    printf '%s\n' "$_sp_archive"
}

# Prints the path of a freshly extracted, verified Sparkle tree (Sparkle.framework,
# bin/sign_update, …) in a new temporary directory. The caller owns it from then on
# and removes it; on any failure this function removes it itself. No trap, because
# this runs inside `$(…)`, where a subshell trap would be easy to get wrong.
sparkle_fetch() {
    _sp_archive=$(_sparkle_archive) || return 1
    _sp_tmp=$(mktemp -d "${TMPDIR:-/tmp}/anyway-sparkle.XXXXXX") || {
        echo "error: could not create a temporary directory for Sparkle" >&2
        return 1
    }
    tar -xJf "$_sp_archive" -C "$_sp_tmp" || {
        rm -rf "$_sp_tmp"
        echo "error: could not extract $_sp_archive" >&2
        return 1
    }
    [ -d "$_sp_tmp/Sparkle.framework" ] || {
        rm -rf "$_sp_tmp"
        echo "error: the Sparkle ${SPARKLE_VERSION} archive has no Sparkle.framework" >&2
        return 1
    }
    printf '%s\n' "$_sp_tmp"
}

# The same verified tree, at a fixed path that outlives one script: the release job's
# sign_update, and harnesses that link against the framework. Replaces a previous
# Sparkle tree at that path, and refuses to replace anything else.
sparkle_extract_to() {
    _sp_dest="${1:-}"
    if [ -z "$_sp_dest" ]; then
        echo "error: sparkle_extract_to needs a directory" >&2
        return 1
    fi
    if [ -e "$_sp_dest" ] && [ ! -d "$_sp_dest/Sparkle.framework" ] &&
       [ -n "$(ls -A "$_sp_dest" 2>/dev/null)" ]; then
        echo "error: refusing to replace $_sp_dest: it is not empty and is not a Sparkle tree" >&2
        return 1
    fi
    _sp_tree=$(sparkle_fetch) || return 1
    rm -rf "$_sp_dest" && mkdir -p "$(dirname "$_sp_dest")" && mv "$_sp_tree" "$_sp_dest" || {
        rm -rf "$_sp_tree"
        echo "error: could not move the Sparkle tree to $_sp_dest" >&2
        return 1
    }
}

# Copy the framework into <app>/Contents/Frameworks, without its XPC services.
#
# Sparkle's XPC services exist for sandboxed apps; its sandboxing guide says an app
# that is not sandboxed may remove them, and that SUEnableInstallerLauncherService must
# not be enabled for one. This app is not sandboxed. Autoupdate and Updater.app stay:
# they are the installer and its progress window. ditto, not cp, because the
# framework's symlinks are part of what its signature covers.
sparkle_embed() {
    _sp_app="${1:?sparkle_embed needs an app}"
    _sp_src="${2:?sparkle_embed needs a Sparkle tree}"
    _sp_fw="$_sp_app/Contents/Frameworks/Sparkle.framework"
    echo "  embedding Sparkle.framework ${SPARKLE_VERSION}"
    mkdir -p "$_sp_app/Contents/Frameworks" &&
        rm -rf "$_sp_fw" &&
        ditto "$_sp_src/Sparkle.framework" "$_sp_fw" || {
        echo "error: could not copy Sparkle.framework into $_sp_app" >&2
        return 1
    }
    rm -rf "$_sp_fw/Versions/B/XPCServices" "$_sp_fw/XPCServices" || {
        echo "error: could not remove Sparkle's XPC services" >&2
        return 1
    }
    for _sp_p in Versions/B/Sparkle Versions/B/Autoupdate Versions/B/Updater.app; do
        [ -e "$_sp_fw/$_sp_p" ] || {
            echo "error: embedded Sparkle.framework has no $_sp_p" >&2
            return 1
        }
    done
}

# Re-sign the embedded framework inside-out with the app's identity: Autoupdate, then
# Updater.app, then the framework — Sparkle's documented order with the two XPC lines
# dropped. No --deep (Sparkle's guide asks for it not to be added: it would re-sign
# nested code with the wrong options), and no --preserve-metadata, so Autoupdate's
# shipped ad-hoc application-identifier entitlement is dropped exactly as Sparkle's own
# commands do. Unlike the helper and app signing lines in build-app.sh, each status is
# checked here: a framework the app loads at launch must not be left half-signed.
# The identity "-" means ad-hoc to codesign.
sparkle_sign() {
    _sp_fw="${1:?sparkle_sign needs an app}/Contents/Frameworks/Sparkle.framework"
    _sp_id="${2:?sparkle_sign needs a signing identity}"
    echo "  signing Sparkle.framework"
    for _sp_p in "$_sp_fw/Versions/B/Autoupdate" "$_sp_fw/Versions/B/Updater.app" "$_sp_fw"; do
        _sp_out=$(codesign --force --timestamp --options runtime --sign "$_sp_id" "$_sp_p" 2>&1) || {
            printf '%s\n' "$_sp_out" >&2
            echo "error: codesign failed on $_sp_p" >&2
            return 1
        }
    done
}

# The Info.plist keys, as lines for a plist <dict>.
#
# Checks are on by default (the daily check needs no first-run permission prompt), and
# SUAllowsAutomaticUpdates=false removes "automatically download and install" from
# Sparkle's UI altogether, so nothing is ever installed without the user saying so.
# The archive is validated before it is extracted, and the feed itself must carry an
# EdDSA signature, so a tampered appcast is rejected as well as a tampered zip.
sparkle_plist_keys() {
    cat <<KEYS
    <key>SUFeedURL</key><string>${1:?sparkle_plist_keys needs a feed URL}</string>
    <key>SUPublicEDKey</key><string>${2:?sparkle_plist_keys needs a public key}</string>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUAllowsAutomaticUpdates</key><false/>
    <key>SUAutomaticallyUpdate</key><false/>
    <key>SUVerifyUpdateBeforeExtraction</key><true/>
    <key>SURequireSignedFeed</key><true/>
KEYS
}

# The committed public key: the first line of the key file that is neither a comment
# nor blank, trimmed.
sparkle_public_key() {
    _sp_key=
    [ -f "$SPARKLE_KEY_FILE" ] &&
        _sp_key=$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$SPARKLE_KEY_FILE" |
                  grep -v -e '^#' -e '^$' | head -n 1)
    if [ -z "$_sp_key" ]; then
        echo "error: $SPARKLE_KEY_FILE is missing or empty" >&2
        return 1
    fi
    printf '%s\n' "$_sp_key"
}

# 0 when the key is base64 of exactly 32 bytes, the size of an Ed25519 public key.
# That regex is the only canonical spelling of 32 bytes: 42 free characters, a 43rd
# whose low two bits are zero, and one "=". Pure text, so it gives the same answer on
# the Linux gate runner as on macOS, and the placeholder can never pass it.
sparkle_key_is_real() {
    _sp_k="${1:-}"
    [ "${#_sp_k}" -eq 44 ] &&
        printf '%s\n' "$_sp_k" | grep -Eq '^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$'
}

# 0 when the version is plain dotted integers and not all zeros: a release build.
# 1.0.1-dev, 1.0.5-rc.40, 0.0.0-pr12.34 and the 0.0.0 of a build with no tag are not.
sparkle_version_is_release() {
    _sparkle_is_dotted "${1:-}" || return 1
    case "$1" in *[1-9]*) return 0 ;; esac
    return 1
}

# ^[0-9]+(\.[0-9]+)*$ in pure shell, so a value with an embedded newline cannot pass
# by having one good line.
_sparkle_is_dotted() {
    case "$1" in
        "" | *[!0-9.]* | .* | *. | *..*) return 1 ;;
    esac
    return 0
}

# 0 when dotted version a is strictly greater than b, numerically per component
# (1.0.10 > 1.0.9; missing components count as 0). 1 otherwise, and 2 when either is
# not plain dotted integers, so a malformed value never compares as "newer".
sparkle_version_gt() {
    for _sp_v in "${1:-}" "${2:-}"; do
        _sparkle_is_dotted "$_sp_v" || {
            echo "error: '$_sp_v' is not a dotted version" >&2
            return 2
        }
    done
    awk -v a="$1" -v b="$2" 'BEGIN {
        na = split(a, x, "."); nb = split(b, y, ".")
        n = (na > nb) ? na : nb
        for (i = 1; i <= n; i++) {
            xi = (i <= na) ? x[i] + 0 : 0
            yi = (i <= nb) ? y[i] + 0 : 0
            if (xi > yi) exit 0
            if (xi < yi) exit 1
        }
        exit 1
    }'
}
