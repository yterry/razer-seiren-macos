import CoreAudio
@testable import SeirenKit
import XCTest

final class DiagnosticsReportTests: XCTestCase {
    private func device(_ name: String, uid: String, transport: UInt32, inputs: Int = 1,
                        outputs: Int = 0) -> DiagnosticsSnapshot.Device {
        DiagnosticsSnapshot.Device(uid: uid, name: name, transport: transport, inputStreams: inputs,
                                   outputStreams: outputs, sampleRate: 48000)
    }

    private func snapshot(devices: [DiagnosticsSnapshot.Device] = [], history: [String] = [],
                          activeSource: MonitorEngine.InputDevice? = nil,
                          inputPreference: MonitorEngine.InputPreference = .automatic,
                          fxRouteFailure: Int32? = nil, stalls: Int = 0,
                          savedMode: MonitorEngine.Mode = .auto, engineMode: MonitorEngine.Mode = .auto,
                          engineState: MonitorEngine.State = .running,
                          mixerState: MixerEngine.State = .off, mixerStalls: Int = 0,
                          recordingBundleIDs: [String]? = ["us.zoom.xos"],
                          taps: [MixerEngine.Tap] = [.init(channelName: "Desktop audio", processCount: 2,
                                                           countsExcludedProcesses: true)],
                          gateThreshold: Float = -50,
                          savedLighting: LightingState? = nil) -> DiagnosticsSnapshot {
        DiagnosticsSnapshot(
            // 2026-12-06 06:03:22 UTC
            date: Date(timeIntervalSince1970: 1_796_537_002), timeZone: TimeZone(secondsFromGMT: 8 * 3600)!,
            versions: .init(app: "1.2.0", macOS: "Version 15.1 (Build 24B83)", architecture: "arm64",
                            installedFX: "1.1.0", bundledFX: "1.2.0", reinstallOffered: false, updateOffered: true),
            settings: .init(mode: savedMode, eqEnabled: true, eqPreset: .podcast, noiseSuppression: .studio,
                            gateThreshold: gateThreshold, lighting: savedLighting, studioAvailable: false, monitorLevel: 0.7,
                            autoStandbyEnabled: false, updateCheckEnabled: true, launchAtLogin: "on"),
            engine: .init(mode: engineMode, state: engineState, inputPreference: inputPreference,
                          activeSource: activeSource, routesThroughFX: fxRouteFailure == nil,
                          fxRouteFailure: fxRouteFailure, standbyRunning: false,
                          route: .init(callbacks: 1200, inputBuffers: 2, outputBuffers: 3, monitorBuffers: 1,
                                       inputPeak: 0.5, sampleRate: 48000),
                          stalls: stalls, recordingBundleIDs: recordingBundleIDs),
            devices: devices,
            mixer: .init(enabled: true, availability: .idle, state: mixerState, channelCount: 3,
                         stalls: mixerStalls,
                         diagnostics: .init(callbacks: 10, inputBuffers: 2, outputBuffers: 1,
                                            inputPeaks: [0.5, 0], channelPeaks: [0.25, 0, 0],
                                            mixOutputPeak: 0.5, sampleRate: 48000,
                                            taps: taps)),
            lighting: .init(attachedModel: "Seiren V3 Pro", deviceConnected: true, lastError: nil),
            microphoneAccess: "authorized", inputMonitoringAccess: "granted", history: history)
    }

    func testStartsWithReviewLineAndListsSectionsInOrder() {
        let report = DiagnosticsReport.render(snapshot())
        XCTAssertTrue(report.hasPrefix("Seiren diagnostics - review before posting\n"))
        let lines = report.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let sections = ["Versions", "Settings", "Engine", "Devices", "Mixer", "Lighting", "Permissions", "History"]
        let positions = sections.map { lines.firstIndex(of: $0) }
        XCTAssertFalse(positions.contains(nil), "\(positions)")
        XCTAssertEqual(positions.compactMap { $0 }, positions.compactMap { $0 }.sorted())
        XCTAssertTrue(report.contains("  Recording apps: us.zoom.xos"))
        XCTAssertTrue(report.contains("  No event history recorded."))
    }

