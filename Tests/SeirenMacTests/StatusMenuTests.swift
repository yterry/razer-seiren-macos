import AppKit
import CoreAudio
import XCTest
@testable import SeirenKit
@testable import seiren_mac

/// The status line at the top of the menu and the top-level items that
/// depend on the engine's state. Every app here runs on `FakeAudioHardware`
/// with a temporary preferences suite, a fixed login item status and fixed
/// host facts.
@MainActor
final class StatusMenuTests: XCTestCase {
    private typealias Device = FakeAudioHardware.Device

    private let seiren = Device(id: 10, uid: "seiren-uid", name: "Razer Seiren V3 Pro",
                                inputStreams: 1, outputStreams: 1)
    private let mini = Device(id: 11, uid: "mini-uid", name: "Razer Seiren V3 Mini", inputStreams: 1)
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

    // MARK: Status text

    private func status(_ state: MonitorEngine.State, source: MonitorEngine.InputDevice? = nil,
                        inputPreference: MonitorEngine.InputPreference = .automatic,
                        deviceHasHeadphoneOutput: Bool = true, fxAvailable: Bool = true,
                        otherInputsSupported: Bool = true) -> String {
        AppDelegate.statusLine(state: state, source: source, inputPreference: inputPreference,
                               deviceHasHeadphoneOutput: deviceHasHeadphoneOutput,
                               fxAvailable: fxAvailable, otherInputsSupported: otherInputsSupported,
                               driverChangeInProgress: false)
    }

    private let proSource = MonitorEngine.InputDevice(uid: "seiren-uid", name: "Razer Seiren V3 Pro", isSeiren: true)
    private let miniSource = MonitorEngine.InputDevice(uid: "mini-uid", name: "Razer Seiren V3 Mini", isSeiren: true)
    private let otherSource = MonitorEngine.InputDevice(uid: "usb-uid", name: "USB Microphone", isSeiren: false)

    func testStatusMonitoringASeiren() {
        XCTAssertEqual(status(.running, source: proSource), "Monitoring: Razer Seiren V3 Pro")
    }

    func testStatusProcessingAJacklessSeiren() {
        XCTAssertEqual(status(.running, source: miniSource, deviceHasHeadphoneOutput: false),
                       "Processing: Razer Seiren V3 Mini → Seiren FX")
    }

    func testStatusAutoWaiting() {
        XCTAssertEqual(status(.waiting, source: proSource), "Auto: waiting for an app to use the mic")
    }

    func testStatusNoSeiren() {
        XCTAssertEqual(status(.noDevice, fxAvailable: false), "No Seiren detected")
        XCTAssertEqual(status(.noDevice, otherInputsSupported: false), "No Seiren detected")
    }

    func testStatusNoMicrophone() {
        XCTAssertEqual(status(.noDevice), "No microphone detected")
    }

    func testStatusNeedsSeirenFX() {
        XCTAssertEqual(status(.needsFX, source: miniSource, deviceHasHeadphoneOutput: false, fxAvailable: false),
                       "Razer Seiren V3 Mini needs Seiren FX")
    }

    func testStatusPermissionDenied() {
        XCTAssertEqual(status(.permissionDenied), "Microphone access denied")
    }

    func testStatusFailed() {
        XCTAssertEqual(status(.failed(kAudioHardwareUnspecifiedError), source: proSource), "Couldn't start audio")
    }

    func testStatusOffWithAMicrophone() {
        XCTAssertEqual(status(.stopped, source: proSource), "Ready: Razer Seiren V3 Pro")
    }

    func testStatusOffWithNoMicrophone() {
        XCTAssertEqual(status(.stopped), "Monitoring off")
    }

    func testStatusOtherMicrophoneRunningAutomatically() {
        XCTAssertEqual(status(.running, source: otherSource), "No Seiren · Seiren FX is using USB Microphone")
    }

    func testStatusOtherMicrophoneRunningWhenChosen() {
        XCTAssertEqual(status(.running, source: otherSource, inputPreference: .device(uid: otherSource.uid)),
                       "Processing: USB Microphone → Seiren FX")
    }

    func testStatusOtherMicrophoneWaitingAutomatically() {
        XCTAssertEqual(status(.waiting, source: otherSource), "No Seiren · Seiren FX will use USB Microphone")
    }

    func testStatusOtherMicrophoneWaitingWhenChosen() {
        XCTAssertEqual(status(.waiting, source: otherSource, inputPreference: .device(uid: otherSource.uid)),
                       "Standby: USB Microphone → Seiren FX")
    }

    // MARK: Top-level menu

    private struct Rig {
        var app: AppDelegate
        var audio: FakeAudioHardware
        var defaults: UserDefaults
        var clock: FakeClock
    }

    private let streamMix = FakeMixerHardware.Device(id: 30, uid: MonitorEngine.streamMixDeviceUID,
                                                     name: "Seiren Stream Mix", inputStreams: 1, outputStreams: 1)

