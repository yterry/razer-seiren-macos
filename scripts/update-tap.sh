#!/usr/bin/env bash
# Bumps the razer-seiren cask in yterry/homebrew-tap to $VERSION so
# `brew upgrade` sees the new release. The release workflow's "Update Homebrew
# tap" step runs it after the GitHub release is published.
#
# Environment:
#   VERSION    the released version, without the leading v
#   SIGNED     "true" when the build is Developer-ID-signed and notarized
#   TAP_TOKEN  a token with Contents and Pull requests read/write on the tap
#
# Every outcome exits 0: the release is already published, so a failed bump
# prints a warning that names the manual step instead of failing the run.
#
# The bump lands via a pull request, not a direct push: the tap's main-branch
# ruleset requires pull requests with NO bypass actors, so a push to main is
# rejected for everyone - including this token (verified 2026-08-12, v1.2.0).
# With zero required approvals the pull request can merge immediately; squash
# keeps the tap history one commit per release.
set -uo pipefail

# The cask tells users releases are notarized, so Gatekeeper would block an
# ad-hoc build for every Homebrew user.
if [[ "${SIGNED:-}" != true ]]; then
  echo "v${VERSION} is not signed and notarized, so the Homebrew tap was left unchanged."
  exit 0
fi
if [[ -z "${TAP_TOKEN:-}" ]]; then
  echo "No HOMEBREW_TAP_TOKEN secret set - skipping tap bump."
  exit 0
fi

bump() {
  git clone "https://x-access-token:${TAP_TOKEN}@github.com/yterry/homebrew-tap.git" tap || return 1
  cd tap || return 1
  git checkout -b "cask-${VERSION}" || return 1
  ./scripts/bump-cask.sh "${VERSION}" || return 1
  git config user.name  "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git add Casks/razer-seiren.rb
  git diff --cached --quiet && { echo "cask already current"; return 0; }
  git commit -m "razer-seiren ${VERSION}" || return 1
  # Force-push: a rerun after a partial failure finds this branch already on
  # the remote with a divergent history. The branch is owned by this
  # automation and exists only to carry one bump, so overwriting it is what
  # makes the step idempotent.
  git push -u --force origin "cask-${VERSION}" || return 1
  # Same idempotency on the pull request: a rerun may find one already open
  # for this branch, which makes `gh pr create` fail - fall through and let
  # the merge (addressed by branch name) pick it up.
  GH_TOKEN="${TAP_TOKEN}" gh pr create --repo yterry/homebrew-tap \
    --title "razer-seiren ${VERSION}" \
    --body "Automated bump from the v${VERSION} release workflow." \
    || echo "gh pr create failed (the pull request may already exist) - trying the merge anyway."
  # A merge failure (e.g. a future required check) is downgraded to a
  # warning: the pull request stays open for a one-click manual merge, which
  # beats rebuilding the bump from scratch.
  GH_TOKEN="${TAP_TOKEN}" gh pr merge "cask-${VERSION}" \
    --repo yterry/homebrew-tap --squash --delete-branch \
    || echo "::warning::Tap pull request opened but auto-merge failed - merge \"razer-seiren ${VERSION}\" in yterry/homebrew-tap manually."
}

bump || echo "::warning::Homebrew tap bump failed - run scripts/bump-cask.sh ${VERSION} in the tap manually."
exit 0
