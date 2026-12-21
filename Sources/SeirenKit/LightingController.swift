import Foundation
import IOKit
import IOKit.hid

/// Errors from the lighting HID channel.
public enum LightingError: Error, Equatable {
    case noDevice
    /// TCC: the binary needs Privacy → Input Monitoring.
    case permissionDenied
    case io(IOReturn)
    /// The device replied, but not with success (status byte attached).
    case deviceRejected(UInt8)
    /// No matching reply arrived within the retry budget.
    case noReply
}

/// A conversation with one attached Seiren over its vendor HID channel
/// (interface 3, Feature report 0x07). Opens the device **non-exclusively** so
/// it never disturbs `AppleUSBAudio` or the audio streams.
///
/// Send path per command (mirrors Synapse's rzDevice25 flow):
///  1. SET_REPORT(Feature 0x07) with the 64-byte command body.
///  2. GET_REPORT(Feature 0x07) polled until the reply echoes our transaction
///     id (Synapse polls every ~5 ms, up to ~10 times).
public final class LightingSession {
    /// How the 64-byte body is framed for `IOHIDDeviceSetReport`. macOS is
    /// genuinely ambiguous here: the HID spec says a control transfer's data
    /// stage excludes the report ID, but hidapi's macOS backend passes numbered
    /// reports **with** the ID as byte 0 - and whether the descriptor's
    /// declared 64 bytes include the ID decides if the body must shrink to 63.
    /// The first command self-calibrates: each candidate is tried until the
    /// device echoes a valid reply, and the winner sticks for the session.
    ///
    /// Confirmed on a real V3 Pro (serial round-trip, 2026-08-05): `.prefixed`
    /// wins - so it goes first and normally resolves on the first try; the
    /// rest remain as fallbacks for other models/macOS versions.
    public enum Framing: String, CaseIterable, Sendable {
        case prefixed = "report ID + 64-byte body"
        case bare = "64-byte body, no report-ID prefix"
        case prefixedTrimmed = "report ID + 63-byte body"
        case bareTrimmed = "63-byte body, no report-ID prefix"

        func wireBytes(for body: [UInt8]) -> [UInt8] {
            switch self {
            case .bare: return body
            case .prefixed: return [SeirenV3ProLighting.hidReportID] + body
            case .prefixedTrimmed:
                return [SeirenV3ProLighting.hidReportID] + body.dropLast()
            case .bareTrimmed: return Array(body.dropLast())
            }
        }
    }

    private let device: any LightingHIDDevice
    private var opened = false
    private var txn: UInt8 = 0
    /// Resolved by the first successful exchange; nil while uncalibrated.
    public private(set) var framing: Framing?
    /// Raw bytes of the most recent GET_REPORT, for diagnostics on failure.
    public private(set) var lastRead: [UInt8] = []

    /// Wrap (and open) a HID device. Fails with `.permissionDenied` when Input
    /// Monitoring hasn't been granted to the calling binary.
    public convenience init(device: IOHIDDevice) throws {
        try self.init(device: IOKitLightingDevice(device))
    }

    /// The same session over any `LightingHIDDevice`. Tests pass a fake.
    /// `framing` is one this device has already answered: the session then
    /// starts calibrated and sends every command with it alone.
    package init(device: any LightingHIDDevice, framing: Framing? = nil) throws {
        self.device = device
        self.framing = framing
        let r = device.open()
        guard r == kIOReturnSuccess || r == kIOReturnExclusiveAccess else {
            throw r == kIOReturnNotPermitted
                ? LightingError.permissionDenied : LightingError.io(r)
        }
        opened = (r == kIOReturnSuccess)
    }

    deinit { if opened { device.close() } }

    /// True when this HID device (collection) carries the Razer vendor channel.
    /// macOS splits every top-level collection of the mic's HID interface into
    /// its own IOHIDDevice (consumer keys, telephony, vendor ...); only the one
    /// exposing usage page 0xFF53 accepts the control reports.
    public static func carriesRazerChannel(_ device: IOHIDDevice, usagePage: Int) -> Bool {
        if let pairs = IOHIDDeviceGetProperty(device, kIOHIDDeviceUsagePairsKey as CFString)
            as? [[String: Int]] {
            if pairs.contains(where: { $0[kIOHIDDeviceUsagePageKey] == usagePage }) {
                return true
            }
        }
        return (IOHIDDeviceGetProperty(device, kIOHIDPrimaryUsagePageKey as CFString)
                as? Int) == usagePage
    }