    /// `preferences` are in the suite before the app's `Settings` reads it.
    /// `savedSettings` is another app's suite, for a relaunch with what that app saved.
    /// The mixer has its own hardware; without `mixerDevices` it has only Seiren Stream Mix.
    private func makeApp(devices: [Device], mixerDevices: [FakeMixerHardware.Device]? = nil,
                         hostFacts: HostFacts = .fixed(installed: "3.0.0"),
                         preferences: [String: Any] = [:], savedSettings: UserDefaults? = nil,
                         microphoneAccess: MonitorEngine.MicrophoneAccess = .granted,
                         configure: (FakeAudioHardware) -> Void = { _ in },
                         makeUpdateChecker: (Settings) -> UpdateChecker? = { _ in nil }) throws -> Rig {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeirenMacTests.StatusMenuTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = directory.appendingPathComponent("defaults").path
        let defaults = try savedSettings ?? XCTUnwrap(UserDefaults(suiteName: suiteName))
        for (key, value) in preferences { defaults.set(value, forKey: key) }
        let clock = FakeClock()
        let audio = FakeAudioHardware(devices: devices, clock: clock)
        configure(audio)
        let mixerHardware = FakeMixerHardware(devices: mixerDevices ?? [streamMix], clock: clock)
        let engine = MonitorEngine(microphoneAccess: { microphoneAccess }, hardware: audio, clock: clock)
        let mixer = MixerEngine(hardware: mixerHardware, clock: clock)
        let settings = Settings(defaults)
        let app = AppDelegate(engine: engine, mixer: mixer, settings: settings,
                              requestMicrophoneAccess: { $0() }, launchAtLoginStatus: { .notRegistered },
                              hostFacts: { hostFacts },
                              driverInstaller: .unexpected, showAlert: unexpectedAlert, sleep: unexpectedSleep,
                              updateChecker: makeUpdateChecker(settings))
        addTeardownBlock { @MainActor in
            // The EQ and the gate live in process-wide DSP state.
            engine.setEQEnabled(false)
            engine.setNoiseSuppression(.off)
            engine.shutdown()
            mixer.shutdown()
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try FileManager.default.removeItem(at: directory)
        }
        return Rig(app: app, audio: audio, defaults: defaults, clock: clock)
    }

    private func menuItems(_ app: AppDelegate) -> [NSMenuItem] {
        app.populateStatusMenu()
        return app.statusMenu.items
    }

    private func index(of title: String, in items: [NSMenuItem],
                       file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        try XCTUnwrap(items.firstIndex { $0.title == title }, "no \"\(title)\" in \(items.map(\.title))",
                      file: file, line: line)
    }

    private func hasVolumeSlider(_ items: [NSMenuItem]) -> Bool {
        items.contains { $0.view?.subviews.contains { $0 is PercentSlider } == true }
    }

    /// The three mode items are present, in order, and only the saved mode is checked.
    private func assertModeItems(_ items: [NSMenuItem], checked mode: MonitorEngine.Mode,
                                 file: StaticString = #filePath, line: UInt = #line) {
        let titles = ["Off", "On — always", "Auto — only while an app uses the mic"]
        let modes = items.filter { titles.contains($0.title) }
        XCTAssertEqual(modes.map(\.title), titles, file: file, line: line)
        XCTAssertEqual(modes.filter { $0.state == .on }.map { $0.representedObject as? String }, [mode.rawValue],
                       file: file, line: line)
    }

    func testPermissionDeniedShowsTheSettingsHelperRightAfterTheStatusRows() throws {
        let app = try makeApp(devices: [seiren], microphoneAccess: .denied).app
        app.applyMode(.always)
        XCTAssertEqual(app.engine.state, .permissionDenied)

        let items = menuItems(app)

        XCTAssertEqual(items[0].title, "Microphone access denied")
        XCTAssertTrue(items[1].isHidden, "the meter row has nothing to show")
        XCTAssertEqual(items[2].title, "Microphone access is required")
        XCTAssertFalse(items[2].isEnabled)
        XCTAssertEqual(items[3].title, "Open Microphone Settings…")
        XCTAssertEqual(items[3].action, NSSelectorFromString("openMicrophoneSettings"))
        XCTAssertTrue(items[3].target === app)
        assertModeItems(items, checked: .always)
    }

    func testFailedStartShowsTheErrorAndAnEnabledTryAgain() throws {
        let code = kAudioHardwareUnspecifiedError
        let app = try makeApp(devices: [seiren]) { $0.startResults = [code] }.app
        app.applyMode(.always)
        XCTAssertEqual(app.engine.state, .failed(code))

        let items = menuItems(app)

        XCTAssertEqual(items[0].title, "Couldn't start audio")
        let error = try index(of: CoreAudioCode.errorDescription(code), in: items)
        XCTAssertFalse(items[error].isEnabled)
        let retry = items[error + 1]
        XCTAssertEqual(retry.title, "Try Again")
        XCTAssertTrue(retry.isEnabled)
        XCTAssertEqual(retry.action, NSSelectorFromString("retryAudio"))
        XCTAssertTrue(retry.target === app)
        XCTAssertFalse(items.contains { $0.title == "Microphone access is required" })
        assertModeItems(items, checked: .always)
    }

    func testFailedSeirenFXStartShowsItsWarningErrorAndTryAgain() throws {
        let code = kAudioHardwareUnspecifiedError
        let app = try makeApp(devices: [seiren, fx, fxFeeder]) { $0.startResults = [code] }.app
        app.applyMode(.always)
        XCTAssertEqual(app.engine.state, .running)
        XCTAssertEqual(app.engine.fxRouteFailure, code)

        let items = menuItems(app)

        XCTAssertEqual(items[0].title, "Monitoring: Razer Seiren V3 Pro")
        XCTAssertEqual(items[2].title, "Seiren FX couldn't start - apps using it hear silence")
        XCTAssertFalse(items[2].isEnabled)
        let error = try index(of: CoreAudioCode.errorDescription(code), in: items)
        XCTAssertGreaterThan(error, 2)
        XCTAssertEqual(items[error + 1].title, "Try Again")
        XCTAssertTrue(items[error + 1].isEnabled)
        XCTAssertEqual(items[error + 1].action, NSSelectorFromString("retryAudio"))
        assertModeItems(items, checked: .always)
    }

