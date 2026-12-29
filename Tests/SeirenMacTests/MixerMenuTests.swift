import AppKit
import CoreAudio
import XCTest
@testable import SeirenKit
@testable import seiren_mac

/// What the Stream Mixer submenu keeps and what it replaces when the mixer
/// changes while the menu is open. Each app runs on fake hardware with a
/// temporary preferences suite.
@MainActor
final class MixerMenuTests: XCTestCase {
    private struct App: MixerAppCandidate {
        var bundleIdentifier: String?
        var localizedName: String?
        var activationPolicy: NSApplication.ActivationPolicy = .regular
        var processIdentifier: pid_t = -1
        var icon: NSImage? { nil }
    }

    @MainActor
    private struct Rig {
        let app: AppDelegate
        let hardware: FakeMixerHardware
        let defaults: UserDefaults

        /// The channels as the next launch reads them.
        var savedChannels: [MixerEngine.Channel] { Settings(defaults).mixerChannels }

        func items() throws -> [NSMenuItem] { try XCTUnwrap(app.mixerMenu).items }
        func lastTitles(_ count: Int) throws -> [String] { try items().suffix(count).map(\.title) }

        func startRecording() { setRecording([30]) }
        func stopRecording() { setRecording([]) }

        private func setRecording(_ devices: Set<AudioObjectID>) {
            hardware.processes[1].recordingFrom = devices
            hardware.fireRunningStateChanged(on: 30)
        }
    }

    private let waiting = "Starts when an app records Seiren Stream Mix"
    private let live = "Live · mixing into Seiren Stream Mix"
    private let voiceSilent = "Voice is silent while monitoring is Off"

