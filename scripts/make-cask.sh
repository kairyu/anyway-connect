#!/bin/sh
#
# Render the Homebrew cask for a released version.
#
#   sh scripts/make-cask.sh <version> <sha256> [url]
#
# Prints the cask to stdout. The release workflow uses it to attach a cask to the
# release and to update the tap; run it by hand to inspect what either will produce.
#
# A cask rather than a formula: formulae build command-line software from source, casks
# install prebuilt macOS applications. This ships an .app.
#
# Two things about this cask are not boilerplate.
#
# depends_on formula: "openconnect" — the app is a UI and lifecycle manager around an
# external openconnect binary and cannot connect without one. Declaring it means
# `brew install --cask anyway-connect` leaves a working installation rather than an app
# that launches and then fails at the first connect.
#
# The uninstall and zap stanzas have real work to do. This app registers a *system*
# launchd daemon and, on the sudo path, may have installed root-owned files outside its
# bundle. Dragging the app to the Trash would leave all of that behind, including a
# sudoers rule — so uninstalling has to unregister and delete them explicitly.
#
# And because that uninstall deletes root-owned files that a LIVE tunnel depends on, it
# is guarded: see the early_script directive and scripts/cask-uninstall-guard.sh.
set -eu

VERSION="${1:?usage: make-cask.sh <version> <sha256> [url]}"
SHA="${2:?usage: make-cask.sh <version> <sha256> [url]}"
# The URL keeps Homebrew's #{version} interpolation so a version bump only ever touches
# the version and sha256 lines. Built with a plain if rather than "${3:-...}", because
# that form ends at the first unescaped } — which is inside #{version}, and silently
# produced a mangled URL.
if [ "$#" -ge 3 ]; then
    URL="$3"
else
    URL='https://github.com/kairyu/anyway-connect/releases/download/v#{version}/AnywayConnect-v#{version}.zip'
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
GUARD_FILE="$HERE/cask-uninstall-guard.sh"
TEARDOWN_FILE="$HERE/cask-uninstall-teardown.sh"
for f in "$GUARD_FILE" "$TEARDOWN_FILE"; do
    [ -r "$f" ] || { echo "make-cask.sh: missing $f" >&2; exit 1; }
done
# The guard goes in as a Ruby heredoc, indented to sit inside the stanza (<<~ strips the
# indent again), its comment lines dropped. \`brew style\` rejects quoting the delimiter,
# so Ruby would act on \`#{\`, \`#\$\`, \`#@\` and backslashes in it: refuse a guard with either, and one
# with a line that would end the heredoc early.
if grep -qE '^ *(GUARD|TEARDOWN) *$' "$GUARD_FILE" "$TEARDOWN_FILE"; then
    echo "make-cask.sh: a script contains a heredoc terminator line" >&2; exit 1
fi
if cat "$GUARD_FILE" "$TEARDOWN_FILE" | grep -v '^ *#' | grep -q -e '#[{$@]' -e '\\'; then
    echo "make-cask.sh: guard code contains #{, #$, #@ or a backslash, which the cask's heredoc would interpret" >&2; exit 1