    func testJacklessSeirenHasNoVolumeSlider() throws {
        let withJack = try makeApp(devices: [seiren, fx, fxFeeder]).app
        withJack.applyMode(.auto)
        XCTAssertTrue(hasVolumeSlider(menuItems(withJack)), "a Seiren with a headphone jack gets the slider")

        let app = try makeApp(devices: [mini, fx, fxFeeder]).app
        app.applyMode(.auto)
        XCTAssertEqual(app.engine.activeSource?.name, "Razer Seiren V3 Mini")
        XCTAssertFalse(app.engine.deviceHasHeadphoneOutput)

        let items = menuItems(app)

        XCTAssertFalse(hasVolumeSlider(items))
        assertModeItems(items, checked: .auto)
    }

    func testPendingCrashReportComesFirstFollowedByASeparator() throws {
        let app = try makeApp(devices: [seiren]).app
        app.crashReport = FileManager.default.temporaryDirectory.appendingPathComponent("seiren-mac.ips")

        let items = menuItems(app)

        XCTAssertEqual(items.prefix(4).map(\.title),
                       ["Seiren quit unexpectedly last time", "Copy Crash Report", "Report on GitHub…", "Dismiss"])
        XCTAssertFalse(items[0].isEnabled)
        XCTAssertEqual(items[1...3].map(\.action), [NSSelectorFromString("copyCrashReport"),
                                                   NSSelectorFromString("reportCrashOnGitHub"),
                                                   NSSelectorFromString("dismissCrashReport")])
        XCTAssertTrue(items[4].isSeparatorItem)
        XCTAssertEqual(items[5].title, "Monitoring off")
        assertModeItems(items, checked: .off)
    }

    func testExactlyTheSavedModeIsChecked() throws {
        let app = try makeApp(devices: [seiren]).app
        assertModeItems(menuItems(app), checked: .off)
        for mode in [MonitorEngine.Mode.always, .auto, .off] {
            app.applyMode(mode)
            assertModeItems(menuItems(app), checked: mode)
        }
    }

    // MARK: Seiren FX driver rows

    /// Seiren FX as drivers before 3.0.0 publish it: apps and the app's own
    /// output share one device, with no hidden feeder.
    private let fxWithoutFeeder = Device(id: 20, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX",
                                         inputStreams: 1, outputStreams: 1)
    private let mixerFX = FakeMixerHardware.Device(id: 20, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX",
                                                   inputStreams: 1)
    private let updateNotice = "A newer Seiren FX comes with this app"
    private let reinstallNotice = "Seiren FX needs a one-time reinstall"

    private func submenuTitles(_ title: String, in items: [NSMenuItem],
                               file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        try XCTUnwrap(items[index(of: title, in: items, file: file, line: line)].submenu,
                      file: file, line: line).items.map(\.title)
    }

    /// The titles of every item in `items` and in their submenus.
    private func allTitles(_ items: [NSMenuItem]) -> [String] {
        items.flatMap { [$0.title] + allTitles($0.submenu?.items ?? []) }
    }

    /// `notice` is a disabled top-level line and the item below it runs `action`.
    private func assertTopLevel(_ items: [NSMenuItem], shows notice: String, followedBy title: String,
                                running action: AppDelegate.DriverAction,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        let row = try index(of: notice, in: items, file: file, line: line)
        XCTAssertFalse(items[row].isEnabled, file: file, line: line)
        XCTAssertEqual(items[row + 1].title, title, file: file, line: line)
        XCTAssertEqual(items[row + 1].representedObject as? AppDelegate.DriverAction, action, file: file, line: line)
        XCTAssertTrue(items[row + 1].isEnabled, file: file, line: line)
    }

    func testANewerBundledDriverIsOfferedAtTheTopLevelAndVoiceOffersUninstall() throws {
        let app = try makeApp(devices: [seiren, fx, fxFeeder], mixerDevices: [mixerFX, streamMix],
                              hostFacts: .fixed(bundled: "3.0.1", installed: "3.0.0")).app

        let items = menuItems(app)

        try assertTopLevel(items, shows: updateNotice, followedBy: "Update Seiren FX…", running: .update)
        XCTAssertTrue(try submenuTitles("Voice", in: items).contains("Uninstall Seiren FX…"))
    }

    func testADriverWithoutItsFeederIsOfferedAReinstallAtTheTopLevel() throws {
        let app = try makeApp(devices: [seiren, fxWithoutFeeder], mixerDevices: [mixerFX, streamMix],
                              hostFacts: .fixed(bundled: "3.0.1", installed: "2.0.0")).app

        let items = menuItems(app)

        try assertTopLevel(items, shows: reinstallNotice, followedBy: "Reinstall Seiren FX…", running: .reinstall)
        XCTAssertFalse(allTitles(items).contains(updateNotice))
    }

    func testStreamMixerOffersTheSameReinstallAsTheTopLevel() throws {
        let app = try makeApp(devices: [seiren, fxWithoutFeeder], mixerDevices: [mixerFX],
                              hostFacts: .fixed(bundled: "3.0.1", installed: "2.0.0")).app

        let items = menuItems(app)

        try assertTopLevel(items, shows: reinstallNotice, followedBy: "Reinstall Seiren FX…", running: .reinstall)
        XCTAssertEqual(try submenuTitles("Stream Mixer", in: items),
                       ["Reinstall Seiren FX…", "Adds the Seiren Stream Mix device"])
        XCTAssertFalse(allTitles(items).contains("Update Seiren FX…"))
    }

    func testStreamMixerOffersAnUpdateWhenOnlySeirenStreamMixIsMissing() throws {
        let app = try makeApp(devices: [seiren, fx, fxFeeder], mixerDevices: [mixerFX],
                              hostFacts: .fixed(bundled: "3.0.0", installed: "3.0.0")).app

        XCTAssertEqual(try submenuTitles("Stream Mixer", in: menuItems(app)),
                       ["Update Seiren FX…", "Adds the Seiren Stream Mix device"])
    }