    func testSecondLineSaysWhenTheReportWasMadeWithItsUTCOffset() {
        let report = DiagnosticsReport.render(snapshot())
        XCTAssertTrue(report.hasPrefix("Seiren diagnostics - review before posting\n" +
                                       "Made: 2026-12-06 14:03:22 +08:00\n\nVersions\n"), report)
    }

    func testSettingsSectionListsEachSavedValue() {
        let report = DiagnosticsReport.render(snapshot())
        XCTAssertTrue(report.contains("""
            Settings
              Saved mode: auto
              Equalizer: on
              Equalizer preset: Podcast
              Noise suppression: studio
              Noise gate room: normal (-50 dBFS)
              Saved lighting: not set
              Studio Denoise available at current rate: no
              Monitor level: 70%
              Auto standby allowed: no
              Update check: on
              Launch at Login: on

            Engine

            """), report)
    }

    func testSettingsSectionNamesTheRoomTheNoiseGateIsSetFor() {
        for (threshold, room) in [(Float(-60), "quiet (-60 dBFS)"), (-50, "normal (-50 dBFS)"),
                                  (-40, "noisy (-40 dBFS)")] {
            let report = DiagnosticsReport.render(snapshot(gateThreshold: threshold))
            XCTAssertTrue(report.contains("\n  Noise suppression: studio\n  Noise gate room: \(room)\n"), report)
        }
    }

    func testSettingsSectionReportsTheSavedLighting() {
        let green = RGB(0, 255, 0)
        for (saved, line) in [
            (nil, "not set"),
            (LightingState(effect: .static, color: green, brightnessPercent: 80), "static 00FF00, 80%"),
            (LightingState(effect: .spectrum), "spectrum, 100%"),
            (LightingState(effect: .spectrum, color: green), "spectrum 00FF00, 100%"),
        ] as [(LightingState?, String)] {
            let report = DiagnosticsReport.render(snapshot(savedLighting: saved))
            XCTAssertTrue(report.contains(" dBFS)\n  Saved lighting: \(line)\n"), report)
        }
    }

    func testSavedModeAndEngineModeAreBothReportedWhenTheyDiffer() {
        let report = DiagnosticsReport.render(snapshot(savedMode: .auto, engineMode: .off))
        XCTAssertTrue(report.contains("\n  Saved mode: auto\n"), report)
        XCTAssertTrue(report.contains("\nEngine\n  Mode: off\n"), report)
    }

    func testRecordingAppsLineTellsNoCheckFromNoAppFound() {
        for (bundleIDs, line) in [(nil, "not checked"), ([], "none"),
                                  (["us.zoom.xos", "com.obsproject.obs-studio"],
                                   "us.zoom.xos, com.obsproject.obs-studio")] as [([String]?, String)] {
            let report = DiagnosticsReport.render(snapshot(recordingBundleIDs: bundleIDs))
            XCTAssertTrue(report.contains("\n  Recording apps: \(line)\n"), report)
        }
    }

    func testEngineSectionReportsTheSeirenFXRouteFailure() {
        let healthy = DiagnosticsReport.render(snapshot())
        XCTAssertTrue(healthy.contains("  Through Seiren FX: yes\n  Seiren FX route failure: none\n"))

        let degraded = DiagnosticsReport.render(snapshot(fxRouteFailure: -66681))
        XCTAssertTrue(degraded.contains("  Through Seiren FX: no\n  Seiren FX route failure: Core Audio error -66681\n"))

        let named = DiagnosticsReport.render(snapshot(fxRouteFailure: kAudioHardwareBadDeviceError))
        XCTAssertTrue(named.contains("  Seiren FX route failure: Core Audio error '!dev' (560227702)\n"))
    }