    /// An app with the menu open, the mixer on, and an app that can record
    /// Seiren Stream Mix but does not yet.
    private func makeApp(mode: MonitorEngine.Mode = .always) async throws -> Rig {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeirenMacTests.MixerMenuTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = directory.appendingPathComponent("defaults").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let clock = FakeClock()
        let hardware = FakeMixerHardware(devices: [
            .init(id: 20, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX", inputStreams: 1),
            .init(id: 30, uid: MonitorEngine.streamMixDeviceUID, name: "Seiren Stream Mix", inputStreams: 1),
            .init(id: 31, uid: MonitorEngine.streamMixFeederUID, name: "Seiren Stream Mix Feeder",
                  outputStreams: 1, isHidden: true),
        ], processes: [
            .init(id: 100, pid: 1100),
            .init(id: 200, pid: 1200, bundleID: "com.example.recorder"),
        ], ownProcess: 100, clock: clock)
        let engine = MonitorEngine(microphoneAccess: { .granted },
                                   hardware: FakeAudioHardware(devices: [], clock: clock), clock: clock)
        let mixer = MixerEngine(hardware: hardware, clock: clock)
        let app = AppDelegate(engine: engine, mixer: mixer, settings: Settings(defaults),
                              requestMicrophoneAccess: { $0() }, launchAtLoginStatus: { .notRegistered },
                              hostFacts: { .fixed(installed: "3.0.0") },
                              driverInstaller: .unexpected, showAlert: unexpectedAlert, sleep: unexpectedSleep)
        addTeardownBlock { @MainActor in
            engine.shutdown()
            mixer.shutdown()
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try FileManager.default.removeItem(at: directory)
        }
        mixer.delegate = app
        app.applyMode(mode)
        app.toggleMixer()
        app.populateStatusMenu()
        app.menuWillOpen(app.statusMenu)
        await menuUpdate()
        XCTAssertEqual(mixer.state, .idle)
        XCTAssertEqual(app.mixerRows.count, 2)
        return Rig(app: app, hardware: hardware, defaults: defaults)
    }

    /// The mixer's delegate updates the menu in a later main-actor task.
    private func menuUpdate() async { await Task { @MainActor in }.value }

    /// Runs the item's action on its own target, as a click does.
    private func click(_ item: NSMenuItem, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(item.isEnabled, "\"\(item.title)\" is disabled", file: file, line: line)
        let target = try XCTUnwrap(item.target as? NSObject, file: file, line: line)
        target.perform(try XCTUnwrap(item.action, file: file, line: line), with: item)
    }

    private func click(_ title: String, in rig: Rig, file: StaticString = #filePath, line: UInt = #line) throws {
        let item = try rig.items().first { $0.title == title }
        try click(try XCTUnwrap(item, "no \"\(title)\"", file: file, line: line), file: file, line: line)
    }

    private func assertSame<T: AnyObject>(_ objects: [T], _ expected: [T], _ message: String = "",
                                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(objects.map(ObjectIdentifier.init), expected.map(ObjectIdentifier.init), message,
                       file: file, line: line)
    }

    /// The submenu shows exactly the rows in `mixerRows`.
    private func assertRowsAreShown(_ rig: Rig, file: StaticString = #filePath, line: UInt = #line) throws {
        assertSame(try rig.items().compactMap { $0.view as? MixerChannelView }, rig.app.mixerRows,
                   file: file, line: line)
    }

    // MARK: State changes

    func testGoingLiveKeepsTheRowsAndReplacesTheWaitingLine() async throws {
        let rig = try await makeApp()
        let rows = rig.app.mixerRows
        XCTAssertEqual(try rig.lastTitles(1), [waiting])

        rig.startRecording()
        XCTAssertEqual(rig.app.mixer.state, .running)
        await menuUpdate()

        assertSame(rig.app.mixerRows, rows)
        try assertRowsAreShown(rig)
        XCTAssertEqual(try rig.lastTitles(1), [live])
        XCTAssertFalse(try rig.items().contains { $0.title == waiting })
    }

    func testGoingLiveWithMonitoringOffKeepsTheRowsAndTheSilentVoiceLine() async throws {
        let rig = try await makeApp(mode: .off)
        let rows = rig.app.mixerRows
        XCTAssertEqual(try rig.lastTitles(2), [waiting, voiceSilent])

        rig.startRecording()
        await menuUpdate()

        assertSame(rig.app.mixerRows, rows)
        try assertRowsAreShown(rig)
        XCTAssertEqual(try rig.lastTitles(2), [live, voiceSilent])
        XCTAssertEqual(try rig.items().filter { $0.title == voiceSilent }.count, 1)
        XCTAssertFalse(try rig.items().contains { $0.title == waiting })
    }

    func testAFailedStartAndTryAgainKeepTheRows() async throws {
        let rig = try await makeApp()
        let rows = rig.app.mixerRows
        rig.startRecording()
        await menuUpdate()
        rig.stopRecording()
        await menuUpdate()
        XCTAssertEqual(try rig.lastTitles(1), [waiting])
        rig.hardware.startResults = [kAudioHardwareIllegalOperationError]

        rig.startRecording()
        await menuUpdate()

        assertSame(rig.app.mixerRows, rows)
        let failure = ["Couldn't start the Stream Mixer", "Core Audio error 'nope' (1852797029)", "Try Again"]
        XCTAssertEqual(try rig.lastTitles(3), failure)
        XCTAssertFalse(try rig.items().contains { [waiting, live].contains($0.title) })

        try click("Try Again", in: rig)
        await menuUpdate()

        assertSame(rig.app.mixerRows, rows)
        try assertRowsAreShown(rig)
        XCTAssertEqual(try rig.lastTitles(1), [live])
        XCTAssertFalse(try rig.items().contains { failure.contains($0.title) })
    }

    func testAStateChangeKeepsEveryItemAboveTheStateLines() async throws {
        let rig = try await makeApp()
        let above = Array(try rig.items().dropLast(1))
        rig.hardware.startResults = [kAudioHardwareIllegalOperationError]

        rig.startRecording()
        await menuUpdate()
        XCTAssertEqual(try rig.lastTitles(1), ["Try Again"])
        assertSame(try rig.items().dropLast(3), above, "failed")

        try click("Try Again", in: rig)
        await menuUpdate()
        XCTAssertEqual(try rig.lastTitles(1), [live])
        assertSame(try rig.items().dropLast(1), above, "live")
    }

    func testALevelAndAMuteSetBeforeTheMenuUpdatesAreKept() async throws {
        let rig = try await makeApp()
        let row = rig.app.mixerRows[1]
        let slider = try XCTUnwrap(row.subviews.compactMap { $0 as? PercentSlider }.first)
        let mute = try XCTUnwrap(row.subviews.compactMap { $0 as? NSButton }.first)

        rig.startRecording()
        XCTAssertEqual(rig.app.mixer.state, .running)
        XCTAssertEqual(try rig.lastTitles(1), [waiting], "the menu has not updated yet")
        slider.doubleValue = 0.25
        slider.sendAction(slider.action, to: slider.target)
        mute.sendAction(mute.action, to: mute.target)
        await menuUpdate()

        XCTAssertEqual(try rig.lastTitles(1), [live])
        let expected = MixerEngine.Channel(source: .desktop, name: "Desktop audio", level: 0.25, muted: true)
        XCTAssertEqual(rig.app.mixer.channels[1], expected)
        XCTAssertEqual(rig.savedChannels, rig.app.mixer.channels)
        XCTAssertEqual(rig.app.mixerRows[1].channel, expected)
    }

    // MARK: Changes that rebuild the submenu

    func testAddAppAndRemoveAppRebuildTheRows() async throws {
        let rig = try await makeApp()
        let rows = rig.app.mixerRows
        let choices = AppDelegate.addAppMenu(appChannels: [], runningApps: [
            App(bundleIdentifier: "com.example.music", localizedName: "Music"),
        ], target: rig.app)

        try click(try XCTUnwrap(choices.items.first))
        await menuUpdate()

        let withApp = rig.app.mixerRows
        XCTAssertEqual(withApp.map(\.channel.source), [.voice, .desktop, .app(bundleID: "com.example.music")])
        XCTAssertEqual(withApp.map(\.channel), rig.app.mixer.channels)
        XCTAssertFalse(withApp.contains { row in rows.contains { $0 === row } })
        try assertRowsAreShown(rig)

        let remove = try XCTUnwrap(try rig.items().first { $0.title == "Remove App" }?.submenu)
        XCTAssertEqual(remove.items.map(\.title), ["Music"])
        try click(remove.items[0])
        await menuUpdate()

        XCTAssertEqual(rig.app.mixerRows.map(\.channel.source), [.voice, .desktop])
        XCTAssertEqual(rig.app.mixerRows.map(\.channel), rig.app.mixer.channels)
        XCTAssertFalse(rig.app.mixerRows.contains { row in withApp.contains { $0 === row } })
        try assertRowsAreShown(rig)
    }

    func testAddAppSavesTheAppWithDesktopAudiosLevelAndMute() async throws {
        let rig = try await makeApp()
        let desktop = rig.app.mixerRows[1]
        let slider = try XCTUnwrap(desktop.subviews.compactMap { $0 as? PercentSlider }.first)
        let mute = try XCTUnwrap(desktop.subviews.compactMap { $0 as? NSButton }.first)
        slider.doubleValue = 0.25
        slider.sendAction(slider.action, to: slider.target)
        mute.sendAction(mute.action, to: mute.target)
        let choices = AppDelegate.addAppMenu(appChannels: [], runningApps: [
            App(bundleIdentifier: "com.example.music", localizedName: "Music"),
        ], target: rig.app)

        try click(try XCTUnwrap(choices.items.first))
        await menuUpdate()

        let expected = MixerEngine.Channel(source: .app(bundleID: "com.example.music"), name: "Music",
                                           level: 0.25, muted: true)
        XCTAssertEqual(rig.savedChannels.count, 3)
        XCTAssertEqual(rig.savedChannels.last, expected)
        XCTAssertEqual(rig.app.mixerRows.last?.channel, expected)
    }

    func testTurningTheMixerOffAndOnRebuildsTheSubmenu() async throws {
        let rig = try await makeApp()
        let rows = rig.app.mixerRows
        let titles = try rig.items().map(\.title)

        try click("Mix into Seiren Stream Mix", in: rig)
        await menuUpdate()

        XCTAssertTrue(rig.app.mixerRows.isEmpty)
        XCTAssertEqual(try rig.items().map(\.title), Array(titles.prefix(2)))
        XCTAssertEqual(try rig.items().first?.state, .off)

        try click("Mix into Seiren Stream Mix", in: rig)
        await menuUpdate()

        XCTAssertEqual(try rig.items().map(\.title), titles)
        XCTAssertEqual(try rig.items().first?.state, .on)
        XCTAssertEqual(rig.app.mixerRows.map(\.channel), rig.app.mixer.channels)
        XCTAssertFalse(rig.app.mixerRows.contains { row in rows.contains { $0 === row } })
        try assertRowsAreShown(rig)
    }
}
