import AppKit
import CoreAudio
import SeirenDSP
import XCTest
@testable import SeirenKit
@testable import seiren_mac

/// What a click on each Mode, Input, Volume and Voice item changes in the
/// engine and in the saved settings, and the menu rows that depend on the
/// engine's state. Every app here runs on `FakeAudioHardware` with a temporary
/// preferences suite.
///
/// No test performs an action that reaches outside the test process: the
/// clipboard, a URL, the login item or Quit.
@MainActor
final class MenuActionTests: XCTestCase {
    private typealias Device = FakeAudioHardware.Device

    private let seiren = Device(id: 10, uid: "seiren-uid", name: "Razer Seiren V3 Pro",
                                inputStreams: 1, outputStreams: 1)
    private let usb = Device(id: 12, uid: "usb-uid", name: "USB Microphone", inputStreams: 1)
    private let fx = Device(id: 20, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX", inputStreams: 1)
    private let fxFeeder = Device(id: 21, uid: MonitorEngine.fxFeederUID, name: "Seiren FX Feeder",
                                  outputStreams: 1, isHidden: true)

    override func tearDown() async throws {
        // Starting a route sets the globals the RT procs read; restore the
        // defaults other tests assume.
        gMonitorEnabled = true
        gMonitorOutBuffers = 1
        try await super.tearDown()
    }

    // MARK: Rig

    @MainActor
    private struct Rig {
        let app: AppDelegate
        let audio: FakeAudioHardware
        let defaults: UserDefaults

        var engine: MonitorEngine { app.engine }

        /// The saved settings as the next launch reads them.
        var saved: Settings { Settings(defaults) }

        /// The menu as it is now, without building it again.
        var items: [NSMenuItem] { app.statusMenu.items }

        func submenuItems(_ title: String) throws -> [NSMenuItem] {
            try XCTUnwrap(items.first { $0.title == title }?.submenu, "no \"\(title)\" in \(items.map(\.title))").items
        }

        func inputItems() throws -> [NSMenuItem] { try submenuItems(Strings.inputTitle) }
        func voiceItems() throws -> [NSMenuItem] { try submenuItems(Strings.voiceTitle) }

        func volumeSlider() throws -> PercentSlider {
            try XCTUnwrap(items.compactMap { $0.view?.subviews.compactMap { $0 as? PercentSlider }.first }.first)
        }
    }

    /// An app that has applied its saved mode, Off, as at launch: the engine
    /// has read the device list and the menu is populated.
    private func makeApp(devices: [Device], configure: (FakeAudioHardware) -> Void = { _ in }) throws -> Rig {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeirenMacTests.MenuActionTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = directory.appendingPathComponent("defaults").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let clock = FakeClock()
        let audio = FakeAudioHardware(devices: devices, clock: clock)
        configure(audio)
        let engine = MonitorEngine(microphoneAccess: { .granted }, hardware: audio, clock: clock)
        let mixer = MixerEngine(hardware: FakeMixerHardware(devices: [], clock: clock), clock: clock)
        let app = AppDelegate(engine: engine, mixer: mixer, settings: Settings(defaults),
                              requestMicrophoneAccess: { $0() }, launchAtLoginStatus: { .notRegistered },
                              hostFacts: { .fixed(installed: "3.0.0") },
                              driverInstaller: .unexpected, showAlert: unexpectedAlert, sleep: unexpectedSleep)
        let level = engine.level
        addTeardownBlock { @MainActor in
            // The volume, the EQ and the gate live in process-wide state.
            engine.level = level
            engine.setEQEnabled(false)
            engine.setNoiseSuppression(.off)
            engine.shutdown()
            mixer.shutdown()
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try FileManager.default.removeItem(at: directory)
        }
        app.applySavedMode()
        return Rig(app: app, audio: audio, defaults: defaults)
    }

    private func item(_ title: String, in items: [NSMenuItem],
                      file: StaticString = #filePath, line: UInt = #line) throws -> NSMenuItem {
        try XCTUnwrap(items.first { $0.title == title }, "no \"\(title)\" in \(items.map(\.title))",
                      file: file, line: line)
    }

    /// Runs the action of the item called `title` on its own target, as a click does.
    private func click(_ title: String, in items: [NSMenuItem],
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let item = try item(title, in: items, file: file, line: line)
        XCTAssertTrue(item.isEnabled, "\"\(title)\" is disabled", file: file, line: line)
        let target = try XCTUnwrap(item.target as? NSObject, file: file, line: line)
        target.perform(try XCTUnwrap(item.action, file: file, line: line), with: item)
    }

    /// The titles among `titles` that have a check mark in `items`.
    private func checked(_ titles: [String], in items: [NSMenuItem]) -> [String] {
        items.filter { titles.contains($0.title) && $0.state == .on }.map(\.title)
    }

    // MARK: Mode

    func testClickingAModeSetsTheEngineSavesItAndMovesTheCheckMark() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        let titles = [Strings.modeOff, Strings.modeAlways, Strings.modeAuto]
        XCTAssertEqual(checked(titles, in: rig.items), [Strings.modeOff])

        for (title, mode) in [(Strings.modeAlways, MonitorEngine.Mode.always),
                              (Strings.modeAuto, .auto), (Strings.modeOff, .off)] {
            try click(title, in: rig.items)

            XCTAssertEqual(rig.engine.mode, mode)
            XCTAssertEqual(rig.saved.mode, mode)
            XCTAssertEqual(checked(titles, in: rig.items), [title])
        }
    }

