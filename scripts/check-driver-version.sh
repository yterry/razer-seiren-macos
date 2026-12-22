#!/usr/bin/env bash
# scripts/check-driver-version.sh - fail when the Seiren FX driver changed since
# the last release without a higher version.
#
# Usage: scripts/check-driver-version.sh [repository]
#
# The app offers a driver update only when the bundled CFBundleShortVersionString
# is higher than the installed one, so a driver change without a higher version
# never reaches users who already have Seiren FX. The working tree, committed or
# not, is compared with the latest release tag reachable from HEAD. A new file
# counts even before git tracks it, unless git ignores it. A tag on HEAD itself
# is ignored, so a release is compared with the one before it.
set -euo pipefail

repo=${1:-$(cd "$(dirname "$0")/.." && pwd)}
plist=Driver/SeirenFX/Info.plist

# Prints the value of key $1 in the plist on standard input.
plist_value() {
  plutil -extract "$1" raw -o - -
}

version=$(plist_value CFBundleShortVersionString < "$repo/$plist")
build=$(plist_value CFBundleVersion < "$repo/$plist")
if [[ "$version" != "$build" ]]; then
  echo "error: $plist has CFBundleShortVersionString $version but CFBundleVersion $build; set both to the same version" >&2
  exit 1
fi

# Same tag rule as scripts/release-version.sh. --no-contains leaves out tags on HEAD.
tags=$(git -C "$repo" tag --merged HEAD --no-contains HEAD --sort=-version:refname)
tag=$(grep -Em1 '^v[0-9]+\.[0-9]+\.[0-9]+$' <<< "$tags" || true)
if [[ -z "$tag" ]]; then
  echo "Driver version comparison skipped: no earlier release tag is reachable from HEAD."
  exit 0
fi

files=(Driver/SeirenFX ':!Driver/SeirenFX/Tests.c')
changed=$(git -C "$repo" diff --name-only "$tag" -- "${files[@]}" &&
  git -C "$repo" ls-files --others --exclude-standard -- "${files[@]}" | sed 's/$/ (untracked)/')
if [[ -z "$changed" ]]; then
  echo "Seiren FX $version is unchanged since $tag."
  exit 0
fi

released=$(git -C "$repo" show "$tag:$plist" | plist_value CFBundleShortVersionString)
highest=$(printf '%s\n' "$released" "$version" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)
if [[ "$version" == "$released" || "$version" != "$highest" ]]; then
  cat >&2 <<MESSAGE
error: Seiren FX changed since $tag, but its version $version is not higher than $released, the version in $tag.
Changed files:
$changed
Raise CFBundleShortVersionString and CFBundleVersion in $plist, or the change never reaches users who already have Seiren FX.
MESSAGE
  exit 1
fi
echo "Seiren FX changed since $tag, and its version went up from $released to $version."
