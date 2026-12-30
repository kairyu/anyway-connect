#!/bin/sh
#
# Assert the invariants a built AnywayConnect.app has to satisfy.
#
# Run locally or from CI:  sh scripts/verify-bundle.sh AnywayConnect.app
#
# These are not style checks. Each one stands for a way the bundle has actually been
# wrong, or could silently become wrong, in a manner that only shows up at run time —
# a daemon that cannot be registered, an icon Finder won't draw, or a root-run script
# missing a patch. A build that passes signing can still fail every one of them.
set -u

APP="${1:-AnywayConnect.app}"
fails=0
ok()   { echo "  ok    $1"; }
bad()  { echo "  FAIL  $1" >&2; fails=$((fails + 1)); }
info() { echo "  --    $1"; }

plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null; }

if [ ! -d "$APP" ]; then
    echo "verify-bundle: no bundle at $APP" >&2
    exit 1
fi
echo "Verifying $APP"

INFO="$APP/Contents/Info.plist"
APP_ID=$(plist "$INFO" CFBundleIdentifier)
[ -n "$APP_ID" ] && ok "bundle identifier: $APP_ID" || bad "Info.plist has no CFBundleIdentifier"

# --- Version ----------------------------------------------------------------
# Derived from the git tag at build time, so this is where a broken derivation shows
# up rather than in a shipped bundle that quietly claims 0.0.0.
SHORT=$(plist "$INFO" CFBundleShortVersionString)
BUILDV=$(plist "$INFO" CFBundleVersion)
case "$SHORT" in
    "") bad "Info.plist has no CFBundleShortVersionString" ;;
    # Not a failure on its own: building from a tarball, or from a shallow clone with no
    # tags fetched, legitimately has no version to derive. The release path asserts the
    # real thing through EXPECT_VERSION below.
    0.0.0) info "version is 0.0.0 — built with no tag to derive from (build $BUILDV)" ;;
    *[!0-9.]*) bad "CFBundleShortVersionString '$SHORT' is not dotted integers" ;;
    *) ok "version: $SHORT (build $BUILDV)" ;;
esac
if [ -n "${EXPECT_VERSION:-}" ]; then
    EXPECTED="${EXPECT_VERSION#v}"
    # Two fields, two different promises, and conflating them failed a correct bundle.
    #
    # CFBundleVersion carries the tag verbatim. CFBundleShortVersionString carries only
    # its dotted-numeric part, because Apple expects dotted integers there and
    # build-app.sh strips any SemVer pre-release suffix accordingly. For a final tag
    # like v1.0.0 the two are identical, which is why comparing the short version
    # against the whole tag passed for every release this project ever made — and why
    # v1.0.1-rc.1, the first hyphenated tag, was rejected with "version is 1.0.1 but
    # 1.0.1-rc.1 was expected" while the bundle was in fact exactly right.
    #
    # So assert each against what it actually promises: the full tag in CFBundleVersion,
    # and the tag's dotted prefix in the short version.
    [ "$BUILDV" = "$EXPECTED" ] \
        && ok "build version matches the expected $EXPECTED" \
        || bad "build version is $BUILDV but $EXPECTED was expected"
    EXPECTED_SHORT="${EXPECTED%%-*}"
    [ "$SHORT" = "$EXPECTED_SHORT" ] \
        && ok "version matches the expected $EXPECTED_SHORT" \
        || bad "version is $SHORT but $EXPECTED_SHORT was expected"
fi

# --- Icon -------------------------------------------------------------------
# An Info.plist naming an icon that isn't there gets the same blank page as no icon
# at all, so the promise and the file are checked together.
ICON_NAME=$(plist "$INFO" CFBundleIconFile)
if [ -z "$ICON_NAME" ]; then
    bad "Info.plist has no CFBundleIconFile — Finder will show a blank icon"