    /// All attached Razer HID collection-devices whose PID belongs to a
    /// registry model **with Chroma lighting**. Models without it (the V3
    /// Mini) are never candidates: their vendor channel is unverified, and
    /// this protocol was recovered for the V3 Pro's firmware only.
    public static func candidateDevices(models: [DeviceModel] = DeviceRegistry.all())
        -> [IOHIDDevice] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        IOHIDManagerSetDeviceMatching(
            manager, [kIOHIDVendorIDKey: SeirenController.razerVendorID] as CFDictionary)
        // No IOHIDManagerOpen: enumeration works without it, and the TCC-gated
        // step is the per-device open inside `LightingSession.init`.
        guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else {
            return []
        }
        let pids = Set(models.filter(\.chromaLighting).map { Int($0.pid) })
        return set.filter {
            let pid = IOHIDDeviceGetProperty($0, kIOHIDProductIDKey as CFString) as? Int
            return pid.map(pids.contains) ?? false
        }
    }

    /// Find the attached Seiren's **vendor-channel** collection and open a
    /// session to it. One-shot helper for CLI use; the menu-bar app uses
    /// `LightingController` for hotplug tracking instead.
    public static func openFirst(models: [DeviceModel] = DeviceRegistry.all()) throws -> LightingSession {
        let candidates = candidateDevices(models: models)
        guard !candidates.isEmpty else { throw LightingError.noDevice }
        let pages = Set(models.filter(\.chromaLighting).map { Int($0.hidUsagePage) })
        // Strongly prefer the collection that declares the Razer vendor usage
        // page; fall back to any candidate only if none does.
        let device = candidates.first(where: { d in
            pages.contains(where: { carriesRazerChannel(d, usagePage: $0) })
        }) ?? candidates[0]
        return try LightingSession(device: device)
    }

    private func nextTxn() -> UInt8 {
        txn = txn == 255 ? 1 : txn + 1
        return txn
    }

    /// Send one command and wait for the device's reply. Until the session
    /// has a framing, a command tries each `Framing` candidate until the device
    /// answers; later commands reuse the winner. When every candidate fails with an I/O error, the
    /// last error is thrown, because the device was never reached.
    @discardableResult
    public func send(_ make: (UInt8) -> RazerReport) throws -> RazerReport.Reply {
        let report = make(nextTxn())
        let candidates = framing.map { [$0] } ?? Framing.allCases
        // A size the kernel rejects just disqualifies that framing candidate.
        var failures: [IOReturn] = []
        for candidate in candidates {
            switch try attempt(report, using: candidate) {
            case .reply(let reply):
                framing = candidate
                guard reply.isSuccess else {
                    throw LightingError.deviceRejected(reply.status)
                }
                return reply
            case .silent:
                break
            case .failed(let code):
                failures.append(code)
            }
        }
        if failures.count == candidates.count, let code = failures.last {
            throw LightingError.io(code)
        }
        throw LightingError.noReply
    }

    private enum Outcome {
        case reply(RazerReport.Reply)
        /// The report went out and no matching reply came back.
        case silent
        /// SET_REPORT or GET_REPORT failed with this code.
        case failed(IOReturn)
    }

    /// One SET_REPORT + reply-poll round with a specific framing. Throws only
    /// when access is denied, which no other framing can fix.
    private func attempt(_ report: RazerReport, using framing: Framing) throws -> Outcome {
        let wire = framing.wireBytes(for: report.encoded())
        let r = device.setFeatureReport(wire, reportID: SeirenV3ProLighting.hidReportID)
        if r == kIOReturnNotPermitted { throw LightingError.permissionDenied }
        guard r == kIOReturnSuccess else { return .failed(r) }

        // Poll for the echoed reply (~5 ms cadence, like Synapse, which
        // retries up to 30 times). BUSY (0x01) means "still processing" -
        // keep polling, it is not a rejection.
        for _ in 0..<30 {
            device.wait(microseconds: 5_000)
            let (g, buf) = device.getFeatureReport(reportID: SeirenV3ProLighting.hidReportID,
                                                   maxLength: RazerReport.bodyLength + 1)
            if g == kIOReturnNotPermitted { throw LightingError.permissionDenied }
            guard g == kIOReturnSuccess else { return .failed(g) }
            let read = Self.parseRead(from: buf, length: buf.count, matching: report, framing: framing)
            lastRead = read.bytes
            if let reply = read.reply { return .reply(reply) }
        }
        return .silent
    }

    /// Keep the bytes GET_REPORT returned for diagnostics. A matching, non-busy
    /// reply ends the poll. An incomplete, unrelated or busy reply needs another read.
    ///
    /// Both ID-stripped and ID-prefixed replies are tolerated (the counterpart
    /// of the send-side ambiguity). A real reply echoes our transaction id AND
    /// command class/id, and carries a known status - anything else at a given
    /// offset is a misparse (the report-ID byte 0x07 read at the wrong offset
    /// can otherwise masquerade as a status).
    static func parseRead(from buf: [UInt8], length: Int, matching report: RazerReport,
                          framing: Framing) -> (bytes: [UInt8], reply: RazerReport.Reply?) {
        let bytes = Array(buf.prefix(max(0, length)))
        // With an ID-prefixed send framing the reply is ID-prefixed too, so
        // prefer that offset; keep the other as a fallback.
        let offsets: [Int]
        switch framing {
        case .prefixed, .prefixedTrimmed: offsets = [1, 0]
        case .bare, .bareTrimmed: offsets = [0, 1]
        }
        for offset in offsets {
            if offset == 1, bytes.first != SeirenV3ProLighting.hidReportID { continue }
            let body = Array(bytes.dropFirst(offset).prefix(RazerReport.bodyLength))
            guard let reply = RazerReport.Reply(body: body),
                  reply.transactionId == report.transactionId,
                  reply.commandClass == report.commandClass,
                  reply.commandId == report.commandId,
                  RazerReport.ReplyStatus(rawValue: reply.status) != nil
            else { continue }
            return (bytes, reply.status == RazerReport.ReplyStatus.busy.rawValue ? nil : reply)
        }
        return (bytes, nil)
    }

    // MARK: High-level commands

    public struct DeviceInfo: Sendable {
        public var firmware: String
        public var serial: String
        public var mode: UInt8
        public var brightnessPercent: Int?
    }

    /// Read-only identification pass - the safe first thing to run on new
    /// hardware. The serial doubles as an end-to-end check of the whole report
    /// format (it must match the sticker / Synapse's value).
    public func probe() throws -> DeviceInfo {
        let fw = try send { RazerCommand.getFirmwareVersion(txn: $0) }
        let serial = try send { RazerCommand.getSerialNumber(txn: $0) }
        let mode = try send { RazerCommand.getDeviceMode(txn: $0) }
        let brightness = try? send { RazerCommand.getBrightness(txn: $0) }
        let serialString = String(bytes: serial.args.prefix(while: { $0 != 0 }),
                                  encoding: .ascii) ?? "?"
        return DeviceInfo(
            firmware: fw.args.count >= 2 ? "v\(fw.args[0]).\(fw.args[1])" : "?",
            serial: serialString,
            mode: mode.args.first ?? 0,
            brightnessPercent: brightness.map { Int($0.args.count >= 3 ? $0.args[2] : 0) * 100 / 255 }
        )
    }

    public func setEffect(_ effect: ChromaEffect, colors: [RGB] = []) throws {
        try send { RazerCommand.setEffect(effect, colors: colors, txn: $0) }
    }

    public func setBrightness(percent: Int) throws {
        try send { RazerCommand.setBrightness(percent: percent, txn: $0) }
    }

    /// Upload and display a full 12-LED ring frame.
    public func showFrame(_ colors: [RGB]) throws {
        try send { RazerCommand.customFrameRow(colors, txn: $0) }
        try send { RazerCommand.setEffect(.customFrame, txn: $0) }
    }

    public func setDeviceMode(_ mode: UInt8) throws {
        try send { RazerCommand.setDeviceMode(mode, txn: $0) }
    }
}