    func testABundledDriverThatIsNotInstalledIsOfferedInVoiceAndStreamMixer() throws {
        let app = try makeApp(devices: [seiren], mixerDevices: [], hostFacts: .fixed(bundled: "3.0.0")).app

        let items = menuItems(app)

        XCTAssertEqual(try submenuTitles("Voice", in: items),
                       ["Install Seiren FX…", "Enables EQ in OBS / Zoom / Discord"])
        XCTAssertEqual(try submenuTitles("Stream Mixer", in: items).first, "Install Seiren FX…")
        XCTAssertFalse(allTitles(items).contains("Uninstall Seiren FX…"))
    }

    func testWithoutABundledOrInstalledDriverVoiceSaysToBuildOneAndOffersNoDriverChange() throws {
        let app = try makeApp(devices: [seiren], mixerDevices: [], hostFacts: .fixed()).app

        let voice = try voiceItems(app)

        XCTAssertEqual(voice.first?.title, "Build the Seiren FX driver to use EQ")
        XCTAssertEqual(voice.filter { $0.representedObject is AppDelegate.DriverAction }.map(\.title), [])
    }

    func testAJacklessSeirenWithoutSeirenFXIsOfferedTheBundledDriver() throws {
        let app = try makeApp(devices: [mini], mixerDevices: [], hostFacts: .fixed(bundled: "3.0.0")).app
        app.applyMode(.always)
        XCTAssertEqual(app.engine.state, .needsFX)

        try assertTopLevel(menuItems(app), shows: "This mic has no headphone jack - it works through Seiren FX",
                           followedBy: "Install Seiren FX…", running: .install)
    }

    func testAJacklessSeirenWithoutABundledDriverIsPointedAtTheScript() throws {
        let app = try makeApp(devices: [mini], mixerDevices: [], hostFacts: .fixed()).app
        app.applyMode(.always)
        XCTAssertEqual(app.engine.state, .needsFX)

        let items = menuItems(app)

        let notice = try index(of: "This mic has no headphone jack - it works through Seiren FX", in: items)
        XCTAssertEqual(items[notice + 1].title, "Install Seiren FX first (scripts/install-driver.sh)")
        XCTAssertFalse(items[notice + 1].isEnabled)
    }

    // MARK: Seiren FX offer

    private let offerRows = ["Equalizer and noise reduction need Seiren FX", "Install Seiren FX…", "Dismiss"]

    /// The rows of the offer that the top level shows, and any other install item there.
    private func shownOfferRows(_ app: AppDelegate) -> [String] {
        app.statusMenu.items.filter { !$0.isHidden && offerRows.contains($0.title) }.map(\.title)
    }

    private func dismissOffer(_ app: AppDelegate) throws {
        let item = try XCTUnwrap(app.statusMenu.items.first { $0.title == "Dismiss" })
        XCTAssertTrue(item.isEnabled)
        try XCTUnwrap(item.target as? NSObject).perform(try XCTUnwrap(item.action), with: item)
    }

    func testASeirenWithAHeadphoneJackIsOfferedSeirenFXAtTheTopLevelInEveryMode() throws {
        for mode in [MonitorEngine.Mode.off, .auto, .always] {
            let app = try makeApp(devices: [seiren], mixerDevices: [], hostFacts: .fixed(bundled: "3.0.0")).app
            app.applyMode(mode)

            let items = menuItems(app)

            try assertTopLevel(items, shows: offerRows[0], followedBy: "Install Seiren FX…", running: .install)
            XCTAssertEqual(shownOfferRows(app), offerRows, "\(mode)")
            XCTAssertTrue(try submenuTitles("Voice", in: items).contains("Install Seiren FX…"), "\(mode)")
        }
    }

    func testSeirenFXIsNotOfferedAtTheTopLevelUnlessEveryConditionHolds() throws {
        let cases: [(String, [Device], HostFacts)] = [
            ("no headphone jack", [mini], .fixed(bundled: "3.0.0")),
            ("no Seiren", [], .fixed(bundled: "3.0.0")),
            ("another microphone only", [Device(id: 12, uid: "usb-uid", name: "USB Microphone", inputStreams: 1)],
             .fixed(bundled: "3.0.0")),
            ("no bundled driver", [seiren], .fixed()),
            ("a loaded driver", [seiren, fx, fxFeeder], .fixed(bundled: "3.0.0", installed: "3.0.0")),
            ("a driver to update", [seiren, fx, fxFeeder], .fixed(bundled: "3.0.1", installed: "3.0.0")),
            ("a driver to reinstall", [seiren, fxWithoutFeeder], .fixed(bundled: "3.0.1", installed: "2.0.0")),
        ]
        for (condition, devices, hostFacts) in cases {
            let app = try makeApp(devices: devices, mixerDevices: [], hostFacts: hostFacts).app
            app.populateStatusMenu()
            XCTAssertEqual(shownOfferRows(app), [], condition)
        }
    }

    func testAJacklessSeirenKeepsItsOwnRowsWithOneInstallItem() throws {
        let app = try makeApp(devices: [mini], mixerDevices: [], hostFacts: .fixed(bundled: "3.0.0")).app
        app.applyMode(.always)

        app.populateStatusMenu()

        XCTAssertEqual(shownOfferRows(app), ["Install Seiren FX…"])
    }