fi
render() {
cat <<CASK
cask "anyway-connect" do
  version "${VERSION}"
  sha256 "${SHA}"

  # No \`verified:\` parameter. Homebrew deprecated it — it warns on every \`brew info\`
  # — because the default check already covers this case: the URL's host and path are
  # a prefix match for \`homepage\`, which is what \`verified:\` used to assert by hand.
  url "${URL}"
  name "AnywayConnect"
  desc "Menu bar client for OpenConnect-compatible SSL VPNs"
  homepage "https://github.com/kairyu/anyway-connect"

  livecheck do
    url :url
    strategy :github_latest
  end

  # The app updates itself with Sparkle. \`auto_updates true\` tells Homebrew so: \`brew
  # upgrade\` compares the installed app's own version with the tap's and leaves it alone
  # once the app has updated itself, and upgrades it as before if brew gets there first.
  # \`brew upgrade --greedy\` always reinstalls. brew's own recorded version may lag the
  # installed one by design.
  #
  # No blank line before depends_on: \`brew style\` puts auto_updates in depends_on's
  # stanza group.
  auto_updates true
  # The app drives an external openconnect binary; without one it launches but cannot
  # connect. vpnc-script comes from the same formula, along with thirteen transitive
  # dependencies of its own — gnutls, p11-kit, ca-certificates and so on — which is why
  # those appear in the dependency tree without being named here.
  #
  # xmlstarlet is needed by openconnect's *own* libexec/openconnect/csd-post.sh, which
  # this app runs for gateways that demand a posture check. The openconnect formula does
  # not declare it, so without this the script prints "xmlstarlet not found in path; CSD
  # token extraction may not work" to stderr and the connect fails for reasons the user
  # never sees. It is a leaf formula with no dependencies, so declaring it is cheap
  # insurance against an obscure failure on the one code path that needs it.
  depends_on formula: "openconnect"
  depends_on formula: "xmlstarlet"
  depends_on macos: :ventura

  app "AnywayConnect.app"

  # Refuse to touch an installation whose tunnel is up.
  #
  # The uninstall stanza below unregisters the privileged daemon and then deletes
  # /usr/local/libexec/anyway-connect, which is where route-wrapper.sh and vpnc-script
  # live: the --script openconnect was handed when the tunnel was built, and what it runs
  # at disconnect to put the routing table and the resolvers back. Deleted from under a
  # live tunnel, nothing is left to undo what the tunnel did, and the machine loses the
  # network in a way that waiting does not fix. \`brew upgrade\` runs that uninstall too.
  #
  # So the first directive, \`early_script\`, runs scripts/cask-uninstall-guard.sh,
  # inlined here and fed to \`/bin/sh -s\` on stdin; brew runs early_script before every
  # other directive, upgrades included, and a non-zero exit stops the uninstall with the
  # script's message. It replaced an \`uninstall_preflight\` Ruby block, which Homebrew 7
  # deprecates and warns about on every command that loads the cask; the suggested
  # \`uninstall_preflight_steps\` cannot inspect anything or refuse.
  #
  # Only the uninstall side is guarded. A plain install deletes nothing: it replaces the
  # bundle, which an orphaned tunnel survives.
  # Order and alphabetisation are what \`brew style\` enforces: launchctl before quit,
  # deletions last and sorted. The daemon is unregistered before the app is asked to
  # quit, and the root-owned paths are removed with it — dragging the app to the Trash
  # would leave a registered root daemon and a sudoers rule behind.
  uninstall early_script: {
              executable:   "/bin/sh",
              args:         ["-s"],
              input:        <<~GUARD,
@@GUARD@@
              GUARD
              # brew's error repeats the script's stderr, so printing it as it runs too
              # would show the refusal twice.
              print_stderr: false,
            },
            quit:         "me.kairyu.anywayconnect",
            # The daemon's job, the sudo rule, the root helper and the support files,
            # removed on uninstall only: an upgrade or reinstall keeps them, as a
            # Sparkle update does (scripts/cask-uninstall-teardown.sh). It asks sudo itself,
            # on uninstall only, so an upgrade needs no password.
            script:       {
              executable: "/bin/sh",
              args:       ["-s"],
              input:      <<~TEARDOWN,
@@TEARDOWN@@
              TEARDOWN
            }

  zap trash: [
    "~/.config/anyway-connect",
    "~/Library/Application Support/me.kairyu.anywayconnect",
    "~/Library/Caches/me.kairyu.anywayconnect",
    "~/Library/HTTPStorages/me.kairyu.anywayconnect",
    "~/Library/Preferences/me.kairyu.anywayconnect.plist",
  ]

  caveats <<~EOS
    AnywayConnect needs root to create the tunnel interface and edit the routing
    table. Open Settings > General > Privileged helper > Install and approve the
    background item when macOS asks. Until then, each connect prompts for sudo.

    To remove the privileged helper before uninstalling, use Remove in that same
    pane — it unregisters the daemon the way macOS expects.
  EOS
end
CASK
}
render | awk -v f="$GUARD_FILE" -v t="$TEARDOWN_FILE" '
    $0 == "@@TEARDOWN@@" {
        while ((getline l < t) > 0) if (l !~ /^ *#/ && l != "") print "                " l
        next
    }
    $0 == "@@GUARD@@" {
        # Its code only: the comments stay in the source file. The guard has no
        # heredoc lines starting with #, so dropping every # line is safe.
        while ((getline l < f) > 0) if (l !~ /^ *#/ && l != "") print "                " l
        next
    }
    { print }'
