#!/bin/sh
# Build AnywayConnect.app, including the privileged XPC daemon, the anyway-mcp
# helper (the stdio MCP server AI clients launch) and anyway-dnsroute (the root DNS
# forwarder the route wrapper starts for split-tunnel domain entries).
#
# Signing: SMAppService will only register a daemon whose signature the system
# trusts, and the XPC listener authenticates its client by code-signing
# requirement, so both sides must be signed by the same Developer ID team.
# Override the identity with CODESIGN_IDENTITY=... if needed.
#
# The build falls back to ad-hoc signing when no Developer ID is present, so it
# still produces a runnable app on another machine — but the daemon cannot
# register in that state, and the app then uses its sudo fallback instead.
set -e
cd "$(dirname "$0")"

# Built to one side and swapped in only once it is signed and verified, because the
# first thing this script does is delete its output. A build that dies in the middle —
# a full disk did exactly this — used to leave no app at all, which for a menu bar app
# means no way to reach the VPN. Staging keeps the working copy until there is a
# complete replacement for it.
FINAL="AnywayConnect.app"
APP="AnywayConnect.app.staging"
BIN="AnywayConnect"

# The one place your identity appears. Everything else is derived from it, so
# forking this only means changing this line (or exporting ANYWAY_BUNDLE_ID).
APP_ID="${ANYWAY_BUNDLE_ID:-me.kairyu.anywayconnect}"

# The helper binary is named identically to its launchd label on purpose: the
# label, the plist filename, the MachServices key, BundleProgram, the codesign
# --identifier and this binary all have to agree, and making them literally the
# same string removes a whole class of typo. It is also what Apple's
# privileged-helper samples do. The ".privhelper" suffix is the same one
# PrivilegedProtocol.swift uses to derive one side's identifier from the other.
HELPER_LABEL="${APP_ID}.privhelper"
HELPER_BIN="$HELPER_LABEL"
SRC_DIR="AnywayConnect"
HELPER_SRC_DIR="AnywayConnectHelper"
# The MCP helper. Named for what users type into a client config, not for a launchd
# label: nothing ties this file name to its signing identifier.
MCP_BIN="anyway-mcp"
MCP_ID="${APP_ID}.mcp"
MCP_SRC_DIR="AnywayConnectMCP"
# The DNS forwarder. Installed root-owned into /usr/local/libexec/anyway-connect and
# started only by route-wrapper.sh, so like the MCP helper its file name is free; its
# identifier is the app's plus ".dnsroute".
DNSROUTE_BIN="anyway-dnsroute"
DNSROUTE_ID="${APP_ID}.dnsroute"
DNSROUTE_SRC_DIR="AnywayDNSRoute"

# --- Deployment target -------------------------------------------------------
# swiftc with no -target compiles for the TOOLCHAIN's default minimum, not for
# anything this project chose. On Swift 6.3 that default is macOS 28, so a build
# on a macOS 27 machine produced binaries stamped `minos 28.0` that the very
# machine that built them refuses to launch:
#
#     You can't use this version of the application "AnywayConnect.app"
#     with this version of macOS.
#
# Finder's message is accurate; `open` reports a misleading -10825, and running
# the executable directly still works, which makes this easy to misdiagnose as
# a signing or notarization problem. It is not. launchd enforces `minos` as
# well, so the privileged daemon would also silently fail to start.
#
# Pinned to the same floor the Info.plist advertises, and both are written from
# this one variable so they cannot drift apart again. The arch is taken from the
# host rather than hardcoded so this keeps working on Intel.
# 14.0, not the 13.0 the Info.plist used to claim: SettingsWindow.swift calls
# NSViewController.loadViewIfNeeded() and NSApplication.activate(), both of which
# are macOS 14.0+. Compiling at 13.0 fails with ten availability errors, so the
# advertised floor was never real — and the released v1.0.0 shipped `minos 15.0`
# while still advertising 13.0, which would have given anyone on macOS 13 or 14
# the same launch refusal. Raise this only alongside the APIs in use.
MIN_OS="${ANYWAY_MIN_MACOS:-14.0}"
TARGET="$(uname -m)-apple-macos${MIN_OS}"
# --- Pick a signing identity -------------------------------------------------
# Auto-detected rather than hardcoded: naming one developer's certificate here
# would leak their identity into the repo and break the build for everyone else.
# Set CODESIGN_IDENTITY to choose a specific one.
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
    SIGN_ID="$CODESIGN_IDENTITY"
