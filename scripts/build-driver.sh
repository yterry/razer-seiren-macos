#!/usr/bin/env bash
# scripts/build-driver.sh — build the SeirenFX virtual audio driver bundle.
#
# Produces dist/SeirenFX.driver, an AudioServerPlugIn (CoreAudio HAL plug-in).
# Pure clang — no Xcode project, so it builds on a Command-Line-Tools-only Mac,
# matching the rest of seiren-mac's no-build-step promise.
#
# Usage:
#   scripts/build-driver.sh                 # ad-hoc signed (unsigned distribution)
#   SIGN_ID="Developer ID Application: …" scripts/build-driver.sh
#
# The bundle is built and signed in a staging directory, so a failed build leaves
# the previous dist/SeirenFX.driver as it was.
#
# Install with scripts/install-driver.sh (needs sudo).
set -euo pipefail
cd "$(dirname "$0")/.."

SRC="Driver/SeirenFX/SeirenFX.c"
PLIST="Driver/SeirenFX/Info.plist"
DIST="dist"
DRIVER="${DIST}/SeirenFX.driver"

# Universal so coreaudiod loads it whatever the host arch.
ARCHS=(-arch arm64 -arch x86_64)

echo "==> compiling ${SRC} (universal arm64 + x86_64)"
mkdir -p "${DIST}"
STAGING="$(mktemp -d "${DIST}/.SeirenFX.XXXXXX")"
BUNDLE="${STAGING}/SeirenFX.driver"
PREVIOUS="${STAGING}/previous.driver"
CONTENTS="${BUNDLE}/Contents"
cleanup() {
  # Put the previous bundle back if the new one did not take its place.
  if [[ -e "${PREVIOUS}" && ! -e "${DRIVER}" ]]; then
    mv "${PREVIOUS}" "${DRIVER}"
  fi
  rm -rf "${STAGING:?}"
}
trap cleanup EXIT
mkdir -p "${CONTENTS}/MacOS"

clang "${ARCHS[@]}" \
  -bundle \
  -mmacosx-version-min=13.0 \
  -fobjc-arc -fmodules \
  -Wall -Wextra -Wno-unused-parameter \
  -O2 \
  -framework CoreAudio -framework CoreFoundation \
  -o "${CONTENTS}/MacOS/SeirenFX" \
  "${SRC}"

cp "${PLIST}" "${CONTENTS}/Info.plist"

# --- Code signing --------------------------------------------------------
# coreaudiod will refuse to load an unsigned HAL plug-in. Ad-hoc signing gives
# it a valid (if not notarized) signature, which is enough for a local install
# on the machine that built it. A paid Developer ID + notarization is required
# to distribute it to other users without Gatekeeper friction.
if [[ -n "${SIGN_ID:-}" ]]; then
  echo "==> codesign with Developer ID: ${SIGN_ID}"
  codesign --force --options runtime --timestamp --sign "${SIGN_ID}" "${BUNDLE}"
else
  echo "==> codesign ad-hoc (no Developer ID provided)"
  codesign --force --sign - "${BUNDLE}"
fi
codesign --verify --strict --verbose=2 "${BUNDLE}"

if [[ -e "${DRIVER}" ]]; then
  mv "${DRIVER}" "${PREVIOUS}"
fi
mv "${BUNDLE}" "${DRIVER}"

echo "==> built ${DRIVER}"
echo "    file: $(file -b "${DRIVER}/Contents/MacOS/SeirenFX")"
echo "    install with: sudo scripts/install-driver.sh"
