import XCTest
import CoreAudio
import SeirenDSP
@testable import SeirenKit

/// The plug, unplug, sleep, wake and driver-restart sequences users hit,
/// run end to end on `FakeAudioHardware` and `FakeClock`. Each test checks
/// the engine state, the active source, and the hardware calls, then shuts
/// the engine down and checks that nothing is left behind in the fakes.
@MainActor
final class MonitorEngineScenarioTests: XCTestCase {
    private typealias Device = FakeAudioHardware.Device
    private typealias IOProc = FakeAudioHardware.IOProc
    private typealias Call = FakeAudioHardware.Call
    private typealias InputDevice = MonitorEngine.InputDevice

    private let seiren = Device(id: 10, uid: "seiren-uid", name: "Razer Seiren V3 Pro",
                                inputStreams: 1, outputStreams: 1)
    private let mini = Device(id: 11, uid: "mini-uid", name: "Razer Seiren V3 Mini", inputStreams: 1)
    private let fx = Device(id: 20, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX", inputStreams: 1)
    private let fxFeeder = Device(id: 21, uid: MonitorEngine.fxFeederUID, name: "Seiren FX Feeder",
                                  outputStreams: 1, isHidden: true)
    private let builtInMic = Device(id: 30, uid: "builtin-mic-uid", name: "MacBook Pro Microphone",
                                    inputStreams: 1, isBuiltIn: true,
                                    inputTerminalType: kAudioStreamTerminalTypeMicrophone)
    private let headset = Device(id: 31, uid: "headset-uid", name: "USB Headset", inputStreams: 1, outputStreams: 1,
                                 inputTerminalType: kAudioStreamTerminalTypeHeadsetMicrophone)

    private let speakers = Device(id: 32, uid: "speakers-uid", name: "MacBook Pro Speakers", outputStreams: 1,
                                  isBuiltIn: true)

    private var clock: FakeClock!

    override func setUp() async throws {
        try await super.setUp()
        clock = FakeClock()
    }

    override func tearDown() async throws {
        // Starting a route sets the globals the RT procs read; restore the
        // defaults other tests assume.
        gMonitorEnabled = true
        gMonitorOutBuffers = 1
        seiren_route_set_monitor_level(0.7)
        clock = nil
        try await super.tearDown()
    }

    // MARK: Scenarios

    func testAlwaysModeSeirenUnpluggedAndPluggedBackIn() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        let engine = makeEngine(on: hardware)
        let monitor = IOProc(kind: .monitor, device: seiren.id)

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertEqual(lifecycleCalls(hardware), [.createIOProc(monitor), .startIOProc(monitor)])

        var mark = hardware.calls.count
        unplug(seiren, from: hardware)
        XCTAssertEqual(engine.state, .noDevice)
        XCTAssertNil(engine.activeSource)
        XCTAssertEqual(engine.mode, .always, "unplugging must not change the monitoring choice")
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.stopIOProc(monitor), .destroyIOProc(monitor)])
        XCTAssertTrue(hardware.ioProcs.isEmpty)

        mark = hardware.calls.count
        plug(seiren, into: hardware)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.createIOProc(monitor), .startIOProc(monitor)])
        XCTAssertEqual(hardware.runningIOProcs, [monitor])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testAutoModeWithFXSeirenUnpluggedDuringRecordingFallsBackToDefaultInputAndBack() throws {
        // The headset is the default input; the built-in mic must not win over it.
        let hardware = FakeAudioHardware(devices: [builtInMic, headset, seiren, fx, fxFeeder], clock: clock)
        hardware.defaultInputID = headset.id
        let engine = makeEngine(on: hardware)
        let standby = IOProc(kind: .standby, device: seiren.id)

        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertEqual(hardware.runningIOProcs, [standby])

        // A call app starts recording from Seiren FX.
        hardware.recorders = [recorder(on: fx.id)]
        hardware.fireRunningStateChanged(on: fx.id)
        XCTAssertEqual(engine.state, .running)
        XCTAssertTrue(engine.isRoutingThroughFX)
        let seirenAggregate = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertEqual(lastAggregateSubDevices(hardware), [seiren.uid, fxFeeder.uid])
        XCTAssertEqual(hardware.runningIOProcs, [standby, IOProc(kind: .route, device: seirenAggregate)])

        // The Seiren is unplugged mid-call: Seiren FX keeps carrying the voice
        // from the default input.
        var mark = hardware.calls.count
        unplug(seiren, from: hardware)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.mode, .auto)
        XCTAssertEqual(engine.activeSource, input(headset, isSeiren: false))
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertFalse(engine.isStandbyRunning)
        XCTAssertFalse(gMonitorEnabled, "another mic must never play its own voice back")
        let headsetAggregate = try XCTUnwrap(hardware.aggregates.first)
        let seirenRoute = IOProc(kind: .route, device: seirenAggregate)
        let headsetRoute = IOProc(kind: .route, device: headsetAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(standby), .destroyIOProc(standby),
            .stopIOProc(seirenRoute), .destroyIOProc(seirenRoute), .destroyAggregate(seirenAggregate),
            .createAggregate(headsetAggregate, subDeviceUIDs: [headset.uid, fxFeeder.uid]),
            .createIOProc(headsetRoute), .startIOProc(headsetRoute),
        ])
        XCTAssertEqual(hardware.runningIOProcs, [headsetRoute])

        // The Seiren returns while the call goes on and takes the route back.
        mark = hardware.calls.count
        plug(seiren, into: hardware)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertTrue(engine.isStandbyRunning)
        XCTAssertTrue(gMonitorEnabled)
        let returnedAggregate = try XCTUnwrap(hardware.aggregates.first)
        let returnedRoute = IOProc(kind: .route, device: returnedAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .createIOProc(standby), .startIOProc(standby),
            .stopIOProc(headsetRoute), .destroyIOProc(headsetRoute), .destroyAggregate(headsetAggregate),
            .createAggregate(returnedAggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
            .createIOProc(returnedRoute), .startIOProc(returnedRoute),
        ])
        XCTAssertEqual(hardware.runningIOProcs, [standby, returnedRoute])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testPinnedInputDisappearsThenAutomaticTakesOverUntilItReturns() throws {
        let hardware = FakeAudioHardware(devices: [seiren, headset, fx, fxFeeder], clock: clock)
        hardware.recorders = [recorder(on: fx.id)]
        let engine = makeEngine(on: hardware)
        let pinned = MonitorEngine.InputPreference.device(uid: headset.uid)

        engine.setInputPreference(pinned)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(headset, isSeiren: false))
        XCTAssertEqual(lastAggregateSubDevices(hardware), [headset.uid, fxFeeder.uid])
        let headsetAggregate = try XCTUnwrap(hardware.aggregates.first)
        let headsetRoute = IOProc(kind: .route, device: headsetAggregate)

        // The pinned input is unplugged: Automatic picks the Seiren.
        var mark = hardware.calls.count
        unplug(headset, from: hardware)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.inputPreference, pinned, "the pinned choice must survive the unplug")
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        let seirenAggregate = try XCTUnwrap(hardware.aggregates.first)
        let seirenRoute = IOProc(kind: .route, device: seirenAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(headsetRoute), .destroyIOProc(headsetRoute), .destroyAggregate(headsetAggregate),
            .createAggregate(seirenAggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
            .createIOProc(seirenRoute), .startIOProc(seirenRoute),
        ])

        // The pinned input returns and takes the route back.
        mark = hardware.calls.count
        plug(headset, into: hardware)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(headset, isSeiren: false))
        let returnedAggregate = try XCTUnwrap(hardware.aggregates.first)
        let returnedRoute = IOProc(kind: .route, device: returnedAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(seirenRoute), .destroyIOProc(seirenRoute), .destroyAggregate(seirenAggregate),
            .createAggregate(returnedAggregate, subDeviceUIDs: [headset.uid, fxFeeder.uid]),
            .createIOProc(returnedRoute), .startIOProc(returnedRoute),
        ])
        XCTAssertEqual(hardware.runningIOProcs, [returnedRoute])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testListedDeadPinFallsBackToSeirenUntilThePinRecovers() throws {
        let hardware = FakeAudioHardware(devices: [headset, seiren, fx, fxFeeder], clock: clock)
        hardware.deadDevices = [headset.id]
        hardware.recorders = [recorder(on: fx.id)]
        let engine = makeEngine(on: hardware)
        let pinned = MonitorEngine.InputPreference.device(uid: headset.uid)
        engine.setInputPreference(pinned)
        engine.setMode(.always)

        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.inputPreference, pinned)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        let seirenAggregate = try XCTUnwrap(hardware.aggregates.first)
        let seirenRoute = IOProc(kind: .route, device: seirenAggregate)
        XCTAssertEqual(lifecycleCalls(hardware), [
            .createAggregate(seirenAggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
            .createIOProc(seirenRoute), .startIOProc(seirenRoute),
        ])

        var mark = hardware.calls.count
        hardware.deadDevices.remove(headset.id)
        hardware.fireDevicesChanged()
        XCTAssertEqual(engine.activeSource, input(headset, isSeiren: false))
        let headsetAggregate = try XCTUnwrap(hardware.aggregates.first)
        let headsetRoute = IOProc(kind: .route, device: headsetAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(seirenRoute), .destroyIOProc(seirenRoute), .destroyAggregate(seirenAggregate),
            .createAggregate(headsetAggregate, subDeviceUIDs: [headset.uid, fxFeeder.uid]),
            .createIOProc(headsetRoute), .startIOProc(headsetRoute),
        ])
        let queryMark = hardware.livenessQueries.count
        clock.advance(by: 3)
        XCTAssertFalse(hardware.livenessQueries[queryMark...].contains(seiren.id),
                       "polling a live pin should not query lower-ranked microphones")

        mark = hardware.calls.count
        hardware.deadDevices = [headset.id, seiren.id]
        hardware.fireDevicesChanged()
        XCTAssertEqual(engine.state, .noDevice)
        XCTAssertNil(engine.activeSource)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(headsetRoute), .destroyIOProc(headsetRoute), .destroyAggregate(headsetAggregate),
        ])
        XCTAssertTrue(hardware.runningIOProcs.isEmpty)
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testListedDeadSeirenFallsBackOnlyWithFXAndARecorder() throws {
        let hardware = FakeAudioHardware(devices: [seiren, builtInMic], clock: clock)
        hardware.deadDevices = [seiren.id]
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .noDevice)
        XCTAssertNil(engine.activeSource)
        XCTAssertEqual(lifecycleCalls(hardware), [])

        hardware.devices += [fx, fxFeeder]
        hardware.fireDevicesChanged()
        XCTAssertEqual(engine.activeSource, input(builtInMic, isSeiren: false))
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertEqual(lifecycleCalls(hardware), [])

        hardware.recorders = [recorder(on: fx.id)]
        hardware.fireRunningStateChanged(on: fx.id)
        XCTAssertEqual(engine.state, .running)
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertFalse(gMonitorEnabled)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)
        XCTAssertEqual(lifecycleCalls(hardware), [
            .createAggregate(aggregate, subDeviceUIDs: [builtInMic.uid, fxFeeder.uid]),
            .createIOProc(route), .startIOProc(route),
        ])
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testTwoSeirensPreferTheFullDuplexOneAndFallBackToTheInputOnlyOne() throws {
        // The input-only Seiren is listed first, so order alone would pick it.
        let hardware = FakeAudioHardware(devices: [mini, seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertTrue(engine.deviceHasHeadphoneOutput)
        XCTAssertEqual(engine.routeDiagnostics.monitorBuffers, 1)
        XCTAssertEqual(lastAggregateSubDevices(hardware), [seiren.uid, fxFeeder.uid])
        let seirenAggregate = try XCTUnwrap(hardware.aggregates.first)
        let seirenRoute = IOProc(kind: .route, device: seirenAggregate)

        let mark = hardware.calls.count
        unplug(seiren, from: hardware)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(mini, isSeiren: true))
        XCTAssertFalse(engine.deviceHasHeadphoneOutput)
        XCTAssertEqual(engine.routeDiagnostics.monitorBuffers, 0, "Seiren FX must lead a jack-less mic's outputs")
        let miniAggregate = try XCTUnwrap(hardware.aggregates.first)
        let miniRoute = IOProc(kind: .route, device: miniAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(seirenRoute), .destroyIOProc(seirenRoute), .destroyAggregate(seirenAggregate),
            .createAggregate(miniAggregate, subDeviceUIDs: [mini.uid, fxFeeder.uid]),
            .createIOProc(miniRoute), .startIOProc(miniRoute),
        ])
        XCTAssertEqual(hardware.runningIOProcs, [miniRoute])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testInputOnlySeirenNeedsFXUntilSeirenFXIsInstalled() throws {
        let hardware = FakeAudioHardware(devices: [mini], clock: clock)
        let engine = makeEngine(on: hardware)

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .needsFX)
        XCTAssertEqual(engine.activeSource, input(mini, isSeiren: true))
        XCTAssertFalse(engine.fxAvailable)
        XCTAssertEqual(lifecycleCalls(hardware), [], "with nowhere to route, nothing may open the mic")

        // Installing the driver restarts coreaudiod, which fires the hotplug listener.
        hardware.devices += [fx, fxFeeder]
        hardware.fireDevicesChanged()
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(mini, isSeiren: true))
        XCTAssertTrue(engine.fxAvailable)
        XCTAssertTrue(engine.isRoutingThroughFX)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)
        XCTAssertEqual(lifecycleCalls(hardware), [
            .createAggregate(aggregate, subDeviceUIDs: [mini.uid, fxFeeder.uid]),
            .createIOProc(route), .startIOProc(route),
        ])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testSeirenFXDeviceIDChangeTearsDownOnceAndStartsOnce() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        let firstAggregate = try XCTUnwrap(hardware.aggregates.first)
        let firstRoute = IOProc(kind: .route, device: firstAggregate)

        // A coreaudiod restart brings the driver's devices back under new IDs
        // and fires the hotplug listener more than once.
        let mark = hardware.calls.count
        for index in hardware.devices.indices where [fx.id, fxFeeder.id].contains(hardware.devices[index].id) {
            hardware.devices[index].id += 100
        }
        hardware.fireDevicesChanged()
        hardware.fireDevicesChanged()

        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertTrue(engine.isRoutingThroughFX)
        let secondAggregate = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertNotEqual(secondAggregate, firstAggregate)
        let secondRoute = IOProc(kind: .route, device: secondAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(firstRoute), .destroyIOProc(firstRoute), .destroyAggregate(firstAggregate),
            .createAggregate(secondAggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
            .createIOProc(secondRoute), .startIOProc(secondRoute),
        ])
        XCTAssertEqual(hardware.runningIOProcs, [secondRoute])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testFailedStartIsRetriedAfterBackoffAndRecovers() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        let engine = makeEngine(on: hardware)
        let monitor = IOProc(kind: .monitor, device: seiren.id)

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareUnspecifiedError))
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertTrue(engine.isRetryScheduled)
        XCTAssertEqual(lifecycleCalls(hardware), [.createIOProc(monitor), .startIOProc(monitor), .destroyIOProc(monitor)])
        XCTAssertTrue(hardware.ioProcs.isEmpty)

        // A hardware event inside the backoff must not start early.
        let mark = hardware.calls.count
        clock.advance(by: 2)
        hardware.fireDevicesChanged()
        clock.advance(by: 2.5)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareUnspecifiedError))
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])

        clock.advance(by: 0.5)
        XCTAssertEqual(engine.state, .running)
        XCTAssertFalse(engine.isRetryScheduled)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.createIOProc(monitor), .startIOProc(monitor)])
        XCTAssertEqual(hardware.runningIOProcs, [monitor])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testMissingDirectIOProcReportsFailureAndRetriesAfterBackoff() {
        for (returned, expected) in [(noErr, kAudioHardwareUnspecifiedError),
                                     (kAudioHardwareBadDeviceError, kAudioHardwareBadDeviceError)] {
            let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
            hardware.nextCreationWithoutID = returned
            let engine = makeEngine(on: hardware)
            let monitor = IOProc(kind: .monitor, device: seiren.id)
            let marker = logMarker()

            engine.setMode(.always)
            XCTAssertEqual(engine.state, .failed(expected))
            XCTAssertTrue(engine.isRetryScheduled)
            assertLoggedIOProcFailure(expected, category: .route, since: marker)
            clock.advance(by: 4)
            XCTAssertEqual(engine.state, .failed(expected))
            XCTAssertEqual(lifecycleCalls(hardware), [])

            clock.advance(by: 1)
            XCTAssertEqual(engine.state, .running)
            XCTAssertFalse(engine.isRetryScheduled)
            XCTAssertEqual(hardware.runningIOProcs, [monitor])
            XCTAssertEqual(lifecycleCalls(hardware), [.createIOProc(monitor), .startIOProc(monitor)])
            assertShutdownLeavesNothing(engine, hardware)
        }
    }

    func testReplacementMicReusingDeviceIDGetsItsOwnStartBackoff() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        let failure = kAudioHardwareUnspecifiedError
        hardware.startResults = Array(repeating: failure, count: 4)
        let engine = makeEngine(on: hardware)
        let monitor = IOProc(kind: .monitor, device: seiren.id)
        let failedAttempt: [Call] = [.createIOProc(monitor), .startIOProc(monitor), .destroyIOProc(monitor)]

        engine.setMode(.always)
        clock.advance(by: 35) // Four failed starts at 0, 5, 15 and 35 seconds.
        XCTAssertEqual(lifecycleCalls(hardware), Array(repeating: failedAttempt, count: 4).flatMap { $0 })

        var mark = hardware.calls.count
        clock.advance(by: 1)
        hardware.fireDevicesChanged()
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])

        hardware.startResults = [failure]
        hardware.devices[0].uid = "replacement-uid"
        hardware.fireDevicesChanged()
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), failedAttempt)
        XCTAssertEqual(engine.state, .failed(failure))

        mark = hardware.calls.count
        clock.advance(by: 4.5)
        hardware.fireDevicesChanged()
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        clock.advance(by: 0.5)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.createIOProc(monitor), .startIOProc(monitor)])
        XCTAssertEqual(engine.state, .running)
        XCTAssertNil(engine.startFailure)
        XCTAssertFalse(engine.isRetryScheduled)
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testAutoModeRecorderGapShorterThanTheGracePeriodKeepsTheRoute() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .waiting)

        hardware.recorders = [recorder(on: fx.id)]
        hardware.fireRunningStateChanged(on: fx.id)
        XCTAssertEqual(engine.state, .running)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)
        let mark = hardware.calls.count

        // The app briefly stops recording, as when a call app reopens its input.
        hardware.recorders = []
        hardware.fireRunningStateChanged(on: fx.id)
        XCTAssertEqual(engine.state, .running)
        clock.advance(by: 0.5)
        XCTAssertEqual(engine.state, .running)

        hardware.recorders = [recorder(on: fx.id)]
        hardware.fireRunningStateChanged(on: fx.id)
        // Run past the grace period and several auto polls.
        clock.advance(by: 5)

        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertEqual(lifecycleCalls(hardware, since: mark).filter { $0.involvesRoute }, [],
                       "a short gap must not tear the route down")
        XCTAssertTrue(hardware.runningIOProcs.contains(route))

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testStandbyStopsForSleepAndStartsAgainOnWake() {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        let standby = IOProc(kind: .standby, device: seiren.id)

        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertTrue(engine.isStandbyRunning)
        XCTAssertEqual(lifecycleCalls(hardware), [.createIOProc(standby), .startIOProc(standby)])
        XCTAssertEqual(hardware.calls.filter { if case .setStreamUsage = $0 { true } else { false } }, [
            .setStreamUsage(standby, scope: kAudioObjectPropertyScopeInput, enabled: [false]),
            .setStreamUsage(standby, scope: kAudioObjectPropertyScopeOutput, enabled: [true]),
        ], "standby must never open the mic")

        var mark = hardware.calls.count
        engine.setStandbyAllowed(false, reason: "system sleeping")
        // Auto polls keep running while asleep and must not restart standby.
        clock.advance(by: 5)
        hardware.fireDevicesChanged()
        XCTAssertFalse(engine.isStandbyRunning)
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.stopIOProc(standby), .destroyIOProc(standby)])
        XCTAssertTrue(hardware.ioProcs.isEmpty)

        mark = hardware.calls.count
        engine.setStandbyAllowed(true)
        clock.advance(by: 5)
        hardware.fireDevicesChanged()
        XCTAssertTrue(engine.isStandbyRunning)
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.createIOProc(standby), .startIOProc(standby)])
        XCTAssertEqual(hardware.runningIOProcs, [standby])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testSampleRateChangeWhileRunningRestartsTheSameIOProc() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.routeDiagnostics.sampleRate, 48000)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)

        let mark = hardware.calls.count
        let index = try XCTUnwrap(hardware.devices.firstIndex { $0.id == aggregate })
        hardware.devices[index].sampleRate = 96000
        hardware.fireSampleRateChanged(on: aggregate)

        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertEqual(engine.routeDiagnostics.sampleRate, 96000)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.stopIOProc(route), .startIOProc(route)])
        XCTAssertEqual(hardware.aggregates, [aggregate])
        XCTAssertEqual(hardware.runningIOProcs, [route])

        assertShutdownLeavesNothing(engine, hardware)
    }

    // MARK: Start failures with microphone access reported

    func testDenialCodeWithAccessGrantedIsRetriedOnAJacklessSeiren() throws {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        hardware.startResults = [kAudioHardwareIllegalOperationError]
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareIllegalOperationError))
        XCTAssertTrue(engine.isRetryScheduled)
        XCTAssertTrue(hardware.ioProcs.isEmpty)

        clock.advance(by: 5)
        XCTAssertEqual(engine.state, .running)
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertFalse(engine.isRetryScheduled)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertEqual(hardware.runningIOProcs, [IOProc(kind: .route, device: aggregate)])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testDenialCodeOnTheFXRouteWithAccessGrantedFallsBackToDirectMonitoring() {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.startResults = [kAudioHardwareIllegalOperationError]
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        XCTAssertFalse(engine.isRoutingThroughFX)
        XCTAssertEqual(hardware.runningIOProcs, [IOProc(kind: .monitor, device: seiren.id)])
        XCTAssertTrue(hardware.aggregates.isEmpty)

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testDenialCodeWithoutReportedAccessIsADenialAndIsNotRetried() {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        hardware.startResults = [kAudioHardwareIllegalOperationError]
        let engine = makeEngine(on: hardware)

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .permissionDenied)
        XCTAssertFalse(engine.isRetryScheduled)

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testDenialCodeWithAccessUndeterminedIsADenial() {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        hardware.startResults = [kAudioHardwareIllegalOperationError]
        let engine = makeEngine(on: hardware, microphoneAccess: { .undetermined })

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .permissionDenied)
        XCTAssertFalse(engine.isRetryScheduled)

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testDenialCodeOnSampleRateRestartWithAccessGrantedIsRetried() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let index = try XCTUnwrap(hardware.devices.firstIndex { $0.id == aggregate })

        hardware.startResults = [kAudioHardwareIllegalOperationError]
        hardware.devices[index].sampleRate = 96000
        hardware.fireSampleRateChanged(on: aggregate)

        XCTAssertEqual(engine.state, .failed(kAudioHardwareIllegalOperationError))
        XCTAssertTrue(engine.isRetryScheduled)

        clock.advance(by: 5)
        XCTAssertEqual(engine.state, .running)

        assertShutdownLeavesNothing(engine, hardware)
    }

    // MARK: Seiren FX start fails and direct monitoring runs in its place

    func testMissingFXIOProcDestroysAggregateAndKeepsDirectMonitorUntilRetry() {
        for (returned, expected) in [(noErr, kAudioHardwareUnspecifiedError),
                                     (kAudioHardwareBadDeviceError, kAudioHardwareBadDeviceError)] {
            let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
            hardware.nextCreationWithoutID = returned
            let engine = makeEngine(on: hardware)
            let monitor = IOProc(kind: .monitor, device: seiren.id)
            let marker = logMarker()

            engine.setMode(.always)
            XCTAssertEqual(engine.state, .running)
            XCTAssertEqual(engine.fxRouteFailure, expected)
            XCTAssertTrue(hardware.aggregates.isEmpty)
            XCTAssertEqual(hardware.runningIOProcs, [monitor])
            assertLoggedIOProcFailure(expected, category: .route, since: marker)
            let mark = hardware.calls.count
            clock.advance(by: 4)
            XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
            XCTAssertFalse(engine.isRoutingThroughFX)

            clock.advance(by: 1)
            XCTAssertTrue(engine.isRoutingThroughFX)
            XCTAssertNil(engine.fxRouteFailure)
            XCTAssertFalse(engine.isRetryScheduled)
            assertShutdownLeavesNothing(engine, hardware)
        }
    }

    func testFailedSeirenFXStartFallsBackToDirectMonitoringAndRecoversAfterBackoff() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })
        let monitor = IOProc(kind: .monitor, device: seiren.id)

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        XCTAssertFalse(engine.isRoutingThroughFX)
        XCTAssertEqual(engine.fxRouteFailure, kAudioHardwareUnspecifiedError)
        XCTAssertTrue(engine.isRetryScheduled)
        XCTAssertEqual(hardware.runningIOProcs, [monitor])
        XCTAssertTrue(hardware.aggregates.isEmpty, "the failed attempt must not leave its aggregate")

        // A hardware event inside the backoff must not start early.
        let mark = hardware.calls.count
        clock.advance(by: 2)
        hardware.fireDevicesChanged()
        clock.advance(by: 2.5)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        XCTAssertEqual(engine.fxRouteFailure, kAudioHardwareUnspecifiedError)

        clock.advance(by: 0.5)
        XCTAssertEqual(engine.state, .running)
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertNil(engine.fxRouteFailure)
        XCTAssertFalse(engine.isRetryScheduled)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .createAggregate(aggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
            .createIOProc(route), .startIOProc(route),
            .stopIOProc(monitor), .destroyIOProc(monitor),
        ], "the headphones must keep their monitor until Seiren FX has started")
        XCTAssertEqual(hardware.runningIOProcs, [route])
        XCTAssertEqual(hardware.listenedProperties.filter { if case .sampleRate = $0 { true } else { false } },
                       [.sampleRate(aggregate)])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testAChangeOfRouteClearsTheMeterOfTheRouteThatEnded() {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })
        engine.setMode(.always)
        XCTAssertFalse(engine.isRoutingThroughFX)

        // The direct IOProc still records while the Seiren FX route starts.
        hardware.onStartIOProc = { seiren_dsp_record_input_peak(1) }
        clock.advance(by: 5)
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertFalse(engine.takeMeterReading().inputClipped)
        hardware.onStartIOProc = {}

        seiren_dsp_record_broadcast_peak(0.5)
        seiren_dsp_record_input_peak(1)
        unplug(fx, from: hardware)
        XCTAssertEqual(engine.state, .running)
        XCTAssertFalse(engine.isRoutingThroughFX)
        let direct = engine.takeMeterReading()
        XCTAssertEqual(direct.peak, 0)
        XCTAssertFalse(direct.inputClipped)

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testRepeatedSeirenFXStartFailuresBackOffAndKeepDirectMonitoring() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let failure = kAudioHardwareUnspecifiedError
        // The first Seiren FX start, the direct start that follows, then four retries.
        hardware.startResults = [failure, noErr, failure, failure, failure, failure]
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })
        let monitor = IOProc(kind: .monitor, device: seiren.id)

        engine.setMode(.always)
        XCTAssertEqual(engine.fxRouteFailure, failure)

        for delay in [5.0, 10, 20, 60] {
            let mark = hardware.calls.count
            clock.advance(by: delay - 0.5)
            XCTAssertEqual(lifecycleCalls(hardware, since: mark), [], "no attempt before \(delay) s")

            clock.advance(by: 0.5)
            let attempt = lifecycleCalls(hardware, since: mark)
            guard case .createAggregate(let aggregate, _)? = attempt.first else {
                return XCTFail("after \(delay) s the attempt must start with the aggregate: \(attempt)")
            }
            let route = IOProc(kind: .route, device: aggregate)
            XCTAssertEqual(attempt, [
                .createAggregate(aggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
                .createIOProc(route), .startIOProc(route),
                .destroyIOProc(route), .destroyAggregate(aggregate),
            ], "after \(delay) s")
            XCTAssertEqual(engine.state, .running)
            XCTAssertEqual(engine.fxRouteFailure, failure)
            XCTAssertTrue(engine.isRetryScheduled)
            XCTAssertEqual(hardware.runningIOProcs, [monitor])
            XCTAssertTrue(hardware.aggregates.isEmpty)
        }

        // The delay stays at 60 s, and the next start succeeds.
        let mark = hardware.calls.count
        clock.advance(by: 59.5)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        clock.advance(by: 0.5)
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertNil(engine.fxRouteFailure)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertEqual(hardware.runningIOProcs, [IOProc(kind: .route, device: aggregate)])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testReplacementMicReusingDeviceIDStartsFXDuringDirectFallback() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let failure = kAudioHardwareUnspecifiedError
        hardware.startResults = [failure, noErr, failure]
        let engine = makeEngine(on: hardware)
        defer { assertShutdownLeavesNothing(engine, hardware) }
        engine.setMode(.always)
        clock.advance(by: 5) // The first FX retry also fails. Direct monitoring continues.
        let monitor = IOProc(kind: .monitor, device: seiren.id)
        XCTAssertEqual(hardware.runningIOProcs, [monitor])
        XCTAssertEqual(engine.fxRouteFailure, failure)

        let mark = hardware.calls.count
        hardware.fireDevicesChanged()
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        hardware.devices[0].uid = "replacement-uid"
        hardware.fireDevicesChanged()
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(monitor), .destroyIOProc(monitor),
            .createAggregate(aggregate, subDeviceUIDs: ["replacement-uid", fxFeeder.uid]),
            .createIOProc(route), .startIOProc(route),
        ])
        XCTAssertEqual(hardware.runningIOProcs, [route])
        XCTAssertNil(engine.fxRouteFailure)
        XCTAssertFalse(engine.isRetryScheduled)
    }

    func testAggregateUIDAlreadyTakenFallsBackToDirectMonitoringAndRetries() throws {
        // A second copy of the app holds the aggregate's fixed UID.
        let taken = Device(id: 40, uid: MonitorEngine.aggregateUID, name: "Seiren Voice",
                           inputStreams: 2, outputStreams: 2, isHidden: true, isVirtual: true)
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder, taken], clock: clock)
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })
        let monitor = IOProc(kind: .monitor, device: seiren.id)

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        XCTAssertFalse(engine.isRoutingThroughFX)
        XCTAssertEqual(engine.fxRouteFailure, kAudioHardwareUnspecifiedError)
        XCTAssertTrue(engine.isRetryScheduled)
        XCTAssertEqual(lifecycleCalls(hardware), [.createIOProc(monitor), .startIOProc(monitor)])

        // Still taken at the first retry: direct monitoring goes on untouched.
        var mark = hardware.calls.count
        clock.advance(by: 5)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        XCTAssertEqual(engine.fxRouteFailure, kAudioHardwareUnspecifiedError)
        XCTAssertTrue(engine.isRetryScheduled)

        // The other copy quits; the second retry is due 10 s after the first.
        hardware.devices.removeAll { $0.id == taken.id }
        mark = hardware.calls.count
        clock.advance(by: 10)
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertNil(engine.fxRouteFailure)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .createAggregate(aggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
            .createIOProc(route), .startIOProc(route),
            .stopIOProc(monitor), .destroyIOProc(monitor),
        ])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testRetryNowStartsSeirenFXWithoutWaitingForTheBackoff() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })
        engine.setMode(.always)
        XCTAssertEqual(engine.fxRouteFailure, kAudioHardwareUnspecifiedError)

        clock.advance(by: 1)
        engine.retryNow()

        XCTAssertEqual(engine.state, .running)
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertNil(engine.fxRouteFailure)
        XCTAssertFalse(engine.isRetryScheduled)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertEqual(hardware.runningIOProcs, [IOProc(kind: .route, device: aggregate)])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testModeOffClearsTheSeirenFXRouteFailureAndItsRetry() {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })
        engine.setMode(.always)
        XCTAssertEqual(engine.fxRouteFailure, kAudioHardwareUnspecifiedError)
        XCTAssertTrue(engine.isRetryScheduled)

        engine.setMode(.off)
        XCTAssertEqual(engine.state, .stopped)
        XCTAssertNil(engine.fxRouteFailure)
        XCTAssertFalse(engine.isRetryScheduled)
        let mark = hardware.calls.count
        clock.advance(by: 60)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testShutdownClearsTheSeirenFXRouteFailureAndItsRetry() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })
        engine.setMode(.always)
        XCTAssertEqual(engine.fxRouteFailure, kAudioHardwareUnspecifiedError)

        let pendingCheck = try XCTUnwrap(clock.pendingRepeatingAction(every: 2))
        assertShutdownLeavesNothing(engine, hardware)
        let mark = hardware.calls.count
        pendingCheck()
        XCTAssertEqual(clock.pendingTimerCount, 0)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        XCTAssertEqual(engine.routeStalls, 0)
        XCTAssertNil(engine.fxRouteFailure)
        XCTAssertFalse(engine.isRetryScheduled)
    }

    func testUnpluggingTheSeirenClearsTheFailureAndTheNextStartIsNotDelayed() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })
        engine.setMode(.always)
        XCTAssertEqual(engine.fxRouteFailure, kAudioHardwareUnspecifiedError)

        unplug(seiren, from: hardware)
        XCTAssertEqual(engine.state, .noDevice)
        XCTAssertNil(engine.fxRouteFailure)
        XCTAssertFalse(engine.isRetryScheduled)

        // Back inside what was the backoff: the route starts at once.
        clock.advance(by: 1)
        plug(seiren, into: hardware)
        XCTAssertEqual(engine.state, .running)
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertNil(engine.fxRouteFailure)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertEqual(hardware.runningIOProcs, [IOProc(kind: .route, device: aggregate)])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testSeirenFXRouteFailureIsLoggedOncePerDistinctStatusAndOnceOnRecovery() {
        let marker = "scenario \(UUID().uuidString)"
        EventLog.shared.log(category: .system, message: "\(marker)")
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let first = kAudioHardwareUnspecifiedError
        let second = kAudioHardwareNotRunningError
        // The first Seiren FX start, the direct start, then three retries.
        hardware.startResults = [first, noErr, first, first, second]
        let engine = makeEngine(on: hardware, microphoneAccess: { .granted })

        engine.setMode(.always)
        clock.advance(by: 5)
        clock.advance(by: 10)
        clock.advance(by: 20)
        XCTAssertEqual(engine.fxRouteFailure, second)
        clock.advance(by: 60)
        XCTAssertNil(engine.fxRouteFailure)

        let recent = EventLog.shared.recent
        let start = recent.lastIndex { $0.message == marker } ?? recent.startIndex
        let route = recent[start...].filter { $0.category == .route }.map(\.message)
        XCTAssertEqual(route.filter { $0.hasPrefix("fx route") }, [
            "fx route failed status=\(first); direct monitoring continues",
            "fx route failed status=\(second); direct monitoring continues",
            "fx route recovered",
        ])
        XCTAssertEqual(route.filter { $0.hasPrefix("start failed") }.count, 1,
                       "a retry that fails must not add an entry of its own: \(route)")

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testDirectMonitoringWithoutSeirenFXSetsNoFailureAndSchedulesNoRetry() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        let engine = makeEngine(on: hardware)

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        XCTAssertFalse(engine.isRoutingThroughFX)
        XCTAssertNil(engine.fxRouteFailure)
        XCTAssertFalse(engine.isRetryScheduled)
        let mark = hardware.calls.count
        clock.advance(by: 120)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])

        assertShutdownLeavesNothing(engine, hardware)
    }

    // MARK: A route whose callbacks stop

    private func reconnectWithPendingStallCheck(_ hardware: FakeAudioHardware,
                                                engine: MonitorEngine) throws -> @MainActor () -> Void {
        let pendingCheck = try XCTUnwrap(clock.pendingRepeatingAction(every: 2))
        unplug(seiren, from: hardware)
        XCTAssertEqual(engine.state, .noDevice)
        plug(seiren, into: hardware)
        XCTAssertEqual(engine.state, .running)
        return pendingCheck
    }

    func testStalledRouteIsTornDownAfterSixSecondsAndStartedAgainFiveSecondsLater() throws {
        let marker = logMarker()
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        let pendingCheck = try reconnectWithPendingStallCheck(hardware, engine: engine)
        let firstAggregate = try XCTUnwrap(hardware.aggregates.first)
        let firstRoute = IOProc(kind: .route, device: firstAggregate)

        // The device stays listed, but the HAL stops calling the IOProc.
        var mark = hardware.calls.count
        hardware.routeCallbacksFrozen = true
        pendingCheck()
        clock.advance(by: 5.9)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.routeStalls, 0)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])

        clock.advance(by: 0.1)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareNotRunningError))
        XCTAssertTrue(engine.isRetryScheduled)
        XCTAssertEqual(engine.routeStalls, 1)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(firstRoute), .destroyIOProc(firstRoute), .destroyAggregate(firstAggregate),
        ])
        XCTAssertTrue(hardware.ioProcs.isEmpty)
        XCTAssertTrue(hardware.aggregates.isEmpty)

        mark = hardware.calls.count
        hardware.routeCallbacksFrozen = false
        clock.advance(by: 4.9)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [], "no attempt before 5 s")
        XCTAssertEqual(engine.state, .failed(kAudioHardwareNotRunningError))

        clock.advance(by: 0.1)
        XCTAssertEqual(engine.state, .running)
        XCTAssertFalse(engine.isRetryScheduled, "a restart that works clears the failure")
        let secondAggregate = try XCTUnwrap(hardware.aggregates.first)
        let secondRoute = IOProc(kind: .route, device: secondAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .createAggregate(secondAggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
            .createIOProc(secondRoute), .startIOProc(secondRoute),
        ])

        // The restarted route keeps cycling and is left alone.
        mark = hardware.calls.count
        clock.advance(by: 60)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        XCTAssertEqual(engine.routeStalls, 1)
        XCTAssertEqual(stallLogEntries(since: marker), ["route stalled: no callbacks for 6 s"])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testCallbacksThatPauseForFourSecondsAndResumeLeaveTheRouteAlone() throws {
        let marker = logMarker()
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        let pendingCheck = try reconnectWithPendingStallCheck(hardware, engine: engine)

        // Two pauses of two unchanged checks each, with one moving check
        // between them: the wait for a stall starts over.
        let mark = hardware.calls.count
        hardware.routeCallbacksFrozen = true
        pendingCheck()
        clock.advance(by: 4)
        hardware.routeCallbacksFrozen = false
        clock.advance(by: 2)
        hardware.routeCallbacksFrozen = true
        clock.advance(by: 4)
        hardware.routeCallbacksFrozen = false
        clock.advance(by: 60)

        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        XCTAssertEqual(engine.routeStalls, 0)
        XCTAssertEqual(stallLogEntries(since: marker), [])

        // Mode off stops the check with the route.
        engine.setMode(.off)
        XCTAssertEqual(clock.pendingTimerCount, 0, "timers left after mode off")

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testStallChecksRunBackToBackKeepTheRoute() throws {
        let marker = logMarker()
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        let check = try XCTUnwrap(clock.pendingRepeatingAction(every: 2))
        let mark = hardware.calls.count

        hardware.routeCallbacksFrozen = true
        for _ in 0..<20 { check() }

        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        XCTAssertEqual(engine.routeStalls, 0)
        XCTAssertEqual(stallLogEntries(since: marker), [])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testRepeatedStallsOnTheSameDevicesBackOffAndTheCountResetsOnceCallbacksResume() {
        let marker = logMarker()
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        let engine = makeEngine(on: hardware)
        let monitor = IOProc(kind: .monitor, device: seiren.id)
        engine.setMode(.always)
        hardware.routeCallbacksFrozen = true
        clock.advance(by: 6)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareNotRunningError))

        // Each restart works, then stalls again 6 s later.
        for delay in [5.0, 10, 20, 60, 60] {
            var mark = hardware.calls.count
            clock.advance(by: delay - 0.1)
            XCTAssertEqual(lifecycleCalls(hardware, since: mark), [], "no attempt before \(delay) s")

            clock.advance(by: 0.1)
            XCTAssertEqual(engine.state, .running, "after \(delay) s")
            XCTAssertFalse(engine.isRetryScheduled)
            XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.createIOProc(monitor), .startIOProc(monitor)])

            mark = hardware.calls.count
            clock.advance(by: 6)
            XCTAssertEqual(engine.state, .failed(kAudioHardwareNotRunningError))
            XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.stopIOProc(monitor), .destroyIOProc(monitor)])
        }
        XCTAssertEqual(engine.routeStalls, 6)
        XCTAssertEqual(stallLogEntries(since: marker),
                       Array(repeating: "route stalled: no callbacks for 6 s", count: 6))

        // The next restart keeps cycling, so a later stall waits 5 s again.
        hardware.routeCallbacksFrozen = false
        clock.advance(by: 60)
        XCTAssertEqual(engine.state, .running)
        clock.advance(by: 2)
        hardware.routeCallbacksFrozen = true
        clock.advance(by: 6)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareNotRunningError))
        let mark = hardware.calls.count
        clock.advance(by: 4.9)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        clock.advance(by: 0.1)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.createIOProc(monitor), .startIOProc(monitor)])
        XCTAssertEqual(engine.routeStalls, 7)

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testReplacementMicReusingDeviceIDGetsItsOwnStallBackoff() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        hardware.routeCallbacksFrozen = true
        let engine = makeEngine(on: hardware)
        let monitor = IOProc(kind: .monitor, device: seiren.id)
        engine.setMode(.always)
        clock.advance(by: 6)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareNotRunningError))

        var mark = hardware.calls.count
        hardware.devices[0].uid = "replacement-uid"
        hardware.fireDevicesChanged()
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.createIOProc(monitor), .startIOProc(monitor)])

        clock.advance(by: 6)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareNotRunningError))
        mark = hardware.calls.count
        clock.advance(by: 4.5)
        hardware.fireDevicesChanged()
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        clock.advance(by: 0.5)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.createIOProc(monitor), .startIOProc(monitor)])
        XCTAssertEqual(engine.state, .running)
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testModeOffPartwayThroughAFreezeStopsTheStallCheckAndStartsNothing() throws {
        let marker = logMarker()
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        XCTAssertNotNil(hardware.aggregates.first)

        // One unchanged check has passed when the user turns monitoring off.
        hardware.routeCallbacksFrozen = true
        clock.advance(by: 3)
        XCTAssertEqual(engine.state, .running)
        let pendingCheck = try XCTUnwrap(clock.pendingRepeatingAction(every: 2))
        engine.setMode(.off)
        XCTAssertEqual(engine.state, .stopped)
        // Deliver the device-list event that destroying the aggregate queued.
        clock.advance(by: 0)
        XCTAssertEqual(clock.pendingTimerCount, 0, "the stall check must stop with the route")

        // Run well past the 6 s stall and the 5 s retry.
        let mark = hardware.calls.count
        pendingCheck()
        XCTAssertEqual(clock.pendingTimerCount, 0)
        clock.advance(by: 30)
        XCTAssertEqual(engine.state, .stopped)
        XCTAssertFalse(engine.isRetryScheduled)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [])
        XCTAssertEqual(engine.routeStalls, 0)
        XCTAssertEqual(stallLogEntries(since: marker), [])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testAutoRouteStoppedWhenTheRecorderLeavesPartwayThroughAFreezeIsNotRestarted() throws {
        let marker = logMarker()
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .waiting)
        let waitingTimers = clock.pendingTimerCount

        hardware.recorders = [recorder(on: fx.id)]
        hardware.fireRunningStateChanged(on: fx.id)
        XCTAssertEqual(engine.state, .running)
        XCTAssertNotNil(hardware.aggregates.first)

        // One unchanged check has passed when the call app stops recording;
        // the route stops after the 1 s grace period, before a stall is due.
        hardware.routeCallbacksFrozen = true
        clock.advance(by: 3)
        XCTAssertEqual(engine.state, .running)
        hardware.recorders = []
        hardware.fireRunningStateChanged(on: fx.id)
        clock.advance(by: 1.5)
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertTrue(hardware.aggregates.isEmpty)
        XCTAssertFalse(hardware.ioProcs.contains { $0.kind == .route })
        XCTAssertEqual(clock.pendingTimerCount, waitingTimers, "the stall check must stop with the route")

        // Run well past the 6 s stall and the 5 s retry.
        let mark = hardware.calls.count
        clock.advance(by: 30)
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertFalse(engine.isRetryScheduled)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark).filter { $0.involvesRoute }, [])
        XCTAssertTrue(hardware.aggregates.isEmpty)
        XCTAssertEqual(engine.routeStalls, 0)
        XCTAssertEqual(stallLogEntries(since: marker), [])

        assertShutdownLeavesNothing(engine, hardware)
    }

    // MARK: Edge cases

    func testDeviceEventsFromTheFailedStartsOwnAggregateDoNotBypassTheBackoff() throws {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        let engine = makeEngine(on: hardware)

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareUnspecifiedError))
        guard case .createAggregate(let failedAggregate, _)? = lifecycleCalls(hardware).first else {
            return XCTFail("the start must begin with the aggregate: \(lifecycleCalls(hardware))")
        }
        let failedRoute = IOProc(kind: .route, device: failedAggregate)
        let attempt: [Call] = [
            .createAggregate(failedAggregate, subDeviceUIDs: [mini.uid, fxFeeder.uid]),
            .createIOProc(failedRoute), .startIOProc(failedRoute),
            .destroyIOProc(failedRoute), .destroyAggregate(failedAggregate),
        ]
        XCTAssertEqual(lifecycleCalls(hardware), attempt)

        // The main queue delivers the device-list events of that create and destroy.
        clock.advance(by: 0)
        clock.advance(by: 4.9)
        XCTAssertEqual(lifecycleCalls(hardware), attempt, "no second attempt before 5 s")
        XCTAssertEqual(engine.state, .failed(kAudioHardwareUnspecifiedError))
        XCTAssertTrue(engine.isRetryScheduled)

        let mark = hardware.calls.count
        clock.advance(by: 0.1)
        XCTAssertEqual(engine.state, .running)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .createAggregate(aggregate, subDeviceUIDs: [mini.uid, fxFeeder.uid]),
            .createIOProc(route), .startIOProc(route),
        ])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testDeniedAccessOpensNothingAndRecheckingAfterAGrantStartsTheMode() throws {
        for mode in [MonitorEngine.Mode.auto, .always] {
            let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
            let access = AccessStub(.denied)
            let engine = makeEngine(on: hardware, microphoneAccess: { access.value })

            engine.setMode(mode)
            clock.advance(by: 5)
            XCTAssertEqual(engine.state, .permissionDenied, "\(mode)")
            XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true), "\(mode)")
            XCTAssertFalse(engine.isStandbyRunning, "\(mode)")
            XCTAssertEqual(lifecycleCalls(hardware), [], "a denied mic must not be opened in \(mode)")

            access.value = .granted
            engine.recheckMicrophoneAccess()
            clock.advance(by: 0)
            switch mode {
            case .auto:
                let standby = IOProc(kind: .standby, device: seiren.id)
                XCTAssertEqual(engine.state, .waiting)
                XCTAssertEqual(lifecycleCalls(hardware), [.createIOProc(standby), .startIOProc(standby)])
                XCTAssertEqual(hardware.runningIOProcs, [standby])
            default:
                XCTAssertEqual(engine.state, .running)
                XCTAssertTrue(engine.isRoutingThroughFX)
                let aggregate = try XCTUnwrap(hardware.aggregates.first)
                XCTAssertEqual(hardware.runningIOProcs, [IOProc(kind: .route, device: aggregate)])
            }
            XCTAssertEqual(engine.mode, mode)

            assertShutdownLeavesNothing(engine, hardware)
        }
    }

    func testDefaultInputChangeWithoutASeirenMovesTheRouteToTheNewDefault() throws {
        let hardware = FakeAudioHardware(devices: [builtInMic, headset, fx, fxFeeder], clock: clock)
        hardware.defaultInputID = builtInMic.id
        hardware.recorders = [recorder(on: fx.id)]
        let engine = makeEngine(on: hardware)

        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(builtInMic, isSeiren: false))
        XCTAssertEqual(lastAggregateSubDevices(hardware), [builtInMic.uid, fxFeeder.uid])
        let firstAggregate = try XCTUnwrap(hardware.aggregates.first)
        let firstRoute = IOProc(kind: .route, device: firstAggregate)

        let mark = hardware.calls.count
        hardware.defaultInputID = headset.id
        hardware.fireDefaultInputChanged()
        clock.advance(by: 3)

        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(headset, isSeiren: false))
        let secondAggregate = try XCTUnwrap(hardware.aggregates.first)
        let secondRoute = IOProc(kind: .route, device: secondAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(firstRoute), .destroyIOProc(firstRoute), .destroyAggregate(firstAggregate),
            .createAggregate(secondAggregate, subDeviceUIDs: [headset.uid, fxFeeder.uid]),
            .createIOProc(secondRoute), .startIOProc(secondRoute),
        ])
        XCTAssertEqual(hardware.runningIOProcs, [secondRoute])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testWithoutPerProcessRecordingAutoRunsASeirenAlwaysAndUsesNoOtherMic() throws {
        // Before macOS 14 the engine cannot see which app records what.
        let hardware = FakeAudioHardware(devices: [builtInMic, fx, fxFeeder], clock: clock)
        hardware.recordingProcessesSupported = false
        hardware.recorders = [recorder(on: fx.id)]
        let engine = makeEngine(on: hardware)

        engine.setMode(.auto)
        clock.advance(by: 5)
        XCTAssertEqual(engine.state, .noDevice, "another mic needs positive recorder evidence")
        XCTAssertNil(engine.activeSource)
        XCTAssertFalse(engine.otherInputsSupported)
        XCTAssertEqual(lifecycleCalls(hardware), [])

        // With a Seiren, Auto runs the route like On - always, with no recorder seen.
        plug(seiren, into: hardware)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertTrue(engine.isRoutingThroughFX)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)
        XCTAssertTrue(hardware.runningIOProcs.contains(route))

        let mark = hardware.calls.count
        clock.advance(by: 10)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [], "auto polls must not stop the route")

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testRecordingAppsAreCheckedInEveryModeAndNilOnlyBeforeMacOS14() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        hardware.recorders = [recorder(on: seiren.id)]
        let engine = makeEngine(on: hardware)

        for mode in [MonitorEngine.Mode.auto, .always, .off] {
            engine.setMode(mode)
            XCTAssertEqual(engine.recordingBundleIDs, ["us.zoom.xos"], "\(mode)")
        }

        hardware.recorders = []
        engine.setMode(.auto)
        XCTAssertEqual(engine.recordingBundleIDs, [], "a check that finds no app is still a check")

        // Before macOS 14 there is no way to check.
        hardware.recordingProcessesSupported = false
        engine.retryNow()
        XCTAssertNil(engine.recordingBundleIDs)

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testRecordersAreCheckedWhileWatchedAndAddNoTimerOtherwise() {
        for mode in [MonitorEngine.Mode.off, .always] {
            let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
            hardware.recorders = [recorder(on: seiren.id)]
            let engine = makeEngine(on: hardware)
            engine.setMode(mode)
            clock.advance(by: 0) // the device event of the route's own aggregate
            XCTAssertEqual(engine.recorders.map(\.recordsSeiren), [true], "\(mode)")
            let queries = hardware.recorderQueries
            clock.advance(by: 30)
            XCTAssertEqual(hardware.recorderQueries, queries, "\(mode): no check runs unless a host watches")

            engine.watchesRecorders = true
            let mark = hardware.calls.count
            hardware.recorders = []
            clock.advance(by: 1.5)
            XCTAssertEqual(engine.recorders, [], "\(mode)")
            XCTAssertEqual(lifecycleCalls(hardware, since: mark), [], "\(mode): a check must not touch the route")

            engine.watchesRecorders = false
            let stopped = hardware.recorderQueries
            clock.advance(by: 30)
            XCTAssertEqual(hardware.recorderQueries, stopped, "\(mode)")

            engine.watchesRecorders = true
            engine.shutdown()
            clock.advance(by: 0) // the device event of the aggregate that is gone
            XCTAssertEqual(clock.pendingTimerCount, 0, "\(mode): timers left")
        }
    }

    func testBeforeMacOS14NothingIsAskedAboutRecorders() {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.recordingProcessesSupported = false
        hardware.recorders = [recorder(on: seiren.id)]
        let engine = makeEngine(on: hardware)

        for mode in [MonitorEngine.Mode.off, .always, .auto] {
            engine.setMode(mode)
            engine.watchesRecorders = true
            clock.advance(by: 5)
            engine.watchesRecorders = false
        }

        XCTAssertEqual(hardware.recorderQueries, 0)
        XCTAssertEqual(engine.recorders, [])
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testAutoIgnoresAnAppOnASeirenThatIsNotItsSource() {
        // The Seiren with the headphone jack is the source.
        let hardware = FakeAudioHardware(devices: [seiren, mini, fx, fxFeeder], clock: clock)
        hardware.recorders = [recorder(on: mini.id)]
        let engine = makeEngine(on: hardware)

        engine.setMode(.auto)
        clock.advance(by: 5)

        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertEqual(engine.recordingBundleIDs, [], "Copy Diagnostics lists what Auto decides on")
        XCTAssertEqual(engine.recorders.map(\.recordsSeiren), [true])
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testWatchingRecordersKeepsAutosTimes() {
        /// When Auto starts and stops for an app that records from 2 s to 7 s.
        func changes(watching: Bool) -> [String] {
            let clock = FakeClock()
            let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
            let engine = MonitorEngine(hardware: hardware, clock: clock)
            engine.setMode(.auto)
            var last = engine.state
            var changes: [String] = []
            for tenth in 1...200 {
                if tenth == 7 { engine.watchesRecorders = watching }
                if tenth == 100 { engine.watchesRecorders = false }
                if tenth == 20 { hardware.recorders = [recorder(on: seiren.id)] }
                if tenth == 70 { hardware.recorders = [] }
                clock.advance(by: 0.1)
                if engine.state != last { changes.append("\(tenth): \(engine.state)") }
                last = engine.state
            }
            engine.shutdown()
            return changes
        }

        let unwatched = changes(watching: false)
        XCTAssertEqual(unwatched.count, 2, "\(unwatched)")
        XCTAssertEqual(changes(watching: true), unwatched)
    }

    func testThisProcessAndItsParentAreNotOtherRecorders() {
        let processes = [(getpid(), nil), (getppid(), nil), (1, "com.apple.controlcenter"), (1, "us.zoom.xos")]
            .map { AudioDevices.RecordingProcess(pid: $0, bundleID: $1, objectID: 0, inputDeviceIDs: []) }
        XCTAssertEqual(AudioDevices.otherRecorders(processes).map(\.bundleID), ["us.zoom.xos"])
    }

    func testRecorderOnStreamMixAloneStartsAutoOnlyWhenStreamMixIsATrigger() throws {
        let streamMix = Device(id: 22, uid: MonitorEngine.streamMixDeviceUID, name: "Seiren Stream Mix",
                               inputStreams: 1)
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder, streamMix], clock: clock)
        hardware.recorders = [recorder(on: streamMix.id)]
        let engine = makeEngine(on: hardware)
        let standby = IOProc(kind: .standby, device: seiren.id)

        engine.setMode(.auto)
        hardware.fireRunningStateChanged(on: streamMix.id)
        clock.advance(by: 5)
        XCTAssertFalse(engine.includeStreamMixInTriggers)
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertEqual(lifecycleCalls(hardware), [.createIOProc(standby), .startIOProc(standby)])

        let mark = hardware.calls.count
        engine.includeStreamMixInTriggers = true
        XCTAssertEqual(engine.state, .running)
        XCTAssertTrue(engine.isRoutingThroughFX)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .createAggregate(aggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
            .createIOProc(route), .startIOProc(route),
        ])
        XCTAssertEqual(hardware.runningIOProcs, [standby, route])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testAudioServiceRestartWithTheSameDeviceIDsBuildsANewAggregateAndIOProc() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        let firstAggregate = try XCTUnwrap(hardware.aggregates.first)
        let firstRoute = IOProc(kind: .route, device: firstAggregate)

        // coreaudiod restarts: every device leaves and returns under the same
        // ID, and the private aggregate is gone. The restart can finish before
        // the main queue delivers its events, so the engine sees only the end.
        let mark = hardware.calls.count
        hardware.devices = [seiren, fx, fxFeeder]
        hardware.fireDevicesChanged()
        hardware.fireDevicesChanged()

        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(engine.activeSource, input(seiren, isSeiren: true))
        XCTAssertTrue(engine.isRoutingThroughFX)
        let secondAggregate = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertNotEqual(secondAggregate, firstAggregate)
        let secondRoute = IOProc(kind: .route, device: secondAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(firstRoute), .destroyIOProc(firstRoute), .destroyAggregate(firstAggregate),
            .createAggregate(secondAggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
            .createIOProc(secondRoute), .startIOProc(secondRoute),
        ])
        XCTAssertEqual(hardware.runningIOProcs, [secondRoute])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testFailedRestartAfterASampleRateChangeFailsRetriesAndRecoversAfterFiveSeconds() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        let firstAggregate = try XCTUnwrap(hardware.aggregates.first)
        let firstRoute = IOProc(kind: .route, device: firstAggregate)
        let index = try XCTUnwrap(hardware.devices.firstIndex { $0.id == firstAggregate })

        var mark = hardware.calls.count
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        hardware.devices[index].sampleRate = 96000
        hardware.fireSampleRateChanged(on: firstAggregate)

        XCTAssertEqual(engine.state, .failed(kAudioHardwareUnspecifiedError))
        XCTAssertTrue(engine.isRetryScheduled)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(firstRoute), .startIOProc(firstRoute),
            .stopIOProc(firstRoute), .destroyIOProc(firstRoute), .destroyAggregate(firstAggregate),
        ])
        XCTAssertTrue(hardware.ioProcs.isEmpty)

        mark = hardware.calls.count
        clock.advance(by: 4.9)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [], "no attempt before 5 s")
        XCTAssertEqual(engine.state, .failed(kAudioHardwareUnspecifiedError))

        clock.advance(by: 0.1)
        XCTAssertEqual(engine.state, .running)
        XCTAssertFalse(engine.isRetryScheduled)
        let secondAggregate = try XCTUnwrap(hardware.aggregates.first)
        let secondRoute = IOProc(kind: .route, device: secondAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .createAggregate(secondAggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
            .createIOProc(secondRoute), .startIOProc(secondRoute),
        ])
        XCTAssertEqual(hardware.runningIOProcs, [secondRoute])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testFailedStopForASampleRateChangeTearsDownTheRouteAndRetriesAfterFiveSeconds() throws {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        let firstAggregate = try XCTUnwrap(hardware.aggregates.first)
        let firstRoute = IOProc(kind: .route, device: firstAggregate)
        let index = try XCTUnwrap(hardware.devices.firstIndex { $0.id == firstAggregate })

        var mark = hardware.calls.count
        hardware.stopResults = [kAudioHardwareNotRunningError]
        hardware.devices[index].sampleRate = 96000
        hardware.fireSampleRateChanged(on: firstAggregate)

        XCTAssertEqual(engine.state, .failed(kAudioHardwareNotRunningError))
        XCTAssertTrue(engine.isRetryScheduled)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .stopIOProc(firstRoute),
            .stopIOProc(firstRoute), .destroyIOProc(firstRoute), .destroyAggregate(firstAggregate),
        ], "a proc that did not stop must not be started again")
        XCTAssertTrue(hardware.ioProcs.isEmpty)
        XCTAssertTrue(hardware.runningIOProcs.isEmpty)
        XCTAssertTrue(hardware.aggregates.isEmpty)

        mark = hardware.calls.count
        clock.advance(by: 4.9)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [], "no attempt before 5 s")
        XCTAssertEqual(engine.state, .failed(kAudioHardwareNotRunningError))

        clock.advance(by: 0.1)
        XCTAssertEqual(engine.state, .running)
        XCTAssertFalse(engine.isRetryScheduled)
        let secondAggregate = try XCTUnwrap(hardware.aggregates.first)
        let secondRoute = IOProc(kind: .route, device: secondAggregate)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [
            .createAggregate(secondAggregate, subDeviceUIDs: [seiren.uid, fxFeeder.uid]),
            .createIOProc(secondRoute), .startIOProc(secondRoute),
        ])
        XCTAssertEqual(hardware.runningIOProcs, [secondRoute])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testMissingStandbyIOProcLogsTheCreationFailure() {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.nextCreationWithoutID = noErr
        let engine = makeEngine(on: hardware)
        let marker = logMarker()
        engine.setMode(.auto)
        assertLoggedIOProcFailure(kAudioHardwareUnspecifiedError, category: .standby, since: marker)
        engine.shutdown()
    }

    func testStandbyNeverStartsWhenItsInputStreamsCannotBeDisabled() {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.streamUsageResults = Array(repeating: kAudioHardwareIllegalOperationError,
                                            count: Self.failingStandbyAttempts)
        let standby = IOProc(kind: .standby, device: seiren.id)
        assertFailingStandbyStartsAreLoggedOnceAndRetried(on: hardware, status: kAudioHardwareIllegalOperationError,
                                                          attempt: [
            .createIOProc(standby),
            .setStreamUsage(standby, scope: kAudioObjectPropertyScopeInput, enabled: [false]),
            .destroyIOProc(standby),
        ])
    }

    func testStandbyDoesNotStartWhenItsOutputStreamsCannotBeEnabled() {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.streamUsageResults = Array(repeating: [noErr, kAudioHardwareUnspecifiedError],
                                            count: Self.failingStandbyAttempts).flatMap { $0 }
        let standby = IOProc(kind: .standby, device: seiren.id)
        assertFailingStandbyStartsAreLoggedOnceAndRetried(on: hardware, status: kAudioHardwareUnspecifiedError,
                                                          attempt: [
            .createIOProc(standby),
            .setStreamUsage(standby, scope: kAudioObjectPropertyScopeInput, enabled: [false]),
            .setStreamUsage(standby, scope: kAudioObjectPropertyScopeOutput, enabled: [true]),
            .destroyIOProc(standby),
        ])
    }

    func testFailedStandbyStartDestroysItsIOProc() {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.startResults = Array(repeating: kAudioHardwareNotRunningError, count: Self.failingStandbyAttempts)
        let standby = IOProc(kind: .standby, device: seiren.id)
        assertFailingStandbyStartsAreLoggedOnceAndRetried(on: hardware, status: kAudioHardwareNotRunningError,
                                                          attempt: [
            .createIOProc(standby),
            .setStreamUsage(standby, scope: kAudioObjectPropertyScopeInput, enabled: [false]),
            .setStreamUsage(standby, scope: kAudioObjectPropertyScopeOutput, enabled: [true]),
            .startIOProc(standby),
            .destroyIOProc(standby),
        ])
    }

    func testStandbyStopsForGoodOnceThisProcessIsSeenRecordingTheSeiren() {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        let standby = IOProc(kind: .standby, device: seiren.id)
        engine.setMode(.auto)
        XCTAssertTrue(engine.isStandbyRunning)
        XCTAssertEqual(lifecycleCalls(hardware), [.createIOProc(standby), .startIOProc(standby)])

        // With no route running, only standby can make this process record the Seiren.
        let mark = hardware.calls.count
        hardware.ownInputs = [seiren.id]
        clock.advance(by: 0.1)
        XCTAssertFalse(engine.isStandbyRunning)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.stopIOProc(standby), .destroyIOProc(standby)])

        // The process stops recording, polls and a device event come and go.
        hardware.ownInputs = nil
        clock.advance(by: 10)
        hardware.fireDevicesChanged()
        XCTAssertFalse(engine.isStandbyRunning)
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.stopIOProc(standby), .destroyIOProc(standby)],
                       "standby must stay stopped")

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testModeChangeDuringBackoffClearsTheFailureAndStartsAtOnce() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        hardware.recorders = [recorder(on: seiren.id)]
        let engine = makeEngine(on: hardware)
        let monitor = IOProc(kind: .monitor, device: seiren.id)

        engine.setMode(.always)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareUnspecifiedError))
        XCTAssertTrue(engine.isRetryScheduled)

        clock.advance(by: 1)
        let mark = hardware.calls.count
        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .running)
        XCTAssertNil(engine.startFailure)
        XCTAssertFalse(engine.isRetryScheduled)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.createIOProc(monitor), .startIOProc(monitor)])
        XCTAssertEqual(hardware.runningIOProcs, [monitor])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testHeadsetLosingAndRegainingItsOutputKeepsTheBroadcastOnSeirenFX() throws {
        let hardware = FakeAudioHardware(devices: [headset, fx, fxFeeder], clock: clock)
        hardware.defaultInputID = headset.id
        hardware.recorders = [recorder(on: fx.id)]
        let engine = makeEngine(on: hardware)
        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .running)
        seiren_dsp_publish(nil, 0)   // no EQ left over from another test
        // The headset's own output stays silent; Seiren FX gets the voice.
        XCTAssertEqual(try renderRoute(hardware), [[0], [0.5]])

        // The output goes and comes back under the same IDs and rate. The HAL
        // updates the running aggregate's layout, then reports the change.
        for (outputs, expected) in [(0, [[Float(0.5)]]), (1, [[0], [0.5]])] {
            let aggregate = try XCTUnwrap(hardware.aggregates.first)
            for index in hardware.devices.indices where [headset.id, aggregate].contains(hardware.devices[index].id) {
                hardware.devices[index].outputStreams = outputs + (hardware.devices[index].id == aggregate ? 1 : 0)
            }
            hardware.fireOutputStreamsChanged(on: headset.id)

            XCTAssertEqual(engine.state, .running)
            XCTAssertTrue(engine.isRoutingThroughFX)
            XCTAssertEqual(try renderRoute(hardware), expected, "\(outputs) headset outputs")
        }

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testAggregateThatSurvivesItsDestructionDoesNotBlockTheNextRoute() throws {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        let first = try XCTUnwrap(hardware.aggregates.first)

        hardware.aggregateDestroyResults = [kAudioHardwareUnspecifiedError]
        engine.setMode(.off)
        XCTAssertEqual(hardware.aggregates, [first])
        engine.setMode(.always)

        XCTAssertEqual(engine.state, .running)
        let second = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertEqual(hardware.aggregates, [second])
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(hardware.runningIOProcs, [IOProc(kind: .route, device: second)])
        engine.shutdown()
        XCTAssertTrue(hardware.aggregates.isEmpty)
    }

    func testAggregateThatKeepsSurvivingIsDestroyedByALaterRetry() throws {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        let first = try XCTUnwrap(hardware.aggregates.first)

        hardware.aggregateDestroyResults = Array(repeating: kAudioHardwareUnspecifiedError, count: 2)
        engine.setMode(.off)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareUnspecifiedError))
        XCTAssertEqual(hardware.aggregates, [first])

        clock.advance(by: 5)

        XCTAssertEqual(engine.state, .running)
        let second = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertEqual(hardware.aggregates, [second])
        XCTAssertEqual(hardware.runningIOProcs, [IOProc(kind: .route, device: second)])
        engine.shutdown()
        XCTAssertTrue(hardware.aggregates.isEmpty)
    }

    func testShutdownDestroysAnAggregateLeftBehind() {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        hardware.aggregateDestroyResults = [kAudioHardwareUnspecifiedError]
        engine.setMode(.off)

        engine.shutdown()

        XCTAssertTrue(hardware.aggregates.isEmpty)
    }

    func testAnAggregateIDThatIsGoneOrReusedIsNotDestroyedAgain() throws {
        // A coreaudiod restart removes the aggregate, and may give its ID away.
        for reused in [false, true] {
            let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
            let engine = makeEngine(on: hardware)
            engine.setMode(.always)
            let first = try XCTUnwrap(hardware.aggregates.first)
            hardware.aggregateDestroyResults = [kAudioHardwareBadObjectError]
            engine.setMode(.off)
            hardware.devices.removeAll { $0.id == first }
            if reused { hardware.devices.append(Device(id: first, uid: "another-device", name: "Speakers")) }
            let mark = hardware.calls.count

            engine.setMode(.always)

            XCTAssertEqual(engine.state, .running, "reused: \(reused)")
            engine.shutdown()
            XCTAssertFalse(hardware.calls[mark...].contains(.destroyAggregate(first)), "reused: \(reused)")
        }
    }

    // MARK: Seiren FX needs its visible microphone

    func testSeirenFXLosingItsVisibleMicrophoneClosesTheMiniUntilItReturns() throws {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertTrue(engine.isRoutingThroughFX)

        // Only the hidden feeder is left, so apps have no Seiren FX to record.
        unplug(fx, from: hardware)
        XCTAssertFalse(engine.fxAvailable)
        XCTAssertFalse(engine.isRoutingThroughFX)
        XCTAssertEqual(engine.state, .needsFX)
        XCTAssertTrue(hardware.runningIOProcs.isEmpty, "the microphone must close")

        plug(fx, into: hardware)
        XCTAssertTrue(engine.fxAvailable)
        XCTAssertEqual(engine.state, .running)
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertEqual(lastAggregateSubDevices(hardware), [mini.uid, fxFeeder.uid])
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testSeirenFXFeederArrivingBeforeItsMicrophoneStartsNothingUntilTheMicrophoneArrives() throws {
        let hardware = FakeAudioHardware(devices: [mini], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .needsFX)

        plug(fxFeeder, into: hardware)
        XCTAssertFalse(engine.fxAvailable)
        XCTAssertEqual(engine.state, .needsFX)
        XCTAssertEqual(lifecycleCalls(hardware), [])

        plug(fx, into: hardware)
        XCTAssertTrue(engine.fxAvailable)
        XCTAssertEqual(engine.state, .running)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)
        XCTAssertEqual(lifecycleCalls(hardware), [
            .createAggregate(aggregate, subDeviceUIDs: [mini.uid, fxFeeder.uid]),
            .createIOProc(route), .startIOProc(route),
        ])
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testSeirenWithHeadphonesMonitorsDirectlyWhileSeirenFXHasNoVisibleMicrophone() {
        let hardware = FakeAudioHardware(devices: [seiren, fxFeeder], clock: clock)
        let engine = makeEngine(on: hardware)
        let monitor = IOProc(kind: .monitor, device: seiren.id)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        XCTAssertFalse(engine.fxAvailable)
        XCTAssertFalse(engine.isRoutingThroughFX)
        XCTAssertNil(engine.fxRouteFailure)
        XCTAssertEqual(lifecycleCalls(hardware), [.createIOProc(monitor), .startIOProc(monitor)])

        plug(fx, into: hardware)
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertEqual(lastAggregateSubDevices(hardware), [seiren.uid, fxFeeder.uid])
        assertShutdownLeavesNothing(engine, hardware)
    }

    // MARK: A failed start across an unplug

    func testReplugDuringStartBackoffShowsTheFailureAndStartsAtTheOriginalDeadline() {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        hardware.recorders = [recorder(on: fx.id)]
        hardware.startResults = [-50]
        let engine = makeEngine(on: hardware)
        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .failed(-50))

        clock.advance(by: 1)
        unplug(mini, from: hardware)
        XCTAssertEqual(engine.state, .noDevice)
        let mark = hardware.calls.count
        plug(mini, into: hardware)
        XCTAssertEqual(engine.state, .failed(-50), "the same mic is back and its start still fails")
        XCTAssertTrue(engine.isRetryScheduled)

        clock.advance(by: 3.9)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [], "no start before the backoff ends")
        XCTAssertEqual(engine.state, .failed(-50))
        clock.advance(by: 0.1)
        XCTAssertEqual(engine.state, .running)
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testRetryNowAfterAReplugDuringStartBackoffStartsAtOnce() {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        hardware.recorders = [recorder(on: fx.id)]
        hardware.startResults = [-50]
        let engine = makeEngine(on: hardware)
        engine.setMode(.auto)
        unplug(mini, from: hardware)
        plug(mini, into: hardware)
        XCTAssertEqual(engine.state, .failed(-50))

        engine.retryNow()
        XCTAssertEqual(engine.state, .running)
        XCTAssertFalse(engine.isRetryScheduled)
        assertShutdownLeavesNothing(engine, hardware)
    }

    // MARK: A sample-rate listener that could not be installed

    func testRouteCheckFindsARateChangeTheMissingListenerWouldHaveReported() throws {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        hardware.refusesListener = { if case .sampleRate = $0 { true } else { false } }
        let engine = makeEngine(on: hardware)
        defer { engine.setNoiseSuppression(.off) }
        engine.setNoiseSuppression(.studio)
        engine.setMode(.always)
        XCTAssertTrue(engine.studioAvailable)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let route = IOProc(kind: .route, device: aggregate)
        let index = try XCTUnwrap(hardware.devices.firstIndex { $0.id == aggregate })

        hardware.devices[index].sampleRate = 44100
        hardware.fireSampleRateChanged(on: aggregate)
        XCTAssertEqual(engine.routeDiagnostics.sampleRate, 48000, "no listener heard the change")
        let mark = hardware.calls.count
        clock.advance(by: 2)
        XCTAssertEqual(engine.routeDiagnostics.sampleRate, 44100)
        XCTAssertFalse(engine.studioAvailable, "Studio cannot run at 44.1 kHz")
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.stopIOProc(route), .startIOProc(route)])
        XCTAssertEqual(engine.state, .running)

        // Once the listener installs, it handles the next change with no wait.
        hardware.refusesListener = { _ in false }
        clock.advance(by: 2)
        XCTAssertTrue(hardware.listenedProperties.contains(.sampleRate(aggregate)))
        hardware.devices[index].sampleRate = 48000
        hardware.fireSampleRateChanged(on: aggregate)
        XCTAssertEqual(engine.routeDiagnostics.sampleRate, 48000)
        XCTAssertTrue(engine.studioAvailable)
        assertShutdownLeavesNothing(engine, hardware)
    }

    // MARK: A listed microphone that is not ready yet

    func testAlwaysStartsAListedSeirenOnceItIsReadyWithNoDeviceEvent() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        hardware.deadDevices = [seiren.id]
        let engine = makeEngine(on: hardware)
        let monitor = IOProc(kind: .monitor, device: seiren.id)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .noDevice)
        XCTAssertEqual(lifecycleCalls(hardware), [])

        hardware.deadDevices = []
        clock.advance(by: 1.5)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(hardware.runningIOProcs, [monitor])
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testReadinessRecheckStopsOnceTheUnreadySeirenIsUnpluggedOrModeIsOff() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        hardware.deadDevices = [seiren.id]
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(clock.pendingTimerCount, 1, "the readiness recheck")

        unplug(seiren, from: hardware)
        XCTAssertEqual(clock.pendingTimerCount, 0)
        plug(seiren, into: hardware)
        XCTAssertEqual(clock.pendingTimerCount, 1)
        engine.setMode(.off)
        XCTAssertEqual(clock.pendingTimerCount, 0)
        engine.setMode(.always)
        engine.shutdown()
        XCTAssertEqual(clock.pendingTimerCount, 0)
        XCTAssertEqual(lifecycleCalls(hardware), [])
    }

    // MARK: EQ across engines

    func testANewEngineBroadcastsFlatAfterAnEarlierEngineUsedAnEQPreset() throws {
        let hardware = FakeAudioHardware(devices: [mini, fx, fxFeeder], clock: clock)
        let earlier = makeEngine(on: hardware)
        earlier.setEQPreset(.broadcast)
        earlier.setEQEnabled(true)
        earlier.setMode(.always)
        XCTAssertNotEqual(try renderRoute(hardware), [[0.5]], "the earlier engine's EQ shapes the broadcast")
        earlier.shutdown()
        clock.advance(by: 0)

        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertFalse(engine.eqEnabled)
        XCTAssertEqual(try renderRoute(hardware), [[0.5]], "a new engine's EQ is off, so the voice passes untouched")
        assertShutdownLeavesNothing(engine, hardware)
    }

    // MARK: Buffer size when the microphone is the Mac's output

    func testFXRouteRequestsALargerBufferOnlyWhenTheSeirenIsTheDefaultOutput() throws {
        for (defaultOutput, frames) in [(seiren.id, 512), (headset.id, 128), (nil, 128)] as [(AudioObjectID?, UInt32)] {
            let hardware = fxHardware(defaultOutput: defaultOutput)
            let engine = makeEngine(on: hardware)

            engine.setMode(.always)
            XCTAssertTrue(engine.isRoutingThroughFX)
            let aggregate = try XCTUnwrap(hardware.aggregates.first)
            XCTAssertEqual(bufferSizeCalls(hardware), [.setBufferFrameSize(device: aggregate, frames: frames)],
                           "default output \(String(describing: defaultOutput))")

            assertShutdownLeavesNothing(engine, hardware)
        }
    }

    func testDirectMonitoringRequestsALargerBufferOnlyWhenTheSeirenIsTheDefaultOutput() {
        for (defaultOutput, frames) in [(seiren.id, 512), (headset.id, 128), (nil, 128)] as [(AudioObjectID?, UInt32)] {
            let hardware = directHardware(defaultOutput: defaultOutput)
            let engine = makeEngine(on: hardware)

            engine.setMode(.always)
            XCTAssertEqual(hardware.runningIOProcs, [IOProc(kind: .monitor, device: seiren.id)])
            XCTAssertEqual(bufferSizeCalls(hardware), [.setBufferFrameSize(device: seiren.id, frames: frames)],
                           "default output \(String(describing: defaultOutput))")

            assertShutdownLeavesNothing(engine, hardware)
        }
    }

    func testDefaultOutputMovingToTheSeirenAndBackResizesTheRunningRouteWithoutARestart() throws {
        for hardware in [fxHardware(defaultOutput: headset.id), directHardware(defaultOutput: headset.id)] {
            let engine = makeEngine(on: hardware)
            engine.setMode(.always)
            let device = hardware.aggregates.first ?? seiren.id

            var mark = hardware.calls.count
            changeDefaultOutput(to: seiren.id, on: hardware)
            XCTAssertEqual(Array(hardware.calls[mark...]), [.setBufferFrameSize(device: device, frames: 512)])

            mark = hardware.calls.count
            changeDefaultOutput(to: headset.id, on: hardware)
            XCTAssertEqual(Array(hardware.calls[mark...]), [.setBufferFrameSize(device: device, frames: 128)])
            XCTAssertEqual(engine.state, .running)

            assertShutdownLeavesNothing(engine, hardware)
        }
    }

    func testDefaultOutputMovingBetweenOtherDevicesLeavesTheBufferSizeAlone() {
        let hardware = fxHardware(defaultOutput: headset.id)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)

        let mark = hardware.calls.count
        changeDefaultOutput(to: speakers.id, on: hardware)
        XCTAssertEqual(Array(hardware.calls[mark...]), [])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testFailedBufferSizeChangeKeepsTheRouteRunningAndIsLogged() throws {
        let hardware = fxHardware(defaultOutput: headset.id)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let status = kAudioHardwareUnsupportedOperationError
        hardware.bufferFrameSizeResults = [status]

        let mark = hardware.calls.count
        let marker = logMarker()
        changeDefaultOutput(to: seiren.id, on: hardware)
        XCTAssertEqual(Array(hardware.calls[mark...]), [.setBufferFrameSize(device: aggregate, frames: 512)])
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(hardware.runningIOProcs, [IOProc(kind: .route, device: aggregate)])
        XCTAssertEqual(routeLogEntries(since: marker).filter { $0.contains("status=\(status)") }.count, 1)

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testDefaultOutputChangeWithNoRouteRunningAppliesToTheNextStart() throws {
        let hardware = fxHardware(defaultOutput: headset.id)
        let engine = makeEngine(on: hardware)

        changeDefaultOutput(to: seiren.id, on: hardware)
        XCTAssertEqual(hardware.calls, [])

        engine.setMode(.always)
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertEqual(bufferSizeCalls(hardware), [.setBufferFrameSize(device: aggregate, frames: 512)])

        // The same after a route has run and stopped.
        engine.setMode(.off)
        let mark = hardware.calls.count
        changeDefaultOutput(to: headset.id, on: hardware)
        XCTAssertEqual(Array(hardware.calls[mark...]), [])

        engine.setMode(.always)
        let nextAggregate = try XCTUnwrap(hardware.aggregates.first)
        XCTAssertEqual(bufferSizeCalls(hardware, since: mark),
                       [.setBufferFrameSize(device: nextAggregate, frames: 128)])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testPreferredBufferFramesOverrideTheDefaultOutputRule() {
        for makeHardware in [fxHardware, directHardware] {
            for defaultOutput in [seiren.id, headset.id, nil] {
                let hardware = makeHardware(defaultOutput)
                let engine = makeEngine(on: hardware, preferredBufferFrames: 256)
                changeDefaultOutput(to: speakers.id, on: hardware)
                changeDefaultOutput(to: defaultOutput, on: hardware)
                XCTAssertEqual(hardware.calls, [])

                engine.setMode(.always)
                let device = hardware.aggregates.first ?? seiren.id
                for newDefault in [seiren.id, headset.id, speakers.id] {
                    changeDefaultOutput(to: newDefault, on: hardware)
                }
                XCTAssertEqual(engine.state, .running)
                XCTAssertEqual(bufferSizeCalls(hardware), [.setBufferFrameSize(device: device, frames: 256)])

                assertShutdownLeavesNothing(engine, hardware)
            }
        }
    }

    func testEachBufferSizeRequestIsLoggedOnce() {
        for hardware in [fxHardware(defaultOutput: seiren.id), directHardware(defaultOutput: seiren.id)] {
            let engine = makeEngine(on: hardware)
            let marker = logMarker()

            engine.setMode(.always)
            changeDefaultOutput(to: headset.id, on: hardware)
            changeDefaultOutput(to: speakers.id, on: hardware)
            changeDefaultOutput(to: seiren.id, on: hardware)

            let entries = routeLogEntries(since: marker).filter { $0.hasPrefix("buffer frames=") }
            XCTAssertEqual(entries, ["buffer frames=512 (the microphone is the default output)",
                                     "buffer frames=128",
                                     "buffer frames=512 (the microphone is the default output)"])
            assertShutdownLeavesNothing(engine, hardware)
        }
    }

    // MARK: The microphone's own monitoring

    func testMonitoringTurnsTheMicrophonesOwnMonitoringOffOnceAndStoppingTurnsItBackOn() throws {
        for devices in [[seirenPlayingThrough], [seirenPlayingThrough, fx, fxFeeder]] {
            let hardware = FakeAudioHardware(devices: devices, clock: clock)
            let settings = Settings(try makeDefaults())
            var notesAtWrite: [[String]] = []
            hardware.onSetPlayThrough = { notesAtWrite.append(settings.playThroughToRestore) }
            let engine = makeEngine(on: hardware, settings: settings)
            XCTAssertEqual(playThroughCalls(hardware), [], "an idle engine leaves the microphone alone")

            engine.setMode(.always)
            XCTAssertEqual(engine.state, .running)
            XCTAssertEqual(engine.isRoutingThroughFX, devices.count > 1)
            hardware.fireDevicesChanged()
            engine.recheckMicrophoneAccess()
            clock.advance(by: 10)
            XCTAssertEqual(playThroughCalls(hardware), [.setPlayThrough(device: seiren.id, on: false)])
            XCTAssertEqual(notesAtWrite, [[seiren.uid]], "the note must be saved before the hardware changes")

            engine.setMode(.off)
            XCTAssertEqual(playThroughCalls(hardware), [.setPlayThrough(device: seiren.id, on: false),
                                                        .setPlayThrough(device: seiren.id, on: true)])
            XCTAssertEqual(settings.playThroughToRestore, [])

            assertShutdownLeavesNothing(engine, hardware)
            XCTAssertEqual(playThroughCalls(hardware).count, 2, "nothing is left to turn back on")
        }
    }

    func testShutdownTurnsTheMicrophonesOwnMonitoringBackOn() throws {
        let hardware = FakeAudioHardware(devices: [seirenPlayingThrough], clock: clock)
        let settings = Settings(try makeDefaults())
        let engine = makeEngine(on: hardware, settings: settings)
        engine.setMode(.always)

        assertShutdownLeavesNothing(engine, hardware)
        XCTAssertEqual(playThroughCalls(hardware), [.setPlayThrough(device: seiren.id, on: false),
                                                    .setPlayThrough(device: seiren.id, on: true)])
        XCTAssertEqual(settings.playThroughToRestore, [])
    }

    func testNewEngineAfterAnUncleanStopTurnsTheMicrophonesOwnMonitoringBackOn() throws {
        let defaults = try makeDefaults()
        let hardware = FakeAudioHardware(devices: [seirenPlayingThrough], clock: clock)
        makeEngine(on: hardware, settings: Settings(defaults)).setMode(.always)
        XCTAssertEqual(hardware.devices.map(\.playThrough), [false])

        // The process ended without a shutdown: the microphone stays as it was
        // and only the saved settings reach the next launch.
        let nextLaunch = FakeAudioHardware(devices: hardware.devices, clock: clock)
        let engine = makeEngine(on: nextLaunch, settings: Settings(defaults))
        XCTAssertEqual(engine.state, .stopped)
        XCTAssertEqual(playThroughCalls(nextLaunch), [.setPlayThrough(device: seiren.id, on: true)])
        XCTAssertEqual(Settings(defaults).playThroughToRestore, [])
        engine.shutdown()
        XCTAssertEqual(playThroughCalls(nextLaunch).count, 1)
    }

    func testMicrophoneWithoutItsOwnMonitoringOnIsNeverWritten() throws {
        for playThrough in [nil, false] as [Bool?] {
            var device = seiren
            device.playThrough = playThrough
            let hardware = FakeAudioHardware(devices: [device], clock: clock)
            let settings = Settings(try makeDefaults())
            let engine = makeEngine(on: hardware, settings: settings)
            engine.setMode(.always)
            XCTAssertEqual(engine.state, .running)
            XCTAssertEqual(settings.playThroughToRestore, [])
            engine.setMode(.off)
            engine.setMode(.always)
            assertShutdownLeavesNothing(engine, hardware)
            XCTAssertEqual(playThroughCalls(hardware), [])
        }
    }

    func testMonitorLevelCrossingZeroTurnsTheMicrophonesOwnMonitoringOffAndBackOn() throws {
        for devices in [[seirenPlayingThrough], [seirenPlayingThrough, fx, fxFeeder]] {
            let hardware = FakeAudioHardware(devices: devices, clock: clock)
            let settings = Settings(try makeDefaults())
            let engine = makeEngine(on: hardware, settings: settings)
            engine.level = 0

            engine.setMode(.always)
            XCTAssertEqual(engine.state, .running)
            clock.advance(by: 10)
            XCTAssertEqual(playThroughCalls(hardware), [], "a monitor at level 0 leaves the microphone alone")
            XCTAssertEqual(settings.playThroughToRestore, [])

            engine.level = 0.2
            XCTAssertEqual(playThroughCalls(hardware), [.setPlayThrough(device: seiren.id, on: false)])
            XCTAssertEqual(settings.playThroughToRestore, [seiren.uid])

            for step: Float in [0.3, 0.6, 1, 0.05] { engine.level = step }
            clock.advance(by: 10)
            XCTAssertEqual(playThroughCalls(hardware).count, 1, "steps above 0 write nothing")

            engine.level = 0
            XCTAssertEqual(playThroughCalls(hardware), [.setPlayThrough(device: seiren.id, on: false),
                                                        .setPlayThrough(device: seiren.id, on: true)])
            XCTAssertEqual(settings.playThroughToRestore, [])
            clock.advance(by: 10)
            XCTAssertEqual(playThroughCalls(hardware).count, 2)

            assertShutdownLeavesNothing(engine, hardware)
            XCTAssertEqual(playThroughCalls(hardware).count, 2)
            XCTAssertEqual(hardware.devices.first { $0.id == seiren.id }?.playThrough, true)
        }
    }

    func testMonitorLevelChangesNeverWriteAMicrophoneWhoseOwnMonitoringTheUserTurnedOff() throws {
        var device = seiren
        device.playThrough = false
        let hardware = FakeAudioHardware(devices: [device], clock: clock)
        let settings = Settings(try makeDefaults())
        let engine = makeEngine(on: hardware, settings: settings)
        engine.level = 0
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)

        for step: Float in [0.4, 0.8, 0, 0.5, 0] { engine.level = step }
        clock.advance(by: 10)
        assertShutdownLeavesNothing(engine, hardware)
        XCTAssertEqual(playThroughCalls(hardware), [])
        XCTAssertEqual(settings.playThroughToRestore, [])
        XCTAssertEqual(hardware.devices.map(\.playThrough), [false])
    }

    func testMicrophoneTheEngineOnlySendsToSeirenFXKeepsItsOwnMonitoring() throws {
        var otherMic = headset
        otherMic.playThrough = true
        var jackless = mini
        jackless.playThrough = true
        for device in [otherMic, jackless] {
            let hardware = FakeAudioHardware(devices: [device, fx, fxFeeder], clock: clock)
            hardware.recorders = [recorder(on: fx.id)]
            let engine = makeEngine(on: hardware, settings: Settings(try makeDefaults()))
            engine.setInputPreference(.device(uid: device.uid))
            engine.setMode(.always)
            XCTAssertEqual(engine.state, .running)
            XCTAssertTrue(engine.isRoutingThroughFX)
            assertShutdownLeavesNothing(engine, hardware)
            XCTAssertEqual(playThroughCalls(hardware), [], device.name)
        }
    }

    func testMicrophoneUnpluggedWhileMonitoredGetsItsOwnMonitoringBackWhenItReturns() throws {
        let hardware = FakeAudioHardware(devices: [seirenPlayingThrough], clock: clock)
        let settings = Settings(try makeDefaults())
        let engine = makeEngine(on: hardware, settings: settings)
        engine.setMode(.always)
        let unplugged = try XCTUnwrap(hardware.devices.first)
        XCTAssertEqual(unplugged.playThrough, false)

        unplug(unplugged, from: hardware)
        engine.setMode(.off)
        XCTAssertEqual(settings.playThroughToRestore, [seiren.uid])

        plug(unplugged, into: hardware)
        XCTAssertEqual(playThroughCalls(hardware), [.setPlayThrough(device: seiren.id, on: false),
                                                    .setPlayThrough(device: seiren.id, on: true)])
        XCTAssertEqual(settings.playThroughToRestore, [])
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testMicrophonesOwnMonitoringStaysOffWhileTheRouteMovesToSeirenFX() throws {
        let hardware = FakeAudioHardware(devices: [seirenPlayingThrough], clock: clock)
        let engine = makeEngine(on: hardware, settings: Settings(try makeDefaults()))
        engine.setMode(.always)
        XCTAssertFalse(engine.isRoutingThroughFX)

        hardware.devices += [fx, fxFeeder]
        hardware.fireDevicesChanged()
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertEqual(playThroughCalls(hardware), [.setPlayThrough(device: seiren.id, on: false)])
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testStalledRouteTurnsTheMicrophonesOwnMonitoringBackOnUntilItRestarts() throws {
        let hardware = FakeAudioHardware(devices: [seirenPlayingThrough], clock: clock)
        let engine = makeEngine(on: hardware, settings: Settings(try makeDefaults()))
        engine.setMode(.always)

        hardware.routeCallbacksFrozen = true
        clock.advance(by: 6)
        XCTAssertEqual(engine.state, .failed(kAudioHardwareNotRunningError))
        XCTAssertEqual(playThroughCalls(hardware), [.setPlayThrough(device: seiren.id, on: false),
                                                    .setPlayThrough(device: seiren.id, on: true)])

        hardware.routeCallbacksFrozen = false
        engine.retryNow()
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(playThroughCalls(hardware).last, .setPlayThrough(device: seiren.id, on: false))
        assertShutdownLeavesNothing(engine, hardware)
        XCTAssertEqual(hardware.devices.map(\.playThrough), [true])
    }

    func testFailureToTurnTheMicrophonesOwnMonitoringBackOnIsRetriedAndLoggedOnce() throws {
        let hardware = FakeAudioHardware(devices: [seirenPlayingThrough, fx, fxFeeder], clock: clock)
        hardware.recorders = [recorder(on: fx.id)]
        let settings = Settings(try makeDefaults())
        let engine = makeEngine(on: hardware, settings: settings)
        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .running)

        // The call ends, and the microphone refuses the change at first.
        let marker = logMarker()
        let refused = kAudioHardwareUnspecifiedError
        hardware.playThroughResults = [refused, refused, refused]
        hardware.recorders = []
        hardware.fireRunningStateChanged(on: fx.id)
        clock.advance(by: 3)
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertEqual(settings.playThroughToRestore, [seiren.uid])

        clock.advance(by: 6)
        XCTAssertEqual(hardware.devices.first { $0.id == seiren.id }?.playThrough, true)
        XCTAssertEqual(settings.playThroughToRestore, [])
        let entries = routeLogEntries(since: marker).filter { $0.contains("own monitoring") }
        XCTAssertEqual(entries, [
            "microphone's own monitoring could not be turned back on status=\(refused) uid=<private>",
            "microphone's own monitoring turned back on uid=<private>",
        ])
        assertShutdownLeavesNothing(engine, hardware)
    }

    func testEngineWithoutSettingsLeavesTheMicrophonesOwnMonitoringAlone() {
        let hardware = FakeAudioHardware(devices: [seirenPlayingThrough], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.always)
        XCTAssertEqual(engine.state, .running)
        assertShutdownLeavesNothing(engine, hardware)
        XCTAssertEqual(playThroughCalls(hardware), [], "with nowhere to note the change, a crash could not be undone")
    }

    // MARK: Auto listens to the Seiren itself

    func testAppRecordingTheSeirenStartsAutoWithoutWaitingForThePoll() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        let engine = makeEngine(on: hardware)
        let monitor = IOProc(kind: .monitor, device: seiren.id)
        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .waiting)

        let before = clock.uptime
        hardware.recorders = [recorder(on: seiren.id)]
        hardware.fireRunningStateChanged(on: seiren.id)
        XCTAssertEqual(clock.uptime, before)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(hardware.runningIOProcs, [monitor])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testAppOpeningTheSeirenWhileAutoStartsListeningIsFoundAtOnce() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        let engine = makeEngine(on: hardware)
        // The app opens the microphone just before the listener is in place,
        // so no event reports it.
        let opened = recorder(on: seiren.id)
        hardware.refusesListener = { [seiren] property in
            if property == .isRunningSomewhere(seiren.id) { hardware.recorders = [opened] }
            return false
        }

        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .running)

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testRunningStateEventsOfTheEnginesOwnStartAndStopStartAndStopNothing() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        let engine = makeEngine(on: hardware)
        let monitor = IOProc(kind: .monitor, device: seiren.id)
        engine.setMode(.auto)

        hardware.recorders = [recorder(on: seiren.id)]
        hardware.fireRunningStateChanged(on: seiren.id)
        // The engine's own start.
        hardware.fireRunningStateChanged(on: seiren.id)
        XCTAssertEqual(engine.state, .running)
        XCTAssertEqual(lifecycleCalls(hardware), [.createIOProc(monitor), .startIOProc(monitor)])

        // The poll finds the end of the call, because the engine keeps the
        // device running and so no event reports it.
        hardware.recorders = []
        clock.advance(by: 5)
        XCTAssertEqual(engine.state, .waiting)
        // The engine's own stop.
        hardware.fireRunningStateChanged(on: seiren.id)
        XCTAssertEqual(engine.state, .waiting)
        XCTAssertEqual(lifecycleCalls(hardware), [.createIOProc(monitor), .startIOProc(monitor),
                                                  .stopIOProc(monitor), .destroyIOProc(monitor)])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testListenerOnTheSeirenIsThereOnlyWhileAutoUsesThatSeiren() {
        let hardware = FakeAudioHardware(devices: [mini, headset, fx, fxFeeder], clock: clock)
        hardware.recorders = [recorder(on: fx.id)]
        let engine = makeEngine(on: hardware)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id])

        engine.setMode(.auto)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id, mini.id])
        engine.setMode(.always)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id])
        engine.setMode(.auto)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id, mini.id])
        engine.setMode(.off)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id])
        engine.setMode(.auto)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id, mini.id])

        engine.setInputPreference(.device(uid: headset.uid))
        XCTAssertEqual(engine.activeSource, input(headset, isSeiren: false))
        XCTAssertEqual(runningStateListeners(hardware), [fx.id])
        engine.setInputPreference(.automatic)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id, mini.id])

        unplug(mini, from: hardware)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id])
        plug(mini, into: hardware)
        XCTAssertEqual(engine.activeSource, input(mini, isSeiren: true))
        XCTAssertEqual(runningStateListeners(hardware), [fx.id, mini.id])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testRunningStateEventsDoNotRetryAFailedStandbyStart() {
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder], clock: clock)
        hardware.startResults = Array(repeating: kAudioHardwareNotRunningError, count: 20)
        let engine = makeEngine(on: hardware)
        let standby = IOProc(kind: .standby, device: seiren.id)
        engine.setMode(.auto)
        XCTAssertFalse(engine.isStandbyRunning)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id])
        for _ in 0..<10 { hardware.fireRunningStateChanged(on: seiren.id) }
        XCTAssertEqual(hardware.calls.filter { $0 == .startIOProc(standby) }.count, 1,
                       "only the poll may try standby again")

        engine.setStandbyAllowed(false)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id, seiren.id])
        engine.setStandbyAllowed(true)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testSeirenFXAndStreamMixAreListenedToInEveryMode() {
        let streamMix = Device(id: 22, uid: MonitorEngine.streamMixDeviceUID, name: "Seiren Stream Mix",
                               inputStreams: 1)
        let hardware = FakeAudioHardware(devices: [seiren, fx, fxFeeder, streamMix], clock: clock)
        let engine = makeEngine(on: hardware)
        for mode in [MonitorEngine.Mode.auto, .always, .off] {
            engine.setMode(mode)
            XCTAssertEqual(runningStateListeners(hardware), [fx.id, streamMix.id], "\(mode)")
        }

        engine.setMode(.auto)
        unplug(seiren, from: hardware)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id, streamMix.id], "no microphone")
        unplug(streamMix, from: hardware)
        XCTAssertEqual(runningStateListeners(hardware), [fx.id])

        assertShutdownLeavesNothing(engine, hardware)
    }

    func testShutdownRemovesTheListenerOnTheSeiren() {
        let hardware = FakeAudioHardware(devices: [seiren], clock: clock)
        let engine = makeEngine(on: hardware)
        engine.setMode(.auto)
        XCTAssertEqual(runningStateListeners(hardware), [seiren.id])

        engine.shutdown()
        XCTAssertEqual(hardware.listenedProperties, [])
        hardware.recorders = [recorder(on: seiren.id)]
        hardware.fireRunningStateChanged(on: seiren.id)
        XCTAssertEqual(engine.state, .stopped)
        XCTAssertEqual(hardware.calls, [])
    }

    // MARK: Helpers

    /// A Seiren that plays the user's voice back by itself, as the V2 X does by default.
    private var seirenPlayingThrough: Device {
        var device = seiren
        device.playThrough = true
        return device
    }

    private func playThroughCalls(_ hardware: FakeAudioHardware) -> [Call] {
        hardware.calls.filter {
            if case .setPlayThrough = $0 { true } else { false }
        }
    }

    /// Settings stored in the test's own temporary directory; see `SettingsTests`.
    private func makeDefaults() throws -> UserDefaults {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeirenKitTests.MonitorEngineScenarioTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suiteName = directory.appendingPathComponent("defaults").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try FileManager.default.removeItem(at: directory)
        }
        return defaults
    }

    /// Runs the route IOProc on one buffer of 0.5, with one output buffer per
    /// stream of the running aggregate, and returns what it wrote to each.
    private func renderRoute(_ hardware: FakeAudioHardware) throws -> [[Float]] {
        let aggregate = try XCTUnwrap(hardware.aggregates.first)
        let count = hardware.streamCount(aggregate, scope: kAudioObjectPropertyScopeOutput)
        var source: [Float] = [0.5]
        var written = [UnsafeMutablePointer<Float>]()
        let input = AudioBufferList.allocate(maximumBuffers: 1)
        let output = AudioBufferList.allocate(maximumBuffers: count)
        defer {
            written.forEach { $0.deallocate() }
            free(input.unsafeMutablePointer)
            free(output.unsafeMutablePointer)
        }
        let size = UInt32(MemoryLayout<Float>.size)
        return source.withUnsafeMutableBufferPointer { samples in
            input[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: size, mData: samples.baseAddress)
            for index in 0..<count {
                written.append(.allocate(capacity: 1))
                written[index].initialize(to: -1)
                output[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: size, mData: written[index])
            }
            var time = AudioTimeStamp()
            XCTAssertEqual(routeIOProc(0, &time, input.unsafePointer, &time,
                                       output.unsafeMutablePointer, &time, nil), noErr)
            return written.map { [$0.pointee] }
        }
    }

    /// Entering Auto and the ten Auto polls after it each try standby once.
    private static let failingStandbyAttempts = 11

    /// Enters Auto on `hardware`, scripted so that the first
    /// `failingStandbyAttempts` standby attempts fail with `status` and make
    /// the calls in `attempt`. Each attempt must leave no standby IOProc,
    /// only the first may be logged, and the next poll must start standby.
    private func assertFailingStandbyStartsAreLoggedOnceAndRetried(
        on hardware: FakeAudioHardware, status: OSStatus, attempt: [Call],
        file: StaticString = #filePath, line: UInt = #line) {
        let engine = makeEngine(on: hardware)
        let standby = IOProc(kind: .standby, device: seiren.id)
        let marker = logMarker()

        engine.setMode(.auto)
        XCTAssertEqual(engine.state, .waiting, file: file, line: line)
        XCTAssertFalse(engine.isStandbyRunning, file: file, line: line)
        XCTAssertEqual(standbyCalls(hardware), attempt, file: file, line: line)
        XCTAssertTrue(hardware.ioProcs.isEmpty, "IOProcs left: \(hardware.ioProcs)", file: file, line: line)
        let entries = standbyLogEntries(since: marker)
        XCTAssertEqual(entries.count, 1, "\(entries)", file: file, line: line)
        XCTAssertTrue(entries.first?.contains("status=\(status)") == true, "\(entries)", file: file, line: line)

        clock.advance(by: 15)
        XCTAssertFalse(engine.isStandbyRunning, file: file, line: line)
        XCTAssertEqual(standbyCalls(hardware),
                       Array(repeating: attempt, count: Self.failingStandbyAttempts).flatMap { $0 },
                       "each Auto poll tries standby once", file: file, line: line)
        XCTAssertTrue(hardware.ioProcs.isEmpty, "IOProcs left: \(hardware.ioProcs)", file: file, line: line)
        XCTAssertEqual(standbyLogEntries(since: marker), entries, "the same failure is logged once",
                       file: file, line: line)

        let mark = hardware.calls.count
        clock.advance(by: 1.5)
        XCTAssertTrue(engine.isStandbyRunning, file: file, line: line)
        XCTAssertEqual(lifecycleCalls(hardware, since: mark), [.createIOProc(standby), .startIOProc(standby)],
                       file: file, line: line)
        XCTAssertEqual(hardware.runningIOProcs, [standby], file: file, line: line)

        assertShutdownLeavesNothing(engine, hardware, file: file, line: line)
    }

    private func assertLoggedIOProcFailure(_ status: OSStatus, category: EventLog.Category, since marker: String,
                                           file: StaticString = #filePath, line: UInt = #line) {
        let entries = EventLog.shared.recent.reversed().prefix { $0.message != marker }
        XCTAssertTrue(entries.contains { $0.category == category && $0.message.contains("create IOProc status=\(status)") },
                      "missing IOProc creation error \(status)", file: file, line: line)
    }

    /// Logs a unique entry, so a test reads only the entries logged after it.
    private func logMarker() -> String {
        let marker = "scenario \(UUID().uuidString)"
        EventLog.shared.log(category: .system, message: "\(marker)")
        return marker
    }

    private func standbyLogEntries(since marker: String) -> [String] {
        let recent = EventLog.shared.recent
        let start = recent.lastIndex { $0.message == marker } ?? recent.startIndex
        return recent[start...].filter { $0.category == .standby }.map(\.message)
    }

    private func stallLogEntries(since marker: String) -> [String] {
        routeLogEntries(since: marker).filter { $0.hasPrefix("route stalled") }
    }

    private func routeLogEntries(since marker: String) -> [String] {
        let recent = EventLog.shared.recent
        let start = recent.lastIndex { $0.message == marker } ?? recent.startIndex
        return recent[start...].filter { $0.category == .route }.map(\.message)
    }

    private func makeEngine(on hardware: FakeAudioHardware,
                            preferredBufferFrames: UInt32? = nil,
                            microphoneAccess: (@MainActor () -> MonitorEngine.MicrophoneAccess)? = nil,
                            settings: Settings? = nil)
        -> MonitorEngine {
        MonitorEngine(preferredBufferFrames: preferredBufferFrames, microphoneAccess: microphoneAccess,
                      settings: settings, hardware: hardware, clock: clock)
    }

    private func fxHardware(defaultOutput: AudioObjectID?) -> FakeAudioHardware {
        let hardware = FakeAudioHardware(devices: [seiren, headset, speakers, fx, fxFeeder], clock: clock)
        hardware.defaultOutputID = defaultOutput
        return hardware
    }

    private func directHardware(defaultOutput: AudioObjectID?) -> FakeAudioHardware {
        let hardware = FakeAudioHardware(devices: [seiren, headset, speakers], clock: clock)
        hardware.defaultOutputID = defaultOutput
        return hardware
    }

    private func changeDefaultOutput(to device: AudioObjectID?, on hardware: FakeAudioHardware) {
        hardware.defaultOutputID = device
        hardware.fireDefaultOutputChanged()
    }

    @MainActor
    private final class AccessStub {
        var value: MonitorEngine.MicrophoneAccess
        init(_ value: MonitorEngine.MicrophoneAccess) { self.value = value }
    }

    private func input(_ device: Device, isSeiren: Bool) -> InputDevice {
        InputDevice(uid: device.uid, name: device.name, isSeiren: isSeiren)
    }

    private func recorder(on device: AudioObjectID) -> AudioDevices.RecordingProcess {
        AudioDevices.RecordingProcess(pid: 4242, bundleID: "us.zoom.xos", objectID: 900, inputDeviceIDs: [device])
    }

    /// The devices whose running state the engine listens to.
    private func runningStateListeners(_ hardware: FakeAudioHardware) -> Set<AudioObjectID> {
        Set(hardware.listenedProperties.compactMap {
            if case .isRunningSomewhere(let device) = $0 { device } else { nil }
        })
    }

    private func unplug(_ device: Device, from hardware: FakeAudioHardware) {
        hardware.devices.removeAll { $0.uid == device.uid }
        hardware.fireDevicesChanged()
    }

    private func plug(_ device: Device, into hardware: FakeAudioHardware) {
        hardware.devices.append(device)
        hardware.fireDevicesChanged()
    }

    /// The calls that open, close, start or stop something, after the first
    /// `index` calls. Buffer sizes and stream usage are left out.
    private func lifecycleCalls(_ hardware: FakeAudioHardware, since index: Int = 0) -> [Call] {
        hardware.calls[index...].filter {
            switch $0 {
            case .setBufferFrameSize, .setStreamUsage: false
            default: true
            }
        }
    }

    private func bufferSizeCalls(_ hardware: FakeAudioHardware, since index: Int = 0) -> [Call] {
        hardware.calls[index...].filter {
            if case .setBufferFrameSize = $0 { true } else { false }
        }
    }

    /// The calls on the standby IOProc, stream usage included.
    private func standbyCalls(_ hardware: FakeAudioHardware) -> [Call] {
        hardware.calls.filter(\.involvesStandby)
    }

    private func lastAggregateSubDevices(_ hardware: FakeAudioHardware) -> [String]? {
        for call in hardware.calls.reversed() {
            if case .createAggregate(_, let subDeviceUIDs) = call { return subDeviceUIDs }
        }
        return nil
    }

    /// Shuts the engine down and checks that every IOProc, aggregate and
    /// listener it made is gone, and that each create was matched by one destroy.
    private func assertShutdownLeavesNothing(_ engine: MonitorEngine, _ hardware: FakeAudioHardware,
                                             file: StaticString = #filePath, line: UInt = #line) {
        engine.shutdown()
        // Deliver the events the shutdown queued; the engine must not act on them.
        let shutdownCalls = hardware.calls.count
        clock.advance(by: 0)
        XCTAssertEqual(lifecycleCalls(hardware, since: shutdownCalls), [], file: file, line: line)
        XCTAssertEqual(engine.state, .stopped, file: file, line: line)
        XCTAssertNil(engine.activeSource, file: file, line: line)
        XCTAssertTrue(hardware.ioProcs.isEmpty, "IOProcs left: \(hardware.ioProcs)", file: file, line: line)
        XCTAssertTrue(hardware.runningIOProcs.isEmpty, file: file, line: line)
        XCTAssertTrue(hardware.aggregates.isEmpty, "aggregates left: \(hardware.aggregates)", file: file, line: line)
        XCTAssertTrue(hardware.listenedProperties.isEmpty,
                      "listeners left: \(hardware.listenedProperties)", file: file, line: line)
        XCTAssertEqual(clock.pendingTimerCount, 0, "timers left", file: file, line: line)

        var createdProcs: [IOProc: Int] = [:]
        var destroyedProcs: [IOProc: Int] = [:]
        var createdAggregates: [AudioObjectID: Int] = [:]
        var destroyedAggregates: [AudioObjectID: Int] = [:]
        for call in hardware.calls {
            switch call {
            case .createIOProc(let proc): createdProcs[proc, default: 0] += 1
            case .destroyIOProc(let proc): destroyedProcs[proc, default: 0] += 1
            case .createAggregate(let id, _): createdAggregates[id, default: 0] += 1
            case .destroyAggregate(let id): destroyedAggregates[id, default: 0] += 1
            default: break
            }
        }
        XCTAssertFalse(createdProcs.isEmpty, "every scenario opens at least one IOProc", file: file, line: line)
        XCTAssertEqual(createdProcs, destroyedProcs, "IOProc creates and destroys", file: file, line: line)
        XCTAssertEqual(createdAggregates, destroyedAggregates, "aggregate creates and destroys", file: file, line: line)
    }
}

private extension FakeAudioHardware.Call {
    /// Whether this call acts on the FX route: its aggregate or its IOProc.
    var involvesRoute: Bool {
        switch self {
        case .createAggregate, .destroyAggregate: true
        case .createIOProc(let proc), .startIOProc(let proc), .stopIOProc(let proc), .destroyIOProc(let proc):
            proc.kind == .route
        case .setStreamUsage(let proc, _, _): proc.kind == .route
        case .setBufferFrameSize, .setPlayThrough: false
        }
    }

    /// Whether this call acts on the standby IOProc.
    var involvesStandby: Bool {
        switch self {
        case .createIOProc(let proc), .startIOProc(let proc), .stopIOProc(let proc), .destroyIOProc(let proc),
             .setStreamUsage(let proc, _, _):
            proc.kind == .standby
        case .createAggregate, .destroyAggregate, .setBufferFrameSize, .setPlayThrough: false
        }
    }
}
