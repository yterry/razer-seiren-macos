#!/usr/bin/env bash
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)
fixture_dir=$(mktemp -d "${TMPDIR:-/tmp}/seiren checksum.XXXXXX")
trap 'rm -rf "${fixture_dir:?}"' EXIT
cd "$fixture_dir"

archive=Seiren-1.2.3.zip
mkdir dist Downloads
printf 'abc' > "dist/$archive"
"$scripts_dir/write-checksum.sh" "dist/$archive"
mv "dist/$archive" "dist/$archive.sha256" Downloads/
cd Downloads

shasum -a 256 -c "$archive.sha256"
# The tap and release verifier read the first field as a lowercase digest.
expected=ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
if [[ $(awk '{print $1}' "$archive.sha256") != "$expected" ]]; then
  echo "Checksum first field is not the expected lowercase digest" >&2
  exit 1
fi

printf 'abd' > "$archive"
if shasum -a 256 -c "$archive.sha256" >/dev/null 2>&1; then
  echo "Checksum verification accepted an archive with a changed byte" >&2
  exit 1
fi