// MARK: - App-level controller

public protocol LightingControllerDelegate: AnyObject {
    func lightingControllerDidChange(_ controller: LightingController)
}

/// What the user asked the lights to do. Persist-friendly.
public struct LightingState: Equatable, Sendable {
    public var effect: ChromaEffect
    public var color: RGB?
    public var brightnessPercent: Int

    public init(effect: ChromaEffect, color: RGB? = nil, brightnessPercent: Int = 100) {
        self.effect = effect
        self.color = color
        self.brightnessPercent = brightnessPercent
    }
}

/// Tracks Seiren hotplug on the main run loop and (re)applies the user's
/// lighting choice - lighting state is volatile on the device, so it must be
/// re-asserted every attach, like the monitor engine does for monitoring.
///
/// `@MainActor` is the real confinement, not a convenience: the IOHIDManager
/// is scheduled on the main run loop, so its C hotplug callbacks arrive on
/// the main thread and re-enter the actor via `assumeIsolated`.
///
/// The exchange with the device is the one part that leaves the main actor.
/// A silent device takes over half a second to give up on, so `apply` and
/// `reassert` return at once and the exchange runs on a serial queue. Its
/// result comes back to the main actor, which then updates `lastError` and
/// tells the delegate.
@MainActor
public final class LightingController {
    public weak var delegate: LightingControllerDelegate?