else
    SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null |
              grep "Developer ID Application" | head -1 |
              sed 's/.*"\(.*\)".*/\1/')
fi

if [ -n "$SIGN_ID" ] && security find-identity -v -p codesigning 2>/dev/null | grep -qF "$SIGN_ID"; then
    SIGN_MODE="developer-id"
else
    if [ -n "$SIGN_ID" ]; then
        echo "warning: '$SIGN_ID' is not in the keychain." >&2
    else
        echo "warning: no 'Developer ID Application' identity found in the keychain." >&2
    fi
    echo "         Falling back to ad-hoc signing. The privileged daemon cannot" >&2
    echo "         register in that state, so the app will use its sudo path." >&2
    SIGN_ID="-"
    SIGN_MODE="adhoc"
fi

# --- Version -----------------------------------------------------------------
# Taken from the git tag rather than written here, so a release, its cask and the
# app's own About panel cannot disagree about which version they are. Hardcoding it
# meant the bundle claimed 1.0 while a v1.0.0 tag shipped it.
#
# Precedence: an explicit ANYWAY_VERSION (what the release workflow passes, since a
# tag-triggered checkout is not guaranteed to have fetched tag objects), then the tag
# at HEAD, then a describe for development builds, then a bare fallback.
if [ -n "${ANYWAY_VERSION:-}" ]; then
    VERSION="${ANYWAY_VERSION#v}"
elif VERSION=$(git describe --exact-match --tags HEAD 2>/dev/null); then
    VERSION="${VERSION#v}"
elif VERSION=$(git describe --tags --always --dirty 2>/dev/null); then
    VERSION="${VERSION#v}"
else
    VERSION="0.0.0"
fi

# CFBundleShortVersionString is the version people see, and Apple expects dotted
# integers there — so a describe like "1.0.0-3-gabc1234-dirty" contributes only its
# "1.0.0". The full string goes in CFBundleVersion, which is where a development build
# can say precisely what it is; the About panel shows it in parentheses when the two
# differ, and shows nothing extra when they agree.
# Anchored at BOTH ends so only a genuine dotted-numeric version, optionally with a
# "-suffix", contributes. The previous pattern took the leading digits of whatever it
# was given, so an untagged build -- where `git describe --always` yields a bare hash --
# advertised the hash's own digits as its version: "41544e3" became 41544, "1499fe7"
# became 1499. A hash now falls through to the 0.0.0 fallback, which is at least honest.
SHORT_VERSION=$(printf '%s' "$VERSION" | sed -n 's/^\([0-9][0-9.]*\)\(-.*\)\{0,1\}$/\1/p')
[ -n "$SHORT_VERSION" ] || SHORT_VERSION="0.0.0"

echo "Building $FINAL (signing: $SIGN_MODE, version: $SHORT_VERSION, build: $VERSION, target: $TARGET)"

# --- Sparkle (in-app updates) ------------------------------------------------
# The pin, the download and the embedding live in scripts/sparkle.sh, which the
# release job and the tests share, so they cannot disagree about what is trusted.
. scripts/sparkle.sh

# One trap for both temporary directories, installed before either exists. The
# ${VAR:+…} form keeps rm from being handed an empty operand while one is unset.
ICON_TMP=
SPARKLE_TREE=
trap 'rm -rf ${ICON_TMP:+"$ICON_TMP"} ${SPARKLE_TREE:+"$SPARKLE_TREE"}' EXIT

# Fails closed: an archive that does not match its SHA-256 pin stops the build.
SPARKLE_TREE=$(sparkle_fetch) || exit 1
PUBKEY=$(sparkle_public_key) || exit 1

# Information only. A placeholder key or a development version is not a build error:
# every build embeds and signs Sparkle the same way, and the app itself decides at
# launch whether to start the updater (only a release version with a real key does).
if ! sparkle_version_is_release "$VERSION"; then
    echo "  updates: disabled in this build (version $VERSION is not a release)"
elif ! sparkle_key_is_real "$PUBKEY"; then
    echo "  updates: disabled in this build (placeholder public key)"
