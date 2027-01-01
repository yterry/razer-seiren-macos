import XCTest
import IOKit
@testable import SeirenKit

/// Hardware-free behavior of the lighting send path and the app-level
/// controller: framing calibration, reply polling and errors on a
/// `FakeLightingDevice`, hotplug through a `FakeLightingManager`, state
/// bookkeeping, exchanges that leave the main actor free, the wake-time
/// `reassert()` contract, and the retries after a wake or an attach, which
/// wait on a `FakeClock`.
///
/// No test opens a HID device. Every controller is on a `FakeLightingManager`
/// and is given its models, so `.noDevice` outcomes do not depend on the mic or
/// the registry folder of the test machine.
@MainActor
final class LightingControllerTests: XCTestCase {

    private final class Recorder: LightingControllerDelegate {
        var changes = 0
        var onChange: (() -> Void)?
        func lightingControllerDidChange(_ controller: LightingController) {
            changes += 1
            onChange?()
        }
    }

    /// Let the main actor run until the delegate has been told `total` times.
    /// A callback the test set on the recorder keeps running meanwhile.
    private func waitForChanges(_ total: Int, on recorder: Recorder) async {
        guard recorder.changes < total else { return }
        let told = expectation(description: "the delegate is told \(total) times")
        let previous = recorder.onChange
        recorder.onChange = { [unowned recorder] in
            previous?()
            if recorder.changes == total { told.fulfill() }
        }
        await fulfillment(of: [told], timeout: 5)
        recorder.onChange = previous
    }

    /// Apply `state` and let the main actor run until its result is in.
    /// Exchanges run one at a time and in order, so every exchange asked for
    /// earlier has ended by then too.
    private func applyAndSettle(_ state: LightingState, to controller: LightingController,
                                _ recorder: Recorder) async {
        let told = recorder.changes
        controller.apply(state)
        await waitForChanges(told + 1, on: recorder)
    }

    /// A started controller on a fake manager with `device` attached, if any.
    private func controller(attaching device: FakeLightingDevice? = nil, clock: FakeClock = FakeClock())
        -> (controller: LightingController, hid: FakeLightingManager, recorder: Recorder) {
        let hid = FakeLightingManager()
        let controller = LightingController(models: DeviceRegistry.builtins, hid: hid, clock: clock)
        let recorder = Recorder()
        controller.delegate = recorder
        controller.start()
        if let device { hid.attach(device) }
        return (controller, hid, recorder)
    }

    func testApplyWithoutDeviceRemembersStateAndReportsNoDevice() {
        let controller = LightingController(models: DeviceRegistry.builtins, hid: FakeLightingManager())
        let recorder = Recorder()
        controller.delegate = recorder

        let state = LightingState(effect: .static, color: RGB(0, 255, 0),
                                  brightnessPercent: 80)
        controller.apply(state)

        XCTAssertEqual(controller.desiredState, state,
                       "the choice must survive to be re-asserted on attach/wake")
        XCTAssertEqual(controller.lastError, .noDevice)
        XCTAssertEqual(recorder.changes, 1)
    }

    func testRepeatedLightingErrorIsLoggedOnce() throws {
        let controller = LightingController(models: DeviceRegistry.builtins, hid: FakeLightingManager())
        let marker = "lighting test start \(UUID())"
        EventLog.shared.log(category: .system, message: "\(marker)")

        controller.apply(LightingState(effect: .static, color: RGB(0, 255, 0), brightnessPercent: 80))
        controller.apply(LightingState(effect: .spectrum))
        controller.reassert()

        XCTAssertEqual(controller.lastError, .noDevice)
        let recent = EventLog.shared.recent
        let start = try XCTUnwrap(recent.lastIndex { $0.message == marker })
        let added = recent[(start + 1)...].filter { $0.category == .lighting }
        XCTAssertEqual(added.map(\.message), ["error: noDevice"])
    }

    func testReassertBeforeAnyUserChoiceIsANoOp() {
        // The "never touch an unconfigured device" contract: waking the Mac
        // must not make the app start driving lights nobody asked it to.
        let controller = LightingController(models: DeviceRegistry.builtins, hid: FakeLightingManager())
        let recorder = Recorder()
        controller.delegate = recorder

        controller.reassert()

        XCTAssertNil(controller.lastError)
        XCTAssertEqual(recorder.changes, 0)
    }

