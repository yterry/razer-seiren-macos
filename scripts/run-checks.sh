#!/usr/bin/env bash
# scripts/run-checks.sh - run check scripts, at most four at a time.
#
# Usage: scripts/run-checks.sh script...
#
# Prints one line for each check that passes, and the whole output of each check
# that fails, as soon as it ends. Exits non-zero unless every check passed.
# Written for bash 3.2, which macOS ships and which has no `wait -n`.
set -euo pipefail

results=$(mktemp -d "${TMPDIR:-/tmp}/seiren checks.XXXXXX")

# When the run is interrupted, slots are still running. Each slot is a process
# group with its check and everything the check started. SIGTERM lets the checks
# remove their own temporary files; SIGKILL ends what is left after that.
clean_up() {
  trap '' INT TERM HUP
  local slot slots
  slots=$(jobs -p)
  for slot in $slots; do kill -TERM -- "-$slot" 2> /dev/null || true; done
  wait
  for slot in $slots; do kill -KILL -- "-$slot" 2> /dev/null || true; done
  rm -rf "${results:?}"
}
trap clean_up EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Runs every check that no other slot has taken, one after another, and reports
# the number and exit status of each on file descriptor 3.
run_slot() {
  # The trap runs once the current check has ended, so the slot outlives it.
  trap 'exit 1' TERM
  local script number=0 status
  for script; do
    number=$((number + 1))
    # Only one slot can make the directory, so only one runs the check.
    mkdir "$results/$number" 2> /dev/null || continue
    status=0
    { bash "$script" || status=$?; } < /dev/null > "$results/$number/output" 2>&1 3>&-
    echo "$number $status" >&3
  done
}

# Descriptor 3 opens the pipe for both directions, because opening one end alone
# would wait for the other. Once this script closes it, only the slots can write,
# and the loop below ends when the last slot does.
mkfifo "$results/ended"
exec 3<> "$results/ended"
# Job control gives each slot its own process group.
set -m
for _ in 1 2 3 4; do run_slot "$@" & done
set +m
exec 4< "$results/ended" 3>&-

passed=0
while read -r number status <&4; do
  output="$results/$number/output"
  if [[ $status -eq 0 ]]; then
    passed=$((passed + 1))
    echo "ok: ${!number}"
  else
    echo "FAIL: ${!number} (exit $status)"
    cat "$output"
    # Keep the next line apart from output that does not end in a newline.
    [[ -z "$(tail -c 1 "$output")" ]] || echo
  fi
done
[[ $passed -eq $# ]]