else
    echo "  updates: enabled"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchDaemons"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>AnywayConnect</string>
    <key>CFBundleDisplayName</key><string>AnywayConnect</string>
    <key>CFBundleIconFile</key><string>${BIN}</string>
    <key>CFBundleIdentifier</key><string>${APP_ID}</string>
    <key>CFBundleVersion</key><string>${VERSION}</string>
    <key>CFBundleShortVersionString</key><string>${SHORT_VERSION}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleExecutable</key><string>$BIN</string>
    <key>LSMinimumSystemVersion</key><string>${MIN_OS}</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
$(sparkle_plist_keys "$SPARKLE_FEED_URL" "$PUBKEY")
</dict>
</plist>
PLIST

# --- launchd job for the privileged daemon -----------------------------------
# BundleProgram is relative to the app bundle. AssociatedBundleIdentifiers makes
# Login Items name the app rather than showing the bare label.
cat > "$APP/Contents/Library/LaunchDaemons/$HELPER_LABEL.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$HELPER_LABEL</string>
    <key>BundleProgram</key><string>Contents/MacOS/$HELPER_BIN</string>
    <key>MachServices</key>
    <dict>
        <key>$HELPER_LABEL</key><true/>
    </dict>
    <key>AssociatedBundleIdentifiers</key>
    <array><string>${APP_ID}</string></array>
    <key>StandardErrorPath</key><string>/var/log/anyway-connect-helper.log</string>
</dict>
</plist>
PLIST

# --- Compile the privileged daemon -------------------------------------------
echo "  compiling $HELPER_BIN"
/usr/bin/swiftc -O \
    -target "$TARGET" \
    -framework Foundation \
    -o "$APP/Contents/MacOS/$HELPER_BIN" \
    "$SRC_DIR/PrivilegedProtocol.swift" \
    "$SRC_DIR/SplitTunnelRules.swift" \
    "$HELPER_SRC_DIR/main.swift"

# --- Compile the MCP helper --------------------------------------------------
# The stdio MCP server an AI client launches. A thin bridge to the running app over
# its Unix socket, so it links nothing but Foundation and Security — never Sparkle.
# Its signing identifier is the app's plus ".mcp", the suffix MCPWire.swift spells as
# kMCPHelperIdentifierSuffix: each side derives the other's identity from its own, and
# the app accepts a peer only if it carries this identifier and our team.
echo "  compiling $MCP_BIN"
/usr/bin/swiftc -O \
    -target "$TARGET" \
    -framework Foundation -framework Security \
    -o "$APP/Contents/MacOS/$MCP_BIN" \
    "$SRC_DIR/PrivilegedProtocol.swift" \
    "$SRC_DIR/MCPWire.swift" \
    "$MCP_SRC_DIR/MCPCore.swift" \
    "$MCP_SRC_DIR/main.swift"
# --- Compile the DNS forwarder -----------------------------------------------
# The flags and sources are in scripts/dnsroute-build.sh, shared with
# test/test-support-files.sh so the test compiles it exactly as this does.
echo "  compiling $DNSROUTE_BIN"
. scripts/dnsroute-build.sh
compile_dnsroute "$TARGET" "$APP/Contents/MacOS/$DNSROUTE_BIN" "$SRC_DIR" "$DNSROUTE_SRC_DIR"

