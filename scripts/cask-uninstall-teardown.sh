#!/bin/sh
#
# The Homebrew cask's privileged teardown, inlined by make-cask.sh as the uninstall
# stanza's `script:` (after the guard and after the app has quit). It runs as the user
# and asks sudo itself, only on an uninstall: with `sudo: true` brew would ask for the
# password before every upgrade too, just for the script to remove nothing.
#
# On `brew uninstall` it removes what the app installed outside its bundle: the
# privileged daemon's job, the sudo rule, the root helper and the support files in
# /usr/local/libexec/anyway-connect. On `brew upgrade` and `brew reinstall` it removes
# nothing: the new version is the same app, as after a Sparkle update, and its first
# launch offers to refresh files that changed (SupportFileRefresh). That is what lets an
# upgrade run with the tunnel up, and without reinstalling the helper afterwards.
#
# brew runs every command as ".../Homebrew/brew.rb <command>"; the command is read from
# this script's ancestors (through sudo). Not found means an uninstall.
#
# Seam for test/test-cask-guard.sh: ANYWAY_TEARDOWN_DRY_RUN=1 prints the commands
# instead of running them.
brew_command() {
    p=$PPID
    for _ in 1 2 3 4 5 6 7 8; do
        case "$p" in '' | *[!0-9]* | 0 | 1) return 0 ;; esac
        args=$(/bin/ps -o args= -p "$p" </dev/null 2>/dev/null)
        case "$args" in
            *"/Homebrew/brew.rb upgrade"* | *"/Homebrew/brew.rb reinstall"*)
                echo "${args#*/Homebrew/brew.rb }" | /usr/bin/awk '{print $1}'
                return 0 ;;
        esac
        p=$(/bin/ps -o ppid= -p "$p" </dev/null 2>/dev/null | /usr/bin/tr -d ' ')
    done
}
command=$(brew_command)
if [ -n "$command" ]; then
    echo "AnywayConnect: $command keeps the privileged daemon, the sudo rule and /usr/local/libexec/anyway-connect."
    exit 0
fi
run() {
    if [ "${ANYWAY_TEARDOWN_DRY_RUN:-}" = 1 ]; then echo "would run: $*"; else /usr/bin/sudo -- "$@" </dev/null; fi
}
label=me.kairyu.anywayconnect.privhelper
# What brew's `launchctl:` directive did: stop the job in the system domain. Either
# call may find nothing, which is fine.
run /bin/launchctl bootout "system/$label" 2>/dev/null || run /bin/launchctl remove "$label" 2>/dev/null
run /bin/rm -f /etc/sudoers.d/anyway-connect
run /bin/rm -rf /usr/local/libexec/anyway-connect
run /bin/rm -f /usr/local/sbin/anyway-root-helper.sh
exit 0
