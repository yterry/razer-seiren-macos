# Homebrew tap

The Homebrew cask is **not kept in this repo**. Its single source of truth is the
tap repo — that is what `brew` installs from, and what release CI bumps
automatically on each signed and notarized tagged release (an ad-hoc signed
release leaves the tap unchanged):

- **Tap:** <https://github.com/yterry/homebrew-tap> → `Casks/razer-seiren.rb`

## Install

Follow the [Homebrew install instructions](../../README.md#install) to add and trust the tap, then install Seiren.
Open **Seiren** from `/Applications` and look for the microphone icon in the menu bar.

A copy used to live here as a "reference snapshot," but it inevitably drifted from
the tap (release CI bumps the tap, not this repo), so it was removed to keep one
source of truth. See [`scripts/update-tap.sh`](../../scripts/update-tap.sh),
which the release workflow's **Update Homebrew tap** step runs, for the
automation, and the tap repo's `scripts/bump-cask.sh` for the manual path.
