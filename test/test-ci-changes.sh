#!/bin/sh
#
# Tests scripts/ci-changes.sh, which decides whether a CI run may skip the build because
# only documentation changed. It is the one input that can turn the required `build`
# checks into a no-op, so every case where it could wrongly say "docs only" is pinned.
#
# A throwaway repository under /tmp, one commit per case branched from the same base,
# and the script run inside it exactly as ci.yml's `changes` job runs it. Nothing
# outside that repository is read or written, and it is deleted at the end.

set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
SCRIPT="$ROOT/scripts/ci-changes.sh"
REPO=$(mktemp -d /tmp/anyway-ci-changes.XXXXXX) || exit 1
trap 'rm -rf "$REPO"' EXIT

pass=0; fail=0

# Isolated from the user's git config: no signing, no hooks, a fixed identity.
g() {
    git -C "$REPO" -c user.name=ci-changes-test -c user.email=test@example.invalid \
        -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"
}

# expect <label> <expected code> <event> <base> <head>
expect() {
    got=$(cd "$REPO" && sh "$SCRIPT" "$3" "$4" "$5" 2>/dev/null)
    if [ "$got" = "code=$2" ]; then
        pass=$((pass + 1)); printf 'ok    %-52s %-13s code=%s\n' "$1" "$3" "$2"
    else
        fail=$((fail + 1)); printf 'FAIL  %-52s %-13s expected code=%s, got %s\n' "$1" "$3" "$2" "${got:-nothing}"
    fi
}

# A fresh commit on top of the base. The body runs inside the repository.
commit_on_base() {
    g checkout -q --detach "$B0" || exit 1
    (cd "$REPO" && eval "$1") || exit 1
    g add -A && g commit -q --allow-empty -m "$2" || exit 1
    g rev-parse HEAD
}

g init -q || exit 1
mkdir -p "$REPO/docs" "$REPO/scripts" "$REPO/src" "$REPO/.github/workflows"
printf 'readme\n'   > "$REPO/README.md"
printf 'features\n' > "$REPO/docs/FEATURES.md"
printf 'notes\n'    > "$REPO/docs/notes.txt"
printf 'echo x\n'   > "$REPO/scripts/x.sh"
printf 'main\n'     > "$REPO/src/main.swift"
printf '1.0.0\n'    > "$REPO/VERSION"
printf 'name: CI\n' > "$REPO/.github/workflows/ci.yml"
printf 'MIT\n'      > "$REPO/LICENSE"
g add -A && g commit -q -m base || exit 1
B0=$(g rev-parse HEAD)

# Both events see the same answer for a single commit on top of the base.
both() {
    expect "$1" "$2" pull_request "$B0" "$3"
    expect "$1" "$2" push         "$B0" "$3"
}

C=$(commit_on_base 'printf " \n" >> README.md' readme);                     both "only README.md"                       false "$C"
C=$(commit_on_base 'printf "more\n" >> docs/FEATURES.md' features);         both "only docs/FEATURES.md"                false "$C"
C=$(commit_on_base 'mkdir -p foo && printf "x\n" > foo/BAR.md' nested);     both "nested foo/BAR.md"                    false "$C"
C=$(commit_on_base 'printf "Apache\n" > LICENSE' license);                  both "only LICENSE"                         false "$C"
C=$(commit_on_base 'printf "{}\n" > anyway-connect.code-workspace' ws);     both "only anyway-connect.code-workspace"   false "$C"
C=$(commit_on_base 'printf " \n" >> README.md; printf "#\n" >> scripts/x.sh' mixed)
                                                                            both "README.md + scripts/x.sh"             true  "$C"
C=$(commit_on_base 'printf "1.0.1\n" > VERSION' version);                   both "only VERSION"                         true  "$C"
C=$(commit_on_base 'printf "#\n" >> .github/workflows/ci.yml' workflow);    both "only .github/workflows/ci.yml"        true  "$C"
C=$(commit_on_base 'printf "x\n" > .github/PULL_REQUEST_TEMPLATE.md' tmpl); both "a .md under .github/"                 true  "$C"
C=$(commit_on_base 'git mv docs/notes.txt src/notes.txt' ren1);             both "rename docs/notes.txt -> src/"        true  "$C"
C=$(commit_on_base 'git mv src/main.swift docs/main.swift' ren2);           both "rename src/main.swift -> docs/"       true  "$C"
C=$(commit_on_base 'git rm -q src/main.swift' del);                         both "delete src/main.swift"                true  "$C"
C=$(commit_on_base ':' empty);                                              both "empty commit (no files)"              true  "$C"

# Three dots on a pull request: a branch that changed only README.md is docs-only even
# though its base has since gained a code change, because the comparison is from where
# the branch left the base. Two dots would see the base's change too.
DOCS=$(commit_on_base 'printf " \n" >> README.md' branch)
MOVED=$(commit_on_base 'printf "#\n" >> scripts/x.sh' base-moved)
expect "PR: README.md only, base moved on with code"   false pull_request "$MOVED" "$DOCS"

ZERO=0000000000000000000000000000000000000000
MISSING=1234567890abcdef1234567890abcdef12345678
C=$(commit_on_base 'printf " \n" >> README.md' readme2)
expect "all-zero before"                               true  push          "$ZERO"    "$C"
expect "empty before"                                  true  push          ""         "$C"
expect "missing base commit"                           true  push          "$MISSING" "$C"
expect "missing base commit"                           true  pull_request  "$MISSING" "$C"
expect "missing head commit"                           true  pull_request  "$B0"      "$MISSING"
expect "base is not a commit id"                       true  push          "--all"    "$C"
expect "workflow_dispatch"                             true  workflow_dispatch "$B0"  "$C"
expect "no event"                                      true  ""            "$B0"      "$C"

# Unrelated history: no merge base, so git diff A...B fails; that must read as code.
g checkout -q --orphan lonely && g rm -rq --cached . && printf 'x\n' > "$REPO/README.md" \
    && g add README.md && g commit -q -m lonely || exit 1
LONELY=$(g rev-parse HEAD)
expect "PR with no merge base"                         true  pull_request  "$B0"      "$LONELY"

# Outside a repository at all: every git call fails.
got=$(cd / && sh "$SCRIPT" push "$B0" "$C" 2>/dev/null)
if [ "$got" = code=true ]; then
    pass=$((pass + 1)); printf 'ok    %-52s %-13s code=true\n' "not in a git repository" push
else
    fail=$((fail + 1)); printf 'FAIL  %-52s expected code=true, got %s\n' "not in a git repository" "${got:-nothing}"
fi

printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
