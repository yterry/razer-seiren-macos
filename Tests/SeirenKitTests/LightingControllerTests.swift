import XCTest
import IOKit
@testable import SeirenKit

/// Hardware-free behavior of the lighting send path and the app-level
/// controller: framing calibration, reply polling and errors on a
/// `FakeLightingDevice`, hotplug through a `FakeLightingManager`, state
/// bookkeeping, the wake-time `reassert()` contract, and its retry policy.
///
/// No test opens a HID device. The tests on the real `LightingController()`
/// never call `start()`, so no IOKit callbacks can fire and `.noDevice`
/// outcomes are deterministic whether or not a mic is attached to the test
/// machine.
@MainActor
final class LightingControllerTests: XCTestCase {

    private final class Recorder: LightingControllerDelegate {
        var changes = 0
        func lightingControllerDidChange(_ controller: LightingController) { changes += 1 }
    }

    func testApplyWithoutDeviceRemembersStateAndReportsNoDevice() {
        let controller = LightingController()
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
        let controller = LightingController()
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
        let controller = LightingController()
        let recorder = Recorder()
        controller.delegate = recorder

        controller.reassert()

        XCTAssertNil(controller.lastError)
        XCTAssertEqual(recorder.changes, 0)
    }

    func testReassertWithoutDeviceFailsOnceAndDoesNotRetry() {
        // .noDevice is not transient (reconnection is the attach callback's
        // job), so a wake with no mic attached asserts exactly once.
        let controller = LightingController()
        let recorder = Recorder()
        controller.delegate = recorder
        controller.apply(LightingState(effect: .spectrum))
        XCTAssertEqual(recorder.changes, 1)

        controller.reassert(attempts: 3, interval: 0.05)
        XCTAssertEqual(recorder.changes, 2)

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
        XCTAssertEqual(recorder.changes, 2, "no retries may fire for .noDevice")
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

        let controller = LightingController(models: [mini])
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

    func testAttachingChromaDeviceAppliesTheDesiredState() throws {
        let hid = FakeLightingManager()
        let controller = LightingController(hid: hid)
        let recorder = Recorder()
        controller.delegate = recorder
        controller.start()
        controller.apply(LightingState(effect: .static, color: green, brightnessPercent: 80))
        XCTAssertEqual(controller.lastError, .noDevice)

        let device = FakeLightingDevice()
        hid.attach(device)

        XCTAssertTrue(controller.deviceConnected)
        XCTAssertEqual(controller.attachedModel?.pid, 0x058E)
        XCTAssertNil(controller.lastError)
        XCTAssertEqual(device.sends.count, 2)
        XCTAssertEqual(device.sends[0].body,
                       expectedBody(device.sends[0]) { RazerCommand.setEffect(.static, colors: [self.green], txn: $0) })
        XCTAssertEqual(device.sends[1].body,
                       expectedBody(device.sends[1]) { RazerCommand.setBrightness(percent: 80, txn: $0) })

        let changes = recorder.changes
        hid.remove(device)

        XCTAssertFalse(controller.deviceConnected)
        XCTAssertNil(controller.attachedModel)
        XCTAssertEqual(recorder.changes, changes + 1)
        XCTAssertEqual(controller.desiredState?.brightnessPercent, 80,
                       "the choice survives the unplug for the next attach")
    }

    func testAttachWithoutDesiredStateSendsNothing() {
        let hid = FakeLightingManager()
        let controller = LightingController(hid: hid)
        controller.start()

        let device = FakeLightingDevice()
        hid.attach(device)

        XCTAssertTrue(controller.deviceConnected)
        XCTAssertEqual(device.openCount, 0, "an unconfigured device is never opened")
        XCTAssertTrue(device.sends.isEmpty)
        XCTAssertNil(controller.lastError)
    }

    func testIOErrorOnTheAttachedDeviceReachesLastError() {
        let hid = FakeLightingManager()
        let controller = LightingController(hid: hid)
        controller.start()
        let device = FakeLightingDevice()
        for framing in allFramings { device.sendFailures[framing] = kIOReturnNoDevice }
        hid.attach(device)

        controller.apply(LightingState(effect: .spectrum))

        XCTAssertEqual(controller.lastError, .io(kIOReturnNoDevice))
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