else
    ICNS="$APP/Contents/Resources/${ICON_NAME%.icns}.icns"
    if [ -s "$ICNS" ]; then
        ok "icon present: ${ICNS#$APP/}"
        # Round-trips the .icns back to an iconset to count what is really inside it.
        # A file that exists but holds one size would pass a mere existence check and
        # still look wrong everywhere but the Dock.
        ICON_TMP=$(mktemp -d)
        if iconutil -c iconset "$ICNS" -o "$ICON_TMP/out.iconset" >/dev/null 2>&1; then
            n=$(find "$ICON_TMP/out.iconset" -name '*.png' | wc -l | tr -d ' ')
            [ "$n" -eq 10 ] && ok "icon has all 10 sizes" \
                            || bad "icon has $n sizes, expected 10"
        else
            bad "iconutil could not read $ICNS"
        fi
        rm -rf "$ICON_TMP"
    else
        bad "Info.plist promises $ICON_NAME but Resources/${ICON_NAME}.icns is missing or empty"
    fi
fi

# --- Privileged daemon identity ---------------------------------------------
# The launchd label, the plist filename, the MachServices key, BundleProgram and the
# helper binary's name all have to be the same string, or registration fails or the
# XPC name cannot be reached. They are derived from one variable in build-app.sh, but
# the suffix is spelled out independently in PrivilegedProtocol.swift — so this is
# where the two are actually compared.
DAEMON_DIR="$APP/Contents/Library/LaunchDaemons"
count=$(find "$DAEMON_DIR" -name '*.plist' 2>/dev/null | wc -l | tr -d ' ')
if [ "$count" -ne 1 ]; then
    bad "expected exactly 1 LaunchDaemons plist, found $count"