# --- Compile the app ---------------------------------------------------------
echo "  compiling $BIN"
# Sparkle is linked from the verified tree and found at run time in the bundle's
# Contents/Frameworks through the rpath. Only the app links it; the root daemon and
# the icon generator do not.
/usr/bin/swiftc -O \
    -target "$TARGET" \
    -framework AppKit -framework Foundation -framework ServiceManagement -framework UserNotifications \
    -framework SystemConfiguration -framework Security \
    -F "$SPARKLE_TREE" -framework Sparkle \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "$APP/Contents/MacOS/$BIN" \
    "$SRC_DIR/Config.swift" \
    "$SRC_DIR/PrivilegedProtocol.swift" \
    "$SRC_DIR/PrivilegedClient.swift" \
    "$SRC_DIR/SingleInstance.swift" \
    "$SRC_DIR/ProfileImporter.swift" \
    "$SRC_DIR/AuthGroupSheet.swift" \
    "$SRC_DIR/PrivilegedInstaller.swift" \
    "$SRC_DIR/PrivilegedRoute.swift" \
    "$SRC_DIR/SplitTunnelRules.swift" \
    "$SRC_DIR/ProxyRules.swift" \
    "$SRC_DIR/DNSWire.swift" \
    "$SRC_DIR/ServerRoutes.swift" \
    "$SRC_DIR/RoutingStatus.swift" \
    "$SRC_DIR/SplitPayload.swift" \
    "$SRC_DIR/VPNRunner.swift" \
    "$SRC_DIR/AppIcon.swift" \
    "$SRC_DIR/PublicIP.swift" \
    "$SRC_DIR/Updater.swift" \
    "$SRC_DIR/UserNotifier.swift" \
    "$SRC_DIR/SupportFileIdentity.swift" \
    "$SRC_DIR/SupportFileRefresh.swift" \
    "$SRC_DIR/MCPWire.swift" \
    "$SRC_DIR/MCPLogRedactor.swift" \
    "$SRC_DIR/HelperLog.swift" \
    "$SRC_DIR/MCPHostIdentity.swift" \
    "$SRC_DIR/MCPHostApprovals.swift" \
    "$SRC_DIR/MCPPermissions.swift" \
    "$SRC_DIR/MCPRouting.swift" \
    "$SRC_DIR/MCPRoutingConfig.swift" \
    "$SRC_DIR/MCPServer.swift" \
    "$SRC_DIR/MCPApprovalPanel.swift" \
    "$SRC_DIR/MCPClientConfig.swift" \
    "$SRC_DIR/MCPConfigSheet.swift" \
    "$SRC_DIR/MCPAppBridge.swift" \
    "$SRC_DIR/Reconnect.swift" \
    "$SRC_DIR/AppDelegate.swift" \
    "$SRC_DIR/LocalProxy.swift" \
    "$SRC_DIR/LocalProxyClientConfig.swift" \
    "$SRC_DIR/SystemProxyRestore.swift" \
    "$SRC_DIR/RoutingSheets.swift" \
    "$SRC_DIR/StatusWindow.swift" \
    "$SRC_DIR/ProxyTab.swift" \
    "$SRC_DIR/SettingsWindow.swift" \
    "$SRC_DIR/main.swift"

# --- Bake the app icon -------------------------------------------------------
# Drawn by the app's own AppIcon.swift, compiled here into a throwaway generator, so
# the icon in the bundle and the one the running app uses for its About panel, its
# alerts and the Dock cannot drift apart.
#
# An .icns is the only thing Finder and the Dock's own slot will read — setting
# NSApp.applicationIconImage at runtime does nothing for either, which is why the app
# still appeared blank in Finder while looking correct in its own windows.
echo "  drawing $BIN.icns"
ICON_TMP=$(mktemp -d)
/usr/bin/swiftc -O \
    -target "$TARGET" \
    -framework AppKit -framework Foundation \
    -o "$ICON_TMP/make-iconset" \
    "$SRC_DIR/AppIcon.swift" \
    tools/make-iconset.swift
"$ICON_TMP/make-iconset" "$ICON_TMP/$BIN.iconset"
iconutil -c icns "$ICON_TMP/$BIN.iconset" -o "$APP/Contents/Resources/$BIN.icns"
# Fail loudly rather than shipping a bundle whose Info.plist promises an icon that
# isn't there — Finder's fallback for that is the same blank page as no icon at all.
if [ ! -s "$APP/Contents/Resources/$BIN.icns" ]; then
    echo "error: iconutil produced no $BIN.icns" >&2
    exit 1
fi

# --- Bundle the privileged support files -------------------------------------
# The app carries everything either backend needs to install, so provisioning is
# a Settings action rather than a Terminal step.
#
# Note these copies are NOT what runs as root. A script executed as root must not
# live where the desktop user can edit it, so both backends run root-owned copies
# under /usr/local. These are the *install sources*, and the bundle's resource
# seal is what makes them trustworthy: `codesign --verify` detects tampering even
# for an ad-hoc signature, so the installer checks the seal before copying.
cp scripts/route-wrapper.sh     "$APP/Contents/Resources/"
cp scripts/open-browser.sh      "$APP/Contents/Resources/"
cp scripts/anyway-root-helper.sh "$APP/Contents/Resources/"
chmod +x "$APP/Contents/Resources/"*.sh

