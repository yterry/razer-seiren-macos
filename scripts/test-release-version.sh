#!/usr/bin/env bash
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)

expect_version() {
  local expected=$1 actual
  shift
  if ! actual=$("$scripts_dir/release-version.sh" "$@"); then
    printf 'release-version.sh %s failed, expected %s\n' "$*" "$expected" >&2
    exit 1
  fi
  if [[ "$actual" != "$expected" ]]; then
    printf 'release-version.sh %s printed %s, expected %s\n' "$*" "$actual" "$expected" >&2
    exit 1
  fi
}

expect_version 1.6.0 push v1.6.0 ''
expect_version 0.0.0-dryrun workflow_dispatch main 0.0.0-dryrun
expect_version 0.0.0-pr pull_request 123/merge ''

for tag in v1.6 v1.6.0-rc1 v1.6.0.1 1.6.0 vnext; do
  if error=$("$scripts_dir/release-version.sh" push "$tag" '' 2>&1); then
    printf 'release-version.sh accepted the tag %s and printed %s\n' "$tag" "$error" >&2
    exit 1
  fi
  if [[ "$error" != *"'$tag'"* || "$error" != *"three dot-separated numbers, such as v1.6.0"* ]]; then
    printf 'The error for the tag %s does not name the tag and the accepted format:\n%s\n' "$tag" "$error" >&2
    exit 1
  fi
done