    func testDismissingTheSeirenFXOfferHidesItAtOnceAndAfterARelaunch() throws {
        let rig = try makeApp(devices: [seiren], mixerDevices: [], hostFacts: .fixed(bundled: "3.0.0"))
        rig.app.populateStatusMenu()
        XCTAssertEqual(shownOfferRows(rig.app), offerRows)

        try dismissOffer(rig.app)

        XCTAssertEqual(shownOfferRows(rig.app), [])
        let relaunched = try makeApp(devices: [seiren], mixerDevices: [], hostFacts: .fixed(bundled: "3.0.0"),
                                     savedSettings: rig.defaults).app
        let items = menuItems(relaunched)
        XCTAssertEqual(shownOfferRows(relaunched), [])
        XCTAssertTrue(try submenuTitles("Voice", in: items).contains("Install Seiren FX…"))
    }

    func testTheOpenMenuFollowsTheMicrophoneAndTheDriver() throws {
        let rig = try makeApp(devices: [], mixerDevices: [], hostFacts: .fixed(bundled: "3.0.0"))
        let menu = rig.app.statusMenu
        rig.app.applyMode(.always)
        rig.app.menuNeedsUpdate(menu)
        rig.app.menuWillOpen(menu)
        defer { rig.app.menuDidClose(menu) }
        let withoutOffer = menu.items
        func attach(_ devices: [Device]) {
            rig.audio.devices = devices
            rig.audio.fireDevicesChanged()
            rig.app.rebuildMenu()
        }

        attach([seiren])
        XCTAssertEqual(shownOfferRows(rig.app), offerRows)
        XCTAssertEqual(menu.items.prefix(5).suffix(3).map(\.title), offerRows, "directly below the status rows")

        attach([])
        XCTAssertEqual(menu.items, withoutOffer)

        attach([seiren])
        attach([mini])
        XCTAssertEqual(shownOfferRows(rig.app), ["Install Seiren FX…"])
        XCTAssertEqual(menu.items[2].title, "This mic has no headphone jack - it works through Seiren FX")

        attach([seiren])
        XCTAssertEqual(shownOfferRows(rig.app), offerRows)
        XCTAssertFalse(menu.items.contains { $0.title.hasPrefix("This mic has no headphone jack") })

        attach([seiren, fx, fxFeeder])
        XCTAssertEqual(menu.items, withoutOffer)
    }

    /// AppKit gives a menu item its title as its accessibility label unless the item sets another.
    func testVoiceOverReadsTheSeirenFXOfferByItsTitlesInOrder() throws {
        let app = try makeApp(devices: [seiren], mixerDevices: [], hostFacts: .fixed(bundled: "3.0.0")).app

        let items = menuItems(app)

        let first = try index(of: offerRows[0], in: items)
        let rows = items[first..<(first + 3)]
        XCTAssertEqual(rows.map { $0.accessibilityLabel() }, offerRows)
        XCTAssertTrue(rows.allSatisfy { $0.view == nil && !$0.isHidden })
    }

    func testACurrentDriverShowsNoUpdateOrReinstallRow() throws {
        let app = try makeApp(devices: [seiren, fx, fxFeeder], mixerDevices: [mixerFX, streamMix],
                              hostFacts: .fixed(bundled: "3.0.0", installed: "3.0.0")).app

        let titles = allTitles(menuItems(app))

        XCTAssertTrue(Set(titles).isDisjoint(with: [updateNotice, reinstallNotice, "Update Seiren FX…",
                                                    "Reinstall Seiren FX…"]), "\(titles)")
    }

    func testVersionLineNamesTheAppAndTheInstalledDriver() throws {
        for (installed, line) in [("3.0.0", "Seiren 1.2.3 · Seiren FX 3.0.0"),
                                  (nil, "Seiren 1.2.3 · Seiren FX not installed")] {
            let app = try makeApp(devices: [seiren], hostFacts: .fixed(installed: installed)).app

            let titles = menuItems(app).map(\.title)

            XCTAssertEqual(titles.filter { $0.contains(" · Seiren FX ") }, [line])
        }
    }

    // MARK: Apps on the wrong microphone

    private let zoomOnSeiren = "Zoom records the Seiren directly, without your voice settings"
    private let zoomOnFXWhileOff = "Zoom records Seiren FX, which is silent while the mode is Off"

    /// Makes `apps` the ones that record, each from its own process.
    private func record(_ apps: [(path: String?, devices: [AudioObjectID])], on audio: FakeAudioHardware,
                        bundleID: String? = "com.example.app") {
        audio.recorders = []
        audio.executablePaths = [:]
        for (index, app) in apps.enumerated() {
            let pid = pid_t(4000 + index)
            audio.recorders.append(.init(pid: pid, bundleID: bundleID, objectID: AudioObjectID(900 + index),
                                         inputDeviceIDs: app.devices))
            audio.executablePaths[pid] = app.path
        }
    }

    private func appPath(_ name: String) -> String { "/Applications/\(name).app/Contents/MacOS/main" }

    /// The lines about recording apps, after a fresh check, as when the menu opens.
    private func wrongMicrophoneLines(_ app: AppDelegate) -> [String] {
        app.menuNeedsUpdate(app.statusMenu)
        return shownWrongMicrophoneLines(app)
    }

    private func shownWrongMicrophoneLines(_ app: AppDelegate) -> [String] {
        app.statusMenu.items.map(\.title).filter {
            $0.contains("the Seiren directly") || $0.contains("silent while the mode is Off")
        }
    }

    func testAnAppThatRecordsTheSeirenAndNotSeirenFXIsNamedWhileVoiceSettingsAreOn() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        let (app, audio) = (rig.app, rig.audio)
        record([(appPath("Zoom"), [seiren.id])], on: audio)
        app.applyMode(.always)
        XCTAssertEqual(wrongMicrophoneLines(app), [], "the equalizer and the suppression are off")