# vpnc-script comes from openconnect's install. Bundling it means the installer
# copies from our sealed bundle instead of reading /opt/homebrew at install time —
# that path is writable by the desktop user without sudo, so treating it as a
# root-install source is a straightforward local privilege escalation.
VPNC_SRC="${VPNC_SCRIPT_SRC:-}"
if [ -z "$VPNC_SRC" ]; then
    for c in /opt/homebrew/etc/vpnc/vpnc-script /usr/local/etc/vpnc/vpnc-script \
             /etc/vpnc/vpnc-script; do
        [ -f "$c" ] && { VPNC_SRC="$c"; break; }
    done
fi
if [ -n "$VPNC_SRC" ]; then
    VPNC_DEST="$APP/Contents/Resources/vpnc-script"
    cp "$VPNC_SRC" "$VPNC_DEST"
    chmod +x "$VPNC_DEST"
    echo "  bundled vpnc-script from $VPNC_SRC"

    # --- Patch: never call networksetup with an empty service name ------------
    #
    # Upstream picks the service to set DNS on from whatever holds the default
    # route at that moment:
    #
    #   ACTIVE_INTERFACE=`route -n get default | grep interface | awk '{print $2}'`
    #   ACTIVE_NETWORK_SERVICE=`networksetup -listnetworkserviceorder \
    #                           | grep -B 1 "$ACTIVE_INTERFACE" ...`
    #   networksetup -setdnsservers "$ACTIVE_NETWORK_SERVICE" $INTERNAL_IP4_DNS
    #
    # By then the default route is already the tunnel, and networksetup only knows
    # *network services* (Wi-Fi, Ethernet) — never a utun. So the grep matches
    # nothing, the service name is empty, and every connect prints:
    #
    #       is not a recognized network service.
    #     ** Error: The parameters were not valid.
    #
    # Guarding rather than repairing the derivation is deliberate. Resolving it to
    # the physical service would start writing a PERSISTENT DNS setting onto Wi-Fi
    # — networksetup edits the saved configuration, not the dynamic store — whose
    # removal would then depend on the symmetric teardown call running correctly
    # on every disconnect, including crashes. DNS already works here via
    # State:/Network/Service/$TUNDEV/DNS, so the correct fix is to stop issuing a
    # malformed command, not to start issuing a consequential one.
    #
    # Patched at build time rather than vendored so we keep tracking upstream
    # (this script runs as root; we want its security fixes). The build fails
    # loudly if the shape changes, because silently shipping it unpatched is the
    # one outcome worth preventing.
    unguarded=$(grep -c '^[[:space:]]*networksetup -setdnsservers' "$VPNC_DEST" || true)
    if [ "$unguarded" -ne 2 ]; then
        echo "  ERROR: expected 2 unguarded 'networksetup -setdnsservers' calls in" >&2
        echo "         $VPNC_SRC, found $unguarded. Upstream changed shape — re-check" >&2
        echo "         this patch before shipping a script that openconnect runs as root." >&2
        exit 1
    fi
    sed -e 's|^\([[:space:]]*\)networksetup -setdnsservers "[$]ACTIVE_NETWORK_SERVICE" \(.*\)$|\1if [ -n "$ACTIVE_NETWORK_SERVICE" ]; then networksetup -setdnsservers "$ACTIVE_NETWORK_SERVICE" \2; fi|' \
        "$VPNC_DEST" > "$VPNC_DEST.patched"
    guarded=$(grep -c 'then networksetup -setdnsservers' "$VPNC_DEST.patched" || true)
    left=$(grep -c '^[[:space:]]*networksetup -setdnsservers' "$VPNC_DEST.patched" || true)
    if [ "$guarded" -ne 2 ] || [ "$left" -ne 0 ]; then
        echo "  ERROR: vpnc-script DNS patch did not apply (guarded=$guarded, unguarded=$left)." >&2
        rm -f "$VPNC_DEST.patched"
        exit 1
    fi
    mv "$VPNC_DEST.patched" "$VPNC_DEST"
    chmod +x "$VPNC_DEST"
    echo "  patched vpnc-script: guarded $guarded networksetup DNS call(s)"