    // MARK: Voice

    func testClickingEqualizerTurnsItOnThenOff() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        XCTAssertEqual(try item(Strings.voiceEqualizer, in: rig.voiceItems()).state, .off)

        for on in [true, false] {
            try click(Strings.voiceEqualizer, in: rig.voiceItems())

            XCTAssertEqual(rig.engine.eqEnabled, on)
            XCTAssertEqual(rig.saved.eqEnabled, on)
            XCTAssertEqual(try item(Strings.voiceEqualizer, in: rig.voiceItems()).state, on ? .on : .off)
        }
    }

    func testClickingAPresetSetsTheEngineAndSavesIt() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        try click(Strings.voiceEqualizer, in: rig.voiceItems())
        let titles = ["Flat", "Podcast", "Studio", "Broadcast"]

        // Flat is the default, so it comes after another choice.
        for (title, preset) in [("Podcast", EQPreset.podcast), ("Studio", .studio),
                                ("Broadcast", .broadcast), ("Flat", .flat)] {
            try click(title, in: rig.voiceItems())

            XCTAssertEqual(rig.engine.eqPreset, preset)
            XCTAssertEqual(rig.saved.eqPreset, preset)
            XCTAssertEqual(checked(titles, in: try rig.voiceItems()), [title])
        }
    }

    func testPresetsAreDisabledWhileTheEqualizerIsOff() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        XCTAssertFalse(rig.engine.eqEnabled)

        for title in ["Flat", "Podcast", "Studio", "Broadcast"] {
            XCTAssertFalse(try item(title, in: rig.voiceItems()).isEnabled, title)
        }
    }

    func testClickingANoiseSuppressionChoiceSetsTheEngineAndSavesIt() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        let titles = [Strings.voiceNoiseSuppressionOff, Strings.voiceNoiseSuppressionGate,
                      Strings.voiceNoiseSuppressionStudio]

        // Off is the default, so it comes after another choice.
        for (title, choice) in [(Strings.voiceNoiseSuppressionGate, MonitorEngine.NoiseSuppression.gate),
                                (Strings.voiceNoiseSuppressionStudio, .studio),
                                (Strings.voiceNoiseSuppressionOff, .off)] {
            try click(title, in: rig.voiceItems())

            XCTAssertEqual(rig.engine.noiseSuppression, choice)
            XCTAssertEqual(rig.saved.noiseSuppression, choice)
            XCTAssertEqual(checked(titles, in: try rig.voiceItems()), [title])
        }
    }

    // MARK: Volume

    func testMovingTheVolumeSliderSetsTheEngineLevelAndSavesIt() throws {
        let rig = try makeApp(devices: [seiren])
        rig.engine.level = 1
        XCTAssertFalse(try rig.volumeSlider().isEnabled, "nothing plays in Off")
        try click(Strings.modeAlways, in: rig.items)
        let slider = try rig.volumeSlider()
        XCTAssertTrue(slider.isEnabled)

        slider.doubleValue = 0.25
        let target = try XCTUnwrap(slider.target as? NSObject)
        target.perform(try XCTUnwrap(slider.action), with: slider)

        XCTAssertEqual(rig.engine.level, 0.25)
        XCTAssertEqual(rig.saved.level, 0.25)
        rig.app.populateStatusMenu()
        XCTAssertEqual(try rig.volumeSlider().doubleValue, 0.25)
    }

    // MARK: Input

    func testClickingAMicrophonePinsAndSavesItAndAutomaticUndoesThat() throws {
        let rig = try makeApp(devices: [seiren, usb, fx, fxFeeder])
        try click(Strings.modeAlways, in: rig.items)
        let titles = [Strings.inputAutomatic, seiren.name, usb.name]
        XCTAssertEqual(rig.engine.activeSource?.uid, seiren.uid)

        try click(usb.name, in: rig.inputItems())

        XCTAssertEqual(rig.engine.inputPreference, .device(uid: usb.uid))
        XCTAssertEqual(rig.engine.activeSource?.uid, usb.uid)
        XCTAssertEqual(rig.saved.inputPreference, .device(uid: usb.uid))
        XCTAssertEqual(rig.saved.inputSourceName, usb.name)
        XCTAssertEqual(checked(titles, in: try rig.inputItems()), [usb.name])

        try click(Strings.inputAutomatic, in: rig.inputItems())

        XCTAssertEqual(rig.engine.inputPreference, .automatic)
        XCTAssertEqual(rig.engine.activeSource?.uid, seiren.uid)
        XCTAssertEqual(rig.saved.inputPreference, .automatic)
        XCTAssertEqual(checked(titles, in: try rig.inputItems()), [Strings.inputAutomatic])
    }

    func testAnotherMicrophoneCanBeChosenOnlyWithSeirenFX() throws {
        let withoutFX = try makeApp(devices: [seiren, usb]).inputItems()
        XCTAssertTrue(try item(seiren.name, in: withoutFX).isEnabled)
        XCTAssertFalse(try item(usb.name, in: withoutFX).isEnabled)

        let withFX = try makeApp(devices: [seiren, usb, fx, fxFeeder]).inputItems()
        XCTAssertTrue(try item(seiren.name, in: withFX).isEnabled)
        XCTAssertTrue(try item(usb.name, in: withFX).isEnabled)
    }

    func testAnotherMicrophoneCannotBeChosenBeforeMacOS14() throws {
        let rig = try makeApp(devices: [seiren, usb, fx, fxFeeder]) { $0.recordingProcessesSupported = false }
        XCTAssertTrue(rig.engine.fxAvailable)

        let items = try rig.inputItems()

        XCTAssertTrue(try item(seiren.name, in: items).isEnabled)
        XCTAssertFalse(try item(usb.name, in: items).isEnabled)
        XCTAssertFalse(try item("Other mics need macOS 14 or later", in: items).isEnabled)
    }

    func testAChosenMicrophoneThatIsUnpluggedStaysListedUnderItsSavedName() throws {
        let rig = try makeApp(devices: [seiren, usb, fx, fxFeeder])
        try click(usb.name, in: rig.inputItems())

        rig.audio.devices.removeAll { $0.id == usb.id }
        rig.audio.fireDevicesChanged()
        rig.app.populateStatusMenu()

        let items = try rig.inputItems()
        XCTAssertFalse(items.contains { $0.title == usb.name })
        XCTAssertFalse(try item("USB Microphone (not connected)", in: items).isEnabled)
        XCTAssertEqual(items.filter { $0.state == .on }.map(\.title), ["USB Microphone (not connected)"])
    }

    // MARK: Row under the status line

    func testAutoWithASeirenSaysTheMeterAppearsWhenAnAppRecords() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        try click(Strings.modeAuto, in: rig.items)
        XCTAssertEqual(rig.engine.state, .waiting)

        XCTAssertEqual(rig.items[1].title, "Meter appears when an app records")
        XCTAssertFalse(rig.items[1].isHidden)
        XCTAssertNil(rig.items[1].view)
    }

    func testAutoWithOnlyAnotherMicrophoneSaysItStartsWhenAnAppRecords() throws {
        let rig = try makeApp(devices: [usb, fx, fxFeeder]) { $0.defaultInputID = self.usb.id }
        try click(Strings.modeAuto, in: rig.items)
        XCTAssertEqual(rig.engine.state, .waiting)

        XCTAssertEqual(rig.items[1].title, "Starts when an app records from Seiren FX")
        XCTAssertFalse(rig.items[1].isHidden)
        XCTAssertNil(rig.items[1].view)
    }

    func testTheLineForAnotherMicrophoneNamesStreamMixOnlyWhileTheStreamMixerIsOn() throws {
        let rig = try makeApp(devices: [usb, fx, fxFeeder]) { $0.defaultInputID = self.usb.id }
        try click(Strings.modeAuto, in: rig.items)

        rig.app.toggleMixer()
        rig.app.menuNeedsUpdate(rig.app.statusMenu)
        XCTAssertEqual(rig.engine.state, .waiting)
        XCTAssertEqual(rig.items[1].title, "Starts when an app records from Seiren FX or Seiren Stream Mix")

        rig.app.toggleMixer()
        rig.app.menuNeedsUpdate(rig.app.statusMenu)
        XCTAssertEqual(rig.engine.state, .waiting)
        XCTAssertEqual(rig.items[1].title, "Starts when an app records from Seiren FX")
    }

    func testTheLevelMeterShowsTheMicrophoneWithoutSeirenFXAndTheProcessedVoiceWithIt() throws {
        for (devices, label, level) in [([seiren], "Microphone level", "-6 dBFS"),
                                        ([seiren, fx, fxFeeder], "Seiren FX input level", "-12 dBFS")] {
            let rig = try makeApp(devices: devices)
            XCTAssertNil(rig.items[1].view, "no meter in Off")
            XCTAssertTrue(rig.items[1].isHidden)

            try click(Strings.modeAuto, in: rig.items)
            XCTAssertEqual(rig.engine.state, .waiting)
            XCTAssertNil(rig.items[1].view, "no meter while waiting")

            try click(Strings.modeAlways, in: rig.items)
            XCTAssertEqual(rig.engine.state, .running)
            XCTAssertEqual(rig.engine.isRoutingThroughFX, devices.count > 1)
            XCTAssertFalse(rig.items[1].isHidden)
            let meter = try XCTUnwrap(rig.items[1].view as? LevelMeterView, label)
            XCTAssertEqual(meter.accessibilityLabel(), label)
            XCTAssertEqual(meter.toolTip, label)

            rig.app.menuWillOpen(rig.app.statusMenu)
            defer { rig.app.menuDidClose(rig.app.statusMenu) }
            seiren_dsp_record_input_peak(0.5)
            seiren_dsp_record_broadcast_peak(0.25)
            meter.sample()
            XCTAssertEqual(meter.accessibilityValueDescription(), level)
        }
    }

    func testTheOpenMenuKeepsTheMeterWithoutTheLastLevelWhenTheRouteChanges() throws {
        let rig = try makeApp(devices: [seiren])
        try click(Strings.modeAlways, in: rig.items)
        rig.app.menuWillOpen(rig.app.statusMenu)
        defer { rig.app.menuDidClose(rig.app.statusMenu) }
        let meter = try XCTUnwrap(rig.items[1].view as? LevelMeterView)
        seiren_dsp_record_input_peak(1)
        meter.sample()
        XCTAssertEqual(meter.accessibilityValueDescription(), "0 dBFS, clipped")

        rig.audio.devices += [fx, fxFeeder]
        rig.audio.fireDevicesChanged()
        XCTAssertTrue(rig.engine.isRoutingThroughFX)
        rig.app.rebuildMenu()

        XCTAssertTrue(rig.items[1].view === meter)
        XCTAssertEqual(meter.accessibilityLabel(), "Seiren FX input level")
        XCTAssertEqual(meter.accessibilityValueDescription(), "Silence")
        seiren_dsp_record_broadcast_peak(0.25)
        meter.sample()
        XCTAssertEqual(meter.accessibilityValueDescription(), "-12 dBFS")
    }

    // MARK: Try Again

    func testClickingTryAgainStartsAudioWithoutWaitingForTheRetryTimer() throws {
        let code = kAudioHardwareUnspecifiedError
        let rig = try makeApp(devices: [seiren]) { $0.startResults = [code] }
        try click(Strings.modeAlways, in: rig.items)
        XCTAssertEqual(rig.engine.state, .failed(code))
        let start = FakeAudioHardware.Call.startIOProc(.init(kind: .monitor, device: seiren.id))
        XCTAssertEqual(rig.audio.calls.filter { $0 == start }.count, 1)

        try click(Strings.tryAgain, in: rig.items)

        XCTAssertEqual(rig.audio.calls.filter { $0 == start }.count, 2)
        XCTAssertEqual(rig.engine.state, .running)
        rig.app.populateStatusMenu()
        XCTAssertFalse(rig.items.contains { $0.title == Strings.tryAgain })
    }

    // MARK: Crash notice

    func testClickingDismissRemovesTheCrashRowsAndSavesWhen() throws {
        let rig = try makeApp(devices: [seiren])
        rig.app.crashReport = FileManager.default.temporaryDirectory.appendingPathComponent("seiren-mac.ips")
        rig.app.populateStatusMenu()
        let crashRows = [Strings.crashNotice, Strings.crashCopy, Strings.crashReport, Strings.crashDismiss]
        XCTAssertEqual(rig.items.prefix(4).map(\.title), crashRows)
        XCTAssertNil(rig.saved.crashReportSeenAt)
        let clicked = Date()

        try click(Strings.crashDismiss, in: rig.items)

        XCTAssertTrue(Set(rig.items.map(\.title)).isDisjoint(with: crashRows), "\(rig.items.map(\.title))")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(rig.saved.crashReportSeenAt), clicked)
    }
}
