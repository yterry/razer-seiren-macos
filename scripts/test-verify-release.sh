#!/usr/bin/env bash
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)
fixture_dir=$(mktemp -d "${TMPDIR:-/tmp}/seiren verifier.XXXXXX")
trap 'rm -rf "${fixture_dir:?}"' EXIT
app="$fixture_dir/Seiren.app"
driver="$app/Contents/Resources/SeirenFX.driver"
archive="$fixture_dir/Seiren-1.2.3.zip"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/en.lproj" "$driver/Contents/MacOS"
touch "$app/Contents/MacOS/seiren-mac" "$driver/Contents/MacOS/SeirenFX" \
  "$app/Contents/Resources/en.lproj/Localizable.strings"
/usr/libexec/PlistBuddy -c 'Add :CFBundleShortVersionString string 1.2.3' "$app/Contents/Info.plist"
ditto -c -k --keepParent "$app" "$archive"
"$scripts_dir/write-checksum.sh" "$archive"

export NOTARIZATION_LOG="$fixture_dir/notarization.log"
run_fixture() {
  local signed=$1 scenario=$2 expected_status=$3 diagnostic=$4 version=${5:-1.2.3}
  local output status=0
  : > "$NOTARIZATION_LOG"
  output=$(PATH="$scripts_dir/fixtures/verify-release:$PATH" TMPDIR="$fixture_dir" \
    SIGNED="$signed" SCENARIO="$scenario" "$scripts_dir/verify-release.sh" "$archive" "$version" 2>&1) || status=$?
  if [[ "$status" -ne "$expected_status" || "$output" != *"$diagnostic"* ]]; then
    printf 'FAIL %s (SIGNED=%s): expected exit %s and "%s", got exit %s\n%s\n' \
      "$scenario" "$signed" "$expected_status" "$diagnostic" "$status" "$output" >&2
    exit 1
  fi
  if [[ "$signed" == false && -s "$NOTARIZATION_LOG" ]]; then
    echo "FAIL $scenario: ad-hoc verification invoked $(cat "$NOTARIZATION_LOG")" >&2
    exit 1
  fi
  echo "PASS $scenario (SIGNED=$signed)"
}

verified="==> verified $archive (1.2.3)"
run_fixture true valid 0 "$verified"
run_fixture true ticket 65 'does not have a ticket stapled to it'
run_fixture true assessment 1 'error: Gatekeeper assessment failed:'
run_fixture true source 1 'error: Gatekeeper did not report a notarized Developer ID'
run_fixture true entitlement 1 'error: microphone entitlement is not enabled'
run_fixture true runtime 1 'error: app is missing the hardened runtime flag'
run_fixture true team 1 'error: driver and app team identifiers differ'

run_fixture false valid 0 "$verified"
for bundle in Seiren.app SeirenFX.driver; do
  run_fixture false "signature-$bundle" 1 "$bundle: invalid signature"
done
for binary in seiren-mac SeirenFX; do
  for arch in arm64 x86_64; do
    run_fixture false "slice-$binary-$arch" 1 "$binary is missing architecture $arch"
  done
done
run_fixture false version 1 'error: expected version 2.0.0, found 1.2.3' 2.0.0
