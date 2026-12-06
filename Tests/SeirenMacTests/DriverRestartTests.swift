import AppKit
import CoreAudio
import XCTest
@testable import SeirenKit
@testable import seiren_mac

/// Choices made while a driver change waits for coreaudiod, and the work that
/// finishes after them: neither may undo the latest choice.
@MainActor
final class DriverRestartTests: XCTestCase {
    private let seiren = FakeAudioHardware.Device(id: 10, uid: "seiren-uid", name: "Razer Seiren V3 Pro",
                                                  inputStreams: 1, outputStreams: 1)
    private var clock: FakeClock!
    private var audio: FakeAudioHardware!
    private var permissionAnswers: [@MainActor () -> Void] = []
    /// When true, a permission request waits in `permissionAnswers`.
    private var permissionPending = false

    override func setUp() async throws {
        try await super.setUp()
        clock = FakeClock()
        audio = FakeAudioHardware(devices: [seiren], clock: clock)
        permissionAnswers = []
        permissionPending = false
    }

    private func makeApp() throws -> AppDelegate {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeirenMacTests.DriverRestartTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = directory.appendingPathComponent("defaults").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let mixerHardware = FakeMixerHardware(devices: [
            .init(id: 20, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX", inputStreams: 1),
            .init(id: 30, uid: MonitorEngine.streamMixDeviceUID, name: "Seiren Stream Mix",
                  inputStreams: 1, outputStreams: 1),
        ], clock: clock)
        let engine = MonitorEngine(hardware: audio, clock: clock)
        let mixer = MixerEngine(hardware: mixerHardware, clock: clock)
        let app = AppDelegate(engine: engine, mixer: mixer, settings: Settings(defaults),
                              requestMicrophoneAccess: { [unowned self] answer in
            if permissionPending { permissionAnswers.append(answer) } else { answer() }
        }, launchAtLoginStatus: { .notRegistered })
        addTeardownBlock { @MainActor in
            engine.shutdown()
            mixer.shutdown()
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try FileManager.default.removeItem(at: directory)
        }
        return app
    }

    private func assertMonitorOff(_ app: AppDelegate, file: StaticString = #filePath, line: UInt = #line) {
        clock.advance(by: 10)
        XCTAssertEqual(app.engine.mode, .off, file: file, line: line)
        XCTAssertTrue(audio.runningIOProcs.isEmpty, "IOProcs: \(audio.runningIOProcs)", file: file, line: line)
    }

    func testOffChosenDuringADriverChangeStaysOff() throws {
        let app = try makeApp()
        app.applyMode(.always)
        XCTAssertEqual(audio.runningIOProcs.count, 1)
        let resume = app.pauseAudioForRestart()

        app.applyMode(.off)
        resume()

        assertMonitorOff(app)
        XCTAssertEqual(app.settings.mode, .off)
    }

    func testModeChosenDuringADriverChangeStartsOnlyWhenItEnds() throws {
        let app = try makeApp()
        app.applyMode(.off)
        let resume = app.pauseAudioForRestart()

        app.applyMode(.always)
        assertMonitorOff(app)
        resume()

        XCTAssertEqual(app.engine.mode, .always)
        XCTAssertEqual(audio.runningIOProcs.count, 1)
    }

    func testDriverChangeWithoutNewChoicesRestoresTheModeAndMixer() throws {
        let app = try makeApp()
        app.applyMode(.always)
        app.toggleMixer()
        let resume = app.pauseAudioForRestart()
        XCTAssertTrue(audio.runningIOProcs.isEmpty)
        XCTAssertFalse(app.mixer.isEnabled)

        resume()

        XCTAssertEqual(app.engine.mode, .always)
        XCTAssertEqual(audio.runningIOProcs.count, 1)
        XCTAssertTrue(app.mixer.isEnabled)
        XCTAssertTrue(app.engine.includeStreamMixInTriggers)
    }

    func testMixerChoiceMadeDuringADriverChangeIsAppliedWhenItEnds() throws {
        for startsOn in [false, true] {
            let app = try makeApp()
            if startsOn { app.toggleMixer() }
            let resume = app.pauseAudioForRestart()

            app.toggleMixer()
            XCTAssertFalse(app.mixer.isEnabled, "the mixer stays off during the change")
            resume()

            XCTAssertEqual(app.mixer.isEnabled, !startsOn)
            XCTAssertEqual(app.settings.mixerEnabled, !startsOn)
            XCTAssertEqual(app.engine.includeStreamMixInTriggers, !startsOn)
        }
    }

    func testMixerMenuKeepsItsChannelsEditableDuringADriverChange() throws {
        let app = try makeApp()
        app.toggleMixer()
        let resume = app.pauseAudioForRestart()
        defer { resume() }

        let menu = try XCTUnwrap(app.streamMixerMenuItem().submenu)

        XCTAssertEqual(menu.items.first?.state, .on)
        XCTAssertEqual(menu.items.compactMap { $0.view as? MixerChannelView }.map(\.channel.source),
                       [.voice, .desktop])
    }

    func testPermissionAnswerAfterOffWasChosenLeavesTheMicrophoneClosed() throws {
        let app = try makeApp()
        permissionPending = true
        app.applyMode(.always)
        app.applyMode(.off)

        permissionAnswers.forEach { $0() }

        assertMonitorOff(app)
    }

    func testPermissionAnswerDuringADriverChangeWaitsForItsEnd() throws {
        let app = try makeApp()
        permissionPending = true
        app.applyMode(.always)
        let resume = app.pauseAudioForRestart()

        permissionAnswers.forEach { $0() }
        assertMonitorOff(app)

        permissionPending = false
        resume()
        XCTAssertEqual(app.engine.mode, .always)
    }
}