    /// True while a Chroma-capable mic's vendor channel is attached.
    public var deviceConnected: Bool { currentDevice != nil }
    /// The registry model of the attached Razer mic, Chroma-capable or not;
    /// nil when none (or an unknown PID) is attached. Lets the UI tell "no mic
    /// plugged in" from "this mic has no Chroma lighting" (V3 Mini) and hide
    /// the Lighting controls for the latter instead of leaving them dangling.
    public private(set) var attachedModel: DeviceModel?
    public private(set) var lastError: LightingError? {
        didSet { if let lastError, lastError != oldValue { EventLog.shared.log(category: .lighting, message: "error: \(lastError)") } }
    }
    /// The state to keep asserted, or nil to leave the device untouched.
    public private(set) var desiredState: LightingState?

    private let hid: any LightingHIDManager
    private let clock: any EngineClock
    private let models: [DeviceModel]
    /// Vendor usage pages of the Chroma-capable models (the send path).
    private let usagePages: Set<Int>
    /// The device lighting is sent to: the most recently attached collection
    /// that takes lighting, or nil when none is attached.
    private var currentDevice: (any LightingHIDDevice)? {
        didSet { if currentDevice !== oldValue { framing = nil } }
    }
    /// Every attached HID collection that belongs to a registry model, with
    /// that model. One mic can surface as several IOHIDDevices (macOS may
    /// split its top-level collections), so `attachedModel` is derived from
    /// what remains rather than cleared on the first removal, and so is
    /// `currentDevice`. The model and whether the collection takes lighting
    /// are kept so that nothing asks the device for them again while an
    /// exchange is using the device.
    private var attachedDevices: [(device: any LightingHIDDevice, model: DeviceModel, takesLighting: Bool)] = []
    /// Monotonic token: a newer apply(), reassert() or attach, or the removal
    /// of the current device, invalidates any older retry chain, so stale
    /// retries can't overwrite a fresher user choice or pile up after
    /// repeated wakes.
    private var assertGeneration = 0
    /// The next retry of the current chain, while it waits out its interval.
    private var retryTimer: (any EngineTimer)?
    /// Every exchange with a device runs here, one at a time, so the main
    /// thread never waits for a reply and two changes never talk to the
    /// device at once.
    private let exchangeQueue = DispatchQueue(label: "SeirenKit.LightingController.exchange")
    /// True from handing an exchange to `exchangeQueue` until its result is
    /// back on the main actor.
    private var exchangeInFlight = false
    /// A change was asked for while an exchange was in flight. One more
    /// exchange follows it, with the state desired by then, so the device
    /// ends in the latest state and a change that never started is not sent.
    private var assertQueued = false
    /// What to run after the queued exchange: the next step of the retry
    /// chain that asked for it.
    private var queuedCompletion: (@MainActor @Sendable () -> Void)?
    /// The framing `currentDevice` last answered. Later exchanges send every
    /// command with it alone. Nil until the device has answered once.
    private var framing: LightingSession.Framing?

