#!/usr/bin/env bash
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/seiren tap.XXXXXX")
trap 'rm -rf "${fixture:?}"' EXIT
mkdir -p "$fixture/bin"
for tool in bash mkdir chmod; do
  ln -s "$(command -v "$tool")" "$fixture/bin/$tool"
done
token=test-tap-token

# Both stubs record their calls in $TRACE and fail a call named in the
# comma-separated $FAIL_ON. A clone leaves a stub bump-cask.sh in the checkout.
# `git diff --cached --quiet` reports a change unless $CASK_CURRENT is true.
cat > "$fixture/bin/git" <<'STUB'
#!/bin/bash
case "$1" in
  clone)
    echo "git clone $2 $3" >> "$TRACE"
    mkdir -p "$3/scripts"
    printf '#!/bin/bash\necho "bump-cask.sh $*" >> "$TRACE"\n' > "$3/scripts/bump-cask.sh"
    chmod +x "$3/scripts/bump-cask.sh"
    ;;
  config|add) ;;
  diff) [[ "$CASK_CURRENT" == true ]] ;;
  *) echo "git $*" >> "$TRACE"; [[ ",$FAIL_ON," != *",git $1,"* ]] ;;
esac
STUB
cat > "$fixture/bin/gh" <<'STUB'
#!/bin/bash
echo "gh $* (token $GH_TOKEN)" >> "$TRACE"
[[ ",$FAIL_ON," != *",gh $1 $2,"* ]]
STUB
chmod +x "$fixture/bin"/{git,gh}

fail() {
  echo "$1" >&2
  cat "$fixture/output" "$fixture/calls" >&2
  exit 1
}

# run_tap SIGNED TAP_TOKEN [CASK_CURRENT] [FAIL_ON]
run_tap() {
  local work
  work=$(mktemp -d "$fixture/work.XXXXXX")
  : > "$fixture/calls"
  ( cd "$work" && env -i PATH="$fixture/bin" TRACE="$fixture/calls" VERSION=1.2.3 \
      SIGNED="$1" TAP_TOKEN="$2" CASK_CURRENT="${3:-false}" FAIL_ON="${4:-}" \
      "$scripts_dir/update-tap.sh" ) > "$fixture/output" 2>&1 \
    || fail "update-tap.sh exited non-zero for SIGNED=$1 CASK_CURRENT=${3:-false} FAIL_ON=${4:-}"
  if grep -Fq "$token" "$fixture/output"; then
    fail "The tap token appeared in the output"
  fi
}

expect_output() {
  grep -Fq -- "$1" "$fixture/output" || fail "Expected \"$1\" in the output"
}

expect_no_calls() {
  [[ ! -s "$fixture/calls" ]] || fail "$1"
}

clone="git clone https://x-access-token:$token@github.com/yterry/homebrew-tap.git tap"
pr_create="gh pr create --repo yterry/homebrew-tap --title razer-seiren 1.2.3 --body Automated bump from the v1.2.3 release workflow. (token $token)"
pr_merge="gh pr merge cask-1.2.3 --repo yterry/homebrew-tap --squash --delete-branch (token $token)"

run_tap true "$token"
diff -u - "$fixture/calls" <<EXPECTED || fail "Unexpected calls for a signed release"
$clone
git checkout -b cask-1.2.3
bump-cask.sh 1.2.3
git commit -m razer-seiren 1.2.3
git push -u --force origin cask-1.2.3
$pr_create
$pr_merge
EXPECTED
if grep -Fq '::warning::' "$fixture/output"; then
  fail "A successful bump printed a warning"
fi

run_tap true "$token" true
expect_output 'cask already current'
diff -u - "$fixture/calls" <<EXPECTED || fail "A current cask still committed, pushed or opened a pull request"
$clone
git checkout -b cask-1.2.3
bump-cask.sh 1.2.3
EXPECTED

# The signing step writes signed=false for an ad-hoc tag build; an empty value
# means the step did not run.
for unsigned in false ''; do
  run_tap "$unsigned" "$token"
  expect_no_calls "An unsigned build (SIGNED=$unsigned) ran git or gh"
  expect_output 'v1.2.3 is not signed and notarized, so the Homebrew tap was left unchanged.'
done

run_tap true ''
expect_no_calls "A run without a token ran git or gh"
expect_output 'No HOMEBREW_TAP_TOKEN secret set'

run_tap true "$token" false 'gh pr create'
grep -Fxq -- "$pr_merge" "$fixture/calls" || fail "A failed gh pr create skipped the merge"

run_tap true "$token" false 'gh pr merge'
expect_output '::warning::'
expect_output 'merge "razer-seiren 1.2.3" in yterry/homebrew-tap manually'

run_tap true "$token" false 'git push'
expect_output '::warning::Homebrew tap bump failed - run scripts/bump-cask.sh 1.2.3 in the tap manually.'
if grep -q '^gh ' "$fixture/calls"; then
  fail "A failed push still reached gh"
fi
