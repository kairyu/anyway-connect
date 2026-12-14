#!/bin/sh
# Decide whether a CI run touches anything but documentation.
#
#   sh scripts/ci-changes.sh <event> <base> <head>
#
# Prints exactly one line on stdout, `code=true` or `code=false`, in the format
# $GITHUB_OUTPUT expects; the reasoning goes to stderr, so it lands in the run log.
# ci.yml's `changes` job is the caller, and test/test-ci-changes.sh tests it.
#
#   pull_request  changed files are `git diff <base>...<head>`: what the branch changed
#                 since it left the base, not what the base has gained since.
#   push          changed files are `git diff <base>..<head>`, base being
#                 github.event.before.
#   anything else code=true.
#
# Fails closed. `code=false` is printed only when the file list was computed without
# error, is non-empty, and EVERY path in it is on the allowlist in is_docs() below. An
# all-zero or missing base, a commit that is not in this clone, a git error, an empty
# diff and an unknown event all print `code=true`, and so does any path that is not
# recognised. The exit status is always 0: a script that died would leave the caller
# with no output at all, which ci.yml also reads as "run everything", but saying so
# here keeps the reason in the log.

set -u

EVENT=${1:-}
BASE=${2:-}
HEAD=${3:-}

decide() {
    echo "ci-changes: $2" >&2
    echo "code=$1"
    exit 0
}

# The allowlist. Anything that does not match is code. Shell `case` patterns let `*`
# match `/`, so `*.md` is a Markdown file at any depth and `docs/*` is the whole tree.
# .github/ is tested first and is always code, even a Markdown file inside it: that
# directory is what defines CI, and "if in doubt, run everything" decides the tie.
is_docs() {
    case "$1" in
        .github/*) return 1 ;;
        *.md | docs/* | LICENSE | anyway-connect.code-workspace) return 0 ;;
        *) return 1 ;;
    esac
}

# A commit id, and nothing that git could read as an option or a revision expression.
is_sha() {
    case "$1" in
        '' | *[!0-9a-f]*) return 1 ;;
        *) return 0 ;;
    esac
}

case "$EVENT" in
    pull_request) RANGE="$BASE...$HEAD" ;;
    push)         RANGE="$BASE..$HEAD" ;;
    *)            decide true "event '$EVENT' is neither pull_request nor push; running everything" ;;
esac

for c in "$BASE" "$HEAD"; do
    is_sha "$c" || decide true "'$c' is not a commit id; running everything"
done
case "$BASE" in
    *[!0]*) ;;
    *) decide true "base is all zeros (a new branch, or no 'before' in the payload); running everything" ;;
esac
for c in "$BASE" "$HEAD"; do
    git rev-parse --verify --quiet "$c^{commit}" >/dev/null \
        || decide true "commit $c is not in this clone; running everything"
done

# --no-renames lists both sides of a rename, so moving a source file into docs/ still
# counts its old path. core.quotePath=true quotes an unusual name ("docs/\303\251.md"),
# which then matches no pattern above and counts as code, rather than being guessed at.
FILES=$(git -c core.quotePath=true diff --no-ext-diff --no-renames --name-only "$RANGE" 2>/dev/null) \
    || decide true "git diff $RANGE failed; running everything"
[ -n "$FILES" ] || decide true "git diff $RANGE lists no files; running everything"

CODE=false
while IFS= read -r f; do
    if is_docs "$f"; then
        echo "ci-changes:   docs  $f" >&2
    else
        echo "ci-changes:   code  $f" >&2
        CODE=true
    fi
done <<EOF
$FILES
EOF

if [ "$CODE" = true ]; then
    decide true "$RANGE changes code; running everything"
fi
decide false "$RANGE changes documentation only; the build is skipped"
