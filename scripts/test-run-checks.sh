#!/usr/bin/env bash
# scripts/test-run-checks.sh - run scripts/run-checks.sh on small stub checks.
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/seiren run checks.XXXXXX")
runner=
# The stubs of an interrupted run write their process IDs to pids, so nothing
# they started outlives this test, even when run-checks.sh left it running.
clean_up() {
  if [[ -s "$fixture/pids" ]]; then
    # shellcheck disable=SC2046 # Each word is one process ID.
    kill -KILL $(< "$fixture/pids") || true
  fi 2> /dev/null
  if [[ -n "$runner" ]]; then
    kill -TERM "$runner" || true
    wait "$runner" || true
  fi 2> /dev/null
  rm -rf "${fixture:?}"
}
trap clean_up EXIT

# run-checks.sh and the stubs put their temporary files here.
export FIXTURE="$fixture" TMPDIR="$fixture/tmp"
mkdir "$TMPDIR"
cd "$fixture"

fail() {
  echo "FAIL: $1" >&2
  if [[ -f "$fixture/output" ]]; then cat "$fixture/output" >&2; fi
  exit 1
}

# run STUB...: sets $status, and saves everything run-checks.sh prints.
run() {
  status=0
  bash "$scripts_dir/run-checks.sh" "$@" > output 2>&1 || status=$?
  [[ -z "$(ls -A "$TMPDIR")" ]] || fail "temporary files are left: $(ls -A "$TMPDIR")"
}

# wait_for FILE, for the stubs: wait until another stub has made FILE. A stub
# that gives up makes it, so the next ones do not wait as long again.
cat > wait-for.sh <<'STUB'
wait_for() {
  until [[ -e "$FIXTURE/$1" ]]; do
    if ((SECONDS > 30)); then
      echo "$1 never appeared"
      touch "$FIXTURE/$1"
      exit 1
    fi
    sleep 0.05
  done
}
STUB

# --- One check fails, and the others still run -----------------------------
cat > failing.sh <<'STUB'
echo "first line"
echo "line on standard error" >&2
printf 'last line, not terminated'
touch "$FIXTURE/failed"
exit 3
STUB
for name in one two three; do
  cat > "$name.sh" <<'STUB'
source "$FIXTURE/wait-for.sh"
wait_for failed
sleep 0.3
echo "output of a check that passes"
echo "ok: ${0##*/}" >> "$FIXTURE/ran"
STUB
done
run failing.sh one.sh two.sh three.sh
[[ $status -ne 0 ]] || fail "a failing check did not fail the run"
[[ "$(sort ran)" == $'ok: one.sh\nok: three.sh\nok: two.sh' ]] || fail "the other checks did not each run once: $(< ran)"
block=$'FAIL: failing.sh (exit 3)\nfirst line\nline on standard error\nlast line, not terminated'
printed=$'\n'$(< output)$'\n'
[[ "$printed" == *$'\n'"$block"$'\n'* ]] || fail "the failing check's output is not whole and under its name"
[[ "$(grep -Fxv -- "$block" output | sort)" == "$(sort ran)" ]] || fail "a passing check did not print exactly one line"

run one.sh two.sh three.sh
[[ $status -eq 0 ]] || fail "a run without a failing check exited $status"
echo "ok: one failing check fails the run, and the others still run"

# --- Four at a time --------------------------------------------------------
# Each stub waits until four run together. The pause after that gives a fifth
# one the time to start, and be counted, if run-checks.sh allowed it.
mkdir running
cat > counting.sh <<'STUB'
source "$FIXTURE/wait-for.sh"
count() { ls "$FIXTURE/running" | wc -l | tr -d ' ' | tee -a "$FIXTURE/counts"; }
touch "$FIXTURE/running/${0##*/}"
if (($(count) >= 4)); then touch "$FIXTURE/four"; fi
wait_for four
sleep 0.2
count
rm "$FIXTURE/running/${0##*/}"
STUB
stubs=()
for number in 1 2 3 4 5 6 7 8; do
  cp counting.sh "counting-$number.sh"
  stubs+=("counting-$number.sh")
done
run "${stubs[@]}"
[[ $status -eq 0 ]] || fail "four checks never ran at the same time"
most=$(sort -n counts | tail -n 1)
[[ "$most" -eq 4 ]] || fail "$most checks ran at the same time"
echo "ok: eight checks run four at a time"

# --- Two checks that print at the same time --------------------------------
# Each stub prints its second half after the other one has printed its first.
for pair in "left right" "right left"; do
  read -r own other <<< "$pair"
  cat > "$own.sh" <<STUB
source "\$FIXTURE/wait-for.sh"
seq -f "$own, first half, line %.0f" 5000
touch "\$FIXTURE/$own"
wait_for $other
seq -f "$own, second half, line %.0f" 5000
exit 1
STUB
  {
    echo "FAIL: $own.sh (exit 1)"
    seq -f "$own, first half, line %.0f" 5000
    seq -f "$own, second half, line %.0f" 5000
  } > "$own.block"
done
run left.sh right.sh
[[ $status -ne 0 ]] || fail "two failing checks did not fail the run"
if ! cat left.block right.block | cmp -s - output && ! cat right.block left.block | cmp -s - output; then
  fail "the output of two checks is mixed"
fi
echo "ok: the output of two checks stays in separate blocks"

# --- An interrupted run ----------------------------------------------------
# Each stub has a temporary file that it needs a moment to remove, a child in
# the foreground, and one in the background that ignores SIGTERM.
cat > sleeping.sh <<'STUB'
file=$(mktemp "$TMPDIR/stub.XXXXXX")
trap 'sleep 0.2; rm "$file"' EXIT
echo $$ >> "$FIXTURE/pids"
(trap '' TERM; exec sleep 60) &
echo $! >> "$FIXTURE/pids"
bash -c 'echo $$ >> "$FIXTURE/pids"; exec sleep 60'
STUB
stubs=()
for number in 1 2 3 4 5 6; do
  cp sleeping.sh "sleeping-$number.sh"
  stubs+=("sleeping-$number.sh")
done
for signal in INT TERM; do
  : > pids
  # Without job control, a script's background jobs ignore SIGINT.
  set -m
  bash "$scripts_dir/run-checks.sh" "${stubs[@]}" > output 2>&1 &
  runner=$!
  set +m
  SECONDS=0
  until [[ $(wc -l < pids) -eq 12 ]]; do
    ((SECONDS <= 30)) || fail "four checks with two children each did not start"
    sleep 0.05
  done
  # Ctrl-C sends SIGINT to the whole process group.
  if [[ $signal == INT ]]; then kill -INT -- "-$runner"; else kill -TERM "$runner"; fi
  # Well before the stubs would end by themselves.
  SECONDS=0
  while kill -0 "$runner" 2> /dev/null; do
    ((SECONDS <= 20)) || fail "SIG$signal did not end the run within 20 seconds"
    sleep 0.05
  done
  status=0
  wait "$runner" || status=$?
  runner=
  [[ $status -ne 0 ]] || fail "a run stopped by SIG$signal exited 0"
  [[ $(wc -l < pids) -eq 12 ]] || fail "a check started after SIG$signal"
  while read -r pid; do
    # A process that was just killed can take a moment to disappear.
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$pid" 2> /dev/null || continue 2
      sleep 0.1
    done
    fail "SIG$signal left a process running: $(ps -o pid=,command= -p "$pid")"
  done < pids
  : > pids
  [[ -z "$(ls -A "$TMPDIR")" ]] || fail "SIG$signal left temporary files: $(ls -A "$TMPDIR")"
  echo "ok: SIG$signal leaves no process and no temporary file"
done