    func testEngineSectionCountsRouteStallsAfterTheRouteLine() {
        let report = DiagnosticsReport.render(snapshot(stalls: 2))
        XCTAssertTrue(report.contains("mic peak -6.0 dBFS\n  Stalls: 2\n\nDevices\n"), report)
        XCTAssertTrue(DiagnosticsReport.render(snapshot()).contains("\n  Stalls: 0\n"))
    }

    func testMixerSectionCountsStallsWhateverTheMixerState() {
        let failed = DiagnosticsReport.render(snapshot(mixerState: .failed(kAudioHardwareNotRunningError),
                                                       mixerStalls: 1))
        XCTAssertTrue(failed.contains("""
            Mixer
              Enabled: yes
              Availability: idle
              State: failed, Core Audio error 'stop' (1937010544)
              Channels: 3
              Stalls: 1

            Lighting

            """), failed)

        let running = DiagnosticsReport.render(snapshot(mixerState: .running))
        XCTAssertTrue(running.contains("  Channels: 3\n  Stalls: 0\n  Callbacks: 10,"), running)
    }

    func testTapsLineSaysWhichCountIsOfExcludedProcesses() {
        func desktop(_ excluded: Int) -> MixerEngine.Tap {
            .init(channelName: "Desktop audio", processCount: excluded, countsExcludedProcesses: true)
        }
        let spotify = MixerEngine.Tap(channelName: "Spotify", processCount: 1, countsExcludedProcesses: false)
        let both = DiagnosticsReport.render(snapshot(mixerState: .running, taps: [desktop(3), spotify]))
        XCTAssertTrue(both.contains("\n  Taps: Desktop audio (all except 3 processes), Spotify (1 process)\n"), both)

        let one = DiagnosticsReport.render(snapshot(mixerState: .running, taps: [desktop(1)]))
        XCTAssertTrue(one.contains("\n  Taps: Desktop audio (all except 1 process)\n"), one)
    }

    func testHistoryHeadingSaysHowManyEventsTheReportLeavesOut() {
        let full = DiagnosticsReport.render(snapshot(history: (0..<300).map { "event \($0)" }))
        XCTAssertTrue(full.contains("\nHistory (last 100 of 300 events)\n  event 200\n"), full)

        let short = DiagnosticsReport.render(snapshot(history: (0..<40).map { "event \($0)" }))
        XCTAssertTrue(short.contains("\nHistory\n  event 0\n"), short)
        XCTAssertFalse(short.contains("History ("))
    }

    func testStateLinesShowAFailureCodeAsFourCharactersAndANumber() {
        let healthy = DiagnosticsReport.render(snapshot())
        XCTAssertTrue(healthy.contains("Engine\n  Mode: auto\n  State: running\n"))
        XCTAssertTrue(healthy.contains("  Availability: idle\n  State: off\n"))

        let failed = DiagnosticsReport.render(snapshot(engineState: .failed(kAudioHardwareIllegalOperationError),
                                                       mixerState: .failed(-50)))
        XCTAssertTrue(failed.contains("Engine\n  Mode: auto\n  State: failed, Core Audio error 'nope' (1852797029)\n"))
        XCTAssertTrue(failed.contains("  Availability: idle\n  State: failed, Core Audio error -50\n"))
    }

