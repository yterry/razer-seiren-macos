#!/usr/bin/env bash
# scripts/test-makefile.sh - fail when a scripts/test-*.sh file is not run by
# `make test-scripts`, so a new test cannot be added and then never run, or when
# a signed release target runs without SIGN_ID.
#
# The commands come from `make -n test-scripts`. Words after a # are a comment,
# so a script named only in a comment does not count as run.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)

# Prints the recipe of the given targets. make passes its own flags to the make
# that runs this script through MAKEFLAGS; drop them so this make only prints.
dry_run() {
  env -u SIGN_ID MAKEFLAGS='' MFLAGS='' make --no-print-directory -n -C "$repo" "$@"
}

commands=$(dry_run test-scripts)

# One word per line, up to the first word of a comment.
run=$(set -f; while read -r line; do
  for word in $line; do
    [[ "$word" == \#* ]] && break
    echo "${word#./}"
  done
done <<< "$commands")

failed=0
for path in "$repo"/scripts/test-*.sh; do
  script=scripts/${path##*/}
  if ! grep -Fqx -- "$script" <<< "$run"; then
    echo "error: $script is not run by make test-scripts; add it to the test-scripts target in the Makefile" >&2
    failed=1
  fi
done

# Without SIGN_ID, package.sh would build an ad-hoc app under the release name.
for arguments in release-signed 'release-signed SIGN_ID=' notarize 'notarize SIGN_ID='; do
  # shellcheck disable=SC2086 # Each word is one argument.
  if output=$(dry_run $arguments 2>&1); then
    printf 'error: make %s succeeded without a SIGN_ID:\n%s\n' "$arguments" "$output" >&2
    failed=1
  elif [[ "$output" != *SIGN_ID* || "$output" == *scripts/package.sh* ]]; then
    printf 'error: make %s did not stop with an error that names SIGN_ID before scripts/package.sh:\n%s\n' "$arguments" "$output" >&2
    failed=1
  fi
done
for arguments in 'release-signed SIGN_ID=x' app release-unsigned; do
  # shellcheck disable=SC2086 # Each word is one argument.
  if ! output=$(dry_run $arguments 2>&1); then
    printf 'error: make %s failed:\n%s\n' "$arguments" "$output" >&2
    failed=1
  fi
done

exit "$failed"
