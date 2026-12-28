import CoreAudio
import XCTest
@testable import SeirenKit
@testable import seiren_mac

/// What the app does to the engine and the Stream Mixer when the Mac wakes.
/// Each app runs on fake hardware with a temporary preferences suite. The clock
/// moves only when a test advances it.
@MainActor
final class WakeTests: XCTestCase {
    private typealias Device = FakeAudioHardware.Device

    private let seiren = Device(id: 10, uid: "seiren-uid", name: "Razer Seiren V3 Pro",
                                inputStreams: 1, outputStreams: 1)
    private let fx = Device(id: 20, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX", inputStreams: 1)
    private let fxFeeder = Device(id: 21, uid: MonitorEngine.fxFeederUID, name: "Seiren FX Feeder",
                                  outputStreams: 1, isHidden: true)
    private let failure = kAudioHardwareIllegalOperationError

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
        let mixerHardware: FakeMixerHardware
        let clock: FakeClock

        var engine: MonitorEngine { app.engine }
        var mixer: MixerEngine { app.mixer }

        /// Whether another app records from `device`, one of the engine's.
        func setRecording(_ device: Device, _ isRecording: Bool) {
            audio.recorders = isRecording
                ? [.init(pid: 1200, bundleID: "com.example.recorder", objectID: 200, inputDeviceIDs: [device.id])]
                : []
        }

        /// Sends what macOS posts before sleep to the method that observes it.
        func sleepMac() {
            app.perform(NSSelectorFromString("standbyConditionChanged:"),
                        with: Notification(name: NSWorkspace.willSleepNotification))
        }
    }

