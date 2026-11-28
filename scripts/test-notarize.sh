#!/usr/bin/env bash
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/seiren notary.XXXXXX")
trap 'rm -rf "${fixture:?}"' EXIT
mkdir -p "$fixture"/{scripts,bin,dist/Seiren.app}
cp "$scripts_dir"/{notarize,write-checksum}.sh "$fixture/scripts/"
for tool in bash dirname basename python3 seq rm shasum tee; do
  ln -s "$(command -v "$tool")" "$fixture/bin/$tool"
done

# Submit and info each consume one scripted response per call. An empty line
# simulates a command that fails without returning JSON.
cat > "$fixture/bin/xcrun" <<'STUB'
#!/bin/bash
case "$1 $2" in
  "notarytool submit") echo submit >> "$TRACE"; IFS= read -r reply <&3 || exit 1 ;;
  "notarytool info") echo "info $3" >> "$TRACE"; IFS= read -r reply <&4 || exit 1 ;;
  "notarytool log") echo "log $3" >> "$TRACE"; exit 0 ;;
  "stapler staple") echo "staple $3" >> "$TRACE"; exit 0 ;;
  *) echo "unexpected xcrun $1 $2" >> "$TRACE"; exit 1 ;;
esac
[[ -n "$reply" ]] || exit 1
printf '%s\n' "$reply"
STUB
cat > "$fixture/bin/sleep" <<'STUB'
#!/bin/bash
echo "sleep $1" >> "$TRACE"
STUB
cat > "$fixture/bin/ditto" <<'STUB'
#!/bin/bash
echo rezip >> "$TRACE"
echo stapled > "${!#}"
STUB
chmod +x "$fixture/bin"/{xcrun,sleep,ditto}

fail() {
  echo "$1" >&2
  cat "$fixture/output" "$fixture/calls" >&2
  exit 1
}

run_notary() {
  local expected=$1 submit=$2 info=$3 result
  : > "$fixture/calls"
  echo original > "$fixture/dist/Seiren-test.zip"
  if env -i PATH="$fixture/bin" TRACE="$fixture/calls" VERSION=test NOTARY_TIMEOUT_MINUTES=1 \
      "$fixture/scripts/notarize.sh" 3<<< "$submit" 4<<< "$info" > "$fixture/output" 2>&1; then
    result=success
  else
    result=failure
  fi
  [[ $result == "$expected" ]] || fail "Expected $expected, got $result for submit response: $submit"
}

for invalid in '{"id":null}' '{}' '{"id":""}' '{"id":" \t "}' '{"id":42}' '{"id":true}' '{"id":[]}' '{"id":{}}'; do
  run_notary failure "$(printf '%s\n' "$invalid" "$invalid" "$invalid")" '{"status":"Accepted"}'
  diff -u - "$fixture/calls" <<'EXPECTED' || fail "Unexpected retry sequence for $invalid"
submit
sleep 30
submit
sleep 30
submit
EXPECTED
done

valid='{"id":"fixture-id"}'
accepted='{"status":"Accepted"}'
run_notary success "malformed
$valid" "$accepted"
# Ignore polling delays when checking what happened to the release artifact.
without_sleeps() { grep -v '^sleep ' "$fixture/calls"; }
diff -u - <(without_sleeps) <<'EXPECTED' || fail "Expected only the valid ID to reach stapling and rezip"
submit
submit
info fixture-id
staple dist/Seiren.app
rezip
EXPECTED

run_notary failure "$valid" $'{"status":"Invalid"}\n'"$accepted"
grep -Fxq 'info fixture-id' "$fixture/calls" || fail "Expected the rejection to be polled"
if grep -Eq '^(staple |rezip$)' "$fixture/calls"; then
  fail "Rejection reached stapling or rezip"
fi

for failed_poll in '' '{"status":null}'; do
  run_notary success "$valid" "$(printf '%s\n' "$failed_poll" "$accepted")"
  diff -u - <(without_sleeps) <<'EXPECTED' || fail "Expected a failed poll to retry the original ID"
submit
info fixture-id
info fixture-id
staple dist/Seiren.app
rezip
EXPECTED
done
