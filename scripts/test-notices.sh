#!/usr/bin/env bash
# scripts/test-notices.sh - fail when NOTICE leaves out a copyright holder that
# Sources/RNNoise/COPYING names in the lines before its first blank line.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/seiren notices.XXXXXX")
trap 'rm -rf "${fixture:?}"' EXIT

# "Copyright (c) 2001-2009, 2020 A Holder" becomes "A Holder".
holders=$(awk '/^[[:space:]]*$/ { exit } /^Copyright \(c\)/' "$repo/Sources/RNNoise/COPYING" \
  | sed -E 's/^Copyright \(c\)//; s/[0-9]{4}(-[0-9]{4})?//g; s/,//g; s/^ +//')
if [[ -z "$holders" ]]; then
  echo "error: no copyright holders found in Sources/RNNoise/COPYING" >&2
  exit 1
fi

# check_notice FILE - report every holder that is not on one line of FILE.
check_notice() {
  local holder missing=0
  while read -r holder; do
    if ! grep -Fq -- "$holder" "$1"; then
      echo "error: NOTICE does not name $holder" >&2
      missing=1
    fi
  done <<< "$holders"
  return "$missing"
}

check_notice "$repo/NOTICE"

removed=${holders%%$'\n'*}
notice=$(< "$repo/NOTICE")
printf '%s\n' "${notice//"$removed"/}" > "$fixture/NOTICE"
if output=$(check_notice "$fixture/NOTICE" 2>&1); then
  echo "error: a NOTICE without $removed was accepted" >&2
  exit 1
fi
if [[ "$output" != "error: NOTICE does not name $removed" ]]; then
  printf 'error: unexpected report for a NOTICE without %s:\n%s\n' "$removed" "$output" >&2
  exit 1
fi

echo "NOTICE names every copyright holder in COPYING"