    /// An app in Off with the Stream Mixer off, while another app records
    /// Seiren Stream Mix.
    private func makeApp(devices: [Device]) throws -> Rig {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeirenMacTests.WakeTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = directory.appendingPathComponent("defaults").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let clock = FakeClock()
        let audio = FakeAudioHardware(devices: devices, clock: clock)
        let mixerHardware = FakeMixerHardware(devices: [
            .init(id: 20, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX", inputStreams: 1),
            .init(id: 30, uid: MonitorEngine.streamMixDeviceUID, name: "Seiren Stream Mix", inputStreams: 1),
            .init(id: 31, uid: MonitorEngine.streamMixFeederUID, name: "Seiren Stream Mix Feeder",
                  outputStreams: 1, isHidden: true),
        ], processes: [
            .init(id: 100, pid: 1100),
            .init(id: 200, pid: 1200, bundleID: "com.example.recorder", recordingFrom: [30]),
        ], ownProcess: 100, clock: clock)
        let engine = MonitorEngine(microphoneAccess: { .granted }, hardware: audio, clock: clock)
        let mixer = MixerEngine(hardware: mixerHardware, clock: clock)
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
        return Rig(app: app, audio: audio, mixerHardware: mixerHardware, clock: clock)
    }

    /// An app in On whose Seiren has just refused four starts in a row, so the
    /// engine waits 60 s. It has no Seiren FX, so each attempt is one start.
    private func makeAppAfterFourFailedStarts() throws -> Rig {
        let rig = try makeApp(devices: [seiren])
        rig.audio.startResults = Array(repeating: failure, count: 4)
        rig.app.applyMode(.always)
        for delay in [5.0, 10, 20] { rig.clock.advance(by: delay) }
        XCTAssertTrue(rig.audio.startResults.isEmpty)
        XCTAssertEqual(rig.engine.state, .failed(failure))
        return rig
    }

    // MARK: After a failed start

    func testAWakeStartsTheEngineAtOnceAfterFourFailedStarts() throws {
        let rig = try makeAppAfterFourFailedStarts()
        let now = rig.clock.uptime

        rig.app.systemDidWake()

        XCTAssertEqual(rig.engine.state, .running)
        XCTAssertEqual(rig.audio.runningIOProcs, [.init(kind: .monitor, device: seiren.id)])
        XCTAssertEqual(rig.clock.uptime, now)
    }

    func testAWakeStartsTheStreamMixerAtOnceAfterAFailedStart() throws {
        let rig = try makeApp(devices: [])
        rig.mixerHardware.startResults = [failure]
        rig.app.toggleMixer()
        XCTAssertEqual(rig.mixer.state, .failed(failure))
        let now = rig.clock.uptime

        rig.app.systemDidWake()

        XCTAssertEqual(rig.mixer.state, .running)
        XCTAssertEqual(rig.mixerHardware.runningIOProcs.count, 1)
        XCTAssertEqual(rig.clock.uptime, now)
    }

    func testTheEngineTriesAgainAfterFiveSecondsWhenTheStartAtWakeFails() throws {
        let rig = try makeAppAfterFourFailedStarts()
        rig.audio.startResults = [failure]

        rig.app.systemDidWake()

        XCTAssertEqual(rig.engine.state, .failed(failure))
        rig.clock.advance(by: 4.9)
        XCTAssertEqual(rig.engine.state, .failed(failure))
        rig.clock.advance(by: 0.1)
        XCTAssertEqual(rig.engine.state, .running)
    }

    func testAWakeInAutoClearsAnOldStartErrorWhenNoAppRecords() throws {
        let rig = try makeApp(devices: [seiren])
        rig.setRecording(seiren, true)
        rig.audio.startResults = [failure]
        rig.app.applyMode(.auto)
        rig.setRecording(seiren, false)
        rig.clock.advance(by: 2)
        XCTAssertEqual(rig.engine.state, .failed(failure), "the error stays after the recording ends")

        rig.app.systemDidWake()

        XCTAssertEqual(rig.engine.state, .waiting)
        XCTAssertTrue(rig.audio.runningIOProcs.isEmpty)
    }

    // MARK: While audio runs

    func testAWakeWhileAudioRunsChangesNoHardwareCall() throws {
        for mode in [MonitorEngine.Mode.always, .auto] {
            let rig = try makeApp(devices: [seiren, fx, fxFeeder])
            rig.setRecording(fx, true)
            rig.app.applyMode(mode)
            rig.app.toggleMixer()
            rig.clock.advance(by: 2)
            XCTAssertEqual(rig.engine.state, .running, "\(mode)")
            XCTAssertEqual(rig.mixer.state, .running, "\(mode)")
            let calls = rig.audio.calls
            let mixerCalls = rig.mixerHardware.calls

            rig.app.systemDidWake()
            rig.clock.advance(by: 2)

            XCTAssertEqual(rig.audio.calls, calls, "\(mode)")
            XCTAssertEqual(rig.mixerHardware.calls, mixerCalls, "\(mode)")
        }
    }

    func testAWakeAfterASleepInAutoOnlyStartsStandby() throws {
        let rig = try makeApp(devices: [seiren, fx, fxFeeder])
        rig.setRecording(fx, true)
        rig.app.applyMode(.auto)
        rig.app.toggleMixer()
        rig.clock.advance(by: 2)
        let standby = FakeAudioHardware.IOProc(kind: .standby, device: seiren.id)
        XCTAssertTrue(rig.audio.runningIOProcs.contains(standby))
        rig.sleepMac()
        XCTAssertFalse(rig.audio.runningIOProcs.contains(standby))
        XCTAssertEqual(rig.engine.state, .running)
        let calls = rig.audio.calls
        let mixerCalls = rig.mixerHardware.calls

        rig.app.systemDidWake()
        rig.clock.advance(by: 2)

        XCTAssertEqual(Array(rig.audio.calls.dropFirst(calls.count)), [
            .createIOProc(standby),
            .setStreamUsage(standby, scope: kAudioObjectPropertyScopeInput, enabled: [false]),
            .setStreamUsage(standby, scope: kAudioObjectPropertyScopeOutput, enabled: [true]),
            .startIOProc(standby),
        ])
        XCTAssertEqual(rig.mixerHardware.calls, mixerCalls)
    }

    // MARK: While audio is off

    func testAWakeInOffStartsNoMonitoringAndNoMixerThatIsOff() throws {
        for mixerOn in [true, false] {
            let rig = try makeAppAfterFourFailedStarts()
            rig.app.applyMode(.off)
            if mixerOn { rig.app.toggleMixer() }
            let calls = rig.audio.calls

            rig.app.systemDidWake()
            rig.clock.advance(by: 60)

            XCTAssertEqual(rig.engine.state, .stopped, "mixer on: \(mixerOn)")
            XCTAssertEqual(rig.audio.calls, calls, "mixer on: \(mixerOn)")
            XCTAssertEqual(rig.mixer.state, mixerOn ? .running : .off)
            XCTAssertEqual(rig.mixerHardware.runningIOProcs.count, mixerOn ? 1 : 0)
        }
    }

    func testAWakeDuringASeirenFXChangeStartsNothingUntilTheChangeEnds() throws {
        let rig = try makeAppAfterFourFailedStarts()
        rig.mixerHardware.startResults = [failure]
        rig.app.toggleMixer()
        let resume = rig.app.pauseAudioForRestart()
        let calls = rig.audio.calls
        let mixerCalls = rig.mixerHardware.calls

        rig.app.systemDidWake()
        rig.clock.advance(by: 60)

        XCTAssertEqual(rig.audio.calls, calls)
        XCTAssertEqual(rig.mixerHardware.calls, mixerCalls)

        resume()

        XCTAssertEqual(rig.engine.mode, .always)
        XCTAssertEqual(rig.engine.state, .running)
        XCTAssertEqual(rig.mixer.state, .running)
    }
}
