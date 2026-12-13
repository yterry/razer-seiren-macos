#!/usr/bin/env bash
# Run build-driver.sh and install-driver.sh in a temporary tree with a fake
# clang and codesign. Every install-driver.sh case stops before it would change
# anything, because the test refuses to run as root.
set -euo pipefail

if [[ "${EUID}" -eq 0 ]]; then
  echo "error: run this test without root, so install-driver.sh cannot install anything" >&2
  exit 1
fi

root=$(cd "$(dirname "$0")/.." && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/seiren driver.XXXXXX")
trap 'rm -rf "${fixture:?}"' EXIT
mkdir -p "$fixture"/{scripts,Driver,bin}
cp "$root"/scripts/{build,install}-driver.sh "$fixture/scripts/"
cp -R "$root/Driver/SeirenFX" "$fixture/Driver/"
dist="$fixture/dist"
bundle="$dist/SeirenFX.driver"

# FAIL names the step that fails: clang, sign, verify or move.
cat > "$fixture/bin/clang" <<'STUB'
#!/bin/bash
echo "$*" >> "$CLANG_CALLS"
[[ "${FAIL:-}" != clang ]] || exit 1
while [[ "$1" != -o ]]; do shift; done
echo "new binary" > "$2"
STUB
cat > "$fixture/bin/codesign" <<'STUB'
#!/bin/bash
step=sign
[[ "$1" != --verify ]] || step=verify
[[ "${FAIL:-}" != "$step" ]]
STUB
# The failing move is the one that puts the new bundle in place.
cat > "$fixture/bin/mv" <<'STUB'
#!/bin/bash
if [[ "${FAIL:-}" == move ]] && grep -qs "new binary" "${@: -2:1}/Contents/MacOS/SeirenFX"; then
  exit 1
fi
exec /bin/mv "$@"
STUB
chmod +x "$fixture/bin"/*

fail() {
  echo "FAIL: $1" >&2
  cat "$fixture/stdout" "$fixture/stderr" >&2
  exit 1
}

# run <failing step, or ""> <script> [args...]: sets $status, saves both outputs.
run() {
  local failing=$1 script=$2
  shift 2
  status=0
  PATH="$fixture/bin:$PATH" SIGN_ID="" FAIL="$failing" CLANG_CALLS="$fixture/clang-calls" \
    "$fixture/scripts/$script" "$@" > "$fixture/stdout" 2> "$fixture/stderr" || status=$?
}

# make_bundle <binary text>: a complete bundle in dist, and nothing else there.
make_bundle() {
  rm -rf "${dist:?}"
  mkdir -p "$bundle/Contents/MacOS"
  echo "$1" > "$bundle/Contents/MacOS/SeirenFX"
  echo "$1 plist" > "$bundle/Contents/Info.plist"
}

for script in build install; do
  bash -n "$fixture/scripts/$script-driver.sh"
done

# --- build-driver.sh -------------------------------------------------------
for step in clang sign verify move; do
  rm -rf "${dist:?}"
  run "$step" build-driver.sh
  [[ $status -ne 0 ]] || fail "build with a failing $step exited 0"
  [[ ! -e "$bundle" ]] || fail "build with a failing $step left a bundle in dist"
  [[ -z "$(ls -A "$dist")" ]] || fail "build with a failing $step left files in dist: $(ls -A "$dist")"

  make_bundle "previous"
  rm -rf "${fixture:?}/previous"
  cp -R "$bundle" "$fixture/previous"
  run "$step" build-driver.sh
  [[ $status -ne 0 ]] || fail "rebuild with a failing $step exited 0"
  diff -r "$fixture/previous" "$bundle" || fail "rebuild with a failing $step changed the previous bundle"
  [[ "$(ls -A "$dist")" == SeirenFX.driver ]] || fail "rebuild with a failing $step left files in dist: $(ls -A "$dist")"
done

check_built() {
  [[ $status -eq 0 ]] || fail "$1 exited $status"
  [[ "$(cat "$bundle/Contents/MacOS/SeirenFX")" == "new binary" ]] || fail "$1 did not put the new binary in dist"
  cmp "$root/Driver/SeirenFX/Info.plist" "$bundle/Contents/Info.plist" || fail "$1 did not put Info.plist in dist"
  [[ "$(ls -A "$bundle")" == Contents ]] || fail "$1 left extra files in the bundle: $(ls -A "$bundle")"
  [[ "$(ls -A "$dist")" == SeirenFX.driver ]] || fail "$1 left files in dist: $(ls -A "$dist")"
}

rm -rf "${dist:?}"
: > "$fixture/clang-calls"
run "" build-driver.sh
check_built "a first build"
grep -Fq -- "-arch arm64 -arch x86_64 -bundle -mmacosx-version-min=13.0" "$fixture/clang-calls" \
  || fail "unexpected clang call: $(cat "$fixture/clang-calls")"

make_bundle "previous"
run "" build-driver.sh
check_built "a rebuild"

# --- install-driver.sh -----------------------------------------------------
expect_usage() {
  run "" install-driver.sh "$@"
  [[ $status -eq 2 ]] || fail "install-driver.sh $* exited $status, expected 2"
  [[ "$(head -n 1 "$fixture/stderr")" == "usage: install-driver.sh [--uninstall]"* ]] \
    || fail "install-driver.sh $* did not print its usage"
  [[ ! -s "$fixture/stdout" ]] || fail "install-driver.sh $* printed to standard output"
}

# expect_error <text> <failing step, or ""> [args...]: exit 1, and the first
# line about the problem or about root is the one that contains <text>.
expect_error() {
  local text=$1 failing=$2
  shift 2
  run "$failing" install-driver.sh "$@"
  [[ $status -eq 1 ]] || fail "install-driver.sh $* exited $status, expected 1 ($text)"
  grep -m 1 '^error:' "$fixture/stderr" | grep -Fq -- "$text" \
    || fail "install-driver.sh $* did not report: $text"
}

make_bundle "complete"
expect_usage uninstall
expect_usage --remove
expect_usage --uninstall extra
expect_error "must run as root" ""
expect_error "signature" verify

rm "$bundle/Contents/Info.plist"
expect_error "Contents/Info.plist" ""

make_bundle "complete"
rm "$bundle/Contents/MacOS/SeirenFX"
expect_error "Contents/MacOS/SeirenFX" ""

# Uninstalling does not need a built driver.
rm -rf "${dist:?}"
expect_error "must run as root" "" --uninstall

echo "driver build and install script tests passed"
