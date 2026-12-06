import Foundation
import IOKit
@testable import SeirenKit

/// In-memory `LightingHIDDevice`, so the lighting send path runs with no HID
/// device. Replies are scripted per framing, and every report, read and wait
/// is counted. Waits take no real time, and a test can hold them to keep an
/// exchange pending.
///
/// The controller calls the device from its exchange queue while the test
/// reads it on the main actor, so a lock guards every property.
final class FakeLightingDevice: LightingHIDDevice, @unchecked Sendable {
    typealias Framing = LightingSession.Framing

    /// What one GET_REPORT returns after a send.
    enum Read: Equatable {
        /// Success with an all-zero buffer, which matches no command.
        case nothing
        /// The sent command echoed back with this status byte.
        case reply(status: UInt8)
        /// The sent command echoed back with success but another transaction ID.
        case otherTransaction
        /// GET_REPORT fails with this code.
        case failure(IOReturn)
    }

    /// One SET_REPORT the session made: the framing its bytes show and the
    /// 64-byte body they carry (a trimmed framing's last byte reads as 0).
    struct Send: Equatable {
        var framing: Framing
        var body: [UInt8]
    }

    private struct State {
        var openResult: IOReturn = kIOReturnSuccess
        var sendFailures: [Framing: IOReturn] = [:]
        var reads: [Framing: [Read]] = [:]
        var sends: [Send] = []
        var readCount = 0
        var waits: [UInt32] = []
        var openCount = 0
        var closeCount = 0
        var readsSinceSend = 0
        var holdingWaits = false
        var waitIsHeld = false
    }

    let productID: Int?
    let usagePages: Set<Int>
    private let condition = NSCondition()
    private var state = State()

    private func locked<T>(_ body: (inout State) -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        return body(&state)
    }

    var openResult: IOReturn {
        get { locked { $0.openResult } }
        set { locked { $0.openResult = newValue } }
    }
    /// SET_REPORT fails with this code for these framings.
    var sendFailures: [Framing: IOReturn] {
        get { locked { $0.sendFailures } }
        set { locked { $0.sendFailures = newValue } }
    }
    /// What the reads after a send with each framing return, in order. The
    /// last entry repeats, and a framing not listed reads `.nothing`.
    var reads: [Framing: [Read]] {
        get { locked { $0.reads } }
        set { locked { $0.reads = newValue } }
    }

    var sends: [Send] { locked { $0.sends } }
    var readCount: Int { locked { $0.readCount } }
    /// The waits that have completed.
    var waits: [UInt32] { locked { $0.waits } }
    var openCount: Int { locked { $0.openCount } }
    var closeCount: Int { locked { $0.closeCount } }

    /// A V3 Pro vendor-channel collection that answers the given framings.
    init(answering framings: Set<Framing> = [.prefixed],
         productID: Int? = 0x058E, usagePages: Set<Int> = [0xFF53]) {
        self.productID = productID
        self.usagePages = usagePages
        for framing in framings {
            state.reads[framing] = [.reply(status: RazerReport.ReplyStatus.success.rawValue)]
        }
    }

    func carriesUsagePage(_ usagePage: Int) -> Bool { usagePages.contains(usagePage) }

    func open() -> IOReturn {
        locked {
            $0.openCount += 1
            return $0.openResult
        }
    }

    func close() { locked { $0.closeCount += 1 } }

    func setFeatureReport(_ bytes: [UInt8], reportID: UInt8) -> IOReturn {
        precondition(reportID == SeirenV3ProLighting.hidReportID)
        let send = Self.decode(bytes)
        return locked {
            $0.sends.append(send)
            $0.readsSinceSend = 0
            return $0.sendFailures[send.framing] ?? kIOReturnSuccess
        }
    }

    func getFeatureReport(reportID: UInt8, maxLength: Int) -> (status: IOReturn, bytes: [UInt8]) {
        precondition(reportID == SeirenV3ProLighting.hidReportID)
        return locked { state in
            state.readCount += 1
            defer { state.readsSinceSend += 1 }
            guard let send = state.sends.last, state.sendFailures[send.framing] == nil,
                  let script = state.reads[send.framing], !script.isEmpty
            else { return (kIOReturnSuccess, [UInt8](repeating: 0, count: maxLength)) }
            var body = send.body
            switch script[min(state.readsSinceSend, script.count - 1)] {
            case .nothing:
                return (kIOReturnSuccess, [UInt8](repeating: 0, count: maxLength))
            case .reply(let status):
                body[0] = status
            case .otherTransaction:
                body[0] = RazerReport.ReplyStatus.success.rawValue
                body[1] &+= 1
            case .failure(let code):
                return (code, [])
            }
            body[RazerReport.bodyLength - 2] = RazerReport.checksum(of: body)
            // An ID-prefixed send gets an ID-prefixed reply.
            switch send.framing {
            case .prefixed, .prefixedTrimmed: return (kIOReturnSuccess, [reportID] + body)
            case .bare, .bareTrimmed: return (kIOReturnSuccess, body)
            }
        }
    }

    /// Counts the wait once it completes. While waits are held, a wait made
    /// off the main thread blocks until `releaseWaits()`. One made on the
    /// main thread completes at once, because the test that would release it
    /// runs on that thread.
    func wait(microseconds: UInt32) {
        condition.lock()
        defer { condition.unlock() }
        if !Thread.isMainThread {
            while state.holdingWaits {
                state.waitIsHeld = true
                condition.broadcast()
                condition.wait()
            }
            state.waitIsHeld = false
        }
        state.waits.append(microseconds)
    }

    /// Make every later wait block, so an exchange stays pending at its
    /// first wait.
    func holdWaits() { locked { $0.holdingWaits = true } }

    /// Let the held wait and every later one complete.
    func releaseWaits() {
        condition.lock()
        state.holdingWaits = false
        condition.broadcast()
        condition.unlock()
    }

    /// Block until an exchange is held at a wait. False when none got there
    /// within `timeout`.
    func reachesHeldWait(timeout: TimeInterval = 5) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while !state.waitIsHeld {
            if !condition.wait(until: deadline) { return state.waitIsHeld }
        }
        return true
    }

    /// The framing and body of SET_REPORT bytes. A body's first byte is its
    /// status, 0 on send, so a leading report ID tells the framings of the
    /// same length apart.
    static func decode(_ bytes: [UInt8]) -> Send {
        let id = SeirenV3ProLighting.hidReportID
        let framing: Framing
        switch bytes.count {
        case 65: framing = .prefixed
        case 63: framing = .bareTrimmed
        default: framing = bytes.first == id ? .prefixedTrimmed : .bare
        }
        var body = framing == .prefixed || framing == .prefixedTrimmed
            ? Array(bytes.dropFirst()) : bytes
        body += [UInt8](repeating: 0, count: RazerReport.bodyLength - body.count)
        return Send(framing: framing, body: body)
    }
}

/// In-memory `LightingHIDManager`: a test attaches and removes devices.
@MainActor
final class FakeLightingManager: LightingHIDManager {
    private var onAttach: (@MainActor (any LightingHIDDevice) -> Void)?
    private var onRemove: (@MainActor (any LightingHIDDevice) -> Void)?

    func start(attached: @escaping @MainActor (any LightingHIDDevice) -> Void,
               removed: @escaping @MainActor (any LightingHIDDevice) -> Void) {
        onAttach = attached
        onRemove = removed
    }

    func attach(_ device: FakeLightingDevice) { onAttach?(device) }
    func remove(_ device: FakeLightingDevice) { onRemove?(device) }
}
