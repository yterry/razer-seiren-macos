# Contributing

Thanks for helping. **Seiren for macOS** is a small creator app for Razer Seiren
mics — **monitoring, EQ, and noise suppression** — and its foundation, *hearing
yourself*, is solved the same way for the whole Seiren line: one full-duplex Core
Audio loop that copies mic → headphone. There are no per-model command bytes to
capture for monitoring (and the EQ/denoise are device-agnostic DSP). That means
most contributions are small: confirm a model works, fix a quirk, or improve the
app.

By participating, you agree to our [Code of Conduct](CODE_OF_CONDUCT.md).

## How support for other Seiren / Razer mics works

Monitoring is **device-agnostic**. `MonitorEngine` finds any physical audio
device whose name contains `seiren` (case-insensitive, configurable via
`MonitorEngine(deviceNameMatch:)`) and installs the IOProc on it. If macOS sees
your mic as a normal full-duplex USB-audio device with a headphone output, it
should Just Work — **no code, no JSON, no captured bytes.**

Mics **without a headphone jack** (the V3 Mini is one) are input-only Core Audio
devices. They are supported too: the engine notices the missing output at
runtime, skips the monitor, and runs the same IOProc into **Seiren FX** so the
EQ + noise suppression reach other apps. The check for those is
`swift run seiren-probe route` (below), since there is nothing to hear.

