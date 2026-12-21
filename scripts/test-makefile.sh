#!/usr/bin/env bash
# scripts/test-makefile.sh - fail when a scripts/test-*.sh file is not run by
# `make test-scripts`, so a new test cannot be added and then never run.
#
# The commands come from `make -n test-scripts`. Words after a # are a comment,
# so a script named only in a comment does not count as run.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)

# make passes its own flags to the make that runs this script through MAKEFLAGS;
# drop them so this make only prints the recipe.
commands=$(MAKEFLAGS='' MFLAGS='' make --no-print-directory -n -C "$repo" test-scripts)

# One word per line, up to the first word of a comment.
run=$(set -f; while read -r line; do
  for word in $line; do
    [[ "$word" == \#* ]] && break
    echo "${word#./}"
  done
done <<< "$commands")

missing=0
for path in "$repo"/scripts/test-*.sh; do
  script=scripts/${path##*/}
  if ! grep -Fqx -- "$script" <<< "$run"; then
    echo "error: $script is not run by make test-scripts; add it to the test-scripts target in the Makefile" >&2
    missing=1
  fi
done

exit "$missing"
