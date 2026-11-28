#!/usr/bin/env bash
set -euo pipefail

archive=$(basename "$1")
cd "$(dirname "$1")"
shasum -a 256 "$archive" | tee "$archive.sha256"