    func testReassertWithoutDeviceFailsOnceAndDoesNotRetry() {
        // .noDevice is not transient (reconnection is the attach callback's
        // job), so a wake with no mic attached asserts exactly once.
        let clock = FakeClock()
        let controller = LightingController(models: DeviceRegistry.builtins, hid: FakeLightingManager(), clock: clock)
        let recorder = Recorder()
        controller.delegate = recorder
        controller.apply(LightingState(effect: .spectrum))
        XCTAssertEqual(recorder.changes, 1)

        controller.reassert(attempts: 3, interval: 1.5)
        XCTAssertEqual(recorder.changes, 2)
        XCTAssertEqual(clock.pendingTimerCount, 0)

        clock.advance(by: 10)
        XCTAssertEqual(recorder.changes, 2, "no retries may fire for .noDevice")
        XCTAssertEqual(clock.pendingTimerCount, 0)
    }

    func testNonChromaModelIsNeverALightingCandidate() throws {
        // The V3 Mini's vendor channel is unverified and it has no Chroma
        // zone; whatever is plugged into the test machine, the lighting code
        // must not consider it. Same for a user JSON that omits the flag.
        let mini = try XCTUnwrap(DeviceRegistry.builtins.first { $0.pid == 0x056A })
        XCTAssertFalse(mini.chromaLighting)
        XCTAssertTrue(LightingSession.candidateDevices(models: [mini]).isEmpty)
        XCTAssertThrowsError(try LightingSession.openFirst(models: [mini])) { error in
            XCTAssertEqual(error as? LightingError, .noDevice)
        }

        let controller = LightingController(models: [mini], hid: FakeLightingManager())
        XCTAssertNil(controller.attachedModel)
        XCTAssertFalse(controller.deviceConnected)
    }

    // MARK: Session on a fake device

    private typealias Framing = LightingSession.Framing
    private let allFramings = LightingSession.Framing.allCases
    private let green = RGB(0, 255, 0)

    /// The 64-byte body the session must send for a command, at the
    /// transaction ID it actually used.
    private func expectedBody(_ sent: FakeLightingDevice.Send,
                              _ make: (UInt8) -> RazerReport) -> [UInt8] {
        make(sent.body[1]).encoded()
    }

    func testFirstFramingAnswersEachCommandWithOneSend() throws {
        let device = FakeLightingDevice(answering: [.prefixed])
        let session = try LightingSession(device: device)

        try session.setEffect(.static, colors: [green])
        try session.setBrightness(percent: 80)

        XCTAssertEqual(session.framing, .prefixed)
        XCTAssertEqual(device.sends.map(\.framing), [.prefixed, .prefixed])
        XCTAssertEqual(device.sends[0].body,
                       expectedBody(device.sends[0]) { RazerCommand.setEffect(.static, colors: [self.green], txn: $0) })
        XCTAssertEqual(device.sends[1].body,
                       expectedBody(device.sends[1]) { RazerCommand.setBrightness(percent: 80, txn: $0) })
        XCTAssertNotEqual(device.sends[0].body[1], device.sends[1].body[1],
                          "each command gets its own transaction ID")
        XCTAssertEqual(device.openCount, 1)
    }

    func testFramingFoundByTheFirstCommandIsKeptForTheNext() throws {
        let device = FakeLightingDevice(answering: [.prefixedTrimmed])
        let session = try LightingSession(device: device)

        try session.setEffect(.spectrum)
        XCTAssertEqual(device.sends.map(\.framing), [.prefixed, .bare, .prefixedTrimmed])
        try session.setBrightness(percent: 50)

        XCTAssertEqual(device.sends.map(\.framing),
                       [.prefixed, .bare, .prefixedTrimmed, .prefixedTrimmed])
        XCTAssertEqual(session.framing, .prefixedTrimmed)
    }

    func testSilentDeviceEndsInNoReplyAfterThirtyPollsPerFraming() throws {
        let device = FakeLightingDevice(answering: [])
        let session = try LightingSession(device: device)

        XCTAssertThrowsError(try session.setEffect(.spectrum)) { error in
            XCTAssertEqual(error as? LightingError, .noReply)
        }
        XCTAssertEqual(device.sends.map(\.framing), allFramings)
        XCTAssertEqual(device.readCount, 120)
        XCTAssertEqual(device.waits, Array(repeating: 5_000, count: 120))
        XCTAssertNil(session.framing)
    }

