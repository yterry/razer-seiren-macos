import CoreAudio
import Darwin
import Foundation
import SeirenDSP

// MonitorEngine — software headphone monitoring for a Razer Seiren on macOS.
//
// Why this exists: the Seiren's hardware sidetone is a USB-Audio Class
// Feature-Unit control that macOS does not let us drive (AppleUSBAudio claims
// the audio interface exclusively, and Apple's Core Audio play-through is not
// wired to the device's hardware mix — both proven with seiren-probe). So we do
// it in software: a single full-duplex AudioDeviceIOProc on the Seiren copies
// mic input straight to the headphone output. Latency is ~one audio buffer.
//
// Jack-less models (the V3 Mini) are input-only Core Audio devices: there is
// no headphone output, so no monitor. They are still fully served by the
// creator path - the same IOProc reads the mic and writes the processed voice
// to the Seiren FX virtual device, which is where the EQ and noise suppression
// reach OBS / Zoom / Discord. The engine detects the missing output at runtime
// (`deviceHasHeadphoneOutput`) rather than keying on a model list.
//
// Real-time discipline: the IOProc (`monitorIOProc`) runs on Core Audio's
// real-time thread. It must not allocate, lock, call into the Objective-C or
// Swift runtimes, or touch any non-`Sendable`/refcounted state. It only reads
// plain C buffers, and the level and diagnostics it shares with the main thread
// are C11 atomics in SeirenDSP (`seiren_route_*`). Everything else — device
// discovery, start/stop, hotplug, auto-mode polling — happens on the main thread.

/// Delegate notified (on the main actor) whenever the engine's observable state
/// changes: state, connected device name, mode, or level.
@MainActor public protocol MonitorEngineDelegate: AnyObject {
    func monitorEngineDidChange(_ engine: MonitorEngine)
}

// MARK: - Real-time globals (read by the audio thread)

// How many leading output buffers belong to the source: 1 on a V3 Pro, 0 on
// a jack-less V3 Mini. A Seiren gets the monitor branch × level; other sources
// get silence. Every buffer after them is Seiren FX and gets broadcast at unity.
// Written before AudioDeviceStart, read on the RT thread. Internal
// (not private) so the RT proc can be driven with synthetic buffers in tests.
nonisolated(unsafe) var gMonitorOutBuffers: Int32 = 1
// A fallback headset can contribute outputs, but must never play its mic back.
nonisolated(unsafe) var gMonitorEnabled = true

// The monitor level each callback ended its last buffer with, so the next one
// can ramp from there: a jump between two buffers is a click. Negative until
// the first buffer of a route, which starts at the current level. One each,
// because both callbacks run while direct monitoring hands over to Seiren FX.
// Owned by the audio thread while its callback runs; the main thread resets it
// only before that callback's device starts.
nonisolated(unsafe) private var gDirectLastLevel: Float = -1
nonisolated(unsafe) private var gRouteLastLevel: Float = -1

// Route diagnostics live in SeirenDSP's atomics, read on the main thread
// through `MonitorEngine.routeDiagnostics`. The callback count also feeds the
// stall check through `AudioHardware.routeCallbackCount`. While the direct
// monitor hands over to Seiren FX, both procs count into it at once.

/// Output-only standby never reads the input buffers or touches route state.
nonisolated(unsafe) let standbyIOProc: AudioDeviceIOProc = {
    (_, _, _, _, outData, _, _) -> OSStatus in
    for buffer in UnsafeMutableAudioBufferListPointer(outData) {
        if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
    }
    return noErr
}

/// A microphone sample, or zero if it is NaN, infinite or too large to be
/// audio: a magnitude above 4.0, which is 12 dB above full scale. A NaN fails
/// the comparison too. Bare comparisons, so it is safe on the audio thread.
@inline(__always) private func finiteOrZero(_ sample: Float) -> Float {
    (sample < 0 ? -sample : sample) <= 4 ? sample : 0
}

/// The gain for one frame of a buffer that moves in a straight line from the
/// `last` level to `level`, which it reaches on the last of its `frames`.
/// Exactly `level` when the two are equal. Safe on the audio thread.
@inline(__always) private func rampedGain(from last: Float, to level: Float, frame: Int, of frames: Int) -> Float {
    last + (level - last) * (Float(frame + 1) / Float(frames))
}

