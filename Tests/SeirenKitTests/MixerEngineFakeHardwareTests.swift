import XCTest
import CoreAudio
@testable import SeirenKit

/// Runs the whole mixer on `FakeMixerHardware`: the path from a hardware
/// event through reconciliation to taps, the aggregate, the IOProc and state,
/// which the policy-function tests do not reach and which needs no audio device here.
@MainActor
final class MixerEngineFakeHardwareTests: XCTestCase {
    private typealias Device = FakeMixerHardware.Device
    private typealias Process = FakeMixerHardware.Process

    private let fx = Device(id: 20, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX", inputStreams: 1)
    private let streamMix = Device(id: 30, uid: MonitorEngine.streamMixDeviceUID, name: "Seiren Stream Mix",
                                   inputStreams: 1)
    private let streamMixFeeder = Device(id: 31, uid: MonitorEngine.streamMixFeederUID,
                                         name: "Seiren Stream Mix Feeder", outputStreams: 1, isHidden: true)
    private let ownProcess = Process(id: 100, pid: 1100)
    private let obs = Process(id: 200, pid: 1200, bundleID: "com.obsproject.obs-studio")
    private let spotify = Process(id: 300, pid: 1300, bundleID: "com.spotify.client")
    private let discord = Process(id: 400, pid: 1400, bundleID: "com.hnc.Discord")

    private var clock: FakeClock!

    override func setUp() async throws {
        try await super.setUp()
        clock = FakeClock()
    }

    override func tearDown() async throws {
        clock = nil
        try await super.tearDown()
    }

    /// The driver installed, Spotify playing into its own channel, and nothing
    /// recording Stream Mix yet.
    private func makeIdleMixer() -> (FakeMixerHardware, MixerEngine) {
        let hardware = FakeMixerHardware(devices: [fx, streamMix, streamMixFeeder],
                                         processes: [ownProcess, obs, spotify], ownProcess: ownProcess.id,
                                         clock: clock)
        let mixer = MixerEngine(hardware: hardware, clock: clock)
        mixer.addApp(bundleID: "com.spotify.client", name: "Spotify")
        mixer.setEnabled(true)
        return (hardware, mixer)
    }

    private func startRecording(_ process: Process, on hardware: FakeMixerHardware) {
        let index = hardware.processes.firstIndex { $0.id == process.id }!
        hardware.processes[index].recordingFrom = [streamMix.id]
        hardware.fireRunningStateChanged(on: streamMix.id)
    }

    private func stopRecording(_ process: Process, on hardware: FakeMixerHardware) {
        let index = hardware.processes.firstIndex { $0.id == process.id }!
        hardware.processes[index].recordingFrom = []
        hardware.fireRunningStateChanged(on: streamMix.id)
    }

    func testAppRecordingStreamMixStartsTheMixer() throws {
        let (hardware, mixer) = makeIdleMixer()
        defer { mixer.shutdown() }
        XCTAssertEqual(mixer.state, .idle)
        XCTAssertTrue(hardware.taps.isEmpty)
        XCTAssertTrue(hardware.aggregates.isEmpty)

        startRecording(obs, on: hardware)

        XCTAssertEqual(mixer.state, .running)
        // Desktop audio leaves out the recorder, this process and every app
        // with its own channel; Spotify's channel taps only Spotify.
        XCTAssertEqual(hardware.taps, [
            MixerTap(processes: .allExcept([ownProcess.id, obs.id, spotify.id]), name: "Seiren Mixer: Desktop audio"),
            MixerTap(processes: .only([spotify.id]), name: "Seiren Mixer: Spotify"),
        ])
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertEqual(hardware.aggregates.count, 1)
        let tapIDs = hardware.calls.compactMap { call -> AudioObjectID? in
            if case .createTap(let id, _) = call { id } else { nil }
        }
        XCTAssertEqual(hardware.calls.last { if case .createAggregate = $0 { true } else { false } },
                       .createAggregate(aggregate, subDeviceUIDs: [fx.uid, streamMixFeeder.uid],
                                        tapUIDs: tapIDs.map { "fake-tap-\($0)" }))
        XCTAssertEqual(hardware.ioProcs, [aggregate])
        XCTAssertEqual(hardware.runningIOProcs, [aggregate])
        XCTAssertEqual(mixer.diagnostics.taps, [
            MixerEngine.Tap(channelName: "Desktop audio", processCount: 3, countsExcludedProcesses: true),
            MixerEngine.Tap(channelName: "Spotify", processCount: 1, countsExcludedProcesses: false),
        ])
    }

    func testAppStoppingRecordingDestroysEverything() throws {
        let (hardware, mixer) = makeIdleMixer()
        defer { mixer.shutdown() }
        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .running)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)

        stopRecording(obs, on: hardware)