else
    # Not fatal: an existing root-owned copy still works. But the in-app installer
    # will have nothing to provision, so say so rather than failing later.
    echo "  WARNING: vpnc-script not found — in-app provisioning will be unavailable." >&2
    echo "           brew install openconnect, or set VPNC_SCRIPT_SRC=/path/to/vpnc-script" >&2
fi

# --- Embed Sparkle -----------------------------------------------------------
# Into Contents/Frameworks, without its XPC services (this app is not sandboxed).
sparkle_embed "$APP" "$SPARKLE_TREE" || exit 1

# --- Sign inner-to-outer -----------------------------------------------------
# The daemon is signed first so the app's signature seals an already-signed
# binary. --options runtime (hardened runtime) is required for notarization.
# Sparkle's nested code comes next, for the same reason, and with the same identity:
# hardened runtime's library validation only lets the app load a framework signed by
# its own team.
echo "  signing $HELPER_BIN"
codesign --force --timestamp --options runtime \
    --identifier "$HELPER_LABEL" \
    --sign "$SIGN_ID" "$APP/Contents/MacOS/$HELPER_BIN" 2>&1 |
    grep -v "replacing existing signature" || true

# Same identity and hardened runtime as the daemon, and no entitlements even ad-hoc:
# it loads only system libraries, so library validation never comes into play.
echo "  signing $MCP_BIN"
codesign --force --timestamp --options runtime \
    --identifier "$MCP_ID" \
    --sign "$SIGN_ID" "$APP/Contents/MacOS/$MCP_BIN" 2>&1 |
    grep -v "replacing existing signature" || true
# The same again for the forwarder: system libraries only, no entitlements.
echo "  signing $DNSROUTE_BIN"
codesign --force --timestamp --options runtime \
    --identifier "$DNSROUTE_ID" \
    --sign "$SIGN_ID" "$APP/Contents/MacOS/$DNSROUTE_BIN" 2>&1 |
    grep -v "replacing existing signature" || true

sparkle_sign "$APP" "$SIGN_ID" || exit 1

# An ad-hoc signature has no Team ID, and library validation refuses any non-system
# library whose Team ID differs from the process's — "not set" included — so an
# ad-hoc build with hardened runtime aborts at launch with dyld's "mapping process and
# mapped file (non-platform) have different Team IDs" as soon as it maps Sparkle.
# Ad-hoc builds (every CI matrix build, any machine without a Developer ID) therefore
# disable library validation, which is also what Sparkle's setup guide suggests for
# debug builds. Developer ID builds carry no entitlements, as before; an ad-hoc build
# can be neither notarized nor updated, and verify-bundle.sh fails a Developer ID
# bundle that carries this entitlement, so it never reaches a distributed build.
ADHOC_ENTITLEMENTS=
if [ "$SIGN_MODE" = "adhoc" ]; then
    ADHOC_ENTITLEMENTS="$ICON_TMP/adhoc-library-validation.entitlements"
    cat > "$ADHOC_ENTITLEMENTS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.cs.disable-library-validation</key><true/>
</dict>
</plist>
PLIST
fi

echo "  signing $APP"
codesign --force --timestamp --options runtime \
    --identifier "$APP_ID" \
    ${ADHOC_ENTITLEMENTS:+--entitlements "$ADHOC_ENTITLEMENTS"} \
    --sign "$SIGN_ID" "$APP" 2>&1 |
    grep -v "replacing existing signature" || true

echo "  verifying"
codesign --verify --strict --verbose=1 "$APP" 2>&1 | sed 's/^/    /'
codesign -dv "$APP/Contents/MacOS/$HELPER_BIN" 2>&1 | grep -E "Identifier|TeamIdentifier|Signature" | sed 's/^/    /'
codesign -dv "$APP/Contents/MacOS/$MCP_BIN" 2>&1 | grep -E "^Identifier" | sed 's/^/    /'
codesign -dv "$APP/Contents/MacOS/$DNSROUTE_BIN" 2>&1 | grep -E "^Identifier" | sed 's/^/    /'

# --- Swap in ------------------------------------------------------------------
# Only now, with a signed and verified bundle in hand. `set -e` means any failure
# above skips this and leaves the previous app untouched. The signature covers the
# bundle's contents rather than its path, so moving it does not invalidate it.
rm -rf "$FINAL"
mv "$APP" "$FINAL"

echo "Built: $(pwd)/$FINAL"