/// The RT callback: fan input channel 0 to every output channel, scaled by the
/// monitor level, ramped when it changed; zero any trailing/extra output frames
/// so we never emit stale buffer contents. RT-safe: no allocation, no locks, no
/// runtime calls.
nonisolated(unsafe) let monitorIOProc: AudioDeviceIOProc = {
    (_, _, inData, _, outData, _, _) -> OSStatus in
    let outBL = UnsafeMutableAudioBufferListPointer(outData)
    let inBL = UnsafeMutableAudioBufferListPointer(
        UnsafeMutablePointer(mutating: inData))
    seiren_route_record_callback(UInt32(inBL.count), UInt32(outBL.count))

    // No usable input this cycle → emit silence rather than garbage.
    guard inBL.count > 0, let srcRaw = inBL[0].mData else {
        for b in outBL { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        return noErr
    }

    let src = inBL[0]
    let srcCh = max(Int(src.mNumberChannels), 1)
    let s = srcRaw.assumingMemoryBound(to: Float.self)
    let srcFrames = Int(src.mDataByteSize) / (MemoryLayout<Float>.size * srcCh)
    let level = seiren_route_monitor_level()
    let lastLevel = gDirectLastLevel < 0 ? level : gDirectLastLevel
    gDirectLastLevel = level

    var peak: Float = 0
    var pf = 0
    while pf < srcFrames {
        let v = finiteOrZero(s[pf * srcCh])
        let a = v < 0 ? -v : v
        if a > peak { peak = a }
        pf += 1
    }
    seiren_route_record_input_level(peak)
    seiren_dsp_record_input_peak(peak)

    for bi in 0..<outBL.count {
        let out = outBL[bi]
        guard let dstRaw = out.mData else { continue }
        let dstCh = max(Int(out.mNumberChannels), 1)
        let d = dstRaw.assumingMemoryBound(to: Float.self)
        let dstFrames = Int(out.mDataByteSize) / (MemoryLayout<Float>.size * dstCh)
        let frames = min(srcFrames, dstFrames)

        var f = 0
        while f < frames {
            let gain = rampedGain(from: lastLevel, to: level, frame: f, of: srcFrames)
            let sample = finiteOrZero(s[f * srcCh]) * gain   // mic = input channel 0
            var c = 0
            while c < dstCh { d[f * dstCh + c] = sample; c += 1 }
            f += 1
        }
        // Zero any output frames we didn't fill (input shorter than output).
        var z = frames
        while z < dstFrames {
            var c = 0
            while c < dstCh { d[z * dstCh + c] = 0; c += 1 }
            z += 1
        }
    }
    return noErr
}

// Mono scratch holding the mic after EQ, shared by `routeIOProc`. Allocated once
// (process lifetime) so the RT thread never allocates and there is no free race.
nonisolated(unsafe) private var gScratch: UnsafeMutablePointer<Float>?     // broadcast branch (→ SeirenFX)
nonisolated(unsafe) private var gScratchMon: UnsafeMutablePointer<Float>?  // monitor branch (→ headphones)
nonisolated(unsafe) private var gScratchCapacity: Int = 0

/// The RT callback for the *creator* path: runs on a private aggregate device
/// {source, SeirenFX}. Reads the source mic (aggregate input buffer 0, ch0),
/// applies the EQ in C (`seiren_dsp_process`), then fans the processed mono mic
/// to the output buffers: the first `gMonitorOutBuffers` belong to the source,
/// with monitoring (× level) for Seirens and silence for other mics. The rest
/// are SeirenFX (unity, so OBS/Zoom record the processed voice). Buffer order
/// is the aggregate's sub-device order [source, SeirenFX], one per stream,
/// verified on hardware, so a jack-less mic (no output streams) puts
/// SeirenFX at buffer 0. RT-safe: no allocation, no locks, no Swift-runtime
/// calls; the only non-trivial call is the C DSP function.
nonisolated(unsafe) let routeIOProc: AudioDeviceIOProc = {
    (_, _, inData, _, outData, _, _) -> OSStatus in
    let outBL = UnsafeMutableAudioBufferListPointer(outData)
    let inBL = UnsafeMutableAudioBufferListPointer(
        UnsafeMutablePointer(mutating: inData))
    seiren_route_record_callback(UInt32(inBL.count), UInt32(outBL.count))

    guard inBL.count > 0, let micRaw = inBL[0].mData,
          let fxBuf = gScratch, let monBuf = gScratchMon else {
        for b in outBL { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        return noErr
    }

    let micCh = max(Int(inBL[0].mNumberChannels), 1)
    let mic = micRaw.assumingMemoryBound(to: Float.self)
    let avail = Int(inBL[0].mDataByteSize) / (MemoryLayout<Float>.size * micCh)
    let frames = min(avail, gScratchCapacity)
    let monitorBuffers = Int(gMonitorOutBuffers)

    // Shared front of the chain: mic channel 0 → gate (gate is zero-latency).
    // The raw-input peak is tracked here, before any processing, so the probe
    // can tell "mic is silent / muted" from "gate closed". A NaN, infinite or
    // oversized sample enters as silence, so it cannot stick in the gate or EQ
    // state.
    var peak: Float = 0
    var f = 0
    while f < frames {
        let v = finiteOrZero(mic[f * micCh])
        fxBuf[f] = v
        let a = v < 0 ? -v : v
        if a > peak { peak = a }
        f += 1
    }
    if peak > 0 && seiren_route_first_input_time() == 0 {
        seiren_route_record_first_input(mach_absolute_time())
    }
    seiren_route_record_input_level(peak)
    seiren_dsp_record_input_peak(peak)
    seiren_dsp_gate(fxBuf, Int32(frames), 1)                 // no-op if gate off

    // Monitor branch (what you hear): EQ only, NO Studio, so it stays
    // low-latency. Independent EQ state bank 0. Skipped for other mics and
    // Seirens without a headphone output.
    if gMonitorEnabled && monitorBuffers > 0 {
        var m = 0
        while m < frames { monBuf[m] = fxBuf[m]; m += 1 }
        seiren_dsp_process_mono(monBuf, Int32(frames), 0)    // no-op once EQ off has faded in
    }

    // Broadcast branch (what apps record via SeirenFX): Studio denoise then EQ.
    // The ~30 ms Studio latency lives here only. Independent EQ state bank 1.
    seiren_dsp_studio_process(fxBuf, Int32(frames), seiren_route_studio_96k())  // no-op if Studio off
    seiren_dsp_process_mono(fxBuf, Int32(frames), 1)        // no-op once EQ off has faded in

    let level = seiren_route_monitor_level()
    let lastLevel = gRouteLastLevel < 0 ? level : gRouteLastLevel
    gRouteLastLevel = level
    var broadcastPeak: Float = 0
    for bi in 0..<outBL.count {
        let out = outBL[bi]
        guard let dstRaw = out.mData else { continue }
        let dstCh = max(Int(out.mNumberChannels), 1)
        let d = dstRaw.assumingMemoryBound(to: Float.self)
        let dstFrames = Int(out.mDataByteSize) / (MemoryLayout<Float>.size * dstCh)
        // Leading source buffers carry the Seiren monitor or silence; the
        // remaining buffers carry the denoised broadcast at unity.
        let isMonitor = bi < monitorBuffers
        if isMonitor && !gMonitorEnabled {
            memset(dstRaw, 0, Int(out.mDataByteSize))
            continue
        }
        let src = isMonitor ? monBuf : fxBuf
        let n = min(frames, dstFrames)

        var ff = 0
        while ff < n {
            let gain = isMonitor ? rampedGain(from: lastLevel, to: level, frame: ff, of: frames) : 1
            let s = src[ff] * gain
            if !isMonitor {
                let magnitude = s < 0 ? -s : s
                if magnitude > broadcastPeak { broadcastPeak = magnitude }
            }
            var c = 0
            while c < dstCh { d[ff * dstCh + c] = s; c += 1 }
            ff += 1
        }
        var z = n
        while z < dstFrames {
            var c = 0
            while c < dstCh { d[z * dstCh + c] = 0; c += 1 }
            z += 1
        }
    }
    seiren_dsp_record_broadcast_peak(broadcastPeak)
    return noErr
}

// MARK: - MonitorEngine

/// Routes a physical mic through FX, with headphone monitoring for Seirens.
/// Other mics are opened only while an app records from FX, in either enabled
/// mode, so the recording indicator stays off when the processed voice is idle.
///
/// Modes (user intent, persisted by the app):
///  - `.off`    — not monitoring.
///  - `.always` — monitor whenever the Seiren is present. The macOS recording
///                indicator stays on the whole time (we hold the mic open).
///  - `.auto`   — monitor *only while another app is recording from the Seiren*
///                (e.g. a Zoom/Teams call). The recording indicator is then on
///                only during calls — when it would be on anyway. Uses the
///                macOS 14+ per-process audio API; on older macOS it falls back
///                to behaving like `.always`.
///
/// `state` is the *actual* state; the engine reconciles it against `mode`, the
/// host's microphone access, and what hardware/other-apps are present, driven by
/// a `kAudioHardwarePropertyDevices` hotplug listener plus (in `.auto`, or
/// while the host sets `watchesRecorders`) a low-rate poll of recording
/// processes. Hosts call `recheckMicrophoneAccess()`
/// when the authorization may have changed outside the app.
/// A start that ends in `.failed` also schedules one reconcile for the moment
/// its backoff expires (`startRetryDelay`), so it recovers with no hardware event.
/// A Seiren FX start that fails while direct monitoring comes up in its place
/// sets `fxRouteFailure` and is retried with the same backoff.
/// A running route whose IOProc has not been called for 6 s is torn down
/// and counts as a failed start with `kAudioHardwareNotRunningError`.
///
/// Threading: this is a `@MainActor` type. All public API and Core Audio device
/// management runs on the main thread. The RT-thread code is the free
/// functions `monitorIOProc`, `routeIOProc` and `standbyIOProc`, which share
/// state with this class only through SeirenDSP's lock-free C functions and
/// the globals written before their device starts.
@MainActor
public final class MonitorEngine {

    public enum Mode: String, Equatable, Sendable {
        case off, always, auto
    }

    public enum MicrophoneAccess: Equatable, Sendable {
        case granted, denied, undetermined
    }

    public enum State: Equatable {
        case stopped            // mode .off
        case running            // IOProc live: monitor and/or FX broadcast
        case waiting            // armed, no app recording from a trigger device
        case noDevice           // enabled but no eligible source
        /// A jack-less Seiren (V3 Mini) is attached but Seiren FX isn't
        /// installed: with no headphone output to monitor to and no virtual
        /// device to carry the processed mic, there is nowhere to route. Clears
        /// by itself once the driver is installed (coreaudiod's restart fires
        /// the hotplug listener).
        case needsFX
        case permissionDenied   // TCC: Microphone access not granted
        case failed(Int32)      // a start failed, with this Core Audio OSStatus
    }

    // MARK: Observable state

    public private(set) var state: State = .stopped {
        didSet {
            guard state != oldValue else { return }
            EventLog.shared.log(category: .engine, message: "state \(oldValue) -> \(state)")
            notify()
        }
    }
    public enum InputPreference: Equatable, Sendable {
        case automatic
        case device(uid: String)
    }

    public struct InputDevice: Equatable, Sendable {
        public var uid: String
        public var name: String
        public var isSeiren: Bool
    }

    /// Other mics must stay closed while FX is idle, which requires the
    /// per-process recording API introduced in macOS 14.
    public private(set) var otherInputsSupported = false {
        didSet { if otherInputsSupported != oldValue { notify() } }
    }

    public private(set) var inputPreference: InputPreference = .automatic
    public private(set) var availableInputs: [InputDevice] = [] {
        didSet { if availableInputs != oldValue { notify() } }
    }
    public private(set) var activeSource: InputDevice? {
        didSet {
            guard activeSource != oldValue else { return }
            let device = activeSource.flatMap { hardware.device(forUID: $0.uid) }
                .flatMap(hardware.diagnosticsDevice)
            EventLog.shared.log(category: .engine, message: device.map { "source: \(device: $0)" }
                ?? (activeSource == nil ? "source: none" : "source: a device that is no longer listed"))
            notify()
        }
    }

    public var includeStreamMixInTriggers = false {
        didSet { if includeStreamMixInTriggers != oldValue { reconcile() } }
    }

    /// Only a Seiren with an output can be monitored. Other mics use FX without
    /// playing back into their own speakers or headphones. With no source, the
    /// default (true) preserves the headphone-equipped Seiren's controls.
    public private(set) var deviceHasHeadphoneOutput = true {
        didSet { if deviceHasHeadphoneOutput != oldValue { notify() } }
    }

    /// Whether the microphone in use, or the one that would be used in Off, is
    /// a Seiren with a headphone jack. False with no source, unlike
    /// `deviceHasHeadphoneOutput`.
    public var seirenHasHeadphoneOutput: Bool {
        selectedSource.map { $0.isSeiren && $0.device.hasOutput } ?? false
    }

    /// Live counters from the RT proc since the route last started, for
    /// `seiren-probe route` and bug reports: proves the IOProc is cycling,
    /// shows the buffer layout the aggregate handed us, and whether the mic is
    /// delivering signal at all.
    public struct RouteDiagnostics: Equatable, Sendable {
        /// IOProc invocations so far.
        public var callbacks: Int
        /// Input / output AudioBuffers per cycle (one per stream).
        public var inputBuffers: Int
        public var outputBuffers: Int
        /// Leading output buffers owned by the source (silent for other mics).
        public var monitorBuffers: Int
        /// Highest |sample| seen on the raw mic (linear, 0…1).
        public var inputPeak: Float
        /// Nominal rate of the device the proc runs on.
        public var sampleRate: Double
    }

    /// Largest magnitude sent to Seiren FX since the previous read.
    public func takeBroadcastPeak() -> Float { seiren_dsp_take_broadcast_peak() }

    /// What the level bar shows for the time since the previous read: the
    /// voice sent to Seiren FX or, during direct monitoring, the raw microphone
    /// before the monitor volume. `inputClipped` is true when the raw
    /// microphone reached full scale on either route.
    public func takeMeterReading() -> (peak: Float, inputClipped: Bool) {
        let input = seiren_dsp_take_input_peak()
        let broadcast = takeBroadcastPeak()
        return (isRoutingThroughFX ? broadcast : input, input >= 0.999)
    }

    public var routeDiagnostics: RouteDiagnostics {
        RouteDiagnostics(callbacks: Int(seiren_route_callbacks()),
                         inputBuffers: Int(seiren_route_input_buffers()),
                         outputBuffers: Int(seiren_route_output_buffers()),
                         monitorBuffers: Int(gMonitorOutBuffers),
                         inputPeak: seiren_route_input_level(),
                         sampleRate: liveSampleRate)
    }

    public private(set) var mode: Mode = .off {
        didSet {
            guard mode != oldValue else { return }
            EventLog.shared.log(category: .engine, message: "mode \(oldValue.rawValue) -> \(mode.rawValue)")
            notify()
        }
    }

    /// Monitor gain, 0...1. Applied live to the RT proc and (by the app)
    /// persisted. Setting it is cheap and safe at any time. A NaN or infinite
    /// value is ignored. At 0 the app does not monitor, so the microphone's
    /// own monitoring is left on, and it is turned off or back on when the
    /// level leaves or reaches 0.
    public var level: Float {
        get { seiren_route_monitor_level() }
        set {
            guard newValue.isFinite else { return }
            let clamped = min(max(newValue, 0), 1)
            let previous = level
            guard clamped != previous else { return }
            seiren_route_set_monitor_level(clamped)
            if previous == 0 {
                turnOffPlayThrough()
            } else if clamped == 0 {
                restorePlayThrough()
            }
            notify()
        }
    }

    public weak var delegate: MonitorEngineDelegate?

    // MARK: EQ (creator path only — requires SeirenFX)

    /// Whether the parametric EQ is active. Takes effect only when routing
    /// through SeirenFX (the EQ shapes the mic that other apps record, and your
    /// headphone monitor). With no SeirenFX installed this is inert.
    public var eqEnabled: Bool { eqEngine.isEnabled }

    /// The active EQ preset (Flat / Podcast / Studio / Broadcast).
    public var eqPreset: EQPreset { eqEngine.preset }

    /// True when a SeirenFX virtual device is installed, so EQ + broadcast to
    /// other apps are available. The UI uses this to explain the EQ is inert
    /// (or prompt to install the driver) when false.
    public var fxAvailable: Bool { hardware.fxOutputDevice() != nil }

    public var fxNeedsReinstall: Bool {
        hardware.fxDevice() != nil && hardware.device(forUID: Self.fxFeederUID) == nil
    }

    /// True when the live IOProc is routing through SeirenFX (vs the direct
    /// monitor fallback). EQ and broadcast are effective only when this is true.
    public private(set) var isRoutingThroughFX = false {
        didSet { if isRoutingThroughFX != oldValue { notify() } }
    }

    /// The status of the last failed Seiren FX start while direct monitoring
    /// runs in its place, nil otherwise. While it is set, apps recording
    /// Seiren FX hear silence and the Seiren FX start is retried.
    public private(set) var fxRouteFailure: Int32? {
        didSet {
            guard fxRouteFailure != oldValue else { return }
            if let fxRouteFailure {
                EventLog.shared.log(category: .route, message: "fx route failed status=\(fxRouteFailure); " +
                    "direct monitoring continues")
            }
            notify()
        }
    }

    public private(set) var isStandbyRunning = false {
        didSet { if isStandbyRunning != oldValue { notify() } }
    }

    /// Routes torn down because their IOProc stopped being called, over this
    /// engine's lifetime. For bug reports only.
    public private(set) var routeStalls = 0

    /// Bundle IDs of the apps the last reconcile found recording from a trigger
    /// device, which is what Auto decides on, or nil when macOS cannot tell
    /// (before macOS 14). For bug reports only.
    public private(set) var recordingBundleIDs: [String]?

    /// A process of another app that records a Seiren, Seiren FX or both.
    package struct Recorder: Equatable, Sendable {
        package var pid: pid_t
        package var bundleID: String?
        package var executablePath: String?
        package var recordsSeiren: Bool
        package var recordsFX: Bool

        package init(pid: pid_t, bundleID: String?, executablePath: String?, recordsSeiren: Bool, recordsFX: Bool) {
            self.pid = pid
            self.bundleID = bundleID
            self.executablePath = executablePath
            self.recordsSeiren = recordsSeiren
            self.recordsFX = recordsFX
        }
    }

    /// What the last reconcile found, in every mode, ordered by process ID.
    /// Empty before macOS 14, which cannot tell.
    package private(set) var recorders: [Recorder] = [] {
        didSet { if recorders != oldValue { notify() } }
    }

    /// True while the host shows `recorders`. They are then checked at the
    /// Auto poll's pace in every mode. Otherwise only a mode that needs the
    /// poll runs it, and `recorders` is as old as the last reconcile.
    public var watchesRecorders = false {
        didSet { updateAutoTimer() }
    }

    public func setEQEnabled(_ on: Bool) {
        guard on != eqEngine.isEnabled else { return }
        eqEngine.setEnabled(on)
        notify()
    }

    public func setEQPreset(_ preset: EQPreset) {
        guard preset != eqEngine.preset else { return }
        eqEngine.setPreset(preset)
        notify()
    }

    // MARK: Noise suppression (creator path only — requires SeirenFX)

    /// Noise-suppression engine. Like the EQ, both modes are effective only on
    /// the SeirenFX route (see the header above); the direct-monitor fallback
    /// does no processing.
    ///  - `.gate`   — zero-latency downward gate (no model, no added latency).
    ///  - `.studio` — RNNoise neural denoiser ("Studio Denoise" in the UI),
    ///    ~30 ms latency; runs at 48 kHz natively or 96 kHz via 2:1 resampling.
    public enum NoiseSuppression: String, Equatable, Sendable {
        case off, gate, studio
    }

    public private(set) var noiseSuppression: NoiseSuppression = .off

    /// The gate thresholds offered for a quiet, a normal and a noisy room, in dBFS.
    public static let gateThresholds: [Float] = [-60, -50, -40]
    nonisolated public static let defaultGateThreshold: Float = -50

    /// Gate open/close threshold in dBFS. Speech above this opens the gate;
    /// quiet room noise below it is muted.
    public private(set) var gateThreshold: Float = MonitorEngine.defaultGateThreshold

    /// True when the live device rate lets RNNoise run (48 kHz native, or
    /// 96 kHz via the 2:1 resampler). At other rates Studio falls back to gate.
    public var studioAvailable: Bool {
        eqEngine.sampleRate == 48000 || eqEngine.sampleRate == 96000
    }

    public func setNoiseSuppression(_ ns: NoiseSuppression) {
        guard ns != noiseSuppression else { return }
        noiseSuppression = ns
        applyNoiseSuppression()
        notify()
    }

    /// Sets the gate threshold to one of `gateThresholds`; any other value is
    /// ignored. A gate that is in use takes it at once, without a route restart.
    public func setGateThreshold(_ dBFS: Float) {
        guard Self.gateThresholds.contains(dBFS), dBFS != gateThreshold else { return }
        gateThreshold = dBFS
        if wantsGate { applyGate() }
        notify()
    }

    /// Studio needs 48k/96k; at any other rate it falls back to the gate so the
    /// user still gets *some* suppression. gate and studio are mutually exclusive.
    private var wantsGate: Bool {
        noiseSuppression == .gate || (noiseSuppression == .studio && !studioAvailable)
    }

    /// Push the NS selection to the C gate + RNNoise at the live sample rate.
    private func applyNoiseSuppression() {
        let wantStudio = noiseSuppression == .studio && studioAvailable
        seiren_route_set_studio_96k(eqEngine.sampleRate == 96000 ? 1 : 0)
        applyGate()
        seiren_dsp_set_studio(wantStudio ? 1 : 0)
    }

    /// Kept apart from `seiren_dsp_set_studio`, which creates a new denoiser
    /// state on every call that turns Studio on.
    private func applyGate() {
        seiren_dsp_set_gate(wantsGate ? 1 : 0, gateThreshold, Float(eqEngine.sampleRate))
    }

    // MARK: Private

    private let deviceNameMatch: String
    private let preferredBufferFrames: UInt32?
    private let autoPollInterval: TimeInterval
    private let fallbackEnabled: Bool
    private let microphoneAccess: (@MainActor () -> MicrophoneAccess)?
    private let settings: Settings?
    private let hardware: any AudioHardware
    private let clock: any EngineClock
    private var lastMicrophoneAccess: MicrophoneAccess?
    private var selectedSource: Source?
    private var procRoute: RouteIdentity?
    private var observedFXDeviceID: AudioObjectID?
    private var isShutdown = false
    private var procID: AudioDeviceIOProcID?      // live IOProc, if running
    private var procDeviceID: AudioObjectID?      // device the IOProc is attached to (Seiren or aggregate)
    private var requestedBufferFrames: UInt32?    // size last requested on `procDeviceID`
    private var aggregateID: AudioObjectID?       // private aggregate, when routing through SeirenFX
    /// An aggregate of ours that the HAL failed to destroy. It still holds
    /// `aggregateUID`, so it is destroyed again before another is created.
    private var undestroyedAggregateID: AudioObjectID?
    private var liveSampleRate: Double = 0        // rate of the device the proc runs on (diagnostics)
    private var autoTimer: (any EngineTimer)?
    /// Whether the last reconcile found that the route depends on the poll.
    private var routeNeedsPoll = false
    private(set) var startFailure: StartFailure?
    private var retryTimer: (any EngineTimer)?
    private var retryGeneration = 0
    var isRetryScheduled: Bool { retryTimer != nil }
    private var stallTimer: (any EngineTimer)?
    private var stallGeneration = 0
    private var stallLastCount = 0
    private var stallLastChange: TimeInterval = 0
    /// The failure the last stall recorded. A start that works clears
    /// `startFailure`, so this carries the count of consecutive stalls across
    /// the restarts in between. Cleared once a route's callbacks are seen.
    private var stallFailure: StartFailure?
    private var recorderAbsentSince: TimeInterval?
    private var routeWasRecorderDriven = false
    private var lastRecorderPresence: Bool?
    private var startupLogTimer: (any EngineTimer)?
    private var routeStartedAt: UInt64?
    private var standbyAllowed = true
    private var standbySuspendReason: EventLog.Message = "host suspended standby"
    private var standbyProcID: AudioDeviceIOProcID?
    private var standbyDeviceID: AudioObjectID?
    private var standbyDeviceUID: String?
    /// Seirens this engine saw itself recording during standby; standby never
    /// runs on them again while the engine lives.
    private var standbyRejectedUIDs: Set<String> = []
    private var standbyValidationTimer: (any EngineTimer)?
    private var standbyFailures = StandbyFailureFilter()
    /// Microphones whose own monitoring could not be turned back on. The Auto
    /// poll tries again every 1.5 s, so this keeps the failure to one log entry.
    private var playThroughRestoreFailures: Set<String> = []

    /// The EQ. Coefficients are pushed to the C DSP core; the route IOProc reads
    /// them on the RT thread. EQ only takes effect on the creator (aggregate)
    /// path — i.e. when SeirenFX is installed.
    private let eqEngine = EQEngine()

    /// Installed listeners, kept so teardown removes exactly what was added.
    /// The devices listener fires on hotplug.
    private var devicesListener: AudioHardwareListener?
    private var defaultInputListener: AudioHardwareListener?
    private var defaultOutputListener: AudioHardwareListener?
    /// Devices as of the last hotplug event, to name the ones that left.
    private var knownDevices: [DiagnosticsSnapshot.Device] = []
    private var sampleRateListener: AudioHardwareListener?
    /// Watches the selected source: a change in its output streams moves
    /// Seiren FX to another of the aggregate's buffers.
    private var sourceOutputListener: (device: AudioObjectID, listener: AudioHardwareListener)?
    private var recorderListeners: [AudioObjectID: AudioHardwareListener] = [:]

    /// - Parameters:
    ///   - deviceNameMatch: case-insensitive substring of the target device name.
    ///   - preferredBufferFrames: best-effort I/O buffer size; smaller = lower
    ///     monitoring latency. Nil requests 512 frames while the source
    ///     microphone is the Mac's default output device and 128 otherwise:
    ///     the size applies to the whole device, and playback through the
    ///     microphone's headphones can drop out at 128. The size is requested
    ///     when the IOProc starts and again when a change of default output
    ///     changes it. A value is requested as is, whatever the default output.
    ///     The HAL clamps the size to the device's allowed range, and a failure
    ///     to apply is non-fatal. At 48 kHz, 128 frames ≈ 2.7 ms and 512 ≈ 10.7 ms.
    ///   - autoPollInterval: recorder heartbeat in seconds, supplementing the
    ///     running-state listeners for prompt call detection. It also rechecks
    ///     a listed microphone that is not ready yet.
    ///   - fallbackEnabled: disable non-Seiren sources for deterministic tests
    ///     and diagnostics that must target only a name-matched microphone.
    ///   - microphoneAccess: the host's current microphone authorization, or
    ///     nil when the host does not report it (headless hosts such as
    ///     `seiren-probe`). Nil is treated as granted when deciding whether to
    ///     start, and a failed start with a status code that a denial typically
    ///     returns is then reported as `.permissionDenied`. A host that reports
    ///     `.granted` gets those codes as ordinary `.failed` starts instead.
    ///   - settings: where the engine notes which microphone's own monitoring
    ///     (Core Audio play-through) it turned off while it monitors, so that
    ///     it can turn it back on even after a crash. Without settings the
    ///     engine leaves play-through alone.
    public convenience init(deviceNameMatch: String = "seiren",
                            preferredBufferFrames: UInt32? = nil,
                            autoPollInterval: TimeInterval = 1.5,
                            fallbackEnabled: Bool = true,
                            microphoneAccess: (@MainActor () -> MicrophoneAccess)? = nil,
                            settings: Settings? = nil) {
        self.init(deviceNameMatch: deviceNameMatch, preferredBufferFrames: preferredBufferFrames,
                  autoPollInterval: autoPollInterval, fallbackEnabled: fallbackEnabled,
                  microphoneAccess: microphoneAccess, settings: settings,
                  hardware: CoreAudioHardware(), clock: SystemClock())
    }

    /// The same engine on the given hardware and clock. Tests pass fakes; the
    /// public initializer passes Core Audio and the system clock.
    package init(deviceNameMatch: String = "seiren",
                 preferredBufferFrames: UInt32? = nil,
                 autoPollInterval: TimeInterval = 1.5,
                 fallbackEnabled: Bool = true,
                 microphoneAccess: (@MainActor () -> MicrophoneAccess)? = nil,
                 settings: Settings? = nil,
                 hardware: any AudioHardware,
                 clock: any EngineClock) {
        self.deviceNameMatch = deviceNameMatch.lowercased()
        self.preferredBufferFrames = preferredBufferFrames
        self.autoPollInterval = autoPollInterval
        self.fallbackEnabled = fallbackEnabled
        self.microphoneAccess = microphoneAccess
        self.settings = settings
        self.hardware = hardware
        self.clock = clock
        installDevicesListenerIfNeeded()
        reconcile()
    }

    /// Fully release Core Audio resources: stop/destroy the IOProc, stop the
    /// auto poll, and remove the hotplug listener. Call before discarding the
    /// engine. Deliberately not in `deinit` (a Swift 6 nonisolated `deinit`
    /// can't touch the non-`Sendable` listener block, and this is a
    /// process-lifetime object); exists for tests and dynamic hosts.
    public func shutdown() {
        isShutdown = true
        updateAutoTimer()
        teardownProc(reason: "shutdown")
        restorePlayThrough()
        destroyUndestroyedAggregate()
        stopStandby(reason: "shutdown")
        updateSourceOutputListener(device: nil)
        selectedSource = nil
        if let listener = devicesListener {
            hardware.removeListener(listener)
            devicesListener = nil
        }
        if let listener = defaultInputListener {
            hardware.removeListener(listener)
            defaultInputListener = nil
        }
        if let listener = defaultOutputListener {
            hardware.removeListener(listener)
            defaultOutputListener = nil
        }
        updateRecorderListeners(devices: [])
        activeSource = nil
        state = .stopped
    }

    // MARK: - User intent

    /// Set the monitoring mode (the user's intent). Idempotent.
    /// Changing to a different mode clears a recorded start failure, so the
    /// next start is attempted at once. Setting the current mode keeps the
    /// failure and its retry timer.
    public func setMode(_ newMode: Mode) {
        isShutdown = false
        if newMode != mode {
            stopStandby(reason: "mode changed to \(newMode.rawValue)")
            clearStartFailure()
        }
        mode = newMode
        installDevicesListenerIfNeeded()
        reconcile()
    }

    /// Re-read the host's microphone authorization and reconsider the route.
    /// Like a poll, it keeps an unrelated failure visible while waiting.
    public func recheckMicrophoneAccess() {
        reconcile(fromPoll: true)
    }

    /// Clear start backoff and immediately reconsider the current route.
    public func retryNow() {
        clearStartFailure()
        reconcile()
    }

    private func clearStartFailure() {
        stopRetryTimer()
        startFailure = nil
    }

    /// Hosts suspend standby while the display or user session is asleep so
    /// output I/O does not keep an idle-system-sleep assertion alive, or when
    /// the user turned it off. `reason` is logged if this stops standby.
    public func setStandbyAllowed(_ allowed: Bool, reason: EventLog.Message = "host suspended standby") {
        standbySuspendReason = reason
        guard standbyAllowed != allowed else { return }
        standbyAllowed = allowed
        reconcile()
    }

    public func setInputPreference(_ preference: InputPreference) {
        guard preference != inputPreference else { return }
        inputPreference = preference
        reconcile()
        notify()
    }

    // MARK: - Reconciliation (actual state ⇄ desired state)

    private func reconcile(fromPoll: Bool = false) {
        guard !isShutdown else { return }
        let access = microphoneAccess?() ?? .granted
        let accessRecovered = lastMicrophoneAccess == .denied && access != .denied
        lastMicrophoneAccess = access
        otherInputsSupported = hardware.recordingProcessesSupported
        let candidates = hardware.candidates()
        let fx = hardware.fxDevice()
        let fxOutput = hardware.fxOutputDevice()
        let fxChanged = fx != observedFXDeviceID
        observedFXDeviceID = fx
        defer { if fxChanged { notify() } }
        let streamMix = hardware.streamMixDevice()
        let inputs = candidates.filter(\.isEligible)
        availableInputs = (inputs.filter { $0.isSeiren(match: deviceNameMatch) }
            + inputs.filter { !$0.isSeiren(match: deviceNameMatch) }).map {
                InputDevice(uid: $0.uid, name: $0.name, isSeiren: $0.isSeiren(match: deviceNameMatch))
            }
        let defaultUID = hardware.defaultInputDevice().flatMap { hardware.deviceUID($0) }
        let selection = Self.selectLiveSource(from: inputs, preference: inputPreference,
                                              defaultInputUID: defaultUID, match: deviceNameMatch,
                                              fxInstalled: fxOutput != nil && fallbackEnabled,
                                              otherInputsSupported: otherInputsSupported,
                                              isAlive: { hardware.isAlive($0) })
        let source = selection.source
        // A listed microphone that is not ready yet gets no event when it
        // becomes ready, so the poll checks it again.
        let waitingForUnreadyInput = selection.unready != nil && mode != .off
        selectedSource = source
        updateSourceOutputListener(device: source?.device.id)
        let shouldRunStandby = Self.shouldRunStandby(mode: mode, source: source, fxInstalled: fx != nil,
                                                     allowed: standbyAllowed && access != .denied)
        // While standby should run, the poll must stay the only retry of a
        // failed standby start, so the Seiren then has no listener.
        let listensToSeiren = mode == .auto && source?.isSeiren == true && !shouldRunStandby
        updateRecorderListeners(devices: Set([fx, streamMix, listensToSeiren ? source?.device.id : nil]
            .compactMap { $0 }))
        activeSource = mode == .off ? nil : source.map {
            InputDevice(uid: $0.device.uid, name: $0.device.name, isSeiren: $0.isSeiren)
        }
        deviceHasHeadphoneOutput = source.map { $0.isSeiren && $0.device.hasOutput } ?? true
        reconcileStandby(shouldRun: shouldRunStandby, source: source, fxInstalled: fx != nil,
                         microphoneAccess: access)

        let dependsOnRecorders = mode == .auto || (mode != .off && source?.isSeiren == false)
        routeNeedsPoll = dependsOnRecorders || waitingForUnreadyInput
        updateAutoTimer()
        var triggers: Set<AudioObjectID> = []
        if let source, source.isSeiren { triggers.insert(source.device.id) }
        if let fx { triggers.insert(fx) }
        if includeStreamMixInTriggers, let streamMix { triggers.insert(streamMix) }
        let seirens = Set(inputs.filter { $0.isSeiren(match: deviceNameMatch) }.map(\.id))
        let allRecorders = otherInputsSupported
            ? hardware.recordingProcesses(fromAny: triggers.union(seirens), loggingAny: dependsOnRecorders ? triggers : [])
            : nil
        recorders = (allRecorders ?? []).map {
            Recorder(pid: $0.pid, bundleID: $0.bundleID, executablePath: hardware.executablePath($0.pid),
                     recordsSeiren: !seirens.isDisjoint(with: $0.inputDeviceIDs),
                     recordsFX: fx.map($0.inputDeviceIDs.contains) ?? false)
        }.filter { $0.recordsSeiren || $0.recordsFX }.sorted { $0.pid < $1.pid }
        let recordingProcesses = allRecorders?.filter { !triggers.isDisjoint(with: $0.inputDeviceIDs) }
        let recording: Set<AudioObjectID>
        if dependsOnRecorders {
            // Before macOS 14 there is no per-process API; only Seirens retain
            // always-on behavior. Other inputs require positive recorder evidence.
            recording = recordingProcesses.map {
                Set($0.flatMap(\.inputDeviceIDs))
            } ?? (source?.isSeiren == true ? triggers : [])
        } else {
            recording = []
        }
        recordingBundleIDs = recordingProcesses?.map { $0.bundleID ?? "(no bundle id)" }
        let decision = Self.runPolicy(mode: mode, source: source, fxInstalled: fxOutput != nil,
                                      recordingDevices: recording, fxDeviceID: fx,
                                      streamMixDeviceID: streamMix,
                                      includeStreamMixInTriggers: includeStreamMixInTriggers,
                                      microphoneAccess: access)
        if dependsOnRecorders {
            let present = !recording.isEmpty
            if present != lastRecorderPresence {
                EventLog.shared.log(category: .auto, message: "recorder \(present ? "present" : "absent") " +
                    "processes=\(recordingProcesses?.map { "pid=\($0.pid) bundle=\($0.bundleID ?? "(no bundle id)")" } ?? [])")
                lastRecorderPresence = present
            }
        } else {
            lastRecorderPresence = nil
        }
        let route = source.map {
            RouteIdentity(sourceID: $0.device.id, sourceUID: $0.device.uid,
                          sourceOutputStreams: hardware.streamCount($0.device.id, scope: kAudioObjectPropertyScopeOutput),
                          fxDeviceID: fxOutput)
        }
        let routeMatches = procID != nil && procRoute == route
            && procDeviceID.map(hardware.isAlive) == true
        let debounced = Self.debouncedRunDecision(
            decision: decision, current: state, recorderDriven: routeWasRecorderDriven, routeMatches: routeMatches,
            absenceSince: recorderAbsentSince, now: clock.uptime)
        recorderAbsentSince = debounced.absenceSince
        if debounced.state == .running, let route {
            ensureRunning(on: route, alreadyRunning: routeMatches)
            if decision == .running, procID != nil { routeWasRecorderDriven = dependsOnRecorders }
        } else {
            let reason: String
            switch decision {
            case .stopped: reason = "mode off"
            case .noDevice: reason = "device gone"
            case .needsFX: reason = "needs FX"
            case .waiting:
                reason = routeMatches ? "debounced recorder absence" : "route identity changed or device gone"
            default: reason = "\(decision)"
            }
            teardownProc(reason: reason)
            state = Self.reconciledState(decision: decision, current: state, fromPoll: fromPoll,
                                         accessRecovered: accessRecovered)
        }
        restorePlayThrough()
    }

    private func pollAuto() { reconcile(fromPoll: true) }

    // MARK: - Output-only warm standby

    private func reconcileStandby(shouldRun: Bool, source: Source?, fxInstalled: Bool,
                                  microphoneAccess: MicrophoneAccess) {
        guard shouldRun, let source else {
            let reason: EventLog.Message
            if mode != .auto { reason = "mode \(mode.rawValue)" }
            else if microphoneAccess == .denied { reason = "microphone access denied" }
            else if !standbyAllowed { reason = standbySuspendReason }
            else if source == nil { reason = "device gone" }
            else if !fxInstalled { reason = "FX unavailable" }
            else { reason = "source has no Seiren headphone output" }
            standbyFailures.reset()
            stopStandby(reason: reason)
            return
        }
        let device = source.device
        if standbyDeviceID != device.id || standbyDeviceUID != device.uid || !hardware.isAlive(device.id) {
            stopStandby(reason: "source changed or device gone")
        }
        guard !standbyRejectedUIDs.contains(device.uid), hardware.isAlive(device.id) else { return }
        guard standbyProcID == nil else {
            scheduleStandbyValidation()
            return
        }
        let (created, createdID) = hardware.createIOProc(on: device.id, standbyIOProc)
        guard created == noErr, let pid = createdID else {
            let status = CoreAudioCode.createIOProcStatus(created, procID: createdID)
            logStandbyFailure("start failed: create IOProc status=\(status)", uid: device.uid)
            return
        }
        let inputCount = hardware.streamCount(device.id, scope: kAudioObjectPropertyScopeInput)
        let outputCount = hardware.streamCount(device.id, scope: kAudioObjectPropertyScopeOutput)
        let inputs = hardware.setIOProcStreamUsage(device.id, proc: pid,
            scope: kAudioObjectPropertyScopeInput, enabled: Array(repeating: false, count: inputCount))
        guard inputs == noErr else {
            hardware.destroyIOProc(pid, on: device.id)
            logStandbyFailure("start refused: could not disable input streams status=\(inputs)", uid: device.uid)
            return
        }
        let outputs = hardware.setIOProcStreamUsage(device.id, proc: pid,
            scope: kAudioObjectPropertyScopeOutput, enabled: Array(repeating: true, count: outputCount))
        guard outputs == noErr else {
            hardware.destroyIOProc(pid, on: device.id)
            logStandbyFailure("start failed: enable output streams status=\(outputs)", uid: device.uid)
            return
        }
        let started = hardware.startIOProc(pid, on: device.id)
        guard started == noErr else {
            hardware.destroyIOProc(pid, on: device.id)
            logStandbyFailure("start failed: AudioDeviceStart status=\(started)", uid: device.uid)
            return
        }
        standbyDeviceID = device.id
        standbyDeviceUID = device.uid
        standbyProcID = pid
        isStandbyRunning = true
        standbyFailures.reset()
        EventLog.shared.log(category: .standby, message: "start: Auto Seiren with FX, host allowed uid=\(private: device.uid)")
        validateStandbyInput()
        scheduleStandbyValidation()
    }

    private func logStandbyFailure(_ failure: String, uid: String) {
        guard standbyFailures.shouldLog(failure, uid: uid) else { return }
        EventLog.shared.log(category: .standby, message: "\(failure)")
    }

    /// Auto polls retry a failed standby start every 1.5 s. Logging only a
    /// failure that differs from the previous one keeps a stuck failure to one
    /// entry. Reset it when standby starts or should no longer run.
    struct StandbyFailureFilter {
        private var last: (failure: String, uid: String)?

        mutating func shouldLog(_ failure: String, uid: String) -> Bool {
            if let last, last.failure == failure, last.uid == uid { return false }
            last = (failure, uid)
            return true
        }

        mutating func reset() { last = nil }
    }

    /// Standby must never light the microphone indicator. With the route off,
    /// the only way this process can be recording the Seiren is standby itself.
    /// The Stream Mixer can make this process an input client of Seiren FX, so
    /// only the Seiren counts, not the process-wide input flag alone.
    private func validateStandbyInput() {
        guard procID == nil, let uid = standbyDeviceUID, let device = standbyDeviceID,
              let inputs = hardware.ownInputDeviceIDs(), inputs.contains(device) else { return }
        standbyRejectedUIDs.insert(uid)
        stopStandby(reason: "this process now records the Seiren (inputs=\(inputs)); " +
                    "disabled for this engine's lifetime uid=\(private: uid)")
    }

    private func scheduleStandbyValidation() {
        guard !isShutdown, standbyProcID != nil, procID == nil, standbyValidationTimer == nil else { return }
        // The HAL's process flags may settle after Start/Stop has returned.
        standbyValidationTimer = clock.schedule(after: 0.1, repeats: false) { [weak self] in
            guard let self else { return }
            self.standbyValidationTimer = nil
            self.validateStandbyInput()
        }
    }

    private func stopStandby(reason: EventLog.Message) {
        standbyValidationTimer?.cancel()
        standbyValidationTimer = nil
        if let device = standbyDeviceID, let pid = standbyProcID {
            hardware.stopIOProc(pid, on: device)
            hardware.destroyIOProc(pid, on: device)
            EventLog.shared.log(category: .standby, message: "stop: " + reason)
        }
        standbyProcID = nil
        standbyDeviceID = nil
        standbyDeviceUID = nil
        isStandbyRunning = false
    }

    private func ensureRunning(on route: RouteIdentity, alreadyRunning: Bool) {
        if alreadyRunning {
            state = .running
            guard fxRouteFailure != nil else {
                clearStartFailure()
                return
            }
            // Direct monitoring is running in place of a failed Seiren FX
            // start. Its backoff gates the retry the same way as a failed start.
            if Self.shouldRetryStart(route: route, failure: startFailure, now: clock.uptime) {
                retryFXRoute(on: route)
            } else if !isRetryScheduled {
                scheduleStartRetry()
            }
            return
        }
        // Aggregate creation/destruction fires the devices listener too. Every
        // entry point must respect backoff, including those self-made events.
        guard Self.shouldRetryStart(route: route, failure: startFailure, now: clock.uptime) else {
            // This route's own failed start holds it back, so report that
            // failure, not what an unplug in between left behind.
            if procID == nil, let startFailure { state = startFailure.result }
            if !isRetryScheduled { scheduleStartRetry() }
            return
        }
        teardownProc(reason: "route identity changed or device gone")
        procRoute = route
        let previousFailure = startFailure
        let fxFailure = startProc(on: route)
        turnOffPlayThrough()
        if state == .running, let fxFailure {
            recordFXRouteFailure(fxFailure, route: route)
        } else if startFailure == previousFailure {
            // Initial sample-rate validation can already record a restart failure.
            // Count that failed start once, even when it happens inside startProc.
            recordStartResult(state, route: route)
        }
    }

    func recordStartResult(_ result: State, route: RouteIdentity) {
        startFailure = StartFailure.recording(result: result, route: route,
                                              now: clock.uptime, previous: startFailure)
        scheduleStartRetry()
        restorePlayThrough()
        state = result
    }

    /// Direct monitoring runs, but the Seiren FX start returned `status`.
    /// Counts the failure and schedules the next Seiren FX start.
    private func recordFXRouteFailure(_ status: OSStatus, route: RouteIdentity) {
        startFailure = StartFailure.recording(result: .failed(status), route: route,
                                              now: clock.uptime, previous: startFailure)
        scheduleStartRetry()
        fxRouteFailure = status
    }

    /// A Seiren FX route that has started but is not yet the engine's route.
    private struct FXRoute {
        var aggregate: AudioObjectID
        var proc: AudioDeviceIOProcID
        var bufferFrames: UInt32
        var aggregateMS: Double
        var startTime: UInt64
        var startMS: Double
    }

    private enum FXRouteStart {
        case started(FXRoute)
        /// `AudioDeviceStart` returned a status that probably means no microphone access.
        case permissionDenied(OSStatus)
        case failed(OSStatus)
    }

    /// The buffer size a route from `source` should run at; see `preferredBufferFrames`.
    private func bufferFrames(for source: AudioObjectID) -> UInt32 {
        preferredBufferFrames ?? (hardware.defaultOutputDevice() == source ? 512 : 128)
    }

    private func requestBufferFrames(_ frames: UInt32, on device: AudioObjectID) {
        let isForDefaultOutput = preferredBufferFrames == nil && frames == 512
        EventLog.shared.log(category: .route, message: "buffer frames=\(frames)" +
            (isForDefaultOutput ? " (the microphone is the default output)" : ""))
        let status = hardware.setBufferFrameSize(device, frames)
        if status != noErr {
            EventLog.shared.log(category: .route, message: "setting \(frames) buffer frames failed: status=\(status)")
        }
    }

    /// Applies a change of default output to the running device, without a restart.
    private func updateBufferFrames() {
        guard let device = procDeviceID, let route = procRoute else { return }
        let frames = bufferFrames(for: route.sourceID)
        guard frames != requestedBufferFrames else { return }
        requestedBufferFrames = frames
        requestBufferFrames(frames, on: device)
    }

    /// Creates the aggregate and starts `routeIOProc` on it. A failed start
    /// destroys what it created. A retry passes `logsFailure: false`, because
    /// `fxRouteFailure` logs a repeated failure once.
    private func startFXRoute(source: AudioObjectID, fx: AudioObjectID, logsFailure: Bool) -> FXRouteStart {
        destroyUndestroyedAggregate()
        let aggregateStart = mach_absolute_time()
        let aggregate = createAggregate(source: source, fx: fx)
        let aggregateMS = Self.elapsedMilliseconds(since: aggregateStart)
        guard let agg = aggregate else {
            if logsFailure {
                EventLog.shared.log(category: .route, message: "start failed: createAggregate=\(aggregateMS) ms")
            }
            return .failed(kAudioHardwareUnspecifiedError)
        }
        let frames = bufferFrames(for: source)
        requestBufferFrames(frames, on: agg)
        configureSampleRate(hardware.nominalRate(agg))

        let (created, createdID) = hardware.createIOProc(on: agg, routeIOProc)
        guard created == noErr, let pid = createdID else {
            let status = CoreAudioCode.createIOProcStatus(created, procID: createdID)
            if logsFailure {
                EventLog.shared.log(category: .route, message: "start failed: create IOProc status=\(status) " +
                    "createAggregate=\(aggregateMS) ms")
            }
            destroyAggregate(agg)
            return .failed(status)
        }
        let startTime = mach_absolute_time()
        let started = hardware.startIOProc(pid, on: agg)
        let startMS = Self.elapsedMilliseconds(since: startTime)
        guard started == noErr else {
            hardware.destroyIOProc(pid, on: agg)
            if logsFailure {
                EventLog.shared.log(category: .route, message: "start failed: createAggregate=\(aggregateMS) ms " +
                    "AudioDeviceStart=\(startMS) ms status=\(started)")
            }
            destroyAggregate(agg)
            return isProbablyPermissionError(started) ? .permissionDenied(started) : .failed(started)
        }
        return .started(FXRoute(aggregate: agg, proc: pid, bufferFrames: frames, aggregateMS: aggregateMS,
                                startTime: startTime, startMS: startMS))
    }

    private func adoptFXRoute(_ route: FXRoute) {
        procID = route.proc
        procDeviceID = route.aggregate
        requestedBufferFrames = route.bufferFrames
        aggregateID = route.aggregate
        isRoutingThroughFX = true
        state = .running
        logRouteStart(aggregateMS: route.aggregateMS, startTime: route.startTime, startMS: route.startMS)
        installSampleRateListener(on: route.aggregate)
        startStallCheck()
    }

    /// All sources use the aggregate for FX. Only a headphone-equipped Seiren
    /// can fall back to direct monitoring if FX is missing or fails to start.
    /// Returns the status of the failed Seiren FX start when direct monitoring
    /// started in its place.
    private func startProc(on route: RouteIdentity) -> OSStatus? {
        Self.ensureScratch()
        resetDiagnostics()
        let source = route.sourceID
        let outputStreams = route.sourceOutputStreams
        gMonitorEnabled = selectedSource?.isSeiren == true && outputStreams > 0
        // One output buffer per source output stream leads the aggregate's
        // output list; a jack-less mic contributes none, so SeirenFX is first.
        gMonitorOutBuffers = Int32(outputStreams)

        // --- Creator path: route through SeirenFX -----------------------------
        var fxFailure: OSStatus?   // why the FX route didn't come up, if it didn't
        if let fx = route.fxDeviceID {
            switch startFXRoute(source: source, fx: fx, logsFailure: true) {
            case .started(let route):
                adoptFXRoute(route)
                return nil
            case .permissionDenied:
                state = .permissionDenied
                return nil
            case .failed(let status):
                fxFailure = status   // non-permission failure → try direct
            }
        }

        // --- Fallback: direct monitor on the Seiren (no FX → no EQ/broadcast) --
        isRoutingThroughFX = false
        guard gMonitorEnabled else {
            // Nothing to monitor to: the FX route was the only route.
            state = fxFailure.map { .failed($0) } ?? .needsFX
            return nil
        }
        let frames = bufferFrames(for: source)
        requestBufferFrames(frames, on: source)
        configureSampleRate(hardware.nominalRate(source))

        let (created, createdID) = hardware.createIOProc(on: source, monitorIOProc)
        guard created == noErr, let pid = createdID else {
            let status = CoreAudioCode.createIOProcStatus(created, procID: createdID)
            state = .failed(status)
            EventLog.shared.log(category: .route, message: "direct start failed: create IOProc status=\(status)")
            return nil
        }
        let startTime = mach_absolute_time()
        let started = hardware.startIOProc(pid, on: source)
        let startMS = Self.elapsedMilliseconds(since: startTime)
        guard started == noErr else {
            hardware.destroyIOProc(pid, on: source)
            state = isProbablyPermissionError(started)
                ? .permissionDenied : .failed(started)
            EventLog.shared.log(category: .route, message: "direct start failed: AudioDeviceStart=\(startMS) ms status=\(started)")
            return nil
        }
        procID = pid
        procDeviceID = source
        requestedBufferFrames = frames
        state = .running
        logRouteStart(aggregateMS: nil, startTime: startTime, startMS: startMS)
        installSampleRateListener(on: source)
        startStallCheck()
        return fxFailure
    }

    /// Starts the Seiren FX route while direct monitoring keeps the headphones
    /// live, and stops the direct IOProc only once the Seiren FX IOProc has
    /// started. A failed attempt leaves direct monitoring as it was.
    private func retryFXRoute(on route: RouteIdentity) {
        guard let fx = route.fxDeviceID, let directProc = procID, let directDevice = procDeviceID else { return }
        // `monitorIOProc` reads no DSP state, so configuring the DSP for the
        // attempt is safe while it runs. Both IOProcs write the diagnostics
        // counters until the direct one stops, which only blurs a report.
        resetDiagnostics()
        gRouteLastLevel = -1   // `gDirectLastLevel` is still in use
        switch startFXRoute(source: route.sourceID, fx: fx, logsFailure: false) {
        case .started(let route):
            if let listener = sampleRateListener {
                hardware.removeListener(listener)
                sampleRateListener = nil
            }
            hardware.stopIOProc(directProc, on: directDevice)
            hardware.destroyIOProc(directProc, on: directDevice)
            _ = takeMeterReading()   // The direct IOProc recorded peaks until it stopped.
            clearStartFailure()
            fxRouteFailure = nil
            EventLog.shared.log(category: .route, message: "fx route recovered")
            adoptFXRoute(route)
        case .permissionDenied(let status), .failed(let status):
            // Direct monitoring has the microphone open, so a status that could
            // mean a denial is an ordinary failure here.
            configureSampleRate(hardware.nominalRate(directDevice))
            recordFXRouteFailure(status, route: route)
        }
    }

    private static func elapsedMilliseconds(since start: UInt64, until end: UInt64 = mach_absolute_time()) -> Double {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(end - start) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000
    }

    private func logRouteStart(aggregateMS: Double?, startTime: UInt64, startMS: Double) {
        EventLog.shared.log(category: .route, message: "start: createAggregate=\(aggregateMS.map { String(format: "%.3f ms", $0) } ?? "n/a (direct)") " +
            "AudioDeviceStart=\(String(format: "%.3f", startMS)) ms")
        guard isRoutingThroughFX else { return }
        routeStartedAt = startTime
        startupLogTimer = clock.schedule(after: 1, repeats: true) { [weak self] in
            guard let self, self.routeStartedAt == startTime else { return }
            let firstInput = seiren_route_first_input_time()
            if firstInput >= startTime {
                let delay = Self.elapsedMilliseconds(since: startTime, until: firstInput)
                EventLog.shared.log(category: .route, message: "first non-zero mic sample: \(String(format: "%.3f", delay)) ms after AudioDeviceStart")
            } else if Self.elapsedMilliseconds(since: startTime) >= 10_000 {
                EventLog.shared.log(category: .route, message: "no non-zero mic sample within 10 s of AudioDeviceStart")
            } else {
                return
            }
            self.startupLogTimer?.cancel()
            self.startupLogTimer = nil
            self.routeStartedAt = nil
        }
    }

    private func teardownProc(reason: String) {
        stopRetryTimer()
        stopStallCheck()
        startupLogTimer?.cancel()
        startupLogTimer = nil
        routeStartedAt = nil
        recorderAbsentSince = nil
        routeWasRecorderDriven = false
        if let listener = sampleRateListener {
            hardware.removeListener(listener)
            sampleRateListener = nil
        }
        if let dev = procDeviceID, let pid = procID {
            hardware.stopIOProc(pid, on: dev)
            hardware.destroyIOProc(pid, on: dev)
            EventLog.shared.log(category: .route, message: "stop: \(reason)")
        }
        procID = nil
        procDeviceID = nil
        requestedBufferFrames = nil
        procRoute = nil
        if let agg = aggregateID {
            destroyAggregate(agg)
            aggregateID = nil
        }
        isRoutingThroughFX = false
        if fxRouteFailure != nil {
            // The backoff belonged to the Seiren FX retry on the route that
            // just stopped, so it must not delay the next start.
            fxRouteFailure = nil
            startFailure = nil
        }
        scheduleStandbyValidation()
    }

    /// Shared by startup and live format changes; internal for DSP tests with
    /// synthetic audio. The IOProc must be stopped before resetting DSP state.
    func configureSampleRate(_ rate: Double) {
        liveSampleRate = rate
        eqEngine.setSampleRate(rate)
        seiren_dsp_set_sample_rate(rate)
        eqEngine.reset()
        applyNoiseSuppression()
    }

    private func installSampleRateListener(on dev: AudioObjectID) {
        sampleRateListener = hardware.addListener(for: .sampleRate(dev)) { [weak self] in
            self?.refreshSampleRate(on: dev)
        }
        // Opening a Bluetooth mic can change its profile during AudioDeviceStart,
        // before the listener is installed. Read again to catch that transition.
        refreshSampleRate(on: dev)
    }

    private func refreshSampleRate(on dev: AudioObjectID) {
        guard procDeviceID == dev, let pid = procID else { return }
        let rate = hardware.nominalRate(dev)
        guard rate != liveSampleRate else { return }
        EventLog.shared.log(category: .route, message: "sample rate \(Int(liveSampleRate)) -> \(Int(rate)) Hz")
        // The DSP reset touches RT-owned delay lines, so pause the proc while
        // recomputing EQ and gate coefficients and replacing Studio's state.
        let stopped = hardware.stopIOProc(pid, on: dev)
        let result: OSStatus
        if stopped == noErr {
            configureSampleRate(rate)
            result = hardware.startIOProc(pid, on: dev)
        } else {
            result = stopped
        }
        if result != noErr {
            let failure: State = isProbablyPermissionError(result) ? .permissionDenied : .failed(result)
            let route = procRoute
            teardownProc(reason: "sample-rate restart failed status=\(result)")
            if let route {
                recordStartResult(failure, route: route)
            } else {
                state = failure
            }
        }
        notify()
    }

    // A guess for hosts that do not report microphone access (nil) or report
    // it as undetermined: `kAudioHardwareIllegalOperationError` is what an
    // input start typically returns when Microphone access is denied, so the
    // common denial codes count as permission. Core Audio also returns them for
    // other reasons, such as a device still settling after wake or after a
    // coreaudiod restart, so when the host reports access as granted they are
    // ordinary failures: the direct-monitor fallback is tried and the start is
    // retried.
    private func isProbablyPermissionError(_ status: OSStatus) -> Bool {
        guard microphoneAccess?() != .granted else { return false }
        return status == kAudioHardwareIllegalOperationError
            || status == kAudioHardwareUnknownPropertyError
    }

    // MARK: - The microphone's own monitoring

    /// The microphone the running IOProc plays back in its own headphones,
    /// at a level above 0.
    private var monitoredUID: String? {
        procID != nil && gMonitorEnabled && level > 0 ? procRoute?.sourceUID : nil
    }

    /// With the microphone's own monitoring on as well, its user hears their
    /// voice twice. Called once per route start and when the level leaves 0,
    /// so a user who turns it on while the route runs keeps it until then.
    private func turnOffPlayThrough() {
        guard let settings, let uid = monitoredUID, let device = procRoute?.sourceID,
              hardware.playThrough(device) == true else { return }
        // Noted first: after a crash in between, the next launch can still undo it.
        if !settings.playThroughToRestore.contains(uid) { settings.playThroughToRestore.append(uid) }
        let status = hardware.setPlayThrough(device, false)
        EventLog.shared.log(category: .route, message: "microphone's own monitoring " +
            (status == noErr ? "turned off" : "could not be turned off status=\(status)") + " uid=\(private: uid)")
    }

    /// Turns the microphone's own monitoring back on wherever this engine, or
    /// one that ended without a shutdown, turned it off and no longer monitors.
    /// A microphone that is not connected keeps its note until it returns.
    private func restorePlayThrough() {
        guard let settings else { return }
        for uid in settings.playThroughToRestore where uid != monitoredUID {
            guard let device = hardware.device(forUID: uid) else { continue }
            // Written without reading first: the HAL may apply a change late,
            // so a read could still return the value from before the turn-off.
            let status = hardware.setPlayThrough(device, true)
            if status == noErr {
                settings.playThroughToRestore.removeAll { $0 == uid }
                playThroughRestoreFailures.remove(uid)
                EventLog.shared.log(category: .route,
                                    message: "microphone's own monitoring turned back on uid=\(private: uid)")
            } else if playThroughRestoreFailures.insert(uid).inserted {
                EventLog.shared.log(category: .route, message: "microphone's own monitoring could not be " +
                    "turned back on status=\(status) uid=\(private: uid)")
            }
        }
    }

    // MARK: - Hotplug listener

    private func installDevicesListenerIfNeeded() {
        if devicesListener == nil {
            devicesListener = hardware.addListener(for: .devices) { [weak self] in
                self?.logDeviceChanges()
                self?.reconcile()
            }
            if devicesListener != nil { knownDevices = hardware.diagnosticsDevices() }
        }
        if defaultInputListener == nil {
            defaultInputListener = hardware.addListener(for: .defaultInput) { [weak self] in
                guard let self else { return }
                self.logDefaultDevice("input", self.hardware.defaultInputDevice())
                self.reconcile()
            }
        }
        // The route never follows the default output; only its buffer size does.
        if defaultOutputListener == nil {
            defaultOutputListener = hardware.addListener(for: .defaultOutput) { [weak self] in
                guard let self else { return }
                self.logDefaultDevice("output", self.hardware.defaultOutputDevice())
                self.updateBufferFrames()
            }
        }
    }

    private func logDeviceChanges() {
        let current = hardware.diagnosticsDevices()
        for device in knownDevices where !current.contains(where: { $0.uid == device.uid }) {
            EventLog.shared.log(category: .devices, message: "removed: \(device: device)")
        }
        for device in current where !knownDevices.contains(where: { $0.uid == device.uid }) {
            EventLog.shared.log(category: .devices, message: "added: \(device: device)")
        }
        knownDevices = current
    }

    private func logDefaultDevice(_ direction: String, _ id: AudioObjectID?) {
        let device = id.flatMap(hardware.diagnosticsDevice)
        EventLog.shared.log(category: .devices, message: device.map { "default \(direction): \(device: $0)" }
            ?? "default \(direction): none")
    }

    private func updateRecorderListeners(devices: Set<AudioObjectID>) {
        for dev in Array(recorderListeners.keys) where !devices.contains(dev) {
            if let listener = recorderListeners.removeValue(forKey: dev) {
                hardware.removeListener(listener)
            }
        }
        for dev in devices where recorderListeners[dev] == nil {
            recorderListeners[dev] = hardware.addListener(for: .isRunningSomewhere(dev)) { [weak self] in
                self?.pollAuto()
            }
        }
    }

    private func updateSourceOutputListener(device: AudioObjectID?) {
        guard sourceOutputListener?.device != device else { return }
        if let old = sourceOutputListener {
            hardware.removeListener(old.listener)
            sourceOutputListener = nil
        }
        guard let device, let listener = hardware.addListener(for: .outputStreams(device), { [weak self] in
            self?.reconcile()
        }) else { return }
        sourceOutputListener = (device, listener)
    }

    // MARK: - Failed-start retry timer

    private func scheduleStartRetry() {
        stopRetryTimer()
        guard !isShutdown, mode != .off, let failure = startFailure,
              let delay = Self.startRetryDelay(result: failure.result,
                                               consecutiveFailures: failure.consecutiveFailures) else { return }
        let remaining = max(0, failure.time + delay - clock.uptime)
        let generation = retryGeneration
        retryTimer = clock.schedule(after: remaining, repeats: false) { [weak self] in
            guard let self, self.retryGeneration == generation else { return }
            self.stopRetryTimer()
            // Reconciliation uses shouldRetryStart, including if this timer
            // fired slightly early or hardware changed while it was pending.
            self.reconcile()
        }
    }

    private func stopRetryTimer() {
        retryTimer?.cancel()
        retryTimer = nil
        // Also invalidate callbacks that have already hopped to the main actor.
        retryGeneration += 1
    }

    // MARK: - Stalled-route check

    private static let stallCheckInterval: TimeInterval = 2
    /// Six seconds rather than four leave room for a device that takes a few
    /// seconds to resume after wake.
    private static let stallTimeout: TimeInterval = 6

    /// Called whenever an IOProc becomes the engine's route.
    private func startStallCheck() {
        stopStallCheck()
        stallLastCount = hardware.routeCallbackCount
        stallLastChange = clock.uptime
        let generation = stallGeneration
        stallTimer = clock.schedule(after: Self.stallCheckInterval, repeats: true) { [weak self] in
            guard let self, self.stallGeneration == generation else { return }
            self.checkForStall()
            self.retrySampleRateListener()
        }
    }

    private func stopStallCheck() {
        stallTimer?.cancel()
        stallTimer = nil
        // A firing already queued on the main actor belongs to the old route.
        stallGeneration += 1
    }

    /// A device can stop calling the IOProc while it stays listed, as USB
    /// devices and aggregates do across sleep, wake and audio service
    /// restarts. A stall is handled as a failed start, so the start backoff
    /// and retry apply.
    private func checkForStall() {
        guard let route = procRoute else { return }
        let count = hardware.routeCallbackCount
        guard count == stallLastCount else {
            stallLastCount = count
            stallLastChange = clock.uptime
            stallFailure = nil
            return
        }
        let silence = clock.uptime - stallLastChange
        guard silence >= Self.stallTimeout else { return }
        let seconds = Int(silence.rounded())
        routeStalls += 1
        EventLog.shared.log(category: .route, message: "route stalled: no callbacks for \(seconds) s")
        teardownProc(reason: "stalled")
        startFailure = stallFailure
        recordStartResult(.failed(kAudioHardwareNotRunningError), route: route)
        stallFailure = startFailure
    }

    /// A route whose sample-rate listener could not be installed would miss
    /// a rate change, so each route check installs it again and reads the
    /// rate, restarting the route at a new rate like the listener does.
    private func retrySampleRateListener() {
        guard sampleRateListener == nil, let device = procDeviceID else { return }
        installSampleRateListener(on: device)
    }

    // MARK: - Auto-mode poll timer

    private func updateAutoTimer() {
        guard !isShutdown, routeNeedsPoll || (watchesRecorders && otherInputsSupported) else {
            autoTimer?.cancel()
            autoTimer = nil
            return
        }
        guard autoTimer == nil else { return }
        autoTimer = clock.schedule(after: autoPollInterval, repeats: true) { [weak self] in
            self?.pollAuto()
        }
    }

    // MARK: - Device discovery

    package struct Candidate: Equatable, Sendable {
        package var id: AudioObjectID
        package var uid: String
        package var name: String
        package var hasInput: Bool
        package var hasOutput: Bool
        package var isVirtual: Bool
        package var isBuiltIn: Bool
        package var inputTerminalType: UInt32?

        package init(id: AudioObjectID, uid: String = "", name: String,
                     hasInput: Bool, hasOutput: Bool, isVirtual: Bool = false,
                     isBuiltIn: Bool = false, inputTerminalType: UInt32? = nil) {
            self.id = id
            self.uid = uid
            self.name = name
            self.hasInput = hasInput
            self.hasOutput = hasOutput
            self.isVirtual = isVirtual
            self.isBuiltIn = isBuiltIn
            self.inputTerminalType = inputTerminalType
        }

        package var isMicrophone: Bool {
            switch inputTerminalType {
            case kAudioStreamTerminalTypeMicrophone, kAudioStreamTerminalTypeHeadsetMicrophone,
                 kAudioStreamTerminalTypeReceiverMicrophone: return true
            default: return false
            }
        }

        package var isEligible: Bool {
            hasInput && !isVirtual && uid != MonitorEngine.fxDeviceUID
                && uid != MonitorEngine.streamMixDeviceUID && uid != MonitorEngine.aggregateUID
                && uid != MixerEngine.aggregateUID
        }

        package func isSeiren(match: String) -> Bool {
            name.lowercased().contains(match.lowercased())
        }
    }

    package struct Source: Equatable, Sendable {
        package var device: Candidate
        package var isSeiren: Bool
    }

    /// Full-duplex Seirens retain headphone monitoring when several mics match.
    nonisolated package static func selectDevice(from candidates: [Candidate], match: String) -> Candidate? {
        let usable = candidates.filter { $0.isEligible && $0.isSeiren(match: match) }
        return usable.first(where: \.hasOutput) ?? usable.first
    }

    nonisolated package static func selectSource(
        from candidates: [Candidate], preference: InputPreference,
        defaultInputUID: String?, match: String, fxInstalled: Bool, otherInputsSupported: Bool
    ) -> Source? {
        let eligible = candidates.filter(\.isEligible)
        if case .device(let uid) = preference,
           let pinned = eligible.first(where: { $0.uid == uid }),
           pinned.isSeiren(match: match) || (fxInstalled && otherInputsSupported) {
            return Source(device: pinned, isSeiren: pinned.isSeiren(match: match))
        }
        if let seiren = selectDevice(from: eligible, match: match) {
            return Source(device: seiren, isSeiren: true)
        }
        guard fxInstalled && otherInputsSupported else { return nil }
        let fallback = eligible.first { $0.uid == defaultInputUID }
            ?? eligible.first(where: \.isBuiltIn) ?? eligible.first(where: \.isMicrophone)
        return fallback.map { Source(device: $0, isSeiren: false) }
    }

    /// `selectSource`, and when its choice is listed but not alive,
    /// `selectSource` again among the other inputs that are alive. `unready`
    /// is the first choice when it was passed over for not being alive.
    nonisolated package static func selectLiveSource(
        from candidates: [Candidate], preference: InputPreference,
        defaultInputUID: String?, match: String, fxInstalled: Bool, otherInputsSupported: Bool,
        isAlive: (AudioObjectID) -> Bool
    ) -> (source: Source?, unready: Source?) {
        func select(from inputs: [Candidate]) -> Source? {
            selectSource(from: inputs, preference: preference, defaultInputUID: defaultInputUID,
                         match: match, fxInstalled: fxInstalled, otherInputsSupported: otherInputsSupported)
        }
        let choice = select(from: candidates)
        guard let first = choice, !isAlive(first.device.id) else { return (choice, nil) }
        let liveInputs = candidates.filter { $0.id != first.device.id && isAlive($0.id) }
        return (select(from: liveInputs), first)
    }

    struct RouteIdentity: Equatable {
        let sourceID: AudioObjectID
        let sourceUID: String
        /// The aggregate's output buffers before Seiren FX's own.
        let sourceOutputStreams: Int
        let fxDeviceID: AudioObjectID?
    }

    struct StartFailure: Equatable {
        var route: RouteIdentity
        var time: TimeInterval
        var result: State
        var consecutiveFailures: Int

        /// A successful start clears the previous failure. Idle reconciliation
        /// must retain it so aggregate hotplug events cannot bypass backoff.
        static func recording(result: State, route: RouteIdentity, now: TimeInterval,
                              previous: StartFailure? = nil) -> StartFailure? {
            switch result {
            case .failed:
                let count = previous.flatMap { $0.route == route ? $0.consecutiveFailures : nil } ?? 0
                return StartFailure(route: route, time: now,
                                    result: result, consecutiveFailures: count + 1)
            case .permissionDenied:
                return StartFailure(route: route, time: now,
                                    result: result, consecutiveFailures: 0)
            default: return nil
            }
        }
    }

    nonisolated static func startRetryDelay(result: State, consecutiveFailures: Int) -> TimeInterval? {
        guard case .failed = result else { return nil }
        return StartRetryBackoff.delay(consecutiveFailures: consecutiveFailures)
    }

    nonisolated static func shouldRetryStart(route: RouteIdentity,
                                             failure: StartFailure?, now: TimeInterval) -> Bool {
        guard let failure, failure.route == route else { return true }
        // Permission denials keep their existing event-driven cooldown, but
        // scheduleStartRetry never schedules a timer for them.
        let delay = startRetryDelay(result: failure.result,
                                    consecutiveFailures: failure.consecutiveFailures) ?? 5
        return now - failure.time >= delay
    }

    nonisolated static func reconciledState(decision: State, current: State, fromPoll: Bool,
                                            accessRecovered: Bool) -> State {
        // Keep actionable errors visible after a call ends, but allow polls and
        // recorder listeners to recover a live call after the retry interval.
        // A denial stops applying once the host reports access again.
        let sticky = current.isSticky && !(accessRecovered && current == .permissionDenied)
        return fromPoll && decision == .waiting && sticky ? current : decision
    }

    /// Only missing recorder evidence gets a grace period. Identity / liveness
    /// checks are supplied by the caller so every other stop remains immediate.
    nonisolated static func debouncedRunDecision(
        decision: State, current: State, recorderDriven: Bool, routeMatches: Bool,
        absenceSince: TimeInterval?, now: TimeInterval
    ) -> (state: State, absenceSince: TimeInterval?) {
        guard decision == .waiting, current == .running, recorderDriven, routeMatches else { return (decision, nil) }
        let since = absenceSince ?? now
        return (now - since < 1 ? .running : .waiting, since)
    }

    nonisolated static func shouldRunStandby(
        mode: Mode, source: Source?, fxInstalled: Bool, allowed: Bool
    ) -> Bool {
        mode == .auto && source?.isSeiren == true && source?.device.hasOutput == true
            && fxInstalled && allowed
    }

    nonisolated static func runPolicy(
        mode: Mode, source: Source?, fxInstalled: Bool,
        recordingDevices: Set<AudioObjectID>, fxDeviceID: AudioObjectID?,
        streamMixDeviceID: AudioObjectID?, includeStreamMixInTriggers: Bool,
        microphoneAccess: MicrophoneAccess = .granted
    ) -> State {
        guard mode != .off else { return .stopped }
        guard microphoneAccess != .denied else { return .permissionDenied }
        guard let source else { return .noDevice }
        if source.isSeiren && !source.device.hasOutput && !fxInstalled { return .needsFX }
        if source.isSeiren && mode == .always { return .running }
        var triggers: Set<AudioObjectID> = []
        if source.isSeiren { triggers.insert(source.device.id) }
        if fxInstalled, let fxDeviceID { triggers.insert(fxDeviceID) }
        if includeStreamMixInTriggers, let streamMixDeviceID { triggers.insert(streamMixDeviceID) }
        return triggers.isDisjoint(with: recordingDevices) ? .waiting : .running
    }

    // MARK: - SeirenFX routing (creator path)

    /// Stable identity of the SeirenFX virtual device (see Driver/SeirenFX).
    nonisolated public static let fxDeviceUID = "SeirenFX:Device:0"
    nonisolated public static let streamMixDeviceUID = "SeirenFX:StreamMix"
    nonisolated public static let fxFeederUID = "SeirenFX:Feeder:0"
    nonisolated public static let streamMixFeederUID = "SeirenFX:StreamMix:Feeder"
    /// UID of our private aggregate. Private + destroyed on teardown, so a fixed
    /// UID is safe (and lets us recognise a leaked one in diagnostics).
    nonisolated public static let aggregateUID = "com.yterry.seiren-mac.route"

    /// The source supplies the clock; drift compensation keeps FX aligned with
    /// it even when the devices have different nominal sample rates.
    private func createAggregate(source: AudioObjectID, fx: AudioObjectID) -> AudioObjectID? {
        guard let sourceUID = hardware.deviceUID(source), let fxUID = hardware.deviceUID(fx) else { return nil }
        let desc: [String: Any] = [
            kAudioAggregateDeviceUIDKey as String: Self.aggregateUID,
            kAudioAggregateDeviceNameKey as String: "Seiren Voice",
            kAudioAggregateDeviceIsPrivateKey as String: 1,
            kAudioAggregateDeviceIsStackedKey as String: 0,
            kAudioAggregateDeviceMasterSubDeviceKey as String: sourceUID,
            kAudioAggregateDeviceSubDeviceListKey as String: [
                [kAudioSubDeviceUIDKey as String: sourceUID],
                [kAudioSubDeviceUIDKey as String: fxUID,
                 kAudioSubDeviceDriftCompensationKey as String: 1],
            ],
        ]
        return hardware.createAggregateDevice(desc)
    }

    /// Destroys one of this engine's aggregates and remembers it if the HAL
    /// keeps it. An ID that no longer has our UID is gone, or names another
    /// device.
    private func destroyAggregate(_ aggregate: AudioObjectID) {
        let status = hardware.destroyAggregateDevice(aggregate)
        let remains = status != noErr && hardware.deviceUID(aggregate) == Self.aggregateUID
        if remains && undestroyedAggregateID != aggregate {
            EventLog.shared.log(category: .route, message: "destroyAggregate failed status=\(status)")
        }
        if remains {
            undestroyedAggregateID = aggregate
        } else if undestroyedAggregateID == aggregate {
            undestroyedAggregateID = nil
        }
    }

    private func destroyUndestroyedAggregate() {
        guard let aggregate = undestroyedAggregateID else { return }
        // The ID may have gone to another device since the failed attempt.
        guard hardware.deviceUID(aggregate) == Self.aggregateUID else {
            undestroyedAggregateID = nil
            return
        }
        destroyAggregate(aggregate)
    }

    /// Zero the RT counters so `routeDiagnostics` describes the route that is
    /// about to start. Main thread, before `AudioDeviceStart`.
    private func resetDiagnostics() {
        _ = takeMeterReading()
        seiren_route_reset_diagnostics()
    }

    /// Forget the levels the last route ended at, and allocate the mono EQ
    /// scratch once (process lifetime), big enough for any realistic IO buffer.
    /// Never freed → the RT thread can read `gScratch` without an allocation or
    /// a free race. Static + internal so tests can drive the RT proc directly.
    static func ensureScratch() {
        gDirectLastLevel = -1
        gRouteLastLevel = -1
        guard gScratch == nil else { return }
        let cap = 16384
        gScratch = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        gScratch?.initialize(repeating: 0, count: cap)
        gScratchMon = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        gScratchMon?.initialize(repeating: 0, count: cap)
        gScratchCapacity = cap
    }

    // MARK: - Delegate

    private func notify() { delegate?.monitorEngineDidChange(self) }
}

private extension MonitorEngine.State {
    /// Keep actionable errors visible while idle. A later running decision
    /// can retry after backoff without a device change or user intervention.
    var isSticky: Bool {
        switch self {
        case .permissionDenied, .needsFX, .failed: return true
        case .stopped, .running, .waiting, .noDevice: return false
        }
    }
}