        app.engine.setEQEnabled(true)
        for (mode, lines) in [(MonitorEngine.Mode.off, []), (.always, [zoomOnSeiren]), (.auto, [zoomOnSeiren])] {
            app.applyMode(mode)
            XCTAssertEqual(wrongMicrophoneLines(app), lines, "\(mode): Seiren FX is silent while the mode is Off")
        }
        XCTAssertEqual(app.statusMenu.items[2].title, zoomOnSeiren, "below the status line and the level bar")
        XCTAssertFalse(app.statusMenu.items[2].isEnabled)
        app.engine.setEQEnabled(false)
        app.engine.setNoiseSuppression(.gate)
        XCTAssertEqual(wrongMicrophoneLines(app), [zoomOnSeiren])

        record([(appPath("Zoom"), [seiren.id, fx.id])], on: audio)
        XCTAssertEqual(wrongMicrophoneLines(app), [])
        record([(appPath("Zoom"), [seiren.id]), (appPath("Zoom"), [fx.id])], on: audio)
        XCTAssertEqual(wrongMicrophoneLines(app), [], "two processes of one app")
        record([(appPath("Zoom"), [fx.id])], on: audio)
        XCTAssertEqual(wrongMicrophoneLines(app), [])

        record([(appPath("Zoom"), [seiren.id])], on: audio)
        audio.devices = [seiren]
        XCTAssertEqual(wrongMicrophoneLines(app), [], "without Seiren FX")
    }

    func testNoAppIsSentToSeirenFXWhileSeirenFXCannotCarrySound() throws {
        let code = kAudioHardwareUnspecifiedError
        for mode in [MonitorEngine.Mode.always, .auto] {
            // In Auto the standby starts first.
            let standby = mode == .auto ? [noErr] : []
            let fxFailed = try makeApp(devices: [seiren, fx, fxFeeder]) { $0.startResults = standby + [code] }
            let denied = try makeApp(devices: [seiren, fx, fxFeeder], microphoneAccess: .denied)
            let failed = try makeApp(devices: [seiren, fx, fxFeeder]) { $0.startResults = standby + [code, code] }
            for (label, rig) in [("Seiren FX start failed", fxFailed), ("access denied", denied),
                                 ("start failed", failed)] {
                rig.app.engine.setEQEnabled(true)
                record([(appPath("Zoom"), [seiren.id])], on: rig.audio)
                rig.app.applyMode(mode)
                XCTAssertTrue(rig.app.engine.fxRouteFailure != nil || rig.app.engine.state != .running,
                              "\(mode), \(label): \(rig.app.engine.state)")
                XCTAssertEqual(wrongMicrophoneLines(rig.app), [], "\(mode), \(label): Seiren FX gives silence")
            }
        }
    }

    func testAnAppThatRecordsSeirenFXIsNamedOnlyWhileTheModeIsOff() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        record([(appPath("Zoom"), [fx.id])], on: rig.audio)

        for (mode, lines) in [(MonitorEngine.Mode.off, [zoomOnFXWhileOff]), (.always, []), (.auto, [])] {
            rig.app.applyMode(mode)
            XCTAssertEqual(wrongMicrophoneLines(rig.app), lines, "\(mode)")
        }
    }

    func testSeveralAppsShareOneLineThatNamesTheFirstByName() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        rig.app.engine.setEQEnabled(true)
        let names = ["Zoom", "Discord", "OBS"]

        for order in [[0, 1, 2], [2, 1, 0], [1, 2, 0]] {
            let apps = order.map { names[$0] }
            let two = apps.filter { $0 != "Discord" }
            rig.app.applyMode(.auto)
            record(apps.map { (appPath($0), [seiren.id]) }, on: rig.audio)
            XCTAssertEqual(wrongMicrophoneLines(rig.app),
                           ["Discord and 2 others record the Seiren directly, without your voice settings"])
            record(two.map { (appPath($0), [seiren.id]) }, on: rig.audio)
            XCTAssertEqual(wrongMicrophoneLines(rig.app),
                           ["OBS and 1 other record the Seiren directly, without your voice settings"])
            rig.app.applyMode(.off)
            record(apps.map { (appPath($0), [fx.id]) }, on: rig.audio)
            XCTAssertEqual(wrongMicrophoneLines(rig.app),
                           ["Discord and 2 others record Seiren FX, which is silent while the mode is Off"])
            record(two.map { (appPath($0), [fx.id]) }, on: rig.audio)
            XCTAssertEqual(wrongMicrophoneLines(rig.app),
                           ["OBS and 1 other record Seiren FX, which is silent while the mode is Off"])
        }
    }

    func testHelpersTakeTheirAppsNameAndABundleIdentifierIsNeverShown() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        rig.app.engine.setEQEnabled(true)
        rig.app.applyMode(.auto)
        let helper = "/Applications/Browser.app/Contents/Frameworks/Browser Helper.app/Contents/MacOS/Browser Helper"
        let unnamed = "An app records the Seiren directly, without your voice settings"

        record([(helper, [seiren.id]), (helper, [seiren.id])], on: rig.audio)
        XCTAssertEqual(wrongMicrophoneLines(rig.app),
                       ["Browser records the Seiren directly, without your voice settings"])
        for path in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", nil] {
            record([(path, [seiren.id])], on: rig.audio)
            XCTAssertEqual(wrongMicrophoneLines(rig.app), [unnamed], path ?? "no path")
        }
        record([(nil, [seiren.id]), (appPath("Zoom"), [seiren.id])], on: rig.audio)
        XCTAssertEqual(wrongMicrophoneLines(rig.app),
                       ["Zoom and 1 other record the Seiren directly, without your voice settings"])

        // A system process that is not an app gives no line, but WebKit and avconferenced record for one.
        let corespeechd = "/System/Library/PrivateFrameworks/CoreSpeech.framework/corespeechd"
        record([(corespeechd, [seiren.id])], on: rig.audio)
        XCTAssertEqual(wrongMicrophoneLines(rig.app), [])
        record([("/usr/libexec/avconferenced", [seiren.id])], on: rig.audio)
        XCTAssertEqual(wrongMicrophoneLines(rig.app), [unnamed])
        record([("/usr/libexec/avconferenced", [seiren.id]), (corespeechd, [seiren.id]),
                (appPath("Zoom"), [seiren.id])], on: rig.audio)
        XCTAssertEqual(wrongMicrophoneLines(rig.app),
                       ["Zoom and 1 other record the Seiren directly, without your voice settings"])
        record([("/System/Library/Frameworks/WebKit.framework/GPU", [seiren.id])], on: rig.audio,
               bundleID: "com.apple.WebKit.GPU")
        XCTAssertEqual(wrongMicrophoneLines(rig.app), [unnamed])
        record([("/usr/libexec/avconferenced", [fx.id])], on: rig.audio)
        rig.app.applyMode(.off)
        XCTAssertEqual(wrongMicrophoneLines(rig.app),
                       ["An app records Seiren FX, which is silent while the mode is Off"])
    }

    func testThisAppIsNotNamedWhileItRecordsTheSeiren() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        rig.app.engine.setEQEnabled(true)
        rig.audio.ownInputs = [seiren.id]

        rig.app.applyMode(.always)

        XCTAssertEqual(rig.app.engine.state, .running)
        XCTAssertEqual(wrongMicrophoneLines(rig.app), [])
    }

    func testTheOpenMenuFollowsAppsWithinOneCheck() async throws {
        let cases = [(MonitorEngine.Mode.off, fx.id, zoomOnFXWhileOff), (.always, seiren.id, zoomOnSeiren),
                     (.auto, seiren.id, zoomOnSeiren)]
        for (mode, device, line) in cases {
            let rig = try makeApp(devices: [seiren, fx, fxFeeder])
            let (app, menu) = (rig.app, rig.app.statusMenu)
            app.engine.delegate = app
            app.engine.setEQEnabled(true)
            app.applyMode(mode)
            app.menuNeedsUpdate(menu)
            app.menuWillOpen(menu)
            await Task { @MainActor in }.value
            let before = menu.items

            record([(appPath("Zoom"), [device])], on: rig.audio)
            rig.clock.advance(by: 1.5)
            await Task { @MainActor in }.value
            XCTAssertEqual(shownWrongMicrophoneLines(app), [line], "\(mode)")
            XCTAssertEqual(menu.items[2].title, line)

            record([], on: rig.audio)
            rig.clock.advance(by: 1.5)
            await Task { @MainActor in }.value
            XCTAssertEqual(menu.items, before, "\(mode): only the line goes")
            app.menuDidClose(menu)
        }
    }

    func testTheOpenMenuKeepsTheSeirenFXRowsBelowTheLine() throws {
        let rig = try makeApp(devices: [seiren, fxWithoutFeeder], mixerDevices: [mixerFX, streamMix],
                              hostFacts: .fixed(bundled: "3.0.1", installed: "2.0.0"))
        let (app, menu) = (rig.app, rig.app.statusMenu)
        app.engine.setEQEnabled(true)
        app.applyMode(.auto)
        app.menuNeedsUpdate(menu)
        app.menuWillOpen(menu)
        defer { app.menuDidClose(menu) }

        record([(appPath("Zoom"), [seiren.id])], on: rig.audio)
        rig.clock.advance(by: 1.5)
        app.rebuildMenu()
        XCTAssertEqual(menu.items[2...4].map(\.title), [zoomOnSeiren, reinstallNotice, "Reinstall Seiren FX…"])

        rig.audio.devices = [seiren]
        rig.audio.fireDevicesChanged()
        app.rebuildMenu()
        XCTAssertFalse(menu.items.contains { $0.title == zoomOnSeiren || $0.title == reinstallNotice })
    }

    // MARK: Noise gate threshold

    private let gateTitles = ["Gate for a quiet room", "Gate for a normal room", "Gate for a noisy room"]

    private func voiceItems(_ app: AppDelegate) throws -> [NSMenuItem] {
        try XCTUnwrap(app.voiceMenuItem().submenu).items
    }

    func testVoiceMenuListsTheGateRoomsOnlyWhileTheGateIsSelected() throws {
        let app = try makeApp(devices: [seiren, fx, fxFeeder]).app

        app.engine.setNoiseSuppression(.gate)
        let titles = try voiceItems(app).map(\.title)
        let gate = try XCTUnwrap(titles.firstIndex(of: "Reduce noise (gate)"), "\(titles)")
        XCTAssertEqual(Array(titles[gate...].prefix(5)),
                       ["Reduce noise (gate)"] + gateTitles + ["Studio Denoise (RNNoise)"])

        for mode in [MonitorEngine.NoiseSuppression.off, .studio] {
            app.engine.setNoiseSuppression(mode)
            let titles = try voiceItems(app).map(\.title)
            XCTAssertTrue(titles.contains("Reduce noise (gate)"), "\(mode): \(titles)")
            XCTAssertTrue(Set(titles).isDisjoint(with: gateTitles), "\(mode): \(titles)")
        }
    }

    func testChoosingTheNoisyRoomSavesItAndSetsTheEngine() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        rig.app.engine.setNoiseSuppression(.gate)
        let noisy = try XCTUnwrap(voiceItems(rig.app).first { $0.title == "Gate for a noisy room" })
        let target = try XCTUnwrap(noisy.target as? NSObject)

        target.perform(try XCTUnwrap(noisy.action), with: noisy)

        XCTAssertEqual(rig.defaults.object(forKey: "voice.ns.gateThreshold") as? Double, -40)
        XCTAssertEqual(Settings(rig.defaults).gateThreshold, -40)
        XCTAssertEqual(rig.app.engine.gateThreshold, -40)
        XCTAssertEqual(try voiceItems(rig.app).filter { gateTitles.contains($0.title) && $0.state == .on }.map(\.title),
                       ["Gate for a noisy room"])
    }

    func testRestoringVoiceSettingsHandsEverySavedChoiceToTheEngine() throws {
        let app = try makeApp(devices: [seiren, fx, fxFeeder], preferences: [
            "voice.ns.mode": "gate",
            "voice.eq.preset": "Podcast",
            "voice.eq.enabled": true,
            "input.source": "seiren-uid",
            "voice.ns.gateThreshold": -40,
        ]).app

        app.restoreVoiceSettings()

        XCTAssertEqual(app.engine.noiseSuppression, .gate)
        XCTAssertEqual(app.engine.eqPreset, .podcast)
        XCTAssertTrue(app.engine.eqEnabled)
        XCTAssertEqual(app.engine.inputPreference, .device(uid: "seiren-uid"))
        XCTAssertEqual(app.engine.gateThreshold, -40)
    }

    // MARK: Update check

    /// Answers every request with release 9.9.9 and counts them, so no test touches the network.
    private final class FakeReleases: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var requestCount: Int { lock.withLock { count } }

        var fetch: UpdateChecker.Fetch {
            { request in
                self.lock.withLock { self.count += 1 }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"tag_name": "v9.9.9"}"#.utf8), response)
            }
        }
    }

    @MainActor
    private struct UpdateRig {
        let app: AppDelegate
        let defaults: UserDefaults
        let checker: UpdateChecker
        let releases: FakeReleases
        let clock: FakeClock

        /// The menu as it is now, without building it again.
        var titles: [String] { app.statusMenu.items.map(\.title) }

        func updateCheckItem() throws -> NSMenuItem {
            try XCTUnwrap(app.statusMenu.items.first { $0.title == "Check for updates daily" }, "\(titles)")
        }

        /// What a click on the item does.
        func chooseUpdateCheckItem() async throws {
            let item = try updateCheckItem()
            let target = try XCTUnwrap(item.target as? NSObject)
            target.perform(try XCTUnwrap(item.action), with: item)
            await checker.lastCheckTask?.value
        }
    }

    /// An app whose checker runs as version 1.0.0 on a fake clock and has made its first check.
    private func makeUpdateApp(preferences: [String: Any] = [:]) async throws -> UpdateRig {
        let releases = FakeReleases()
        let clock = FakeClock()
        var checker: UpdateChecker?
        let rig = try makeApp(devices: [seiren], preferences: preferences, makeUpdateChecker: { settings in
            checker = UpdateChecker(settings: settings, runningVersion: "1.0.0", fetch: releases.fetch,
                                    now: { Date(timeIntervalSinceReferenceDate: 800_000_000 + clock.uptime) },
                                    clock: clock)
            return checker
        })
        let updateRig = UpdateRig(app: rig.app, defaults: rig.defaults, checker: try XCTUnwrap(checker),
                                  releases: releases, clock: clock)
        updateRig.checker.start()
        await updateRig.checker.lastCheckTask?.value
        rig.app.populateStatusMenu()
        return updateRig
    }

    func testUpdateCheckItemFollowsTheVersionLines() async throws {
        let rig = try await makeUpdateApp()

        let version = try XCTUnwrap(rig.titles.firstIndex { $0.contains(" · Seiren FX ") }, "\(rig.titles)")
        XCTAssertEqual(Array(rig.titles[(version + 1)...].prefix(3)),
                       ["Version 9.9.9 is available", "Check for updates daily", "Copy Diagnostics"])
        XCTAssertEqual(try rig.updateCheckItem().state, .on)
    }

    func testTurningTheUpdateCheckOffRemovesTheReleaseLineAndStopsTheRequests() async throws {
        let rig = try await makeUpdateApp()
        XCTAssertTrue(rig.titles.contains("Version 9.9.9 is available"), "\(rig.titles)")
        XCTAssertEqual(rig.releases.requestCount, 1)

        try await rig.chooseUpdateCheckItem()

        XCTAssertFalse(Settings(rig.defaults).updateCheckEnabled)
        XCTAssertFalse(rig.titles.contains("Version 9.9.9 is available"), "\(rig.titles)")
        XCTAssertEqual(try rig.updateCheckItem().state, .off)
        for _ in 0..<48 {
            rig.clock.advance(by: 60 * 60)
            await rig.checker.lastCheckTask?.value
        }
        XCTAssertEqual(rig.releases.requestCount, 1)
    }

    func testTurningTheUpdateCheckOnMakesOneRequest() async throws {
        let rig = try await makeUpdateApp(preferences: ["updates.checkEnabled": false])
        XCTAssertEqual(rig.releases.requestCount, 0)

        try await rig.chooseUpdateCheckItem()

        XCTAssertTrue(Settings(rig.defaults).updateCheckEnabled)
        XCTAssertEqual(try rig.updateCheckItem().state, .on)
        XCTAssertEqual(rig.releases.requestCount, 1)
    }

    func testUpdateCheckTurnedOffEarlierShowsUncheckedOnTheFirstMenu() async throws {
        let rig = try await makeUpdateApp(preferences: ["updates.checkEnabled": false])

        XCTAssertEqual(try rig.updateCheckItem().state, .off)
    }
}
