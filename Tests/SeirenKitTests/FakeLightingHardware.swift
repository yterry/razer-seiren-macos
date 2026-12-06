import Foundation
import IOKit
@testable import SeirenKit

/// In-memory `LightingHIDDevice`, so the lighting send path runs with no HID
/// device. Replies are scripted per framing, and every report, read and wait
/// is counted. Waits take no real time.
final class FakeLightingDevice: LightingHIDDevice {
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

    var productID: Int?
    var usagePages: Set<Int>
    var openResult: IOReturn = kIOReturnSuccess
    /// SET_REPORT fails with this code for these framings.
    var sendFailures: [Framing: IOReturn] = [:]
    /// What the reads after a send with each framing return, in order. The
    /// last entry repeats, and a framing not listed reads `.nothing`.
    var reads: [Framing: [Read]] = [:]

    private(set) var sends: [Send] = []
    private(set) var readCount = 0
    private(set) var waits: [UInt32] = []
    private(set) var openCount = 0
    private(set) var closeCount = 0
    private var readsSinceSend = 0

    /// A V3 Pro vendor-channel collection that answers the given framings.
    init(answering framings: Set<Framing> = [.prefixed],
         productID: Int? = 0x058E, usagePages: Set<Int> = [0xFF53]) {
        self.productID = productID
        self.usagePages = usagePages
        for framing in framings { reads[framing] = [.reply(status: RazerReport.ReplyStatus.success.rawValue)] }
    }

    func carriesUsagePage(_ usagePage: Int) -> Bool { usagePages.contains(usagePage) }

    func open() -> IOReturn {
        openCount += 1
        return openResult
    }

    func close() { closeCount += 1 }

    func setFeatureReport(_ bytes: [UInt8], reportID: UInt8) -> IOReturn {
        precondition(reportID == SeirenV3ProLighting.hidReportID)
        let send = Self.decode(bytes)
        sends.append(send)
        readsSinceSend = 0
        return sendFailures[send.framing] ?? kIOReturnSuccess
    }

    func getFeatureReport(reportID: UInt8, maxLength: Int) -> (status: IOReturn, bytes: [UInt8]) {
        precondition(reportID == SeirenV3ProLighting.hidReportID)
        readCount += 1
        defer { readsSinceSend += 1 }
        guard let send = sends.last, sendFailures[send.framing] == nil,
              let script = reads[send.framing], !script.isEmpty
        else { return (kIOReturnSuccess, [UInt8](repeating: 0, count: maxLength)) }
        var body = send.body
        switch script[min(readsSinceSend, script.count - 1)] {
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

    func wait(microseconds: UInt32) { waits.append(microseconds) }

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
