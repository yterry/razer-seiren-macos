#!/usr/bin/env bash
set -euo pipefail

driver_plist="$(dirname "$0")/../Driver/SeirenFX/Info.plist"
driver_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$driver_plist")
install_url=https://github.com/yterry/razer-seiren-macos/blob/main/README.md#install
echo "Seiren v${VERSION} for macOS."
if [[ "$SIGNED" == true ]]; then
  cat <<EOF
Signed with a Developer ID and notarized by Apple.
Follow the [Homebrew install instructions]($install_url) or download the zip below.
To update with Homebrew, run \`brew update && brew upgrade --cask razer-seiren\`.
EOF
else
  cat <<EOF
This build is ad-hoc signed and has not been notarized by Apple.
Download the zip below and follow the [install instructions]($install_url) if Gatekeeper blocks the app.
EOF
fi
echo "macOS asks for microphone access when you first enable monitoring."
echo "The Lighting menu asks for Input Monitoring on first use."
echo "This release includes Seiren FX $driver_version."
