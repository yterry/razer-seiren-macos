#!/usr/bin/env bash
# scripts/test-package.sh - run scripts/package.sh in a temporary tree with fake
# build and signing tools, and check what it assembles and how it signs it.
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)
source_repo=$(dirname "$scripts_dir")
fixture=$(mktemp -d "${TMPDIR:-/tmp}/seiren package.XXXXXX")
trap 'rm -rf "${fixture:?}"' EXIT
repo="$fixture/repo"
app="$repo/dist/Seiren.app"
package_tmp="$fixture/tmp dir"
mkdir -p "$fixture/bin" "$package_tmp" "$repo"/{scripts,Sources/{seiren-mac,RNNoise}}
cp "$scripts_dir"/{package,write-checksum}.sh "$repo/scripts/"
cp "$source_repo"/Sources/seiren-mac/{Info.plist,Seiren.entitlements} "$repo/Sources/seiren-mac/"
cp "$source_repo"/{LICENSE,NOTICE} "$repo/"
cp "$source_repo/Sources/RNNoise/COPYING" "$repo/Sources/RNNoise/"
cp -R "$source_repo/Resources" "$repo/Resources"

# Every fake appends "== <tool>" and then its arguments, one per line, to $TRACE.
# $FAIL_ON names the one call that fails: iconutil or verify.
cat > "$fixture/bin/fake" <<'STUB'
#!/bin/bash
tool=${0##*/}
{ echo "== $tool"; printf '%s\n' "$@"; } >> "$TRACE"
case "$tool" in
  swift)
    bin="$PWD/.build/fixture"
    if [[ " $* " == *" --show-bin-path "* ]]; then
      echo "$bin"
    else
      mkdir -p "$bin"
      echo binary > "$bin/seiren-mac"
    fi
    ;;
  lipo) echo "$LIPO_ARCHS" ;;
  iconutil)
    [[ "$FAIL_ON" != iconutil && -d "$3" ]] || exit 1
    echo icns > "${!#}"
    ;;
  codesign)
    [[ "$1" != --verify || "$FAIL_ON" != verify ]] || exit 1
    while (($#)); do
      if [[ "$1" == --entitlements && ! -f "$2" ]]; then
        echo "$2: no such entitlements file" >&2
        exit 1
      fi
      shift
    done
    ;;
  sips|ditto) echo "$tool" > "${!#}" ;;
esac
STUB
chmod +x "$fixture/bin/fake"
for tool in swift lipo sips iconutil codesign ditto; do
  ln -s fake "$fixture/bin/$tool"
done
cat > "$repo/scripts/build-driver.sh" <<'STUB'
#!/bin/bash
{ echo "== build-driver"; echo "SIGN_ID=$SIGN_ID"; } >> "$TRACE"
mkdir -p dist/SeirenFX.driver/Contents/MacOS
echo driver > dist/SeirenFX.driver/Contents/MacOS/SeirenFX
STUB
chmod +x "$repo/scripts/build-driver.sh"

fail() {
  echo "$1" >&2
  cat "$fixture/output" "$fixture/trace" >&2
  exit 1
}

# run_package EXPECTED [NAME=VALUE...]
# env -i drops the caller's SIGN_ID, ARCHS and VERSION, so package.sh sees only
# the ones a case names.
run_package() {
  local expected=$1 result
  shift
  rm -rf "${repo:?}/dist" "${repo:?}/.build"
  mkdir "$repo/dist"
  : > "$fixture/trace"
  if env -i PATH="$fixture/bin:/usr/bin:/bin" TMPDIR="$package_tmp" TRACE="$fixture/trace" \
      "$@" "$repo/scripts/package.sh" > "$fixture/output" 2>&1; then
    result=success
  else
    result=failure
  fi
  [[ $result == "$expected" ]] || fail "Expected $expected, got $result for: $*"
}

# call TOOL N - print the arguments of the Nth call to TOOL, one per line.
call() {
  awk -v header="== $1" -v n="$2" \
    '/^== / { on = ($0 == header && ++seen == n); next } on' "$fixture/trace"
}

# has_args CALL ARG... - succeed when CALL holds these arguments in a row.
has_args() {
  local call=$1 args
  shift
  args=$(printf '%s\n' "$@")
  [[ $'\n'"$call"$'\n' == *$'\n'"$args"$'\n'* ]]
}

expect_iconset_removed() {
  local iconset
  iconset=$(call iconutil 1 | grep '\.iconset$') || fail "No iconset path was recorded"
  [[ ! -e "$(dirname "$iconset")" ]] || fail "The iconset's directory was left behind: $iconset"
  [[ "$iconset" == "$package_tmp"/* ]] || fail "The iconset was outside TMPDIR: $iconset"
}

expect_verified() {
  local verify
  verify=$(call codesign 2)
  has_args "$verify" --verify --strict || fail "No codesign --verify --strict call followed the signing call"
  [[ "${verify##*$'\n'}" == dist/Seiren.app ]] || fail "codesign verified something other than the app"
}

expect_no_zip() {
  if compgen -G "$repo/dist/*.zip" > /dev/null; then
    fail "A build that failed verification left a zip"
  fi
}

identity="Developer ID Application: Test (TEAM123456)"

run_package success
expect_iconset_removed
run_package failure FAIL_ON=iconutil
expect_iconset_removed
run_package failure FAIL_ON=verify
expect_iconset_removed
expect_no_zip
run_package failure FAIL_ON=verify SIGN_ID="$identity"
expect_iconset_removed
expect_no_zip

run_package success SIGN_ID="$identity"
signing=$(call codesign 1)
has_args "$signing" --options runtime || fail "The app was signed without the hardened runtime"
has_args "$signing" --timestamp || fail "The app was signed without a timestamp"
has_args "$signing" --entitlements Sources/seiren-mac/Seiren.entitlements \
  || fail "The app was signed without its entitlements"
has_args "$signing" --sign "$identity" || fail "The app was not signed with SIGN_ID"
[[ "${signing##*$'\n'}" == dist/Seiren.app ]] || fail "codesign signed something other than the app"
[[ "$(call build-driver 1)" == "SIGN_ID=$identity" ]] || fail "The driver build did not receive SIGN_ID"
expect_verified

# The release workflow passes an empty SIGN_ID for an unsigned build.
for unsigned in '' SIGN_ID=; do
  run_package success ${unsigned:+"$unsigned"}
  diff -u <(printf '%s\n' --force --sign - dist/Seiren.app) <(call codesign 1) \
    || fail "Unexpected ad-hoc signing call (${unsigned:-SIGN_ID unset})"
  expect_verified
done

run_package success VERSION=1.2.3 ARCHS="arm64 x86_64" LIPO_ARCHS="x86_64 arm64"
for key in CFBundleShortVersionString CFBundleVersion; do
  version=$(/usr/libexec/PlistBuddy -c "Print :$key" "$app/Contents/Info.plist")
  [[ "$version" == 1.2.3 ]] || fail "$key is $version, expected 1.2.3"
done
for file in Seiren-1.2.3.zip Seiren-1.2.3.zip.sha256; do
  [[ -f "$repo/dist/$file" ]] || fail "dist/$file is missing"
done
for file in en.lproj/Localizable.strings en.lproj/InfoPlist.strings AppIcon.icns \
    SeirenFX.driver/Contents/MacOS/SeirenFX; do
  [[ -f "$app/Contents/Resources/$file" ]] || fail "Contents/Resources/$file is missing"
done
expect_license() {
  cmp "$source_repo/$1" "$app/Contents/Resources/Licenses/$2" \
    || fail "Contents/Resources/Licenses/$2 is missing or differs from $1"
}
expect_license LICENSE LICENSE
expect_license NOTICE NOTICE
expect_license Sources/RNNoise/COPYING RNNoise-COPYING

run_package failure ARCHS="arm64 x86_64" LIPO_ARCHS=arm64
grep -Fq 'has no x86_64 slice' "$fixture/output" || fail "The missing x86_64 slice was not reported"

rm "$repo/Resources/AppIcon.png"
run_package success
[[ ! -e "$app/Contents/Resources/AppIcon.icns" ]] || fail "AppIcon.icns was built without a source icon"

echo "package.sh checks passed"