So the most useful thing you can do is **tell us your model works** (or doesn't):

1. **Confirm it the fast way** with the bundled probe + reference monitor:
   ```sh
   swift run seiren-probe                 # read-only: lists devices + every audio control
   swift run seiren-probe monitor swmon 0.9   # software monitor: speak, hear yourself, Return to stop
   swift run seiren-probe route           # jack-less mic: run the real engine 5 s via Seiren FX
   ```
   `swmon` runs the diagnostic tool's own copy of the app's direct monitor. If
   you hear yourself, the app will work for your device. For a mic with no
   headphone jack, `route` (with Seiren FX installed) prints whether the route
   came up, the buffer layout the aggregate produced, and the mic's peak level -
   that output is what to paste in an issue.
2. **Open a [device report](https://github.com/yterry/razer-seiren-macos/issues/new?template=device-report.yml)**.
   The form lists what to include, such as the text from **Copy Diagnostics** in
   the Seiren menu. If you built from source, add the `seiren-probe` output
   there too.

### When a model needs more than the name match

Three realistic cases, all small:

- **Name doesn't contain "seiren"** (some Razer mics are branded differently). Fix
  is a one-liner: broaden the match or let the app accept a user-supplied match
  string. Propose the device name in an issue and we'll add it.
- **No headphone jack** (input-only). Already handled - the engine detects it.
  What helps is a `seiren-probe route` printout confirming it on your model, and
  a `devices/<model>.json` file (`name`, `pid` and `hidUsagePage`) plus the
  regenerated Swift list so the registry knows the model - see
  [below](#what-devicesjson-is-and-isnt-for).
- **Channel layout is unusual** (mic isn't input channel 0, or output isn't where
  you expect). The reference IOProc fans **input channel 0 → all output channels**;
  if a device differs, the probe dump tells us, and the fix is a small,
  data-driven tweak to channel selection — not a new transport.

### What `devices/*.json` is (and isn't) for

Each file in `devices/` describes one built-in model, and it is the only place that model is written down.
The app does not read the files at run time: `scripts/generate-device-registry.sh` copies their text into `Sources/SeirenKit/DeviceRegistry+Builtins.swift`, which `DeviceRegistry.builtins` decodes.
To add a model:

1. Add `devices/<model>.json` with `name`, `pid` and `hidUsagePage` (JSON numbers are decimal, so `0x056A` is `1386`), ending with a newline.
2. Run `bash scripts/generate-device-registry.sh`.
3. Commit both the JSON file and the regenerated Swift file.

`swift test` fails when a file does not decode, when two files share a `pid` or a `name`, or when the Swift file no longer matches the files.
`bash scripts/test-device-registry.sh`, part of `make test`, fails when the Swift file is not exactly what the script would write.

The `devices/` JSON files and the `DeviceRegistry` are about the **HID** side:
the vendor control channel (lighting today, EQ/DSP commands if ever captured)
and per-model capabilities - **not** monitoring or the audio DSP, which need
none of it. Three fields matter:

- `pid` - the USB product ID; how the HID code recognises the model.
- `chromaLighting` - `true` only for models with a Chroma zone driven by the
  verified "Device25" protocol (the V3 Pro and the V3 Chroma). **Absent means `false`**, and a
  model without it is never opened or written to by the lighting code. Don't
  flip it on for a model just because it has an LED: the V3 Mini's HID channel
  has the same report shape on a different usage page (`0xFF07`) and has never
  been exercised - see [`docs/PROTOCOL.md`](docs/PROTOCOL.md) §1.1.
- `waveReactsToSound` - `true` when the model's Wave effect follows sound (the
  V3 Chroma), so the menu calls it Sound Reactive. Absent means `false`.

The `commands` object (`monitorOn`, `monitorOff` and `handshake`) holds captured HID command bytes, in the format [`docs/PROTOCOL.md`](docs/PROTOCOL.md) §3 describes.
The app never sends them: monitoring is software, and no code creates the `SeirenController` that would send them.
The fields are kept for a future path that turns on the mic's hardware sidetone, so leave them `null` unless you have captured the bytes.

See [`docs/PROTOCOL.md`](docs/PROTOCOL.md) and
[`docs/HARDWARE_SIDETONE.md`](docs/HARDWARE_SIDETONE.md) for why monitoring lives
in Core Audio instead.

### Exercising the app without a Seiren

`SEIREN_DEVICE_MATCH="<name substring>" swift run seiren-mac` points the engine at
any other input device (an input-only USB interface is a faithful stand-in for a
jack-less Seiren), and `swift run seiren-probe route 5 --device "<name>"` does
the same for the probe.
The app logs route, standby, device and power events to the unified log; watch them with
`log stream --predicate 'subsystem == "com.yterry.seiren-mac"' --level debug`.
`SEIREN_MONITOR_DEBUG=1` also prints them to stderr.

## How it works

The app opens the Seiren as a **full-duplex Core Audio device** and installs **one `AudioDeviceIOProc`**.
On every audio cycle that callback copies the mic input (channel 0) into every headphone output channel, scaled by your level (`0…1`).
That's the whole monitoring path - input to output, in-process, on the real-time audio thread.
With Seiren FX installed, the same copy runs in `routeIOProc` on a private aggregate of the microphone and Seiren FX, after the gate and the EQ.

- **Auto start/stop.**
  The engine listens on `kAudioHardwarePropertyDevices`.
  When a Seiren appears it starts the IOProc; when it disappears it tears down cleanly (`AudioDeviceStop` + `AudioDeviceDestroyIOProcID`).
  Your "monitoring on" intent survives unplugging.
- **Real-time-safe callback.**
  The IOProc does no allocation, no locks, no Obj-C, no Swift-runtime calls - it just reads samples and writes samples.
  The level is a single atomically-readable value the UI can change live.
- **Device match by name.**
  Any *physical* audio device whose name contains `seiren` (case-insensitive) and has an input stream qualifies, so most Seiren models work with no per-model code.
  A model with an output stream (headphone jack) gets the monitor; an input-only model (V3 Mini) runs the same IOProc into Seiren FX only - the engine notices the missing output at runtime, so there is no model list to maintain.
  The app's own virtual devices (Seiren FX, its private aggregate) are excluded even though their names match.
  With no Seiren connected, the same route runs from another physical input (the Input menu), into Seiren FX only.

The core lives in **`SeirenKit`** (no AppKit, fully testable):

```swift
let engine = MonitorEngine(deviceNameMatch: "seiren")
engine.setMode(.always)  // find the Seiren, start the IOProc (the mode persists across unplug)
engine.level = 0.8       // 0...1, applied live
engine.setMode(.off)     // stop monitoring
```

> The reference IOProc is already in the repo - see `swMonProc` / `softwareMonitor()` in [`Sources/seiren-probe/main.swift`](Sources/seiren-probe/main.swift), which you can run today (`swift run seiren-probe monitor swmon 0.9`) to hear the diagnostic tool's own copy of the app's direct monitor.

### The latency trade-off, honestly

> **The monitor is *software*.**
> macOS blocks the route to the Seiren's *hardware* sidetone (every hardware path is blocked or silent - see [Why software monitoring?](docs/HARDWARE_SIDETONE.md#why-software-monitoring-the-hardware-sidetone-path-macos-blocks)), so the app runs one full-duplex Core Audio loop that copies mic → headphone in userspace.
> The EQ/denoise add nothing to this direct-monitor path (Studio denoise applies only to the broadcast).
> It is not a sample-accurate DAW monitor.

The monitoring delay depends on the audio I/O buffer.
The engine asks for a 128-frame buffer, about 2.7 ms at 48 kHz, and for 512 frames, about 10.7 ms, while the microphone is also the Mac's default output.
For *hearing your own voice* this is fine - it's well under the threshold where you'd notice an echo.
It is **not** a zero-latency hardware path (which, again, macOS won't give us here), so it isn't the right tool for sample-accurate latency-free DAW monitoring.

## Architecture

```
Sources/
  SeirenKit/         model-independent core (no AppKit, fully testable)
    MonitorEngine.swift      IOProc: mic → gate → EQ → monitor; +Studio → Seiren FX
    AudioDevices.swift       Core Audio device + recording-process queries
    AudioHardware.swift      everything MonitorEngine asks of Core Audio, behind a protocol tests fake
    EngineClock.swift        the clock and timers the engines, the update check and the lighting use, so tests can move time forward
    MixerEngine.swift        Stream Mixer: process taps + Seiren FX → Seiren Stream Mix
    MixerHardware.swift      the process taps and devices MixerEngine asks Core Audio for
    EQEngine.swift           RBJ-cookbook coefficient math + voice presets
    Settings.swift           versioned UserDefaults preferences + schema migrations
    EventLog.swift           recent engine, route, device, mixer, lighting and power events
    DiagnosticsReport.swift  the text the menu's Copy Diagnostics puts on the clipboard
    UpdateCheck.swift        the daily check for a newer GitHub release
    CrashReportFinder.swift  finds the report macOS wrote after the app crashed
    DriverCheck.swift        the Seiren FX devices `seiren-probe driver-check` expects
    CoreAudioCode.swift      Core Audio error codes as readable text
    DriverInstallation.swift copies Seiren FX into place behind the admin prompt, checks its signature, removes it
    RouteProbeReport.swift   the text `seiren-probe route` prints, as a function tests can check
    ProbeArguments.swift     the commands `seiren-probe` accepts, how it parses them, and its help text
    LightingController.swift, RazerLighting.swift
                             Chroma lighting over the mic's vendor HID channel
    LightingHardware.swift   the HID device and hotplug calls lighting makes, behind protocols tests fake
    DeviceModel.swift, DeviceRegistry.swift, SeirenController.swift, Hex.swift
                             HID model and registry types (see docs/PROTOCOL.md)
  SeirenDSP/         RT-safe C DSP: biquad EQ, noise gate, RNNoise bridge, resampler,
                     stream mix bus (gain ramps + limiter)
  RNNoise/           vendored xiph/rnnoise (BSD-3) — the "Studio" denoiser
  seiren-mac/        the menu-bar agent (main.swift + AppDelegate.swift): 🎙 menu —
                     modes, Volume, Input ▸, Voice ▸ (EQ + noise suppression, Seiren FX install),
                     Stream Mixer ▸, Lighting ▸, Launch at Login
                     AppDelegate+{Voice,Mixer,Lighting,Driver,LaunchAtLogin,Diagnostics,FirstLaunch}.swift, MixerChannelView.swift, PercentSlider.swift
                     AppDelegate+WrongMicrophone.swift (the lines about apps that record the wrong microphone)
                     LevelMeterView.swift (the level bar under the status line)
                     DriverInstaller.swift (Seiren FX install), HostFacts.swift (the app and Seiren FX facts
                     the menu reads, passed in so tests can fix them), Strings.swift (the app's menu and dialog
                     text, mirrored in Resources/en.lproj/Localizable.strings)
  seiren-probe/      Core Audio and HID diagnostic + the reference swmon IOProc; read-only with no
                     arguments, but `monitor on|off|hold` change the mic's hardware play-through,
                     and `lighting` with any argument except `info` or `scan` writes the mic's lighting
Tests/
  SeirenKitTests/    SeirenKit unit tests, with fake Core Audio, mixer and lighting hardware
  SeirenMacTests/    menu-bar app tests: menu states, strings, driver install, first launch
Driver/SeirenFX/     the loopback virtual audio devices, Seiren FX and Seiren
                     Stream Mix (AudioServerPlugIn)
docs/
  HARDWARE_SIDETONE.md  why hardware sidetone isn't reachable on macOS
  PROTOCOL.md           device topology, the HID protocol notes and the lighting protocol
  CREATOR_DESIGN.md     the original design for the creator features (historical; see its status note)
  RNNOISE_PLAN.md       the plan behind Studio Denoise (historical; see its status note)
devices/             one JSON file per built-in model; scripts/generate-device-registry.sh
                     turns them into Sources/SeirenKit/DeviceRegistry+Builtins.swift
Resources/           the app icon and en.lproj (Localizable.strings, InfoPlist.strings),
                     which scripts/package.sh puts into Seiren.app
scripts/             build, install and test the Seiren FX driver and check its version; package,
                     notarize, verify and checksum releases; check release tags, write release
                     notes and bump the Homebrew tap; generate the built-in device list and the
                     app icon; the tests `make test` runs for them
packaging/           a pointer to the Homebrew tap, which holds the cask
```

Supporting another Seiren is **usually zero code** - the name match catches it.
See [How support for other Seiren / Razer mics works](#how-support-for-other-seiren--razer-mics-works).

## Code style & rules

- **Keep `SeirenKit` AppKit-free.** No `import AppKit`/`UIKit` in the library — it
  must stay headless and unit-testable. AppKit lives only in the `seiren-mac`
  target.
- **The IOProc is real-time-safe — keep it that way.** Inside any
  `AudioDeviceIOProc` (and anything it calls): **no** memory allocation, locks,
  Obj-C/`NSObject`, Swift runtime calls (no `print`, no `String`, no
  reference-counted types), and no blocking. Read/write samples only. Share state
  with the UI through a `nonisolated(unsafe)` global or an atomic the callback
  reads — never a lock.
- **Swift 6 concurrency-clean.** The package builds under the Swift 6 language
  mode with no `swiftLanguageModes` override (CLT-only installs break on it). RT
  globals are marked `nonisolated(unsafe)`; delegate callbacks hop to `@MainActor`
  before touching UI. New code must compile clean — no new warnings.
- **Clean teardown.** Every `AudioDeviceCreateIOProcID` is paired with
  `AudioDeviceStop` + `AudioDeviceDestroyIOProcID`. Every property listener you
  add, you remove.
- **New user-facing text in the app goes in `Strings.swift`.**
  Add it as an `NSLocalizedString` with an English `value`, then add the same key and value to `Resources/en.lproj/Localizable.strings`.
  `LocalizableStringsTests` fails when the two files differ.
- **Don't fuzz HID bytes against hardware.** If you do work on the EQ/DSP HID path,
  only replay captured commands — a stray command class could hit a firmware/DFU
  path. Don't commit raw `.pcap`/`.pcapng` dumps (they're git-ignored); commit
  decoded JSON.

## Build / test / PR flow

```sh
swift build          # must succeed (CI pins a full Xcode toolchain)
make test            # release script checks, SeirenFX driver tests, swift test; must pass
swift run seiren-mac # smoke-test the menu-bar app
```

CI also runs the tests under sanitizers, in a separate job because sanitized builds are slower.
Run the same checks locally when you change the C code in `Sources/SeirenDSP` or `Driver/SeirenFX`:

```sh
swift test --sanitize=thread           # data races, e.g. in the handoffs to the audio thread
swift test --sanitize=address          # use-after-free and out-of-bounds access
SANITIZE=1 bash scripts/test-driver.sh # driver tests with AddressSanitizer and UndefinedBehaviorSanitizer
```

Then:

1. Branch, commit focused changes, push.
2. Open a PR using the template — describe what you tested and on which device
   (name + PID + macOS version + `swift --version`). Paste relevant `seiren-probe`
   output for device work.
3. CI (`.github/workflows/ci.yml`) must stay **green**. If it's red, it's not ready.

### Without Xcode

`swift test` needs XCTest, which comes with Xcode, so with only the Command Line Tools it cannot run, and neither can the last step of `make test`.
Every other step of `make test` works without Xcode:

```sh
make test-scripts    # make test without swift test
```

`swift build` and `swift run seiren-probe` work with only the Command Line Tools on some toolchains; pull request #100 was built that way.
If the package manifest fails to link, see [Build error with only the Command Line Tools](README.md#build-error-with-only-the-command-line-tools).
Without Xcode, say in the pull request that you ran `make test-scripts` but not `swift test`, and let CI run it.

### What CI runs on a pull request

A pull request runs the three jobs in `.github/workflows/ci.yml`:

- **Build & test (macOS)**, on Apple silicon: `swift build`, the driver tests and `swift test`, then it builds the Seiren FX driver, loads it and checks the devices it publishes.
- **Build, test & launch (Intel)**: `swift build`, the driver tests and `swift test`, then it packages the app, verifies the archive and launches the app.
- **Sanitizers (macOS)**: the driver tests and `swift test` again, under sanitizers.

The release workflow's dry run (`.github/workflows/release.yml`), which runs `make test`, runs on a pull request only when it changes `scripts/`, the `Makefile`, `Package.swift`, `Driver/` or the release workflow itself.

GitHub can hold a first-time contributor's CI run until a maintainer approves it.
A run that shows as waiting has not failed; it starts once it is approved.

Small, well-scoped PRs review fastest. Thank you.

## Releasing

Pushing a `vX.Y.Z` tag runs `.github/workflows/release.yml`.
It runs `make test`, builds the universal app with `scripts/package.sh`, signs it in `scripts/package.sh` and `scripts/build-driver.sh`, notarizes it with `scripts/notarize.sh`, checks the zip with `scripts/verify-release.sh`, publishes the GitHub release, and opens and merges a pull request in `yterry/homebrew-tap` that bumps the cask.
The steps below are the ones a person does around that workflow.
In the commands, `X.Y.Z` is the new version and `P.Q.R` is the previous release.

### Release notes

The [releases page](https://github.com/yterry/razer-seiren-macos/releases) is the record of what changed in each version.
A release's notes start with a paragraph about installing, written by `scripts/write-release-notes.sh` according to whether the build is signed.
Below it, GitHub lists every pull request merged since the previous release, one line each: the pull request's title, its author and a link.
No label, author or title prefix is left out of that list.
Users read those titles as the list of changes, so title each pull request as a plain sentence about what changed, in the `type(scope): summary` form the repository already uses.

### Before tagging

1. Run `make test` on the commit you will tag.
2. `make test` enforces the driver's version: if anything in `Driver/SeirenFX` except `Tests.c` changed since the last release, it fails until `CFBundleShortVersionString` and `CFBundleVersion` in `Driver/SeirenFX/Info.plist` are raised to the same new version.
   The app offers to update Seiren FX only when the bundled `CFBundleShortVersionString` is higher than the installed one, so a driver change without a bump never reaches users who already have Seiren FX.
3. If the driver changed, run the on-Mac driver checklist below and record the result of each check in the pull request that bumps the driver version.
4. Run the release workflow as a signed dry run on the commit you will tag.
   It runs every step a tag runs up to the release, including signing, notarization and the signed-mode checks in `scripts/verify-release.sh`, and publishes nothing.
   ```sh
   gh workflow run release.yml -f version=X.Y.Z -f sign=true
   gh run watch                              # pick the Release run
   gh run download <run-id> -n release -D /tmp/seiren-dry-run
   ```
   The run must pass.
   A signed dry run fails loudly when the `MACOS_CERT_P12` signing certificate secret is missing, instead of building ad-hoc.
   Its summary shows the release notes a `vX.Y.Z` tag would publish: the install paragraph, and under "Preview generated release notes" the list of merged pull requests that goes below it.
   The install paragraph must say "Signed with a Developer ID and notarized by Apple".
   The log of the "Verify release archive" step must include `checking notarization and Gatekeeper assessment`, then the line `source=Notarized Developer ID`, and end with `verified dist/Seiren-X.Y.Z.zip (X.Y.Z)`.
   That `source=Notarized Developer ID` line is the Gatekeeper evidence for the build.
   Quit any installed `Seiren.app` and unzip the download with `ditto -x -k /tmp/seiren-dry-run/Seiren-X.Y.Z.zip /tmp/seiren-dry-run`.
   `gh run download` does not mark files as downloaded from the internet, so Gatekeeper ignores the app until you quarantine it:
   ```sh
   xattr -w com.apple.quarantine "0081;$(printf %x "$(date +%s)");Safari;" /tmp/seiren-dry-run/Seiren.app
   spctl --assess --type execute -vv /tmp/seiren-dry-run/Seiren.app
   open /tmp/seiren-dry-run/Seiren.app
   ```
   `spctl` must print `accepted` and `source=Notarized Developer ID`, and the app must open with no Gatekeeper warning.

The app's own version comes from the tag: `scripts/package.sh` writes it into `Seiren.app`, so there is no app version to bump by hand.

### On-Mac driver checklist

`make test` runs the driver's logic in `Driver/SeirenFX/Tests.c`, and CI loads the built plug-in into `coreaudiod` on a hosted runner and runs `swift run seiren-probe driver-check`, but the checks below still need a real Mac.
These checks need admin rights, a mic, and a calling app such as Teams, Zoom or Google Meet.
Before you start, quit any installed `Seiren.app` and note the default input and output in System Settings ▸ Sound, then set them back when you are done.

1. **Reinstall prompt.**
   With the previous release's Seiren FX still installed, package the release commit with `VERSION=X.Y.Z scripts/package.sh` and open `dist/Seiren.app`.
   The 🎙 menu shows "A newer Seiren FX comes with this app" and **Update Seiren FX…**.
   If the installed driver is older than 3.0.0 (it has no hidden feeders), it shows "Seiren FX needs a one-time reinstall" and **Reinstall Seiren FX…** instead.
   Choose the item, confirm the audio restart, and enter your password.
   Afterwards the update item is gone from the 🎙 menu.
   If you cannot use the packaged app, install the new driver with `scripts/build-driver.sh` and then `sudo scripts/install-driver.sh`, and record this check as not run.
2. **Device topology.**
   `swift run seiren-probe driver-check` prints the four Seiren FX devices and `Seiren FX driver check passed.`
   `swift run seiren-probe inputs` lists `Seiren FX` and `Seiren Stream Mix` with `streams: 1 in / 0 out`, and prints `Seiren FX installed: yes`.
   Neither `Seiren FX Feeder` nor `Seiren Stream Mix Feeder` appears in `system_profiler SPAudioDataType`.
   The feeders are hidden output devices that the app writes into.
3. **Speaker lists.**
   Seiren FX and Seiren Stream Mix are missing from the output list in System Settings ▸ Sound and from the speaker list of the calling app.
   They still appear in both places as microphones.
4. **Recording across two calls, Seiren FX.**
   Run `dist/Seiren.app` in Auto mode.
   Join a call with Seiren FX as the microphone, check that the other side (or the app's mic test) hears your processed voice and that your speakers play the call, then leave.
   Join a second call and check both again.
   Then run `swift run seiren-probe listen "Seiren FX" 10` twice in a row while speaking; both runs print peaks well above silence.
5. **Recording across two calls, Seiren Stream Mix.**
   Turn on 🎙 ▸ Stream Mixer ▸ **Mix into Seiren Stream Mix**.
   Repeat the two calls from step 4 with Seiren Stream Mix as the microphone, then run `swift run seiren-probe listen "Seiren Stream Mix" 10` twice in a row while speaking; both runs print peaks well above silence.
6. **Sample-rate changes.**
   While the app sends your voice into Seiren FX, start `swift run seiren-probe listen "Seiren FX" 60` and keep speaking.
   During the run, open Audio MIDI Setup and set Seiren FX to 44.1 kHz, then 96 kHz, then back to 48 kHz.
   After each change the per-second peaks keep tracking your voice, with no long run of silence.
   Repeat with Seiren Stream Mix and `swift run seiren-probe listen "Seiren Stream Mix" 60`.

### Tagging

```sh
git tag -a vX.Y.Z -m "vX.Y.Z"
git push origin vX.Y.Z
gh run list --workflow release.yml --event push --limit 1
gh run watch <run-id>
```

A release tag is `v` followed by three dot-separated numbers, such as `v1.6.0`, the only form the app's update check reads as a release.
The workflow stops at its "Derive version" step on any other tag that starts with `v`, such as `v1.6` or `v1.6.0-rc1`, before it builds or publishes anything.
To check a tag before you push it, run `scripts/release-version.sh push vX.Y.Z ''`, which prints the version or the error.

Notarization can take hours.
`scripts/notarize.sh` polls Apple for up to 3 hours by default (`NOTARY_TIMEOUT_MINUTES`), and a new Developer ID account's first submissions have sat "In Progress" for over 40 minutes.
If notarization fails or times out, no GitHub release is created, and the signed build stays on the run as the `signed-prenotarization` artifact for 7 days.
Once the cause is fixed, rerun the workflow with `gh run rerun <run-id>`.

### After the workflow

1. **Read the release notes.**
   Read the generated notes on the release, and add a short summary above them if the release needs one, such as a change users must act on:

   ```sh
   gh release view vX.Y.Z --json body -q .body > notes.md
   # edit notes.md: add the summary above the install paragraph
   gh release edit vX.Y.Z --notes-file notes.md
   ```

2. **Confirm the tap pull request merged.**
   `gh pr list --repo yterry/homebrew-tap --state all --search "razer-seiren X.Y.Z"` shows it as merged.
   The "Update Homebrew tap" step runs `scripts/update-tap.sh`, which opens that pull request from a `cask-X.Y.Z` branch and squash-merges it.
   The step never fails the run, so read its log for a skip or a warning.
   It leaves the tap unchanged when the release is ad-hoc signed, because the cask expects a notarized app; that release has no pull request, and none should be made by hand.
   If the pull request is still open, merge it.
   If there is none, bump the cask by hand in a clone of `yterry/homebrew-tap`: run `scripts/bump-cask.sh X.Y.Z` on a new branch, commit `Casks/razer-seiren.rb`, and merge it through a pull request, because the tap's main branch accepts changes only through pull requests.
3. **Upgrade on a Mac.**
   Run `brew update && brew upgrade --cask razer-seiren`, then check that `brew list --cask --versions razer-seiren` prints `X.Y.Z`.

### Rolling back a release

1. **Point Homebrew at the previous version.**
   In a clone of `yterry/homebrew-tap`, find the bump commit with `git log --oneline -- Casks/razer-seiren.rb`; its title is `razer-seiren X.Y.Z`.
   Run `git revert <commit>` on a new branch and merge it through a pull request.
   `Casks/razer-seiren.rb` then names version `P.Q.R` and its `sha256` again.
   Users who already upgraded get the previous version with `brew update && brew reinstall --cask razer-seiren`.
2. **Move "latest" back to the previous release.**
   Run `gh release edit vX.Y.Z --prerelease`, so GitHub's latest release is `vP.Q.R` again.

### Rolling back the driver

The app offers its bundled Seiren FX as an update only when the bundled version is higher than the installed one, or when the installed version cannot be read (`DriverInstaller.offersUpdate` in `Sources/seiren-mac/DriverInstaller.swift`).
Going back to an older `Seiren.app` alone therefore leaves a newer, bad driver in place.
To go back through the app, choose **Voice ▸ Uninstall Seiren FX…** in the newer app first (releases after 1.5.0 have this item), then open the older `Seiren.app` and choose **Install Seiren FX…**, which a packaged app offers whenever no Seiren FX is installed.
From a source checkout:

```sh
git checkout vP.Q.R
scripts/build-driver.sh
sudo scripts/install-driver.sh
```

### Secrets

The release workflow reads these repository secrets.
The comment block at the top of `.github/workflows/release.yml` describes the signing ones, and the comment above its "Update Homebrew tap" step describes the tap token.

- `MACOS_CERT_P12`, `MACOS_CERT_PASSWORD`, `APPLE_ID`, `APPLE_TEAM_ID` and `NOTARY_PASSWORD` sign and notarize the app.
  Without `MACOS_CERT_P12` the workflow publishes an ad-hoc signed build; with it but any of the others missing, the run fails before packaging.
- `HOMEBREW_TAP_TOKEN` lets the workflow bump the tap; without it that step is skipped.
