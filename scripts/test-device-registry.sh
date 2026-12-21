#!/usr/bin/env bash
# Fails when Sources/SeirenKit/DeviceRegistry+Builtins.swift is not what
# scripts/generate-device-registry.sh makes from the current devices/*.json.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
generated=Sources/SeirenKit/DeviceRegistry+Builtins.swift
fresh=$(mktemp "${TMPDIR:-/tmp}/DeviceRegistry+Builtins.XXXXXX")
trap 'rm -f "${fresh:?}"' EXIT

if ! bash "$root/scripts/generate-device-registry.sh" "$fresh" > /dev/null; then
  echo "error: scripts/generate-device-registry.sh failed; fix the file, then run: bash scripts/generate-device-registry.sh" >&2
  exit 1
fi

if ! diff -u "$root/$generated" "$fresh" >&2; then
  echo "error: $generated does not match devices/*.json; run: bash scripts/generate-device-registry.sh" >&2
  exit 1
fi
echo "ok: $generated matches devices/*.json"
