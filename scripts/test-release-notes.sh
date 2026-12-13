#!/usr/bin/env bash
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)
install_url=https://github.com/yterry/razer-seiren-macos/blob/main/README.md#install
driver_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$scripts_dir/../Driver/SeirenFX/Info.plist")

if ! grep -Eiq '^#{1,6}[[:space:]]+Install[[:space:]]*$' "$scripts_dir/../README.md"; then
  echo "The README has no Install heading for the release notes to link to." >&2
  exit 1
fi

expect_text() {
  if ! grep -Fq -- "$1" <<< "$notes"; then
    printf 'Expected %s in release notes:\n%s\n' "$1" "$notes" >&2
    exit 1
  fi
}

for signed in true false ''; do
  # The signing step has an empty output when skipped on a pull request.
  notes=$(VERSION=2.3.4 SIGNED="$signed" "$scripts_dir/write-release-notes.sh")
  expect_text 'v2.3.4'
  expect_text "]($install_url)"
  expect_text 'microphone access when you first enable monitoring'
  if [[ "$(tail -n 1 <<< "$notes")" != "This release includes Seiren FX $driver_version." ]]; then
    printf 'Expected Seiren FX %s in the last line of the release notes:\n%s\n' "$driver_version" "$notes" >&2
    exit 1
  fi
  if [[ "$signed" == true ]]; then
    expect_text 'Signed with a Developer ID and notarized by Apple'
    expect_text 'brew update && brew upgrade --cask razer-seiren'
  else
    expect_text 'ad-hoc signed and has not been notarized'
    expect_text 'if Gatekeeper blocks the app'
    if grep -Fq 'brew install --cask' <<< "$notes"; then
      echo "The ad-hoc note suggests installing the cask as a Gatekeeper workaround." >&2
      exit 1
    fi
  fi
done
