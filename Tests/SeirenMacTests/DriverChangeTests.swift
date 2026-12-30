import AppKit
import CoreAudio
import XCTest
@testable import SeirenKit
@testable import seiren_mac

/// Every way a Seiren FX change can end after a click on its menu item: what
/// happens to the audio, and which dialogs the user sees. The installer, the
/// dialogs and the wait are the rig's own, so nothing here installs a driver,
/// asks for a password, shows a dialog or sleeps.
@MainActor
final class DriverChangeTests: XCTestCase {
    private typealias Device = FakeAudioHardware.Device
    private typealias Action = AppDelegate.DriverAction

    private static let seiren = Device(id: 10, uid: "seiren-uid", name: "Razer Seiren V3 Pro",
                                       inputStreams: 1, outputStreams: 1)
    private static let fx = Device(id: 20, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX", inputStreams: 1)
    private static let fxFeeder = Device(id: 21, uid: MonitorEngine.fxFeederUID, name: "Seiren FX Feeder",
                                         outputStreams: 1, isHidden: true)
    /// Seiren FX from before the feeder, which the menu offers to reinstall.
    private static let oldFX = Device(id: 22, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX",
                                      inputStreams: 1, outputStreams: 1)

    override func tearDown() async throws {
        // Starting a route sets the globals the RT procs read; restore the
        // defaults other tests assume.
        gMonitorEnabled = true
        gMonitorOutBuffers = 1
        try await super.tearDown()
    }

    // MARK: Rig

    /// Monitoring is On, and the menu offers `action`. The confirmation gets
    /// `confirmation` as its answer; the installer returns `result`.
    @MainActor
    private final class Rig {
        let audio: FakeAudioHardware
        private(set) var app: AppDelegate!
        /// The driver item, as the menu had it before the click.
        private(set) var item: NSMenuItem!

        private(set) var installs = 0
        private(set) var uninstalls = 0
        /// Every dialog in order, the confirmation included.
        private(set) var alerts: [NSAlert] = []
        /// The engine's mode when each dialog was shown.
        private(set) var modesAtAlerts: [MonitorEngine.Mode] = []
        private(set) var sleeps: [Duration] = []
        /// Runs inside each sleep, given how many came before it.
        var duringSleep: (Int) -> Void = { _ in }

        init(_ action: Action, defaults: UserDefaults, confirmation: NSApplication.ModalResponse,
             result: DriverInstaller.Result) throws {
            let clock = FakeClock()
            let drivers: [Device]
            let hostFacts: HostFacts
            switch action {
            case .install: (drivers, hostFacts) = ([], .fixed(bundled: "3.0.1"))
            case .update: (drivers, hostFacts) = ([fx, fxFeeder], .fixed(bundled: "3.0.1", installed: "3.0.0"))
            case .reinstall: (drivers, hostFacts) = ([oldFX], .fixed(bundled: "3.0.1", installed: "2.0.0"))
            case .uninstall: (drivers, hostFacts) = ([fx, fxFeeder], .fixed(bundled: "3.0.0", installed: "3.0.0"))
            }
            audio = FakeAudioHardware(devices: [seiren] + drivers, clock: clock)
            app = AppDelegate(
                engine: MonitorEngine(microphoneAccess: { .granted }, hardware: audio, clock: clock),
                mixer: MixerEngine(hardware: FakeMixerHardware(devices: [], clock: clock), clock: clock),
                settings: Settings(defaults), requestMicrophoneAccess: { $0() },
                launchAtLoginStatus: { .notRegistered }, hostFacts: { hostFacts },
                driverInstaller: .init(install: { [unowned self] in
                    installs += 1
                    return result
                }, uninstall: { [unowned self] in
                    uninstalls += 1
                    return result
                }),
                showAlert: { [unowned self] alert in
                    alerts.append(alert)
                    modesAtAlerts.append(app.engine.mode)
                    return alerts.count == 1 ? confirmation : .alertFirstButtonReturn
                },
                sleep: { [unowned self] duration in
                    sleeps.append(duration)
                    duringSleep(sleeps.count - 1)
                })
            app.applyMode(.always)
            item = try XCTUnwrap(Self.allItems(app.statusMenu).first {
                $0.representedObject as? Action == action
            }, "the menu does not offer \(action)")
        }

        private static func allItems(_ menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { [$0] + ($0.submenu.map(allItems) ?? []) }
        }

        /// The titles of the rows that offer Seiren FX at the top level.
        var offerRows: [String] {
            let titles = ["Equalizer and noise reduction need Seiren FX", "Install Seiren FX…", "Dismiss"]
            return app.statusMenu.items.filter { !$0.isHidden && titles.contains($0.title) }.map(\.title)
        }

        /// Runs the driver item's action on its own target, as a click does.
        func click() throws {
            let target = try XCTUnwrap(item.target as? NSObject)
            target.perform(try XCTUnwrap(item.action), with: item)
        }

        /// Clicks, then waits for the change to end.
        func clickAndFinish() async throws {
            try click()
            await app.lastDriverChangeTask?.value
        }

        /// Replaces the Seiren FX devices, as a coreaudiod restart does.
        func load(_ drivers: [Device]) {
            audio.devices = audio.devices.filter { ![fx.uid, fxFeeder.uid].contains($0.uid) } + drivers
            audio.fireDevicesChanged()
        }
    }

    private func makeRig(_ action: Action, confirmation: NSApplication.ModalResponse = .alertFirstButtonReturn,
                         result: DriverInstaller.Result = .ok) throws -> Rig {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeirenMacTests.DriverChangeTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = directory.appendingPathComponent("defaults").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let rig = try Rig(action, defaults: defaults, confirmation: confirmation, result: result)
        addTeardownBlock { @MainActor in
            rig.app.engine.shutdown()
            rig.app.mixer.shutdown()
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try FileManager.default.removeItem(at: directory)
        }
        return rig
    }

    private func assertAudioIsPaused(_ rig: Rig, _ action: Action, line: UInt = #line) {
        XCTAssertEqual(rig.app.statusMenu.items.first?.title, "Restarting audio for Seiren FX…", "\(action)", line: line)
        XCTAssertEqual(rig.app.engine.mode, .off, "\(action)", line: line)
        XCTAssertTrue(rig.audio.runningIOProcs.isEmpty, "\(action)", line: line)
    }

    private func assertMonitoringIsOn(_ rig: Rig, _ action: Action, line: UInt = #line) {
        XCTAssertFalse(rig.app.driverChangeInProgress, "\(action)", line: line)
        XCTAssertEqual(rig.app.engine.mode, .always, "\(action)", line: line)
        XCTAssertFalse(rig.audio.runningIOProcs.isEmpty, "\(action)", line: line)
        XCTAssertEqual(rig.app.statusMenu.items.first?.title, "Monitoring: Razer Seiren V3 Pro", "\(action)", line: line)
    }

    // MARK: Changes that do not happen

    func testCancelInTheConfirmationChangesNothing() async throws {
        for action in [Action.install, .update, .reinstall, .uninstall] {
            let rig = try makeRig(action, confirmation: .alertSecondButtonReturn)
            let calls = rig.audio.calls

            try await rig.clickAndFinish()

            XCTAssertEqual(rig.alerts.map(\.messageText), ["\(action.verb) Seiren FX?"])
            XCTAssertEqual(rig.installs + rig.uninstalls, 0, "\(action)")
            XCTAssertEqual(rig.audio.calls, calls, "\(action)")
            assertMonitoringIsOn(rig, action)
        }
    }

    func testCancelAtThePasswordPromptNeitherPausesAudioNorShowsADialog() async throws {
        for action in [Action.install, .uninstall] {
            let rig = try makeRig(action, result: .cancelled)
            let calls = rig.audio.calls

            try await rig.clickAndFinish()

            XCTAssertEqual(rig.installs, action == .install ? 1 : 0)
            XCTAssertEqual(rig.uninstalls, action == .uninstall ? 1 : 0)
            XCTAssertEqual(rig.alerts.count, 1, "only the confirmation of \(action)")
            XCTAssertEqual(rig.audio.calls, calls, "\(action)")
            assertMonitoringIsOn(rig, action)
        }
    }

    func testAFailedChangeSaysWhyAndLeavesMonitoringOn() async throws {
        for (action, title) in [(Action.install, "Couldn't install Seiren FX:"),
                                (.uninstall, "Couldn't uninstall Seiren FX:")] {
            let rig = try makeRig(action, result: .failed("mv: Permission denied"))
            let calls = rig.audio.calls

            try await rig.clickAndFinish()

            XCTAssertEqual(rig.alerts.count, 2, "the confirmation and the failure of \(action)")
            let failure = try XCTUnwrap(rig.alerts.last)
            XCTAssertEqual(failure.alertStyle, .warning, "\(action)")
            XCTAssertTrue(failure.informativeText.contains(title), failure.informativeText)
            XCTAssertTrue(failure.informativeText.contains("mv: Permission denied"), failure.informativeText)
            // The packaged app, the only one that offers the change, has no scripts.
            XCTAssertFalse(failure.informativeText.contains("scripts/"), failure.informativeText)
            XCTAssertEqual(rig.audio.calls, calls, "\(action)")
            assertMonitoringIsOn(rig, action)
        }
    }

    // MARK: Changes that restart audio

    func testAnInstallWhoseDeviceLoadsResumesTheSavedModeAndSaysSo() async throws {
        for (action, title) in [(Action.install, "Seiren FX installed"), (.update, "Seiren FX updated"),
                                (.reinstall, "Seiren FX reinstalled")] {
            let rig = try makeRig(action)
            rig.duringSleep = { [unowned rig] index in
                self.assertAudioIsPaused(rig, action)
                if index == 0 { rig.load([]) }
                if index == 2 { rig.load([Self.fx, Self.fxFeeder]) }
            }

            try await rig.clickAndFinish()

            XCTAssertEqual(rig.installs, 1, "\(action)")
            XCTAssertEqual(rig.sleeps.count, 3, "the wait for \(action) ends once the device has loaded")
            XCTAssertEqual(rig.alerts.map(\.messageText), ["\(action.verb) Seiren FX?", title])
            XCTAssertEqual(rig.modesAtAlerts.last, .always, "audio is back before the \(action) dialog")
            XCTAssertTrue(rig.app.engine.isRoutingThroughFX, "\(action)")
            assertMonitoringIsOn(rig, action)
        }
    }

    func testAnInstallWhoseDeviceNeverLoadsResumesTheSavedModeAfterTheTimeoutAndSaysSo() async throws {
        // The old Seiren FX stays loaded after the reinstall, which is not the new one loading.
        for (action, loaded) in [(Action.install, []), (.reinstall, [Self.oldFX])] {
            let rig = try makeRig(action)
            rig.duringSleep = { [unowned rig] index in
                self.assertAudioIsPaused(rig, action)
                if index == 0 { rig.load(loaded) }
            }

            try await rig.clickAndFinish()

            XCTAssertEqual(rig.installs, 1, "\(action)")
            XCTAssertEqual(rig.sleeps.reduce(.zero, +), .seconds(10), "\(action)")
            XCTAssertEqual(rig.alerts.map(\.messageText),
                           ["\(action.verb) Seiren FX?", "Seiren FX was copied but macOS did not load it"])
            assertMonitoringIsOn(rig, action)
        }
    }

    func testAnUninstallResumesTheSavedModeAfterTheSettleTimeWithoutADialog() async throws {
        let rig = try makeRig(.uninstall)
        rig.duringSleep = { [unowned rig] _ in
            self.assertAudioIsPaused(rig, .uninstall)
            rig.load([])
        }

        try await rig.clickAndFinish()

        XCTAssertEqual(rig.uninstalls, 1)
        XCTAssertEqual(rig.sleeps, [DriverInstaller.restartSettle])
        XCTAssertEqual(rig.alerts.map(\.messageText), ["Uninstall Seiren FX?"])
        assertMonitoringIsOn(rig, .uninstall)
    }

    // MARK: The offer at the top level

    private let offerRows = ["Equalizer and noise reduction need Seiren FX", "Install Seiren FX…", "Dismiss"]

    func testAFinishedInstallRemovesTheOffer() async throws {
        let rig = try makeRig(.install)
        XCTAssertEqual(rig.offerRows, offerRows)
        rig.duringSleep = { [unowned rig] index in
            XCTAssertEqual(rig.offerRows, self.offerRows)
            let install = rig.app.statusMenu.items.first { $0.title == "Install Seiren FX…" }
            XCTAssertEqual(install?.isEnabled, false, "the change is still in progress")
            if index == 1 { rig.load([Self.fx, Self.fxFeeder]) }
        }

        try await rig.clickAndFinish()

        XCTAssertEqual(rig.sleeps.count, 2)
        XCTAssertEqual(rig.offerRows, [])
    }

    func testAnInstallThatIsCancelledOrFailsKeepsTheOffer() async throws {
        for (confirmation, result) in [(NSApplication.ModalResponse.alertSecondButtonReturn, DriverInstaller.Result.ok),
                                       (.alertFirstButtonReturn, .cancelled),
                                       (.alertFirstButtonReturn, .failed("mv: Permission denied"))] {
            let rig = try makeRig(.install, confirmation: confirmation, result: result)

            try await rig.clickAndFinish()

            rig.app.populateStatusMenu()
            XCTAssertEqual(rig.offerRows, offerRows, "\(result)")
        }
    }

    func testOnlyAFinishedUninstallDismissesTheOffer() async throws {
        for (result, expected) in [(DriverInstaller.Result.ok, []), (.cancelled, offerRows),
                                   (.failed("rm: Permission denied"), offerRows)] {
            let rig = try makeRig(.uninstall, result: result)
            XCTAssertEqual(rig.offerRows, [], "Seiren FX is loaded")

            try await rig.clickAndFinish()
            rig.load([])
            rig.app.populateStatusMenu()

            XCTAssertEqual(rig.offerRows, expected, "\(result)")
        }
    }

    func testASecondClickDuringTheWaitIsIgnored() async throws {
        let rig = try makeRig(.install)
        var secondClick: Result<Void, any Error>?
        rig.duringSleep = { [unowned rig] index in
            if index == 0 { secondClick = Result { try rig.click() } }
            if index == 1 { rig.load([Self.fx, Self.fxFeeder]) }
        }

        try await rig.clickAndFinish()

        try XCTUnwrap(secondClick, "the change never waited").get()
        XCTAssertEqual(rig.installs, 1)
        XCTAssertEqual(rig.alerts.map(\.messageText), ["Install Seiren FX?", "Seiren FX installed"])
        assertMonitoringIsOn(rig, .install)
    }
}