    public convenience init(models: [DeviceModel] = DeviceRegistry.all()) {
        self.init(models: models, hid: IOKitLightingManager())
    }

    /// The same controller over any `LightingHIDManager` and `EngineClock`.
    /// Tests pass fakes.
    package init(models: [DeviceModel] = DeviceRegistry.all(), hid: any LightingHIDManager,
                 clock: any EngineClock = SystemClock()) {
        self.models = models
        usagePages = Set(models.filter(\.chromaLighting).map { Int($0.hidUsagePage) })
        self.hid = hid
        self.clock = clock
    }

    /// Start tracking hotplug. Nothing opens a device until `apply` or an
    /// attach with a desired state, so users who never touch Lighting never
    /// see the Input Monitoring prompt.
    public func start() {
        hid.start(attached: { [weak self] in self?.attached($0) },
                  removed: { [weak self] in self?.removed($0) })
    }

    /// Apply (and remember) a lighting state. Passing the state again after a
    /// replug is handled automatically.
    public func apply(_ state: LightingState) {
        desiredState = state
        supersedeRetries()
        assertDesiredState()
    }

    /// Re-assert the desired state after system wake. The mic's firmware
    /// reverts to its built-in spectrum effect when USB power drops during
    /// sleep, and wake usually does NOT re-enumerate the device - no attach
    /// callback fires, so without this the user's choice stays lost until a
    /// replug or app restart. The device can also answer late for a few
    /// seconds after wake, so transient failures retry on a fixed interval.
    /// An attach runs the same retry chain, because a replugged device can
    /// answer late too.
    ///
    /// No-op until the user has ever configured lighting (`desiredState`
    /// nil), preserving the "never touch an unconfigured device" contract.
    public func reassert(attempts: Int = 5, interval: TimeInterval = 1.5) {
        guard desiredState != nil else { return }
        supersedeRetries()
        attemptReassert(remaining: attempts, interval: interval,
                        generation: assertGeneration)
    }

    /// End the current retry chain. Cancelling the timer is not enough: its
    /// action may already be queued, and an exchange still in flight would
    /// schedule the next retry when it ends. Both check the generation.
    private func supersedeRetries() {
        assertGeneration &+= 1
        retryTimer?.cancel()
        retryTimer = nil
    }

    private func attemptReassert(remaining: Int, interval: TimeInterval,
                                 generation: Int) {
        guard generation == assertGeneration else { return }  // superseded
        assertDesiredState { [weak self] in
            guard let self, generation == self.assertGeneration,
                  let error = self.lastError, Self.isTransient(error), remaining > 1
            else { return }
            self.retryTimer = self.clock.schedule(after: interval, repeats: false) { [weak self] in
                self?.attemptReassert(remaining: remaining - 1, interval: interval,
                                      generation: generation)
            }
        }
    }

    /// Errors worth retrying after a wake or an attach. `.noDevice` is
    /// deliberately not transient: reconnection is the attach callback's job,
    /// and it starts a retry chain of its own. `.permissionDenied` is TCC -
    /// retrying can't fix it.
    nonisolated static func isTransient(_ error: LightingError) -> Bool {
        switch error {
        case .io, .noReply, .deviceRejected: return true
        case .noDevice, .permissionDenied: return false
        }
    }

    private func attached(_ device: any LightingHIDDevice) {
        guard let model = Self.model(of: device, in: models)
        else { return }   // some other Razer device (keyboard/mouse) - ignore
        // Only a Chroma-capable model's vendor-channel collection is ever
        // opened or written to. Each top-level HID collection arrives as its
        // own device; only the Razer vendor-channel one takes control reports.
        let takesLighting = model.chromaLighting && usagePages.contains(where: device.carriesUsagePage)
        attachedDevices.append((device, model, takesLighting))
        if takesLighting {
            currentDevice = device
            reassert()
        }
        refreshAttachedModel()
        notify()
    }