else
    DPLIST=$(find "$DAEMON_DIR" -name '*.plist')
    FILE_LABEL=$(basename "$DPLIST" .plist)
    LABEL=$(plist "$DPLIST" Label)
    PROGRAM=$(plist "$DPLIST" BundleProgram)
    ASSOC=$(plist "$DPLIST" "AssociatedBundleIdentifiers:0")
    MACH=$(/usr/libexec/PlistBuddy -c "Print :MachServices" "$DPLIST" 2>/dev/null \
           | sed -n 's/^ *\([^ =]*\) = .*/\1/p' | head -1)

    [ "$LABEL" = "$FILE_LABEL" ] && ok "daemon label matches its plist filename: $LABEL" \
        || bad "daemon Label ($LABEL) != plist filename ($FILE_LABEL)"
    [ "$MACH" = "$LABEL" ] && ok "MachServices key matches the label" \
        || bad "MachServices key ($MACH) != Label ($LABEL)"
    [ "$PROGRAM" = "Contents/MacOS/$LABEL" ] && ok "BundleProgram points at Contents/MacOS/$LABEL" \
        || bad "BundleProgram ($PROGRAM) != Contents/MacOS/$LABEL"
    [ -x "$APP/Contents/MacOS/$LABEL" ] && ok "daemon binary present and executable" \
        || bad "no executable at Contents/MacOS/$LABEL"
    [ "$ASSOC" = "$APP_ID" ] && ok "AssociatedBundleIdentifiers matches the app" \
        || bad "AssociatedBundleIdentifiers ($ASSOC) != CFBundleIdentifier ($APP_ID)"

    # The duplicated literal: the suffix the build script appended, versus the one the
    # Swift constant will append at run time. Disagreement means the app derives a Mach
    # name the daemon never listens on, and every connect silently falls back to sudo.
    BUILT_SUFFIX=${LABEL#"$APP_ID"}
    SWIFT_SUFFIX=$(sed -n 's/^public let kHelperIdentifierSuffix = "\(.*\)"/\1/p' \
                   AnywayConnect/PrivilegedProtocol.swift 2>/dev/null)
    if [ -z "$SWIFT_SUFFIX" ]; then
        info "could not read kHelperIdentifierSuffix (running outside the source tree)"
    elif [ "$BUILT_SUFFIX" = "$SWIFT_SUFFIX" ]; then
        ok "helper suffix agrees between build-app.sh and PrivilegedProtocol.swift ($SWIFT_SUFFIX)"
    else
        bad "helper suffix disagrees: bundle has '$BUILT_SUFFIX', Swift expects '$SWIFT_SUFFIX'"
    fi
fi

# --- MCP helper -------------------------------------------------------------
# Contents/MacOS/anyway-mcp, the stdio server an AI client launches. The app accepts a
# socket peer only if it is signed "<app id>.mcp" by the app's own team, so a helper
# with the wrong identifier, another team or a broken signature cannot reach the app
# at all — a failure that would otherwise surface only as "Can't reach AnywayConnect".
MCP="$APP/Contents/MacOS/anyway-mcp"
if [ -f "$MCP" ] && [ -x "$MCP" ]; then
    ok "MCP helper present and executable: Contents/MacOS/anyway-mcp"
    MCP_IDENT=$(codesign -dv "$MCP" 2>&1 | sed -n 's/^Identifier=//p' | head -n 1)
    [ "$MCP_IDENT" = "$APP_ID.mcp" ] && ok "MCP helper identifier is $APP_ID.mcp" \
        || bad "MCP helper identifier is '${MCP_IDENT:-unknown}', expected $APP_ID.mcp"
    # The same duplicated-literal check as the daemon's suffix.
    MCP_SWIFT_SUFFIX=$(sed -n 's/^public let kMCPHelperIdentifierSuffix = "\(.*\)"/\1/p' \
                       AnywayConnect/MCPWire.swift 2>/dev/null)
    MCP_BUILT_SUFFIX=${MCP_IDENT#"$APP_ID"}
    if [ -z "$MCP_SWIFT_SUFFIX" ]; then
        info "could not read kMCPHelperIdentifierSuffix (running outside the source tree)"
    elif [ "$MCP_BUILT_SUFFIX" = "$MCP_SWIFT_SUFFIX" ]; then
        ok "MCP helper suffix agrees between build-app.sh and MCPWire.swift ($MCP_SWIFT_SUFFIX)"
    else
        bad "MCP helper suffix disagrees: bundle has '$MCP_BUILT_SUFFIX', Swift expects '$MCP_SWIFT_SUFFIX'"
    fi
    codesign --verify --strict "$MCP" >/dev/null 2>&1 \
        && ok "signature verifies (--strict) on Contents/MacOS/anyway-mcp" \
        || bad "codesign --verify --strict failed on Contents/MacOS/anyway-mcp"
    codesign -dv --verbose=4 "$MCP" 2>&1 | grep -q "flags=.*runtime" \
        && ok "hardened runtime on Contents/MacOS/anyway-mcp" \
        || bad "no hardened runtime on Contents/MacOS/anyway-mcp"
    MCP_TEAM=$(codesign -dv --verbose=4 "$MCP" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -n 1)
    MCP_APP_TEAM=$(codesign -dv --verbose=4 "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -n 1)
    if [ -z "$MCP_TEAM" ] || [ "$MCP_TEAM" != "$MCP_APP_TEAM" ]; then
        bad "MCP helper has Team ID '${MCP_TEAM:-unknown}', the app has '${MCP_APP_TEAM:-unknown}'"
    elif [ "$MCP_TEAM" = "not set" ]; then
        info "MCP helper and the app are both ad-hoc signed (no Team ID): AI assistant control is unavailable"
    else
        ok "MCP helper has the app's Team ID ($MCP_TEAM)"
    fi
    if codesign -dv --verbose=4 "$MCP" 2>&1 | grep -q '^Authority='; then
        ents=$(codesign -d --entitlements - --xml "$MCP" 2>/dev/null | grep -c '<key>' || true)
        [ "${ents:-0}" -eq 0 ] && ok "MCP helper carries no entitlements" \
            || bad "MCP helper signed with a certificate carries $ents entitlement(s)"
    fi
    # Foundation-only: it must never load Sparkle or anything else from the bundle.
    if otool -L "$MCP" 2>/dev/null | grep -q '@rpath'; then
        bad "MCP helper links an @rpath library: $(otool -L "$MCP" | grep '@rpath' | head -n 1 | sed 's/^[[:space:]]*//')"
    else
        ok "MCP helper links no @rpath libraries"
    fi
else
    bad "no executable MCP helper at Contents/MacOS/anyway-mcp"
fi
# --- DNS forwarder ----------------------------------------------------------
# Contents/MacOS/anyway-dnsroute, installed root-owned into
# /usr/local/libexec/anyway-connect and run as root by the route wrapper for
# split-tunnel domain entries. The same checks as the MCP helper: a root binary with a
# broken signature, another team's identity or a bundled library to load is exactly
# what the bundle seal is meant to rule out.
DNSR="$APP/Contents/MacOS/anyway-dnsroute"
if [ -f "$DNSR" ] && [ -x "$DNSR" ]; then
    ok "DNS forwarder present and executable: Contents/MacOS/anyway-dnsroute"
    DNSR_IDENT=$(codesign -dv "$DNSR" 2>&1 | sed -n 's/^Identifier=//p' | head -n 1)
    [ "$DNSR_IDENT" = "$APP_ID.dnsroute" ] && ok "DNS forwarder identifier is $APP_ID.dnsroute" \
        || bad "DNS forwarder identifier is '${DNSR_IDENT:-unknown}', expected $APP_ID.dnsroute"
    codesign --verify --strict "$DNSR" >/dev/null 2>&1 \
        && ok "signature verifies (--strict) on Contents/MacOS/anyway-dnsroute" \
        || bad "codesign --verify --strict failed on Contents/MacOS/anyway-dnsroute"
    codesign -dv --verbose=4 "$DNSR" 2>&1 | grep -q "flags=.*runtime" \
        && ok "hardened runtime on Contents/MacOS/anyway-dnsroute" \
        || bad "no hardened runtime on Contents/MacOS/anyway-dnsroute"
    DNSR_TEAM=$(codesign -dv --verbose=4 "$DNSR" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -n 1)
    DNSR_APP_TEAM=$(codesign -dv --verbose=4 "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -n 1)
    if [ -z "$DNSR_TEAM" ] || [ "$DNSR_TEAM" != "$DNSR_APP_TEAM" ]; then
        bad "DNS forwarder has Team ID '${DNSR_TEAM:-unknown}', the app has '${DNSR_APP_TEAM:-unknown}'"
    elif [ "$DNSR_TEAM" = "not set" ]; then
        info "DNS forwarder and the app are both ad-hoc signed (no Team ID)"
    else
        ok "DNS forwarder has the app's Team ID ($DNSR_TEAM)"
    fi
    if codesign -dv --verbose=4 "$DNSR" 2>&1 | grep -q '^Authority='; then
        ents=$(codesign -d --entitlements - --xml "$DNSR" 2>/dev/null | grep -c '<key>' || true)
        [ "${ents:-0}" -eq 0 ] && ok "DNS forwarder carries no entitlements" \
            || bad "DNS forwarder signed with a certificate carries $ents entitlement(s)"
    fi
    # System frameworks only: a root process must never load code from the bundle.
    if otool -L "$DNSR" 2>/dev/null | grep -q '@rpath'; then
        bad "DNS forwarder links an @rpath library: $(otool -L "$DNSR" | grep '@rpath' | head -n 1 | sed 's/^[[:space:]]*//')"
    else
        ok "DNS forwarder links no @rpath libraries"
    fi
else
    bad "no executable DNS forwarder at Contents/MacOS/anyway-dnsroute"
fi
# The wrapper protocol marker. The daemon and the helper refuse an Include tunnel or
# domains or a live list update unless the installed route-wrapper.sh carries
# ANYWAY_WRAPPER_PROTOCOL of at least kRouteWrapperProtocol (1: Include mode, domains,
# the live update, and anyway-dnsroute owning every user-list route). A bundle whose wrapper carried less than the
# constant would install files that can never take a live update, and one carrying
# more would claim a protocol the daemon does not know, so the two copies must be
# equal. The same duplicated-literal check as the suffixes.
WRAPPER_MARKER=$(sed -n 's/^ANYWAY_WRAPPER_PROTOCOL=\([0-9][0-9]*\)$/\1/p' \
                 "$APP/Contents/Resources/route-wrapper.sh" 2>/dev/null | head -n 1)
SWIFT_MARKER=$(sed -n 's/^public let kRouteWrapperProtocol = \([0-9][0-9]*\)$/\1/p' \
               AnywayConnect/PrivilegedProtocol.swift 2>/dev/null)
if [ -z "$WRAPPER_MARKER" ]; then
    bad "bundled route-wrapper.sh has no ANYWAY_WRAPPER_PROTOCOL marker"
elif [ -z "$SWIFT_MARKER" ]; then
    info "could not read kRouteWrapperProtocol (running outside the source tree)"
elif [ "$WRAPPER_MARKER" = "$SWIFT_MARKER" ]; then
    ok "wrapper protocol marker agrees between route-wrapper.sh and PrivilegedProtocol.swift ($SWIFT_MARKER)"
else
    bad "wrapper protocol marker disagrees: route-wrapper.sh has $WRAPPER_MARKER, PrivilegedProtocol.swift has $SWIFT_MARKER"
fi

# --- vpnc-script patch ------------------------------------------------------
# openconnect runs this as root. Shipping it unpatched is the one outcome the build
# exists to prevent, so the shipped copy is checked rather than trusted.
VPNC="$APP/Contents/Resources/vpnc-script"
if [ -f "$VPNC" ]; then
    guarded=$(grep -c 'then networksetup -setdnsservers' "$VPNC" 2>/dev/null || true)
    left=$(grep -c '^[[:space:]]*networksetup -setdnsservers' "$VPNC" 2>/dev/null || true)
    if [ "$guarded" -eq 2 ] && [ "$left" -eq 0 ]; then
        ok "bundled vpnc-script has both networksetup DNS calls guarded"
    else
        bad "bundled vpnc-script patch wrong (guarded=$guarded, unguarded=$left)"
    fi
else
    info "no bundled vpnc-script (openconnect not installed at build time)"
fi

# --- Support scripts --------------------------------------------------------
for s in route-wrapper.sh open-browser.sh anyway-root-helper.sh; do
    [ -x "$APP/Contents/Resources/$s" ] && ok "$s bundled and executable" \
        || bad "missing or non-executable: Resources/$s"
done

# --- Sparkle ----------------------------------------------------------------
# The updater installs code on the user's machine, so how it is embedded, signed and
# configured is asserted here rather than trusted to the build. The pinned version and
# the key check come from scripts/sparkle.sh, next to this script, so there is one
# definition of each.
. "$(cd "$(dirname "$0")" && pwd)/sparkle.sh"

FW="$APP/Contents/Frameworks/Sparkle.framework"
if [ -d "$FW" ]; then
    ok "Sparkle.framework embedded in Contents/Frameworks"
    current=$(readlink "$FW/Versions/Current" 2>/dev/null)
    [ "$current" = "B" ] && ok "Sparkle.framework Versions/Current -> B" \
        || bad "Sparkle.framework Versions/Current is '${current:-missing}', expected B"
    for p in Sparkle Autoupdate Updater.app; do
        [ -e "$FW/Versions/B/$p" ] && ok "Sparkle.framework has Versions/B/$p" \
            || bad "Sparkle.framework has no Versions/B/$p"
    done
    # A non-sandboxed app must not ship Sparkle's XPC services (Sparkle's sandboxing
    # guide), and nothing here enables them.
    xpc=$(find "$FW" \( -name XPCServices -o -name '*.xpc' \) 2>/dev/null | head -n 1)
    [ -z "$xpc" ] && ok "no XPC services in Sparkle.framework" \
        || bad "Sparkle.framework still contains ${xpc#$APP/}"
    fwv=$(plist "$FW/Versions/B/Resources/Info.plist" CFBundleShortVersionString)
    [ "$fwv" = "$SPARKLE_VERSION" ] && ok "Sparkle.framework is the pinned $SPARKLE_VERSION" \
        || bad "Sparkle.framework is version '${fwv:-unknown}', the pin is $SPARKLE_VERSION"
else
    bad "no Sparkle.framework in Contents/Frameworks"
fi

EXE="$APP/Contents/MacOS/$(plist "$INFO" CFBundleExecutable)"
if [ -f "$EXE" ]; then
    otool -L "$EXE" 2>/dev/null | grep -q '^[[:space:]]*@rpath/Sparkle\.framework/Versions/B/Sparkle ' \
        && ok "app links @rpath/Sparkle.framework/Versions/B/Sparkle" \
        || bad "app does not link @rpath/Sparkle.framework/Versions/B/Sparkle"
    otool -l "$EXE" 2>/dev/null |
        awk '/cmd LC_RPATH/ { r = 1; next } r && $1 == "path" { print $2; r = 0 }' |
        grep -qx '@executable_path/../Frameworks' \
        && ok "app has LC_RPATH @executable_path/../Frameworks" \
        || bad "app has no LC_RPATH @executable_path/../Frameworks"
else
    bad "no app executable at ${EXE#$APP/}"
fi

# Library validation lets the app load only code signed by its own team, so every
# piece of Sparkle must carry the app's Team ID, and hardened runtime, which
# notarization requires of nested code as well.
team() { codesign -dv --verbose=4 "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -n 1; }
APP_TEAM=$(team "$APP")
for c in "$FW" "$FW/Versions/B/Autoupdate" "$FW/Versions/B/Updater.app"; do
    [ -e "$c" ] || continue
    name=${c#$APP/}
    codesign --verify --strict "$c" >/dev/null 2>&1 && ok "signature verifies (--strict) on $name" \
        || bad "codesign --verify --strict failed on $name"
    codesign -dv --verbose=4 "$c" 2>&1 | grep -q "flags=.*runtime" \
        && ok "hardened runtime on $name" || bad "no hardened runtime on $name"
    t=$(team "$c")
    if [ -z "$t" ] || [ "$t" != "$APP_TEAM" ]; then
        bad "$name has Team ID '${t:-unknown}', the app has '${APP_TEAM:-unknown}'"
    elif [ "$t" = "not set" ]; then
        info "$name and the app are both ad-hoc signed (no Team ID)"
    else
        ok "$name has the app's Team ID ($t)"
    fi
done

# The ad-hoc build's library-validation exception must never reach a build signed
# with a real certificate: there it would let the app load code from any team.
APP_AUTH=$(codesign -dv --verbose=4 "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -n 1)
if codesign -d --entitlements - --xml "$APP" 2>/dev/null |
        grep -q 'com.apple.security.cs.disable-library-validation'; then
    dlv=yes
else
    dlv=no
fi
if [ -n "$APP_AUTH" ]; then
    [ "$dlv" = "no" ] && ok "no disable-library-validation entitlement (signed by $APP_AUTH)" \
        || bad "app signed by $APP_AUTH carries com.apple.security.cs.disable-library-validation"
elif [ "$dlv" = "yes" ]; then
    info "ad-hoc build: library validation disabled so it can load its ad-hoc Sparkle"
else
    info "ad-hoc build without disable-library-validation: it would abort when it loads Sparkle"
fi

# Updater configuration. Checks on, never installing without asking, the archive
# validated before extraction and the feed itself signed, over https only.
feed=$(plist "$INFO" SUFeedURL)
case "$feed" in
    https://*) ok "SUFeedURL is https: $feed" ;;
    "") bad "Info.plist has no SUFeedURL" ;;
    *) bad "SUFeedURL is not https: $feed" ;;
esac
pubkey=$(plist "$INFO" SUPublicEDKey)
[ -n "$pubkey" ] && ok "SUPublicEDKey present" || bad "Info.plist has no SUPublicEDKey"
for kv in SUEnableAutomaticChecks=true SUAllowsAutomaticUpdates=false \
          SUAutomaticallyUpdate=false SUVerifyUpdateBeforeExtraction=true \
          SURequireSignedFeed=true; do
    k=${kv%%=*}
    want=${kv#*=}
    got=$(plist "$INFO" "$k")
    [ "$got" = "$want" ] && ok "$k is $want" || bad "$k is '${got:-missing}', expected $want"
done
# Sparkle's XPC services are for sandboxed apps, and App Transport Security exceptions
# (plain-http feeds) belong only in the local end-to-end test host.
for k in SUEnableInstallerLauncherService SUEnableDownloaderService NSAppTransportSecurity; do
    [ -z "$(plist "$INFO" "$k")" ] && ok "$k absent" || bad "Info.plist sets $k"
done

# What only a release must satisfy: release.yml sets EXPECT_UPDATES=true for final
# tags, so a final version cannot ship with updates switched off by a placeholder key
# or a version the app would read as a development build.
if [ "${EXPECT_UPDATES:-}" = "true" ]; then
    sparkle_key_is_real "$pubkey" && ok "SUPublicEDKey is a 32-byte EdDSA public key" \
        || bad "SUPublicEDKey is not a real EdDSA public key ('$pubkey'); see $SPARKLE_KEY_FILE"
    sparkle_version_is_release "$BUILDV" && ok "build version $BUILDV is a release version" \
        || bad "build version '$BUILDV' is not plain dotted integers above zero, so the app would not update"
else
    sparkle_key_is_real "$pubkey" && info "SUPublicEDKey is a real EdDSA public key" \
        || info "SUPublicEDKey is a placeholder: updates are off in this build"
    sparkle_version_is_release "$BUILDV" && info "build version $BUILDV is a release version" \
        || info "build version $BUILDV is not a release: updates are off in this build"
fi

# --- Signature --------------------------------------------------------------
if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
    ok "signature verifies (--deep --strict)"
else
    bad "codesign --verify --deep --strict failed"
fi

# Hardened runtime is a notarization prerequisite, and it is easier to lose than to
# notice: nothing at run time complains, and the submission fails much later.
for target in "$APP" "$APP/Contents/MacOS/$(basename "${LABEL:-x}")"; do
    [ -e "$target" ] || continue
    if codesign -dv --verbose=4 "$target" 2>&1 | grep -q "flags=.*runtime"; then
        ok "hardened runtime on ${target#$APP/}"
    else
        bad "no hardened runtime on ${target#$APP/}"
    fi
done

# Informational: whether this build could ever register the daemon, and whether it
# would survive Gatekeeper somewhere else. Neither is a failure — an unsigned CI build
# is expected to be both ad-hoc and unnotarized.
AUTH=$(codesign -dv --verbose=4 "$APP" 2>&1 | sed -n 's/^Authority=\(.*\)/\1/p' | head -1)
if [ -n "$AUTH" ]; then
    info "signed by: $AUTH"
else
    info "ad-hoc signed — the privileged daemon cannot register; the app uses its sudo path"
fi
if xcrun stapler validate "$APP" >/dev/null 2>&1; then
    info "notarization ticket stapled"
else
    info "not notarized (fine locally; a copy that travels with a quarantine flag will be gatekept)"
fi

echo
if [ "$fails" -eq 0 ]; then
    echo "verify-bundle: all checks passed"
    exit 0
fi
echo "verify-bundle: $fails check(s) failed" >&2
exit 1