        XCTAssertEqual(mixer.state, .idle)
        XCTAssertTrue(hardware.runningIOProcs.isEmpty)
        XCTAssertTrue(hardware.ioProcs.isEmpty, "the IOProc must be destroyed, not only stopped")
        XCTAssertTrue(hardware.aggregates.isEmpty)
        XCTAssertTrue(hardware.taps.isEmpty)
        let stop = try XCTUnwrap(hardware.calls.firstIndex(of: .stopIOProc(device: aggregate)))
        let destroy = try XCTUnwrap(hardware.calls.firstIndex(of: .destroyIOProc(device: aggregate)))
        XCTAssertLessThan(stop, destroy, "the IOProc must stop before it is destroyed")
    }

    func testFXWithoutStreamMixNeedsADriverUpdate() {
        let hardware = FakeMixerHardware(processes: [ownProcess], ownProcess: ownProcess.id, clock: clock)
        let mixer = MixerEngine(hardware: hardware, clock: clock)
        defer { mixer.shutdown() }
        mixer.setEnabled(true)
        XCTAssertEqual(mixer.state, .needsFX)

        // A driver from before Stream Mix existed.
        hardware.devices.append(fx)
        hardware.fireDevicesChanged()

        XCTAssertEqual(mixer.state, .needsDriverUpdate)
        XCTAssertEqual(mixer.availability, .needsDriverUpdate)
        XCTAssertTrue(hardware.calls.isEmpty, "nothing may be created without Stream Mix")
    }

    func testStreamMixMicrophoneArrivesAfterItsFeederAndDisappearsWhileRecording() {
        let hardware = FakeMixerHardware(devices: [fx, streamMixFeeder],
                                         processes: [ownProcess, obs], ownProcess: ownProcess.id,
                                         clock: clock)
        let mixer = MixerEngine(hardware: hardware, clock: clock)
        defer { mixer.shutdown() }
        XCTAssertEqual(mixer.availability, .needsDriverUpdate)
        mixer.setEnabled(true)
        XCTAssertEqual(mixer.state, .needsDriverUpdate)
        XCTAssertEqual(tapsCreated(hardware), 0)

        hardware.devices.append(streamMix)
        hardware.fireDevicesChanged()
        XCTAssertEqual(mixer.availability, .idle)
        XCTAssertEqual(mixer.state, .idle)
        XCTAssertEqual(tapsCreated(hardware), 0)

        startRecording(obs, on: hardware)
        hardware.fireDevicesChanged()
        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(startAttempts(hardware), 1)

        hardware.devices.removeAll { $0.id == streamMix.id }
        hardware.fireDevicesChanged()
        XCTAssertEqual(mixer.availability, .needsDriverUpdate)
        XCTAssertEqual(mixer.state, .needsDriverUpdate)
        XCTAssertTrue(hardware.taps.isEmpty)
        XCTAssertTrue(hardware.aggregates.isEmpty)
        XCTAssertTrue(hardware.ioProcs.isEmpty)
    }

    func testInputOnlyStreamMixNeedsItsFeederWhileRecording() {
        let hardware = FakeMixerHardware(devices: [fx, streamMix],
                                         processes: [ownProcess, obs], ownProcess: ownProcess.id,
                                         clock: clock)
        let mixer = MixerEngine(hardware: hardware, clock: clock)
        defer { mixer.shutdown() }
        mixer.setEnabled(true)
        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.availability, .needsDriverUpdate)
        XCTAssertEqual(mixer.state, .needsDriverUpdate)
        XCTAssertEqual(tapsCreated(hardware), 0)

        hardware.devices.append(streamMixFeeder)
        hardware.fireDevicesChanged()
        XCTAssertEqual(mixer.state, .running)

        hardware.devices.removeAll { $0.id == streamMixFeeder.id }
        hardware.fireDevicesChanged()
        XCTAssertEqual(mixer.availability, .needsDriverUpdate)
        XCTAssertEqual(mixer.state, .needsDriverUpdate)
        XCTAssertTrue(hardware.runningIOProcs.isEmpty)
    }

    func testLegacyDuplexStreamMixCanRecordWithoutAFeeder() {
        var duplex = streamMix
        duplex.outputStreams = 1
        let hardware = FakeMixerHardware(devices: [fx, duplex],
                                         processes: [ownProcess, obs], ownProcess: ownProcess.id,
                                         clock: clock)
        let mixer = MixerEngine(hardware: hardware, clock: clock)
        defer { mixer.shutdown() }
        XCTAssertEqual(mixer.availability, .idle)
        mixer.setEnabled(true)
        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(hardware.runningIOProcs.count, 1)
    }

    // MARK: Failed starts

    func testTapCreationFailureDestroysTheTapsAlreadyCreated() throws {
        let (hardware, mixer) = makeIdleMixer()
        // Desktop audio's tap is created, then Spotify's fails.
        hardware.tapResults = [noErr, kAudioHardwareIllegalOperationError]

        startRecording(obs, on: hardware)

        XCTAssertEqual(mixer.state, .failed(kAudioHardwareIllegalOperationError))
        let created = try XCTUnwrap(hardware.calls.compactMap { call -> AudioObjectID? in
            if case .createTap(let id, _) = call { id } else { nil }
        }.first)
        XCTAssertTrue(hardware.calls.contains(.destroyTap(created)))
        XCTAssertTrue(hardware.taps.isEmpty)
        XCTAssertEqual(aggregatesCreated(hardware), 0)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testAggregateCreationFailureDestroysTheTaps() {
        let (hardware, mixer) = makeIdleMixer()
        hardware.aggregateResults = [kAudioHardwareBadDeviceError]

        startRecording(obs, on: hardware)

        XCTAssertEqual(mixer.state, .failed(kAudioHardwareBadDeviceError))
        XCTAssertEqual(tapsCreated(hardware), 2)
        XCTAssertTrue(hardware.taps.isEmpty)
        XCTAssertTrue(hardware.aggregates.isEmpty)
        XCTAssertTrue(hardware.ioProcs.isEmpty)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testIOProcStartFailureDestroysTheIOProcAggregateAndTaps() {
        let (hardware, mixer) = makeIdleMixer()
        hardware.startResults = [kAudioHardwareNotRunningError]

        startRecording(obs, on: hardware)

        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))
        XCTAssertEqual(startAttempts(hardware), 1)
        XCTAssertTrue(hardware.runningIOProcs.isEmpty)
        XCTAssertTrue(hardware.ioProcs.isEmpty)
        XCTAssertTrue(hardware.aggregates.isEmpty)
        XCTAssertTrue(hardware.taps.isEmpty)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testDeviceWithoutTheStreamTheMixNeedsFailsAndRetriesWithBackoff() {
        // Seiren FX with no input stream, then Stream Mix with no output stream.
        for (deviceID, missing) in [(fx.id, kAudioObjectPropertyScopeInput),
                                    (streamMixFeeder.id, kAudioObjectPropertyScopeOutput)] {
            let (hardware, mixer) = makeIdleMixer()
            let index = hardware.devices.firstIndex { $0.id == deviceID }!
            if missing == kAudioObjectPropertyScopeInput {
                hardware.devices[index].inputStreams = 0
            } else {
                hardware.devices[index].outputStreams = 0
            }

            startRecording(obs, on: hardware)

            XCTAssertEqual(mixer.state, .failed(kAudioHardwareUnsupportedOperationError))
            XCTAssertEqual(aggregatesCreated(hardware), 1)
            XCTAssertTrue(hardware.taps.isEmpty)
            XCTAssertTrue(hardware.aggregates.isEmpty)
            XCTAssertTrue(hardware.ioProcs.isEmpty)
            XCTAssertTrue(hardware.runningIOProcs.isEmpty)

            var times = [clock.uptime]
            times += attemptTimes(3, on: hardware, attemptsMade: { self.aggregatesCreated($0) })
            let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
            for (delay, gap) in zip([5.0, 10, 20], gaps) {
                XCTAssertGreaterThanOrEqual(gap, delay, "after a \(delay) s delay")
                XCTAssertLessThan(gap, delay + 1.5, "after a \(delay) s delay")
            }
            XCTAssertEqual(mixer.state, .failed(kAudioHardwareUnsupportedOperationError))
            XCTAssertTrue(hardware.taps.isEmpty)
            XCTAssertTrue(hardware.aggregates.isEmpty)
            assertShutdownLeavesNothing(mixer, hardware)
        }
    }

    func testMissingOwnProcessObjectFailsLogsOnceAndStartsWhenItAppears() {
        let (hardware, mixer) = makeIdleMixer()
        let mark = EventLog.shared.recent.last
        hardware.ownProcess = nil

        startRecording(obs, on: hardware)
        for _ in 0..<5 { clock.advance(by: 1.5) }

        XCTAssertEqual(mixer.state, .failed(kAudioHardwareBadObjectError))
        XCTAssertEqual(hardware.calls, [], "nothing may be created without our process object")
        XCTAssertEqual(mixerMessages(after: mark),
                       ["start failed: no process object status=\(kAudioHardwareBadObjectError)"])

        hardware.ownProcess = ownProcess.id
        clock.advance(by: 1.5)

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(startAttempts(hardware), 1)
        XCTAssertEqual(hardware.taps.first,
                       MixerTap(processes: .allExcept([ownProcess.id, obs.id, spotify.id]),
                                name: "Seiren Mixer: Desktop audio"))
        XCTAssertEqual(mixerMessages(after: mark), [
            "start failed: no process object status=\(kAudioHardwareBadObjectError)",
            "start: 3 channels, 2 taps",
        ])
        clock.advance(by: 6)
        XCTAssertEqual(startAttempts(hardware), 1)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    // MARK: Retrying a failed start

    func testReturningRecorderKeepsTheOriginalRetryDeadline() {
        let (hardware, mixer) = makeIdleMixer()
        let mark = EventLog.shared.recent.last
        hardware.startResults = [kAudioHardwareNotRunningError]

        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))
        stopRecording(obs, on: hardware)
        clock.advance(by: 3)
        XCTAssertEqual(mixer.state, .idle)
        XCTAssertEqual(startAttempts(hardware), 1)

        startRecording(obs, on: hardware)
        clock.advance(by: 1.5)
        XCTAssertEqual(startAttempts(hardware), 1, "no retry before 5 s")
        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))

        clock.advance(by: 1.5)

        XCTAssertEqual(startAttempts(hardware), 2)
        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(mixerMessages(after: mark), [
            "start failed: status=\(kAudioHardwareNotRunningError)",
            "start: 3 channels, 2 taps",
            "start recovered after 2 attempts",
        ])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testRepeatedFailedStartsWaitFiveTenTwentyThenSixtySeconds() {
        let (hardware, mixer) = makeIdleMixer()
        hardware.startResults = Array(repeating: kAudioHardwareNotRunningError, count: 6)

        startRecording(obs, on: hardware)
        var times = [clock.uptime]
        times += attemptTimes(5, on: hardware)
        guard times.count == 6 else { return XCTFail("expected 6 attempts, got \(times.count)") }

        // The 1.5 s poll makes each attempt, so it lands up to 1.5 s after the delay.
        for (index, delay) in [5.0, 10, 20, 60, 60].enumerated() {
            let gap = times[index + 1] - times[index]
            XCTAssertGreaterThanOrEqual(gap, delay, "attempt \(index + 2)")
            XCTAssertLessThan(gap, delay + 1.5, "attempt \(index + 2)")
        }
        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testTwentyFailuresWithTheSameStatusLogOneEntry() {
        let (hardware, mixer) = makeIdleMixer()
        let mark = EventLog.shared.recent.last
        hardware.startResults = Array(repeating: kAudioHardwareNotRunningError, count: 20)

        startRecording(obs, on: hardware)
        _ = attemptTimes(19, on: hardware)

        XCTAssertEqual(startAttempts(hardware), 20)
        XCTAssertEqual(mixerMessages(after: mark), ["start failed: status=\(kAudioHardwareNotRunningError)"])

        // A different status is logged again.
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        _ = attemptTimes(1, on: hardware)
        XCTAssertEqual(mixer.state, .failed(kAudioHardwareUnspecifiedError))
        XCTAssertEqual(mixerMessages(after: mark), ["start failed: status=\(kAudioHardwareNotRunningError)",
                                                    "start failed: status=\(kAudioHardwareUnspecifiedError)"])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testReturningRecorderCanRetryTheOriginalFailureAtOnce() {
        let (hardware, mixer) = makeIdleMixer()
        hardware.startResults = [kAudioHardwareNotRunningError]
        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))
        stopRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .idle)

        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))
        XCTAssertEqual(startAttempts(hardware), 1)

        mixer.retryNow()

        XCTAssertEqual(startAttempts(hardware), 2)
        XCTAssertEqual(mixer.state, .running)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testDifferentRecorderStartsDuringBackoff() {
        let (hardware, mixer) = makeIdleMixer()
        hardware.startResults = [kAudioHardwareNotRunningError]
        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))
        stopRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .idle)

        startRecording(spotify, on: hardware)

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(startAttempts(hardware), 2)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testRetryNowThatWorksLogsTheRecovery() {
        let (hardware, mixer) = makeIdleMixer()
        let mark = EventLog.shared.recent.last
        hardware.startResults = [kAudioHardwareNotRunningError]
        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))

        mixer.retryNow()

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(mixerMessages(after: mark), [
            "start failed: status=\(kAudioHardwareNotRunningError)",
            "start: 3 channels, 2 taps",
            "start recovered after 2 attempts",
        ])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testTurningTheMixerOffAndOnStartsAtOnce() {
        let (hardware, mixer) = makeIdleMixer()
        hardware.startResults = [kAudioHardwareNotRunningError]
        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))

        mixer.setEnabled(false)
        XCTAssertEqual(mixer.state, .off)
        mixer.setEnabled(true)

        XCTAssertEqual(startAttempts(hardware), 2)
        XCTAssertEqual(mixer.state, .running)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    // MARK: Changes while running

    func testDevicesReturningWithTheSameIDsGetANewAggregate() throws {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        let old = try XCTUnwrap(hardware.aggregates.first)
        let mark = hardware.calls.count

        // A coreaudiod restart: every device goes away, our aggregate with
        // them, and the driver's devices come back with the same IDs.
        hardware.devices.removeAll()
        hardware.devices = [fx, streamMix, streamMixFeeder]
        hardware.fireDevicesChanged()

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(aggregatesCreated(hardware, since: mark), 1)
        let new = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertNotEqual(new, old)
        XCTAssertEqual(hardware.aggregates, [new])
        XCTAssertEqual(hardware.runningIOProcs, [new])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testAddingAnAppChannelWhileRunningRestartsOnceWithATapForIt() {
        let (hardware, mixer) = makeIdleMixer()
        hardware.processes.append(discord)
        startRecording(obs, on: hardware)
        let mark = hardware.calls.count

        mixer.addApp(bundleID: "com.hnc.Discord", name: "Discord")

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(aggregatesDestroyed(hardware, since: mark), 1)
        XCTAssertEqual(aggregatesCreated(hardware, since: mark), 1)
        XCTAssertEqual(startAttempts(hardware, since: mark), 1)
        XCTAssertEqual(hardware.taps, [
            MixerTap(processes: .allExcept([ownProcess.id, obs.id, spotify.id, discord.id]),
                     name: "Seiren Mixer: Desktop audio"),
            MixerTap(processes: .only([spotify.id]), name: "Seiren Mixer: Spotify"),
            MixerTap(processes: .only([discord.id]), name: "Seiren Mixer: Discord"),
        ])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    /// Notes the channels the menu would show at each change.
    private final class ChannelRecorder: MixerEngineDelegate {
        var seen: [[MixerEngine.Channel]] = []
        func mixerEngineDidChange(_ engine: MixerEngine) { seen.append(engine.channels) }
    }

    /// Adds Discord to a running mix and checks its channel, that it never had
    /// another level or mute, and that the other channels stay as they were.
    private func assertAddedApp(to mixer: MixerEngine, on hardware: FakeMixerHardware, hasLevel level: Float,
                                muted: Bool, file: StaticString = #filePath, line: UInt = #line) {
        hardware.processes.append(discord)
        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .running, file: file, line: line)
        let before = mixer.channels
        let recorder = ChannelRecorder()
        mixer.delegate = recorder

        mixer.addApp(bundleID: "com.hnc.Discord", name: "Discord")

        let expected = before + [MixerEngine.Channel(source: .app(bundleID: "com.hnc.Discord"), name: "Discord",
                                                     level: level, muted: muted)]
        XCTAssertEqual(mixer.channels, expected, file: file, line: line)
        XCTAssertFalse(recorder.seen.isEmpty, file: file, line: line)
        XCTAssertTrue(recorder.seen.allSatisfy { $0 == expected }, "seen: \(recorder.seen)", file: file, line: line)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testAddedAppStartsAtDesktopAudiosLevel() {
        let (hardware, mixer) = makeIdleMixer()
        mixer.setLevel(0.3, for: .desktop)
        assertAddedApp(to: mixer, on: hardware, hasLevel: 0.3, muted: false)
    }

    func testAddedAppStartsMutedWhileDesktopAudioIsMuted() {
        let (hardware, mixer) = makeIdleMixer()
        mixer.setMuted(true, for: .desktop)
        assertAddedApp(to: mixer, on: hardware, hasLevel: 0.7, muted: true)
    }

    func testAddedAppStartsAt70PercentWithTheDefaultChannels() {
        let (hardware, mixer) = makeIdleMixer()
        assertAddedApp(to: mixer, on: hardware, hasLevel: 0.7, muted: false)
    }

    func testAddingAnAppThatHasAChannelChangesNothing() {
        let (_, mixer) = makeIdleMixer()
        defer { mixer.shutdown() }
        mixer.setLevel(0.3, for: .desktop)
        mixer.setMuted(true, for: .desktop)
        let before = mixer.channels

        mixer.addApp(bundleID: "com.spotify.client", name: "Spotify")

        XCTAssertEqual(mixer.channels, before)
    }

    func testAddingASeventhAppChangesNothing() {
        let (_, mixer) = makeIdleMixer()
        defer { mixer.shutdown() }
        for number in 2...6 { mixer.addApp(bundleID: "com.example.app\(number)", name: "App \(number)") }
        XCTAssertEqual(mixer.channels.count, 8, "Voice, Desktop audio and six apps")
        mixer.setLevel(0.3, for: .desktop)
        mixer.setMuted(true, for: .desktop)
        let before = mixer.channels

        mixer.addApp(bundleID: "com.example.app7", name: "App 7")

        XCTAssertEqual(mixer.channels, before)
    }

    func testLevelAndMuteChangesWhileRunningKeepTheRoute() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .running)
        let mark = hardware.calls.count

        // What the menu does for each slider movement and mute click.
        for source: MixerEngine.Source in [.voice, .desktop, .app(bundleID: "com.spotify.client")] {
            for (level, muted) in [(Float(0.2), false), (0.9, true), (0.5, false)] {
                mixer.setLevel(level, for: source)
                mixer.setMuted(muted, for: source)
                let channel = mixer.channels.first { $0.source == source }
                XCTAssertEqual(channel?.level, level, "\(source)")
                XCTAssertEqual(channel?.muted, muted, "\(source)")
            }
        }
        XCTAssertEqual(Array(hardware.calls[mark...]), [], "calls for level and mute changes")

        // Nor does the next poll rebuild the route.
        clock.advance(by: 3)
        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(Array(hardware.calls[mark...]), [])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testRemovingAnAppChannelWhileRunningRestartsOnceWithoutItsTap() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        let mark = hardware.calls.count

        mixer.removeApp(bundleID: "com.spotify.client")

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(mixer.channels.map(\.source), [.voice, .desktop])
        XCTAssertEqual(aggregatesDestroyed(hardware, since: mark), 1)
        XCTAssertEqual(aggregatesCreated(hardware, since: mark), 1)
        XCTAssertEqual(startAttempts(hardware, since: mark), 1)
        // Spotify plays into Desktop audio again.
        XCTAssertEqual(hardware.taps, [
            MixerTap(processes: .allExcept([ownProcess.id, obs.id]), name: "Seiren Mixer: Desktop audio"),
        ])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testRemovingAnAppWithoutAChannelChangesNothing() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        let channels = mixer.channels
        let mark = hardware.calls.count

        mixer.removeApp(bundleID: "com.hnc.Discord")

        XCTAssertEqual(mixer.channels, channels)
        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(Array(hardware.calls[mark...]), [])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testFXSampleRateChangeRestartsAtTheNewRate() throws {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.diagnostics.sampleRate, 48000)
        let mark = hardware.calls.count

        let index = try XCTUnwrap(hardware.devices.firstIndex { $0.id == fx.id })
        hardware.devices[index].sampleRate = 96000
        hardware.fireSampleRateChanged(on: fx.id)

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(aggregatesDestroyed(hardware, since: mark), 1)
        XCTAssertEqual(aggregatesCreated(hardware, since: mark), 1)
        XCTAssertEqual(mixer.diagnostics.sampleRate, 96000)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testRecordingAppStoppingAndStartingAgainGoesIdleAndBack() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .running)

        stopRecording(obs, on: hardware)
        XCTAssertEqual(mixer.state, .idle)
        XCTAssertTrue(hardware.aggregates.isEmpty)
        let mark = hardware.calls.count

        startRecording(obs, on: hardware)

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(aggregatesCreated(hardware, since: mark), 1)
        XCTAssertEqual(hardware.aggregates.count, 1)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    // MARK: A process object given to another process

    func testReplacementProcessWithTheSameObjectIDLeavesTheOldAppsChannel() {
        let (hardware, mixer) = makeIdleMixer()
        mixer.setMuted(true, for: .app(bundleID: "com.spotify.client"))
        startRecording(obs, on: hardware)
        let desktop = MixerTap(processes: .allExcept([ownProcess.id, obs.id]), name: "Seiren Mixer: Desktop audio")

        // Spotify quits and a game takes its object ID before the next look.
        hardware.processes[2] = Process(id: spotify.id, pid: 1500, bundleID: "com.example.game")
        hardware.fireProcessListChanged()
        clock.advance(by: 1.5)

        XCTAssertEqual(hardware.taps, [desktop])
        XCTAssertEqual(mixer.state, .running)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testReplacementProcessWithTheSameObjectIDGetsItsOwnChannel() {
        let (hardware, mixer) = makeIdleMixer()
        mixer.addApp(bundleID: "com.hnc.Discord", name: "Discord")
        startRecording(obs, on: hardware)

        hardware.processes[2] = Process(id: spotify.id, pid: discord.pid, bundleID: "com.hnc.Discord")
        hardware.fireProcessListChanged()
        clock.advance(by: 1.5)

        XCTAssertEqual(hardware.taps, [
            MixerTap(processes: .allExcept([ownProcess.id, obs.id, spotify.id]), name: "Seiren Mixer: Desktop audio"),
            MixerTap(processes: .only([spotify.id]), name: "Seiren Mixer: Discord"),
        ])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testABurstOfProcessListChangesRefreshesOnce300msAfterTheLast() {
        let (hardware, mixer) = makeIdleMixer()
        mixer.addApp(bundleID: "com.hnc.Discord", name: "Discord")
        startRecording(obs, on: hardware)
        let mark = hardware.calls.count
        // The 1.5 s poll comes next at this time, so every check below is before it.
        let poll = clock.uptime + 1.5

        // Discord starts, and the HAL reports it three times within 0.3 s.
        hardware.processes.append(discord)
        hardware.fireProcessListChanged()
        clock.advance(by: 0.125)
        hardware.fireProcessListChanged()
        clock.advance(by: 0.125)
        hardware.fireProcessListChanged()

        // 0.25 s after the last event, past 0.3 s after the first two.
        clock.advance(by: 0.25)
        XCTAssertEqual(aggregatesCreated(hardware, since: mark), 0, "no refresh before 0.3 s after the last event")
        // 0.35 s after the last event.
        clock.advance(by: 0.1)
        XCTAssertEqual(aggregatesCreated(hardware, since: mark), 1)
        XCTAssertEqual(aggregatesDestroyed(hardware, since: mark), 1)
        XCTAssertEqual(hardware.taps.last, MixerTap(processes: .only([discord.id]), name: "Seiren Mixer: Discord"))

        clock.advance(by: 0.8)
        XCTAssertLessThan(clock.uptime, poll)
        XCTAssertEqual(aggregatesCreated(hardware, since: mark), 1, "one refresh for the burst")
        XCTAssertEqual(mixer.state, .running)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testUnchangedProcessesKeepTheRunningRoute() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        let mark = hardware.calls.count

        hardware.fireProcessListChanged()
        clock.advance(by: 60)

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(Array(hardware.calls[mark...]), [], "calls while callbacks keep coming")
        assertShutdownLeavesNothing(mixer, hardware)
    }

    // MARK: A channel's process that quits

    private let spotifyHelper = Process(id: 301, pid: 1301, bundleID: "com.spotify.client")

    /// Removes the process and waits past the 0.3 s refresh.
    private func quit(_ process: Process, on hardware: FakeMixerHardware) {
        hardware.processes.removeAll { $0.id == process.id }
        hardware.fireProcessListChanged()
        clock.advance(by: 0.35)
    }

    /// Lists the process and waits past the 0.3 s refresh.
    private func open(_ process: Process, on hardware: FakeMixerHardware) {
        hardware.processes.append(process)
        hardware.fireProcessListChanged()
        clock.advance(by: 0.35)
    }

    /// The route was rebuilt once since `mark`, and the next 30 s leave it alone.
    private func assertRebuiltOnce(_ mixer: MixerEngine, _ hardware: FakeMixerHardware, since mark: Int,
                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(aggregatesDestroyed(hardware, since: mark), 1, file: file, line: line)
        XCTAssertEqual(aggregatesCreated(hardware, since: mark), 1, file: file, line: line)
        XCTAssertEqual(startAttempts(hardware, since: mark), 1, file: file, line: line)
        let rebuilt = hardware.calls.count
        clock.advance(by: 30)
        XCTAssertEqual(Array(hardware.calls[rebuilt...]), [], "calls after the rebuild", file: file, line: line)
        XCTAssertEqual(mixer.state, .running, file: file, line: line)
    }

    func testQuittingAChannelsOnlyProcessKeepsTheRoute() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        let mark = hardware.calls.count

        quit(spotify, on: hardware)
        clock.advance(by: 30)

        XCTAssertEqual(Array(hardware.calls[mark...]), [])
        XCTAssertEqual(mixer.state, .running)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testQuittingOneOfAChannelsTwoProcessesKeepsTheRoute() {
        let (hardware, mixer) = makeIdleMixer()
        hardware.processes.append(spotifyHelper)
        startRecording(obs, on: hardware)
        XCTAssertEqual(hardware.taps.last, MixerTap(processes: .only([spotify.id, spotifyHelper.id]),
                                                    name: "Seiren Mixer: Spotify"))
        let mark = hardware.calls.count

        quit(spotifyHelper, on: hardware)
        clock.advance(by: 30)

        XCTAssertEqual(Array(hardware.calls[mark...]), [])
        XCTAssertEqual(mixer.state, .running)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testOpeningAnAppThatQuitRebuildsOnceWithItsNewProcess() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        quit(spotify, on: hardware)
        clock.advance(by: 30)
        let mark = hardware.calls.count

        open(Process(id: 310, pid: 1310, bundleID: "com.spotify.client"), on: hardware)

        assertRebuiltOnce(mixer, hardware, since: mark)
        XCTAssertEqual(hardware.taps, [
            MixerTap(processes: .allExcept([ownProcess.id, obs.id, 310]), name: "Seiren Mixer: Desktop audio"),
            MixerTap(processes: .only([310]), name: "Seiren Mixer: Spotify"),
        ])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testObjectIDThatQuitAndReturnsForAnAppWithoutAChannelIsHeardInDesktopAudio() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        quit(spotify, on: hardware)
        clock.advance(by: 30)
        let mark = hardware.calls.count

        open(Process(id: spotify.id, pid: 1500, bundleID: "com.example.game"), on: hardware)

        assertRebuiltOnce(mixer, hardware, since: mark)
        XCTAssertEqual(hardware.taps, [
            MixerTap(processes: .allExcept([ownProcess.id, obs.id]), name: "Seiren Mixer: Desktop audio"),
        ])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testObjectIDThatQuitAndReturnsForTheSameAppRebuildsOnce() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        quit(spotify, on: hardware)
        clock.advance(by: 30)
        let mark = hardware.calls.count

        open(Process(id: spotify.id, pid: 1310, bundleID: "com.spotify.client"), on: hardware)

        assertRebuiltOnce(mixer, hardware, since: mark)
        XCTAssertEqual(hardware.taps, [
            MixerTap(processes: .allExcept([ownProcess.id, obs.id, spotify.id]), name: "Seiren Mixer: Desktop audio"),
            MixerTap(processes: .only([spotify.id]), name: "Seiren Mixer: Spotify"),
        ])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testAChannelsProcessThatStartsRecordingStreamMixIsLeftOutOfTheMix() {
        let (hardware, mixer) = makeIdleMixer()
        hardware.processes.append(spotifyHelper)
        startRecording(obs, on: hardware)
        let mark = hardware.calls.count

        startRecording(spotifyHelper, on: hardware)

        assertRebuiltOnce(mixer, hardware, since: mark)
        XCTAssertEqual(hardware.taps, [
            MixerTap(processes: .allExcept([ownProcess.id, obs.id, spotify.id, spotifyHelper.id]),
                     name: "Seiren Mixer: Desktop audio"),
            MixerTap(processes: .only([spotify.id]), name: "Seiren Mixer: Spotify"),
        ])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testARouteThatStallsAfterAQuitWaitsFiveSecondsBeforeItStartsAgain() throws {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        let mark = hardware.calls.count
        quit(spotify, on: hardware)
        clock.advance(by: 9)
        XCTAssertEqual(Array(hardware.calls[mark...]), [])

        hardware.callbacksFrozen = true
        for _ in 0..<20 where mixer.routeStalls == 0 { clock.advance(by: 0.5) }
        XCTAssertEqual(mixer.routeStalls, 1)
        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))
        XCTAssertEqual(startAttempts(hardware, since: mark), 0, "no start at the stall")
        let stalled = clock.uptime
        hardware.callbacksFrozen = false

        let restarted = try XCTUnwrap(attemptTimes(1, on: hardware).first)
        XCTAssertGreaterThanOrEqual(restarted - stalled, 5)
        XCTAssertLessThan(restarted - stalled, 5 + 1.5 + 0.5)
        assertRebuiltOnce(mixer, hardware, since: mark)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    // MARK: A route the HAL stops calling

    func testMixerIsCalledAndKeptRunningWhileNoAppPlaysAudio() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        let mark = hardware.calls.count

        clock.advance(by: 30)
        let callbacks = mixer.diagnostics.callbacks
        clock.advance(by: 30)

        XCTAssertGreaterThan(callbacks, 0, "the voice must not wait for another app's audio")
        XCTAssertGreaterThan(mixer.diagnostics.callbacks, callbacks)
        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(Array(hardware.calls[mark...]), [])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testFrozenCallbacksReleaseTheRouteAndStartAnotherAfterFiveSeconds() throws {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        let first = try XCTUnwrap(hardware.aggregates.first)
        clock.advance(by: 10)

        hardware.callbacksFrozen = true
        clock.advance(by: 5)
        XCTAssertEqual(mixer.state, .running, "a pause under 6 s is not a stall")
        clock.advance(by: 4)

        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))
        XCTAssertTrue(hardware.aggregates.isEmpty)
        XCTAssertTrue(hardware.ioProcs.isEmpty)
        XCTAssertTrue(hardware.taps.isEmpty)

        hardware.callbacksFrozen = false
        clock.advance(by: 6)

        XCTAssertEqual(mixer.state, .running)
        XCTAssertNotEqual(try XCTUnwrap(hardware.aggregates.first), first)
        XCTAssertEqual(hardware.runningIOProcs, hardware.aggregates)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testAStallCountsOnceAndTheCountOutlastsTheRestart() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        clock.advance(by: 10)
        XCTAssertEqual(mixer.routeStalls, 0)

        hardware.callbacksFrozen = true
        clock.advance(by: 9)
        XCTAssertEqual(mixer.state, .failed(kAudioHardwareNotRunningError))
        XCTAssertEqual(mixer.routeStalls, 1)

        hardware.callbacksFrozen = false
        clock.advance(by: 6)
        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(mixer.routeStalls, 1)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testCallbacksThatResumeWithinSixSecondsKeepTheRoute() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        clock.advance(by: 10)
        let mark = hardware.calls.count

        for _ in 0..<3 {
            hardware.callbacksFrozen = true
            clock.advance(by: 4.5)
            hardware.callbacksFrozen = false
            clock.advance(by: 3)
        }

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(Array(hardware.calls[mark...]), [])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testStallChecksRunBackToBackKeepTheRoute() throws {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        clock.advance(by: 10)
        let check = try XCTUnwrap(clock.pendingRepeatingAction(every: 1.5))
        let mark = hardware.calls.count

        hardware.callbacksFrozen = true
        for _ in 0..<20 { check() }

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(Array(hardware.calls[mark...]), [])
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testRepeatedStallsBackOffUntilCallbacksAreSeenAgain() throws {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        hardware.callbacksFrozen = true   // the new routes are never called either

        // Each gap is the 6 s stall wait plus the retry delay, give or take
        // the heartbeats that notice each.
        var times = [clock.uptime]
        times += attemptTimes(4, on: hardware)
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
        for (delay, gap) in zip([5.0, 10, 20, 60], gaps) {
            XCTAssertGreaterThanOrEqual(gap, 6 + delay, "after a \(delay) s delay")
            XCTAssertLessThan(gap, 6 + delay + 4.5, "after a \(delay) s delay")
        }

        // Callbacks are seen, so the next stall waits 5 s again.
        hardware.callbacksFrozen = false
        clock.advance(by: 10)
        XCTAssertEqual(mixer.state, .running)
        hardware.callbacksFrozen = true
        let frozen = clock.uptime
        let next = attemptTimes(1, on: hardware)
        XCTAssertLessThan(try XCTUnwrap(next.first) - frozen, 6 + 5 + 4.5)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testTurningTheMixerOffDuringAStallStartsNothing() {
        for stalled in [false, true] {
            let (hardware, mixer) = makeIdleMixer()
            startRecording(obs, on: hardware)
            hardware.callbacksFrozen = true
            clock.advance(by: stalled ? 9 : 3)
            XCTAssertEqual(mixer.state == .running, !stalled)
            mixer.setEnabled(false)
            let mark = hardware.calls.count

            clock.advance(by: 60)

            XCTAssertEqual(mixer.state, .off)
            XCTAssertEqual(Array(hardware.calls[mark...]), [])
            assertShutdownLeavesNothing(mixer, hardware)
        }
    }

    // MARK: An aggregate the HAL fails to destroy

    func testAggregateThatSurvivesItsDestructionDoesNotBlockTheNextStart() throws {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        let first = try XCTUnwrap(hardware.aggregates.first)

        hardware.aggregateDestroyResults = [kAudioHardwareUnspecifiedError]
        stopRecording(obs, on: hardware)
        XCTAssertEqual(hardware.aggregates, [first])
        startRecording(obs, on: hardware)

        XCTAssertEqual(mixer.state, .running)
        XCTAssertEqual(hardware.aggregates.count, 1)
        XCTAssertNotEqual(hardware.aggregates.first, first)
        assertShutdownLeavesNothing(mixer, hardware)
    }

    func testShutdownDestroysAnAggregateLeftBehind() {
        let (hardware, mixer) = makeIdleMixer()
        startRecording(obs, on: hardware)
        hardware.aggregateDestroyResults = [kAudioHardwareUnspecifiedError]
        stopRecording(obs, on: hardware)

        assertShutdownLeavesNothing(mixer, hardware)
    }

    // MARK: Helpers

    private func calls(_ hardware: FakeMixerHardware, since mark: Int,
                       where match: (FakeMixerHardware.Call) -> Bool) -> Int {
        hardware.calls[mark...].filter(match).count
    }

    private func tapsCreated(_ hardware: FakeMixerHardware, since mark: Int = 0) -> Int {
        calls(hardware, since: mark) { if case .createTap = $0 { true } else { false } }
    }

    private func aggregatesCreated(_ hardware: FakeMixerHardware, since mark: Int = 0) -> Int {
        calls(hardware, since: mark) { if case .createAggregate = $0 { true } else { false } }
    }

    private func aggregatesDestroyed(_ hardware: FakeMixerHardware, since mark: Int = 0) -> Int {
        calls(hardware, since: mark) { if case .destroyAggregate = $0 { true } else { false } }
    }

    /// Each start that gets as far as starting the IOProc.
    private func startAttempts(_ hardware: FakeMixerHardware, since mark: Int = 0) -> Int {
        calls(hardware, since: mark) { if case .startIOProc = $0 { true } else { false } }
    }

    /// Advances the clock one 1.5 s poll at a time until `count` more starts
    /// have been attempted, and returns the time of each. `attemptsMade`
    /// counts attempts for starts that fail before the IOProc starts.
    private func attemptTimes(_ count: Int, on hardware: FakeMixerHardware,
                              file: StaticString = #filePath, line: UInt = #line,
                              attemptsMade: ((FakeMixerHardware) -> Int)? = nil) -> [TimeInterval] {
        let made = attemptsMade ?? { self.startAttempts($0) }
        var times: [TimeInterval] = []
        var attempts = made(hardware)
        for _ in 0..<1000 where times.count < count {
            clock.advance(by: 1.5)
            let now = made(hardware)
            XCTAssertLessThanOrEqual(now, attempts + 1, "one attempt per poll", file: file, line: line)
            if now > attempts { times.append(clock.uptime) }
            attempts = now
        }
        XCTAssertEqual(times.count, count, "attempts made", file: file, line: line)
        return times
    }

    /// The mixer's event log messages after `mark`, the last entry before the test acted.
    private func mixerMessages(after mark: EventLog.Entry?) -> [String] {
        let recent = EventLog.shared.recent
        let start = mark.flatMap { recent.lastIndex(of: $0) }.map { $0 + 1 } ?? 0
        return recent[start...].filter { $0.category == .mixer }.map(\.message)
    }

    private func assertShutdownLeavesNothing(_ mixer: MixerEngine, _ hardware: FakeMixerHardware,
                                             file: StaticString = #filePath, line: UInt = #line) {
        mixer.shutdown()
        XCTAssertEqual(mixer.state, .off, file: file, line: line)
        XCTAssertTrue(hardware.taps.isEmpty, "taps left: \(hardware.taps)", file: file, line: line)
        XCTAssertTrue(hardware.aggregates.isEmpty, "aggregates left: \(hardware.aggregates)", file: file, line: line)
        XCTAssertTrue(hardware.ioProcs.isEmpty, "IOProcs left: \(hardware.ioProcs)", file: file, line: line)
        XCTAssertTrue(hardware.runningIOProcs.isEmpty, file: file, line: line)
        XCTAssertTrue(hardware.listenedProperties.isEmpty,
                      "listeners left: \(hardware.listenedProperties)", file: file, line: line)
        XCTAssertEqual(clock.pendingTimerCount, 0, "timers left", file: file, line: line)
    }
}