    func testNotPermittedIsPermissionDeniedOnTheFirstCall() throws {
        let closed = FakeLightingDevice()
        closed.openResult = kIOReturnNotPermitted
        XCTAssertThrowsError(try LightingSession(device: closed)) { error in
            XCTAssertEqual(error as? LightingError, .permissionDenied)
        }
        XCTAssertTrue(closed.sends.isEmpty)

        let refusing = FakeLightingDevice()
        for framing in allFramings { refusing.sendFailures[framing] = kIOReturnNotPermitted }
        let session = try LightingSession(device: refusing)
        XCTAssertThrowsError(try session.setEffect(.spectrum)) { error in
            XCTAssertEqual(error as? LightingError, .permissionDenied)
        }
        XCTAssertEqual(refusing.sends.count, 1, "no other framing can fix a denied access")
    }

    func testIOErrorOnEveryFramingIsReportedWithItsCode() throws {
        let unsent = FakeLightingDevice()
        for framing in allFramings { unsent.sendFailures[framing] = kIOReturnNoDevice }
        XCTAssertThrowsError(try LightingSession(device: unsent).setEffect(.spectrum)) { error in
            XCTAssertEqual(error as? LightingError, .io(kIOReturnNoDevice))
        }
        XCTAssertEqual(unsent.sends.map(\.framing), allFramings)
        XCTAssertEqual(unsent.readCount, 0)

        let unread = FakeLightingDevice(answering: [])
        for framing in allFramings { unread.reads[framing] = [.failure(kIOReturnNoDevice)] }
        XCTAssertThrowsError(try LightingSession(device: unread).setEffect(.spectrum)) { error in
            XCTAssertEqual(error as? LightingError, .io(kIOReturnNoDevice))
        }
        XCTAssertEqual(unread.readCount, 4, "a failed read ends that framing's poll")
    }

    func testIOErrorOnOneFramingOnlyDisqualifiesThatFraming() throws {
        let device = FakeLightingDevice(answering: [.bare])
        device.sendFailures[.prefixed] = kIOReturnBadArgument
        let session = try LightingSession(device: device)

        try session.setEffect(.static, colors: [green])
        try session.setBrightness(percent: 80)

        XCTAssertEqual(device.sends.map(\.framing), [.prefixed, .bare, .bare])
        XCTAssertEqual(session.framing, .bare)

        let silent = FakeLightingDevice(answering: [])
        silent.sendFailures[.prefixed] = kIOReturnBadArgument
        XCTAssertThrowsError(try LightingSession(device: silent).setEffect(.spectrum)) { error in
            XCTAssertEqual(error as? LightingError, .noReply,
                           "a framing that went out and got no answer is not an I/O error")
        }
    }

    func testIOErrorAfterCalibrationIsReportedAtOnce() throws {
        let device = FakeLightingDevice(answering: [.prefixed])
        let session = try LightingSession(device: device)
        try session.setEffect(.spectrum)

        device.sendFailures[.prefixed] = kIOReturnNoDevice
        XCTAssertThrowsError(try session.setBrightness(percent: 80)) { error in
            XCTAssertEqual(error as? LightingError, .io(kIOReturnNoDevice))
        }
        XCTAssertEqual(device.sends.map(\.framing), [.prefixed, .prefixed])
    }

    func testBusyAndOtherTransactionRepliesKeepThePollGoing() throws {
        let device = FakeLightingDevice()
        device.reads[.prefixed] = [.otherTransaction, .reply(status: RazerReport.ReplyStatus.busy.rawValue),
                                   .nothing, .reply(status: RazerReport.ReplyStatus.success.rawValue)]
        let session = try LightingSession(device: device)

        try session.setEffect(.spectrum)

        XCTAssertEqual(device.sends.count, 1)
        XCTAssertEqual(device.readCount, 4)
        XCTAssertEqual(session.framing, .prefixed)
    }

    func testFailureStatusIsARejection() throws {
        let device = FakeLightingDevice()
        device.reads[.prefixed] = [.reply(status: RazerReport.ReplyStatus.failure.rawValue)]
        let session = try LightingSession(device: device)

        XCTAssertThrowsError(try session.setEffect(.spectrum)) { error in
            XCTAssertEqual(error as? LightingError,
                           .deviceRejected(RazerReport.ReplyStatus.failure.rawValue))
        }
        XCTAssertEqual(device.sends.count, 1)
    }

