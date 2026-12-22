#!/usr/bin/env bash
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)
fixture_dir=$(mktemp -d "${TMPDIR:-/tmp}/seiren verifier.XXXXXX")
trap 'rm -rf "${fixture_dir:?}"' EXIT

# Build a fixture app in a new directory named $1, delete the path $2 inside the
# app when given, zip it with its checksum, and print the archive's path.
make_archive() {
  local dir="$fixture_dir/$1"
  local app="$dir/Seiren.app" archive="$dir/Seiren-1.2.3.zip"
  local driver="$app/Contents/Resources/SeirenFX.driver" licenses="$app/Contents/Resources/Licenses" file
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/en.lproj" "$driver/Contents/MacOS" "$licenses"
  touch "$app/Contents/MacOS/seiren-mac" "$driver/Contents/MacOS/SeirenFX" \
    "$app/Contents/Resources/en.lproj/Localizable.strings" \
    "$app/Contents/Resources/en.lproj/InfoPlist.strings"
  for file in LICENSE NOTICE RNNoise-COPYING; do echo "$file text" > "$licenses/$file"; done
  /usr/libexec/PlistBuddy -c 'Add :CFBundleShortVersionString string 1.2.3' "$app/Contents/Info.plist" > /dev/null
  if [[ -n "${2:-}" ]]; then rm -r "${app:?}/$2"; fi
  ditto -c -k --keepParent "$app" "$archive"
  "$scripts_dir/write-checksum.sh" "$archive" > /dev/null
  echo "$archive"
}
archive=$(make_archive valid)

export NOTARIZATION_LOG="$fixture_dir/notarization.log"
run_fixture() {
  local signed=$1 scenario=$2 expected_status=$3 diagnostic=$4 version=${5:-1.2.3} zip=${6:-$archive}
  local output status=0
  : > "$NOTARIZATION_LOG"
  output=$(PATH="$scripts_dir/fixtures/verify-release:$PATH" TMPDIR="$fixture_dir" \
    SIGNED="$signed" SCENARIO="$scenario" "$scripts_dir/verify-release.sh" "$zip" "$version" 2>&1) || status=$?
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
run_fixture true entitlement-absent 1 'error: microphone entitlement is not enabled'
run_fixture true runtime 1 'error: app is missing the hardened runtime flag'
run_fixture true team 1 'error: driver and app team identifiers differ'
run_fixture true team-absent 1 'error: app has no team identifier'

run_fixture false valid 0 "$verified"
for bundle in Seiren.app SeirenFX.driver; do
  run_fixture false "signature-$bundle" 1 "$bundle: invalid signature"
done
for binary in seiren-mac SeirenFX; do
  for arch in arm64 x86_64; do
    run_fixture false "slice-$binary-$arch" 1 "error: $binary has no $arch slice"
  done
done
run_fixture false version 1 'error: expected version 2.0.0, found 1.2.3' 2.0.0

tampered=$(make_archive tampered)
printf 'x' >> "$tampered"
run_fixture false tampered 1 'error: archive checksum does not match' 1.2.3 "$tampered"

no_checksum=$(make_archive no-checksum)
rm "$no_checksum.sha256"
run_fixture false no-checksum 1 "error: $no_checksum.sha256 is missing" 1.2.3 "$no_checksum"

bad_checksum=$(make_archive bad-checksum)
echo "not-a-digest  ${bad_checksum##*/}" > "$bad_checksum.sha256"
run_fixture false bad-checksum 1 'error: invalid SHA-256 checksum file' 1.2.3 "$bad_checksum"

# The digest is right, but shasum -c looks for the zip under dist/ and fails.
dist_name=$(make_archive dist-name)
echo "$(awk '{print $1}' "$dist_name.sha256")  dist/Seiren-1.2.3.zip" > "$dist_name.sha256"
run_fixture false dist-name 1 \
  "error: $dist_name.sha256 names dist/Seiren-1.2.3.zip, expected Seiren-1.2.3.zip" 1.2.3 "$dist_name"

# A zip made without --keepParent holds the app's contents but no Seiren.app.
no_app=$(make_archive no-app)
ditto -c -k "${no_app%/*}/Seiren.app" "$no_app"
"$scripts_dir/write-checksum.sh" "$no_app" > /dev/null
run_fixture false no-app 1 'error: Seiren.app is missing from the archive' 1.2.3 "$no_app"

run_fixture false no-driver 1 'error: SeirenFX.driver is missing from the app' 1.2.3 \
  "$(make_archive no-driver Contents/Resources/SeirenFX.driver)"
for strings in Localizable.strings InfoPlist.strings; do
  run_fixture false "no-$strings" 1 "error: en.lproj/$strings is missing from the app" 1.2.3 \
    "$(make_archive "no-$strings" "Contents/Resources/en.lproj/$strings")"
done
for file in LICENSE NOTICE RNNoise-COPYING; do
  no_license=$(make_archive "no-$file" "Contents/Resources/Licenses/$file")
  for signed in true false; do
    run_fixture "$signed" "no-$file" 1 "error: Licenses/$file is missing from the app" 1.2.3 "$no_license"
  done
done

empty_notice=$(make_archive empty-NOTICE)
: > "${empty_notice%/*}/Seiren.app/Contents/Resources/Licenses/NOTICE"
ditto -c -k --keepParent "${empty_notice%/*}/Seiren.app" "$empty_notice"
"$scripts_dir/write-checksum.sh" "$empty_notice" > /dev/null
run_fixture false empty-NOTICE 1 'error: Licenses/NOTICE is missing from the app' 1.2.3 "$empty_notice"

run_fixture false no-version 1 'error: Info.plist has no CFBundleShortVersionString' 1.2.3 \
  "$(make_archive no-version Contents/Info.plist)"