    private func removed(_ device: any LightingHIDDevice) {
        guard let index = attachedDevices.firstIndex(where: { $0.device === device })
        else { return }
        attachedDevices.remove(at: index)
        if device === currentDevice {
            supersedeRetries()
            currentDevice = attachedDevices.last(where: \.takesLighting)?.device
            if currentDevice != nil { reassert() }
        }
        refreshAttachedModel()
        notify()
    }

    /// The registry model for a HID device's product ID, if any.
    private static func model(of device: any LightingHIDDevice, in models: [DeviceModel]) -> DeviceModel? {
        guard let pid = device.productID else { return nil }
        return models.first { Int($0.pid) == pid }
    }

    /// Re-derive `attachedModel`: the Chroma device we hold wins; otherwise the
    /// most recently attached registry collection still present.
    private func refreshAttachedModel() {
        let anchor = attachedDevices.last { $0.device === currentDevice } ?? attachedDevices.last
        attachedModel = anchor?.model
    }

    /// Send the desired state to the attached device, without waiting for it.
    /// The exchange runs on `exchangeQueue`. When it ends, the main actor
    /// records the result in `lastError`, tells the delegate, and then runs
    /// `completion`. With no device attached all of that happens before this
    /// returns. While another exchange is in flight, this one is queued behind
    /// it, and a newer request takes the place of a queued one.
    private func assertDesiredState(then completion: (@MainActor @Sendable () -> Void)? = nil) {
        guard let state = desiredState else { return }
        guard !exchangeInFlight else {
            assertQueued = true
            // The chain a queued completion belongs to is superseded by the
            // request that takes its place, so the completion goes with it.
            queuedCompletion = completion
            return
        }
        guard let device = currentDevice else {
            lastError = .noDevice
            notify()
            completion?()
            return
        }
        exchangeInFlight = true
        exchangeQueue.async { [weak self, framing] in
            let outcome = Self.exchange(state, with: device, framing: framing)
            Task { @MainActor in
                self?.exchangeFinished(outcome, with: device, then: completion)
            }
        }
    }

    /// What one exchange ended with: its error, if any, and the framing the
    /// device answered, if it answered.
    private struct ExchangeOutcome: Sendable {
        var error: LightingError?
        var framing: LightingSession.Framing?
    }

    /// Open the device and send `state` to it. Blocks until the device has
    /// answered or the session gives up, so it runs on `exchangeQueue`.
    private nonisolated static func exchange(_ state: LightingState, with device: any LightingHIDDevice,
                                             framing: LightingSession.Framing?) -> ExchangeOutcome {
        let session: LightingSession
        do {
            session = try LightingSession(device: device, framing: framing)
        } catch {
            return ExchangeOutcome(error: error as? LightingError ?? .noReply, framing: framing)
        }
        do {
            // Effect first - it is the visible change; a brightness hiccup
            // afterwards must not leave the ring stuck in the previous effect.
            switch state.effect {
            case .static:
                try session.setEffect(.static, colors: state.color.map { [$0] } ?? [RGB(0, 255, 0)])
            case .breathing:
                try session.setEffect(.breathing, colors: state.color.map { [$0] } ?? [])
            default:
                try session.setEffect(state.effect)
            }
            try session.setBrightness(percent: state.brightnessPercent)
            return ExchangeOutcome(error: nil, framing: session.framing)
        } catch {
            return ExchangeOutcome(error: error as? LightingError ?? .noReply, framing: session.framing)
        }
    }

    private func exchangeFinished(_ outcome: ExchangeOutcome, with device: any LightingHIDDevice,
                                  then completion: (@MainActor @Sendable () -> Void)?) {
        exchangeInFlight = false
        if device === currentDevice { framing = outcome.framing }
        lastError = outcome.error
        notify()
        completion?()
        if assertQueued {
            assertQueued = false
            let queued = queuedCompletion
            queuedCompletion = nil
            assertDesiredState(then: queued)
        }
    }

    private func notify() { delegate?.lightingControllerDidChange(self) }
}