    // MARK: Controller on a fake manager

    func testTheV3ChromaGetsTheSameReportsAsTheV3Pro() async {
        for pid in [0x058E, 0x056F] {
            let device = FakeLightingDevice(productID: pid)
            let (controller, _, recorder) = controller(attaching: device)
            XCTAssertEqual(controller.attachedModel.map { Int($0.pid) }, pid)
            await applyAndSettle(LightingState(effect: .wave, brightnessPercent: 80), to: controller, recorder)
            XCTAssertNil(controller.lastError)
            let sends = device.sends
            guard sends.count == 2 else { return XCTFail("expected 2 sends, got \(sends.count)") }
            XCTAssertEqual(sends.map(\.framing), [.prefixed, .prefixed])
            XCTAssertEqual(sends[0].body, expectedBody(sends[0]) { RazerCommand.setEffect(.wave, txn: $0) })
            XCTAssertEqual(sends[1].body, expectedBody(sends[1]) { RazerCommand.setBrightness(percent: 80, txn: $0) })
        }
    }

    func testAttachingChromaDeviceAppliesTheDesiredState() async {
        let hid = FakeLightingManager()
        let controller = LightingController(models: DeviceRegistry.builtins, hid: hid)
        let recorder = Recorder()
        controller.delegate = recorder
        controller.start()
        controller.apply(LightingState(effect: .static, color: green, brightnessPercent: 80))
        XCTAssertEqual(controller.lastError, .noDevice)

        let device = FakeLightingDevice()
        hid.attach(device)

        XCTAssertTrue(controller.deviceConnected)
        XCTAssertEqual(controller.attachedModel?.pid, 0x058E)
        // Told of the missing device, of the attach, and of the exchange's result.
        await waitForChanges(3, on: recorder)
        XCTAssertNil(controller.lastError)
        let sends = device.sends
        guard sends.count == 2 else { return XCTFail("expected 2 sends, got \(sends.count)") }
        XCTAssertEqual(sends[0].body,
                       expectedBody(sends[0]) { RazerCommand.setEffect(.static, colors: [self.green], txn: $0) })
        XCTAssertEqual(sends[1].body,
                       expectedBody(sends[1]) { RazerCommand.setBrightness(percent: 80, txn: $0) })

        let changes = recorder.changes
        hid.remove(device)

        XCTAssertFalse(controller.deviceConnected)
        XCTAssertNil(controller.attachedModel)
        XCTAssertEqual(recorder.changes, changes + 1)
        XCTAssertEqual(controller.desiredState?.brightnessPercent, 80,
                       "the choice survives the unplug for the next attach")
    }

    func testWithoutADesiredStateNothingIsSent() async {
        let device = FakeLightingDevice()
        let (controller, _, recorder) = controller(attaching: device)
        controller.reassert()

        XCTAssertTrue(controller.deviceConnected)
        XCTAssertNil(controller.lastError)

        // An exchange started by the attach or the reassert would end before
        // this one and show up in the counts.
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertEqual(device.openCount, 1, "an unconfigured device is never opened")
        XCTAssertEqual(device.sends.count, 2)
    }

    func testIOErrorOnTheAttachedDeviceReachesLastError() async {
        let device = FakeLightingDevice()
        for framing in allFramings { device.sendFailures[framing] = kIOReturnNoDevice }
        let (controller, _, recorder) = controller(attaching: device)

        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)