    func testOtherDevicesAreListedByTransportInsteadOfName() {
        let airpods = device("Alex's AirPods", uid: "AA-BB-CC-DD-EE-FF:input",
                             transport: kAudioDeviceTransportTypeBluetooth)
        let report = DiagnosticsReport.render(snapshot(
            devices: [
                device("Razer Seiren V3 Pro", uid: "AppleUSBAudioEngine:Razer:Seiren:SN0042:1",
                       transport: kAudioDeviceTransportTypeUSB, outputs: 1),
                device("MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice",
                       transport: kAudioDeviceTransportTypeBuiltIn),
                airpods,
                device("Alex's USB Mic", uid: "AppleUSBAudioEngine:Acme:Mic:SN9:1",
                       transport: kAudioDeviceTransportTypeUSB),
                device("Seiren FX", uid: MonitorEngine.fxDeviceUID, transport: kAudioDeviceTransportTypeVirtual,
                       inputs: 1, outputs: 0),
            ],
            activeSource: .init(uid: airpods.uid, name: airpods.name, isSeiren: false),
            inputPreference: .device(uid: airpods.uid)))

        XCTAssertFalse(report.contains("Alex"))
        XCTAssertFalse(report.contains("SN0042"))
        XCTAssertFalse(report.contains("AA-BB-CC"))
        XCTAssertTrue(report.contains("  Razer Seiren V3 Pro: USB, 1 in / 1 out streams, 48000 Hz, Seiren"))
        XCTAssertTrue(report.contains("  Built-in input: Built-in"))
        XCTAssertTrue(report.contains("  Bluetooth input 1: Bluetooth"))
        XCTAssertTrue(report.contains("  USB input 1: USB"))
        XCTAssertTrue(report.contains("  Seiren FX: Virtual, 1 in / 0 out streams, 48000 Hz, Seiren FX"))
        XCTAssertTrue(report.contains("  Input preference: Pinned: Bluetooth input 1"))
        XCTAssertTrue(report.contains("  Active source: Bluetooth input 1"))
    }

    func testAggregateOrVirtualDeviceNamedSeirenIsListedByTransport() {
        let aggregate = device("Alex's Seiren + AirPods", uid: "alex-aggregate",
                               transport: kAudioDeviceTransportTypeAggregate, outputs: 1)
        let report = DiagnosticsReport.render(snapshot(
            devices: [aggregate,
                      device("Alex's Seiren Loopback", uid: "alex-loopback",
                             transport: kAudioDeviceTransportTypeVirtual)],
            activeSource: .init(uid: "unlisted", name: "Alex's Seiren Mic", isSeiren: true)))

        XCTAssertFalse(report.contains("Alex"))
        XCTAssertTrue(report.contains("  Aggregate input and output 1: Aggregate, 1 in / 1 out streams, 48000 Hz\n"))
        XCTAssertTrue(report.contains("  Virtual input 1: Virtual, 1 in / 0 out streams, 48000 Hz\n"))
        XCTAssertTrue(report.contains("  Active source: an unlisted input"))
    }

    func testReportContainsNoHomeDirectoryPath() {
        let report = DiagnosticsReport.render(snapshot(
            devices: [device("/Users/alex/Seiren Loopback", uid: "loop",
                             transport: kAudioDeviceTransportTypeUSB)],
            history: ["Opened /Users/alex/Applications/Seiren.app", "Driver at /Users/alex/Library/Audio"]))
        XCTAssertFalse(report.contains("/Users/"))
        XCTAssertFalse(report.contains("alex"))
        XCTAssertTrue(report.contains("Opened ~/Applications/Seiren.app"))
    }

    func testTenDevicesAndFullHistoryStayUnder200Lines() {
        let devices = (0..<10).map {
            device("Interface \($0)", uid: "usb-\($0)", transport: kAudioDeviceTransportTypeUSB,
                   inputs: 1, outputs: 1)
        }
        let history = (0..<300).map { "event \($0)" }
        let report = DiagnosticsReport.render(snapshot(devices: devices, history: history, mixerState: .running))
        let lines = report.split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertLessThan(lines.count, 200)
        XCTAssertTrue(report.contains("  Taps: Desktop audio (all except 2 processes)"))
        XCTAssertFalse(report.contains("  event 199\n"))
        XCTAssertTrue(report.contains("  event 200\n"))
        XCTAssertTrue(report.contains("  event 299\n"))
    }
}