        XCTAssertEqual(controller.lastError, .io(kIOReturnNoDevice))
    }

    // MARK: Exchanges off the main actor

    /// `change` asks a controller with a desired state to send it to a silent
    /// device. It must return while the device is still being asked, leave
    /// the main actor free, and report `.noReply` once the exchange gives up.
    private func assertReturnsWhileASilentDeviceIsAsked(_ change: (LightingController) -> Void,
                                                        file: StaticString = #filePath,
                                                        line: UInt = #line) async {
        let device = FakeLightingDevice()
        let (controller, _, recorder) = controller(attaching: device)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertNil(controller.lastError, file: file, line: line)
        device.reads = [:]
        device.holdWaits()
        let told = recorder.changes
        let waits = device.waits.count

        change(controller)

        XCTAssertEqual(device.waits.count, waits,
                       "returned after a wait for the device's reply", file: file, line: line)
        XCTAssertTrue(device.reachesHeldWait(), "no exchange reached the device", file: file, line: line)
        let other = Task { @MainActor in true }
        let ranOtherWork = await other.value
        XCTAssertTrue(ranOtherWork, file: file, line: line)
        XCTAssertEqual(device.waits.count, waits, file: file, line: line)
        XCTAssertNil(controller.lastError, "the previous result stays until the new one is in",
                     file: file, line: line)
        XCTAssertEqual(recorder.changes, told, file: file, line: line)

        device.releaseWaits()
        await waitForChanges(told + 1, on: recorder)
        XCTAssertEqual(controller.lastError, .noReply, file: file, line: line)
        XCTAssertEqual(recorder.changes, told + 1, file: file, line: line)
    }

    func testApplyReturnsWhileASilentDeviceIsAsked() async {
        await assertReturnsWhileASilentDeviceIsAsked {
            $0.apply(LightingState(effect: .static, color: self.green, brightnessPercent: 80))
        }
    }

    func testReassertReturnsWhileASilentDeviceIsAsked() async {
        await assertReturnsWhileASilentDeviceIsAsked { $0.reassert(attempts: 1) }
    }

    func testLaterChangesSendEachCommandOnceWithTheFramingTheDeviceAnswered() async {
        for framing in allFramings {
            let device = FakeLightingDevice(answering: [framing])
            let (controller, _, recorder) = controller(attaching: device)
            await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
            let probing = device.sends.count

            await applyAndSettle(LightingState(effect: .static, color: green, brightnessPercent: 80),
                                 to: controller, recorder)

            XCTAssertNil(controller.lastError, "\(framing)")
            XCTAssertEqual(device.sends.dropFirst(probing).map(\.framing), [framing, framing])
        }
    }

    func testFramingIsProbedAgainAfterAReplug() async {
        let device = FakeLightingDevice(answering: [.bare])
        let (controller, hid, recorder) = controller(attaching: device)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertEqual(device.sends.map(\.framing), [.prefixed, .bare, .bare])

        hid.remove(device)
        let told = recorder.changes
        hid.attach(device)
        // Told of the attach and of the result of the exchange it starts.
        await waitForChanges(told + 2, on: recorder)

        XCTAssertNil(controller.lastError)
        XCTAssertEqual(device.sends.dropFirst(3).map(\.framing), [.prefixed, .bare, .bare])
    }

    func testChangesMadeWhileOneIsPendingEndInTheLatestAndSkipTheOneBetween() async {
        let device = FakeLightingDevice()
        let (controller, _, recorder) = controller(attaching: device)
        let told = recorder.changes
        device.holdWaits()

        controller.apply(LightingState(effect: .static, color: green, brightnessPercent: 10))
        XCTAssertTrue(device.reachesHeldWait())
        controller.apply(LightingState(effect: .breathing, color: green, brightnessPercent: 20))
        controller.apply(LightingState(effect: .spectrum, brightnessPercent: 30))
        device.releaseWaits()
        // Told of the result of the first and of the third.
        await waitForChanges(told + 2, on: recorder)
        // A fourth change ends after everything asked for before it, so a
        // second that was still to come would show up in the sends.
        await applyAndSettle(LightingState(effect: .wave, brightnessPercent: 40), to: controller, recorder)

        XCTAssertNil(controller.lastError)
        let sends = device.sends
        guard sends.count == 6 else { return XCTFail("expected 6 sends, got \(sends.count)") }
        XCTAssertEqual(sends[0].body,
                       expectedBody(sends[0]) { RazerCommand.setEffect(.static, colors: [self.green], txn: $0) })
        XCTAssertEqual(sends[1].body, expectedBody(sends[1]) { RazerCommand.setBrightness(percent: 10, txn: $0) })
        XCTAssertEqual(sends[2].body, expectedBody(sends[2]) { RazerCommand.setEffect(.spectrum, txn: $0) })
        XCTAssertEqual(sends[3].body, expectedBody(sends[3]) { RazerCommand.setBrightness(percent: 30, txn: $0) })
        XCTAssertEqual(sends[4].body, expectedBody(sends[4]) { RazerCommand.setEffect(.wave, txn: $0) })
        XCTAssertEqual(sends[5].body, expectedBody(sends[5]) { RazerCommand.setBrightness(percent: 40, txn: $0) })
    }

    // MARK: Retries after wake

    /// Move `clock` to the moment the pending 1.5 s retry fires, and check
    /// that it does not fire earlier.
    private func fireRetry(on clock: FakeClock, file: StaticString = #filePath, line: UInt = #line) {
        clock.advance(by: 1.25)
        XCTAssertEqual(clock.pendingTimerCount, 1, "no retry is waiting just before 1.5 s", file: file, line: line)
        clock.advance(by: 0.25)
        XCTAssertEqual(clock.pendingTimerCount, 0, "the retry did not fire", file: file, line: line)
    }

    func testReassertRetriesASilentDeviceUntilItsAttemptsRunOut() async {
        let device = FakeLightingDevice(answering: [])
        let clock = FakeClock()
        let (controller, _, recorder) = controller(attaching: device, clock: clock)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertEqual(controller.lastError, .noReply)
        XCTAssertEqual(clock.pendingTimerCount, 0, "a change the user makes is not retried")
        let told = recorder.changes

        controller.reassert(attempts: 3, interval: 1.5)
        await waitForChanges(told + 1, on: recorder)
        XCTAssertEqual(device.openCount, 2, "one exchange for the apply and one per attempt")
        fireRetry(on: clock)
        await waitForChanges(told + 2, on: recorder)
        XCTAssertEqual(device.openCount, 3)
        fireRetry(on: clock)
        await waitForChanges(told + 3, on: recorder)
        XCTAssertEqual(device.openCount, 4)

        XCTAssertEqual(controller.lastError, .noReply)
        XCTAssertEqual(clock.pendingTimerCount, 0)
    }

    func testReassertStopsRetryingOnceTheDeviceAnswers() async {
        let device = FakeLightingDevice(answering: [])
        let clock = FakeClock()
        let (controller, _, recorder) = controller(attaching: device, clock: clock)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        let told = recorder.changes

        controller.reassert(attempts: 5, interval: 1.5)
        await waitForChanges(told + 1, on: recorder)
        XCTAssertEqual(controller.lastError, .noReply)
        device.reads[.prefixed] = [.reply(status: RazerReport.ReplyStatus.success.rawValue)]
        fireRetry(on: clock)
        await waitForChanges(told + 2, on: recorder)

        XCTAssertNil(controller.lastError)
        XCTAssertEqual(device.openCount, 3)
        XCTAssertEqual(clock.pendingTimerCount, 0, "a retry that succeeds is the last one")
    }

    func testAChangeDuringARetryWaitCancelsTheRetry() async {
        let device = FakeLightingDevice(answering: [])
        let clock = FakeClock()
        let (controller, _, recorder) = controller(attaching: device, clock: clock)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        controller.reassert(attempts: 3, interval: 1.5)
        await waitForChanges(recorder.changes + 1, on: recorder)
        XCTAssertEqual(controller.lastError, .noReply)
        XCTAssertEqual(clock.pendingTimerCount, 1)

        await applyAndSettle(LightingState(effect: .static, color: green, brightnessPercent: 80),
                             to: controller, recorder)
        XCTAssertEqual(clock.pendingTimerCount, 0, "the change cancels the retry's timer")
        let opens = device.openCount
        clock.advance(by: 10)

        // An exchange started by a retry would end before this one and show
        // up in the count.
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertEqual(device.openCount, opens + 1, "the cancelled retry must not reach the device")
        XCTAssertEqual(clock.pendingTimerCount, 0)
    }

    func testARetryAlreadyQueuedWhenAChangeIsMadeDoesNotReachTheDevice() async throws {
        let device = FakeLightingDevice(answering: [])
        let clock = FakeClock()
        let (controller, _, recorder) = controller(attaching: device, clock: clock)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        controller.reassert()
        await waitForChanges(recorder.changes + 1, on: recorder)
        let queuedRetry = try XCTUnwrap(clock.pendingOneShotAction(after: 1.5))

        await applyAndSettle(LightingState(effect: .wave), to: controller, recorder)
        let opens = device.openCount
        queuedRetry()

        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertEqual(device.openCount, opens + 1)
    }

    func testAChangeDuringARetriedExchangeEndsTheRetries() async {
        let device = FakeLightingDevice(answering: [])
        let clock = FakeClock()
        let (controller, _, recorder) = controller(attaching: device, clock: clock)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        let told = recorder.changes
        device.holdWaits()

        controller.reassert()
        XCTAssertTrue(device.reachesHeldWait())
        controller.apply(LightingState(effect: .wave))
        device.releaseWaits()
        // Told of the result of the reassert and of the change.
        await waitForChanges(told + 2, on: recorder)

        XCTAssertEqual(controller.lastError, .noReply)
        XCTAssertEqual(clock.pendingTimerCount, 0, "neither the old chain nor the change schedules a retry")
    }

    // MARK: Retries after an attach

    func testADeviceThatAnswersLateAfterAReconnectGetsTheStateOnTheRetry() async {
        let device = FakeLightingDevice()
        let clock = FakeClock()
        let (controller, hid, recorder) = controller(attaching: device, clock: clock)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertNil(controller.lastError)
        hid.remove(device)
        device.reads = [:]
        let opens = device.openCount
        let told = recorder.changes

        hid.attach(device)
        // Told of the attach and of the result of the exchange it starts.
        await waitForChanges(told + 2, on: recorder)
        clock.advance(by: 1.25)
        XCTAssertEqual(device.openCount, opens + 1)
        XCTAssertEqual(controller.lastError, .noReply)

        device.reads[.prefixed] = [.reply(status: RazerReport.ReplyStatus.success.rawValue)]
        clock.advance(by: 0.25)
        await waitForChanges(told + 3, on: recorder)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(device.openCount, opens + 2)
        XCTAssertEqual(clock.pendingTimerCount, 0)
    }

    func testADeviceThatNeverAnswersGetsFiveExchangesAfterAnAttach() async {
        let device = FakeLightingDevice(answering: [])
        let clock = FakeClock()
        let (controller, hid, recorder) = controller(clock: clock)
        controller.apply(LightingState(effect: .spectrum))
        hid.attach(device)
        let told = recorder.changes

        for attempt in 1...5 {
            await waitForChanges(told + attempt, on: recorder)
            XCTAssertEqual(device.openCount, attempt)
            if attempt < 5 { fireRetry(on: clock) }
        }

        XCTAssertEqual(controller.lastError, .noReply)
        XCTAssertEqual(clock.pendingTimerCount, 0)
    }

    func testADeviceThatRefusesToOpenIsNotRetriedAfterAnAttach() async {
        let device = FakeLightingDevice()
        device.openResult = kIOReturnNotPermitted
        let clock = FakeClock()
        let (controller, hid, recorder) = controller(clock: clock)
        controller.apply(LightingState(effect: .spectrum))
        let told = recorder.changes

        hid.attach(device)
        await waitForChanges(told + 2, on: recorder)

        XCTAssertEqual(controller.lastError, .permissionDenied)
        XCTAssertEqual(device.openCount, 1)
        XCTAssertEqual(clock.pendingTimerCount, 0)
    }

    func testAnAttachWithoutASavedStateOpensAndSchedulesNothing() async {
        let device = FakeLightingDevice(answering: [])
        let clock = FakeClock()
        let (controller, _, recorder) = controller(attaching: device, clock: clock)

        XCTAssertTrue(controller.deviceConnected)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(clock.pendingTimerCount, 0)
        // An exchange started by the attach would end before this one and
        // show up in the count.
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertEqual(device.openCount, 1)
        XCTAssertEqual(clock.pendingTimerCount, 0)
    }

    func testAnAttachDuringAnExchangeRetriesFromTheQueuedOne() async {
        let device = FakeLightingDevice(answering: [])
        let clock = FakeClock()
        let (controller, hid, recorder) = controller(attaching: device, clock: clock)
        device.holdWaits()
        controller.apply(LightingState(effect: .spectrum))
        XCTAssertTrue(device.reachesHeldWait())
        hid.remove(device)
        hid.attach(device)
        let told = recorder.changes

        device.releaseWaits()
        // Told of the result of the change and of the queued exchange.
        await waitForChanges(told + 2, on: recorder)
        XCTAssertEqual(device.openCount, 2)
        fireRetry(on: clock)
        await waitForChanges(told + 3, on: recorder)
        XCTAssertEqual(device.openCount, 3)
    }

    func testRemovingTheLastDeviceCancelsTheRetry() async {
        let device = FakeLightingDevice(answering: [])
        let clock = FakeClock()
        let (controller, hid, recorder) = controller(clock: clock)
        controller.apply(LightingState(effect: .spectrum))
        let told = recorder.changes
        hid.attach(device)
        await waitForChanges(told + 2, on: recorder)
        XCTAssertEqual(clock.pendingTimerCount, 1)

        hid.remove(device)

        XCTAssertFalse(controller.deviceConnected)
        XCTAssertEqual(clock.pendingTimerCount, 0)
    }

    // MARK: Several attached devices

    func testRemovingTheSecondOfTwoDevicesLeavesTheFirstInUse() async {
        let first = FakeLightingDevice()
        let second = FakeLightingDevice()
        let (controller, hid, recorder) = controller(attaching: first)
        hid.attach(second)

        hid.remove(second)

        XCTAssertTrue(controller.deviceConnected)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(first.sends.count, 2)
        XCTAssertTrue(second.sends.isEmpty)
    }

    func testRemovingTheFirstOfTwoDevicesLeavesTheSecondInUse() async {
        let first = FakeLightingDevice()
        let second = FakeLightingDevice()
        let (controller, hid, recorder) = controller(attaching: first)
        hid.attach(second)

        hid.remove(first)

        XCTAssertTrue(controller.deviceConnected)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(second.sends.count, 2)
        XCTAssertTrue(first.sends.isEmpty)
    }

    func testRemovingBothDevicesEndsInNoDevice() {
        let first = FakeLightingDevice()
        let second = FakeLightingDevice()
        let (controller, hid, _) = controller(attaching: first)
        hid.attach(second)

        hid.remove(second)
        hid.remove(first)

        XCTAssertFalse(controller.deviceConnected)
        controller.apply(LightingState(effect: .spectrum))
        XCTAssertEqual(controller.lastError, .noDevice)
    }

    func testRemovingTheCurrentDeviceSendsTheStateToTheMostRecentOfTheRest() async {
        let first = FakeLightingDevice()
        let second = FakeLightingDevice()
        let third = FakeLightingDevice()
        let clock = FakeClock()
        let (controller, hid, recorder) = controller(attaching: first, clock: clock)
        hid.attach(second)
        hid.attach(third)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertEqual(third.openCount, 1)
        second.reads = [:]
        let told = recorder.changes

        hid.remove(third)
        // Told of the removal and of the result of the exchange it starts.
        await waitForChanges(told + 2, on: recorder)
        XCTAssertEqual(second.openCount, 1)
        XCTAssertEqual(controller.lastError, .noReply)

        second.reads[.prefixed] = [.reply(status: RazerReport.ReplyStatus.success.rawValue)]
        fireRetry(on: clock)
        await waitForChanges(told + 3, on: recorder)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(second.openCount, 2)
        XCTAssertEqual(first.openCount, 0)
    }

    func testRemovingTheProNeverTurnsToAMiniThatIsStillAttached() async {
        let pro = FakeLightingDevice()
        let mini = FakeLightingDevice(productID: 0x056A, usagePages: [0xFF07])
        let (controller, hid, recorder) = controller(attaching: pro)
        hid.attach(mini)
        await applyAndSettle(LightingState(effect: .spectrum), to: controller, recorder)
        XCTAssertEqual(pro.sends.count, 2)

        hid.remove(pro)

        XCTAssertFalse(controller.deviceConnected)
        controller.apply(LightingState(effect: .wave))
        XCTAssertEqual(controller.lastError, .noDevice)
        XCTAssertEqual(mini.openCount, 0)
        XCTAssertTrue(mini.sends.isEmpty)
    }

    func testWakeRetryPolicy() {
        XCTAssertTrue(LightingController.isTransient(.io(kIOReturnError)),
                      "USB stack still resuming after wake")
        XCTAssertTrue(LightingController.isTransient(.noReply),
                      "device enumerated but not answering yet")
        XCTAssertTrue(LightingController.isTransient(.deviceRejected(2)),
                      "groggy firmware can refuse the first command")
        XCTAssertFalse(LightingController.isTransient(.noDevice),
                       "the attach callback owns reconnection")
        XCTAssertFalse(LightingController.isTransient(.permissionDenied),
                       "retrying cannot grant Input Monitoring")
    }
}
