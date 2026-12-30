import XCTest
import CoreAudio
import Darwin
import SeirenDSP
@testable import SeirenKit

/// Drives the creator-path RT callback (`routeIOProc`) with synthetic buffer
/// lists, the way Core Audio would, to pin down the one thing hardware can't
/// be relied on to show on CI: which output buffers get the headphone monitor
/// (× level) and which get the Seiren FX broadcast (unity). The aggregate's
/// output list is [Seiren output streams…, Seiren FX], so a V3 Pro (one
/// headphone stream) puts FX at buffer 1 while a jack-less V3 Mini puts FX at
/// buffer 0 - `gMonitorOutBuffers` is the count that tells them apart.
@MainActor
final class RouteProcTests: XCTestCase {

    private var allocations: [UnsafeMutablePointer<Float>] = []
    private var lists: [UnsafeMutableAudioBufferListPointer] = []

    override func setUp() async throws {
        try await super.setUp()
        MonitorEngine.ensureScratch()
        // Pass-through DSP so the numbers are exact: no EQ, gate, or Studio.
        seiren_dsp_publish(nil, 0)
        seiren_dsp_set_gate(0, -50, 48000)
        seiren_dsp_set_studio(0)
        seiren_dsp_reset()
    }

    override func tearDown() async throws {
        gMonitorEnabled = true
        gMonitorOutBuffers = 1   // the V3 Pro default other code assumes
        for l in lists { l.unsafeMutablePointer.deallocate() }
        for p in allocations { p.deallocate() }
        lists = []
        allocations = []
        try await super.tearDown()
    }

    /// `count` mono Float32 buffers of `frames` frames, each filled with `fill`.
    private func bufferList(count: Int, frames: Int, fill: Float)
        -> UnsafeMutableAudioBufferListPointer {
        let list = AudioBufferList.allocate(maximumBuffers: count)
        list.count = count
        for i in 0..<count {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            p.initialize(repeating: fill, count: frames)
            allocations.append(p)
            list[i] = AudioBuffer(mNumberChannels: 1,
                                  mDataByteSize: UInt32(frames * MemoryLayout<Float>.size),
                                  mData: UnsafeMutableRawPointer(p))
        }
        lists.append(list)
        return list
    }

    private func samples(_ list: UnsafeMutableAudioBufferListPointer, _ i: Int,
                         frames: Int) -> [Float] {
        let p = list[i].mData!.assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: p, count: frames))
    }

    private func run(inputs: UnsafeMutableAudioBufferListPointer,
                     outputs: UnsafeMutableAudioBufferListPointer) -> OSStatus {
        var ts = AudioTimeStamp()
        return routeIOProc(0, &ts, inputs.unsafePointer, &ts,
                           outputs.unsafeMutablePointer, &ts, nil)
    }

    private func runDirectMonitor(inputs: UnsafeMutableAudioBufferListPointer,
                                  outputs: UnsafeMutableAudioBufferListPointer) -> OSStatus {
        var ts = AudioTimeStamp()
        return monitorIOProc(0, &ts, inputs.unsafePointer, &ts,
                             outputs.unsafeMutablePointer, &ts, nil)
    }

    func testJackLessMicSendsBroadcastAtUnityToBufferZero() {
        // V3 Mini layout: the Seiren contributes no output stream, so the
        // only output buffer is Seiren FX and must carry the unity broadcast -
        // not the level-scaled monitor, which would quietly attenuate what
        // OBS/Zoom record.
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        engine.level = 0.25
        gMonitorOutBuffers = 0
        let frames = 64
        let inputs = bufferList(count: 1, frames: frames, fill: 0.5)
        let outputs = bufferList(count: 1, frames: frames, fill: 0)

        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)

        let fx = samples(outputs, 0, frames: frames)
        XCTAssertEqual(fx, [Float](repeating: 0.5, count: frames),
                       "Seiren FX must get the mic at unity, untouched by the monitor level")
    }

    func testHeadphoneMicSplitsMonitorAndBroadcast() {
        // V3 Pro layout: buffer 0 = headphones (× level), buffer 1 = Seiren FX.
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        engine.level = 0.25
        gMonitorOutBuffers = 1
        let frames = 64
        let inputs = bufferList(count: 1, frames: frames, fill: 0.5)
        let outputs = bufferList(count: 2, frames: frames, fill: 0)

        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)

        XCTAssertEqual(samples(outputs, 0, frames: frames),
                       [Float](repeating: 0.125, count: frames),
                       "headphones hear the mic scaled by the monitor level")
        XCTAssertEqual(samples(outputs, 1, frames: frames),
                       [Float](repeating: 0.5, count: frames),
                       "Seiren FX gets the broadcast at unity")
    }

    func testFallbackHeadsetSilencesItsOutputAndBroadcastsToFX() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        engine.level = 0.25
        gMonitorOutBuffers = 1
        gMonitorEnabled = false
        let frames = 64
        let inputs = bufferList(count: 1, frames: frames, fill: 0.5)
        let outputs = bufferList(count: 2, frames: frames, fill: 0.9)

        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        XCTAssertEqual(samples(outputs, 0, frames: frames), [Float](repeating: 0, count: frames))
        XCTAssertEqual(samples(outputs, 1, frames: frames), [Float](repeating: 0.5, count: frames))
    }

    func testStereoInputUsesChannelZeroAndZeroesTrailingFrames() {
        // Interleaved stereo mic with a shorter buffer than the output: channel
        // 0 is the mic, and output frames past the input are zeroed, not stale.
        gMonitorOutBuffers = 0
        let inFrames = 8, outFrames = 12
        let inputs = bufferList(count: 1, frames: inFrames * 2, fill: 0)
        let inPtr = inputs[0].mData!.assumingMemoryBound(to: Float.self)
        for f in 0..<inFrames { inPtr[f * 2] = 0.75; inPtr[f * 2 + 1] = -1.0 }
        inputs[0].mNumberChannels = 2
        let outputs = bufferList(count: 1, frames: outFrames, fill: 0.3)

        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)

        let out = samples(outputs, 0, frames: outFrames)
        XCTAssertEqual(Array(out.prefix(inFrames)), [Float](repeating: 0.75, count: inFrames))
        XCTAssertEqual(Array(out.suffix(outFrames - inFrames)),
                       [Float](repeating: 0, count: outFrames - inFrames))
    }

    func testDiagnosticsReportLayoutAndPeak() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        seiren_route_reset_diagnostics()
        gMonitorOutBuffers = 0
        let inputs = bufferList(count: 2, frames: 16, fill: 0.5)   // mic + FX's own input
        let outputs = bufferList(count: 1, frames: 16, fill: 0)
        let before = engine.routeDiagnostics.callbacks

        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)

        let d = engine.routeDiagnostics
        XCTAssertEqual(d.callbacks, before + 1)
        XCTAssertEqual(d.inputBuffers, 2)
        XCTAssertEqual(d.outputBuffers, 1)
        XCTAssertEqual(d.monitorBuffers, 0)
        XCTAssertEqual(d.inputPeak, 0.5, "peak tracks |raw mic|")
    }

    func testBroadcastPeakMeasuresFXAfterEQAndResetsBetweenReads() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        _ = engine.takeBroadcastPeak()
        gMonitorOutBuffers = 1
        engine.level = 0.25
        // A half-gain EQ distinguishes the FX output from both the raw mic
        // and the quieter headphone monitor.
        seiren_dsp_publish([0.5, 0, 0, 0, 0], 1)
        let inputs = bufferList(count: 1, frames: 4, fill: 0.25)
        let mic = inputs[0].mData!.assumingMemoryBound(to: Float.self)
        let outputs = bufferList(count: 2, frames: 4, fill: 0)
        mic[2] = -0.75
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        mic[2] = 0.25
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        XCTAssertEqual(engine.takeBroadcastPeak(), 0.375)
        XCTAssertEqual(engine.takeBroadcastPeak(), 0)
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        XCTAssertEqual(engine.takeBroadcastPeak(), 0.125)
        XCTAssertGreaterThanOrEqual(engine.routeDiagnostics.inputPeak, 0.75)
    }

    func testInputClipReadsTheRawMicBeforeTheEQAndResetsBetweenReads() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        _ = engine.takeMeterReading().inputClipped
        _ = engine.takeBroadcastPeak()
        gMonitorOutBuffers = 0
        // Half gain keeps the processed FX output far below full scale, so
        // only the raw input can light the clip mark.
        seiren_dsp_publish([0.5, 0, 0, 0, 0], 1)
        let inputs = bufferList(count: 1, frames: 4, fill: 0.25)
        let mic = inputs[0].mData!.assumingMemoryBound(to: Float.self)
        let outputs = bufferList(count: 1, frames: 4, fill: 0)

        mic[1] = 0.998
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        XCTAssertFalse(engine.takeMeterReading().inputClipped)

        mic[1] = -0.999
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        mic[1] = 0.25
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        XCTAssertLessThan(engine.takeBroadcastPeak(), 0.5)
        XCTAssertTrue(engine.takeMeterReading().inputClipped)
        XCTAssertFalse(engine.takeMeterReading().inputClipped)

        mic[1] = 0.999
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        XCTAssertTrue(engine.takeMeterReading().inputClipped)
        XCTAssertGreaterThanOrEqual(engine.routeDiagnostics.inputPeak, 0.999)
    }

    func testDirectMonitoringMetersTheMicrophoneBeforeTheVolumeAndResetsBetweenReads() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        let level = engine.level
        defer { engine.level = level }
        _ = engine.takeMeterReading()
        seiren_route_reset_diagnostics()
        let inputs = bufferList(count: 1, frames: 4, fill: 0.25)
        let mic = inputs[0].mData!.assumingMemoryBound(to: Float.self)
        let outputs = bufferList(count: 1, frames: 4, fill: 0)

        for volume: Float in [1, 0] {
            engine.level = volume
            mic[2] = -0.5
            XCTAssertEqual(runDirectMonitor(inputs: inputs, outputs: outputs), noErr)
            mic[2] = 0.25
            XCTAssertEqual(runDirectMonitor(inputs: inputs, outputs: outputs), noErr)

            let reading = engine.takeMeterReading()
            XCTAssertEqual(reading.peak, 0.5, "volume \(volume)")
            XCTAssertFalse(reading.inputClipped, "volume \(volume)")
            XCTAssertEqual(engine.takeMeterReading().peak, 0, "volume \(volume)")
            XCTAssertEqual(engine.routeDiagnostics.inputPeak, 0.5, "reading the meter keeps the maximum")
        }

        mic[2] = -0.999
        XCTAssertEqual(runDirectMonitor(inputs: inputs, outputs: outputs), noErr)
        XCTAssertTrue(engine.takeMeterReading().inputClipped)
        XCTAssertFalse(engine.takeMeterReading().inputClipped)
    }

    func testBroadcastPeakIsSilentWhileTheGateIsClosed() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        _ = engine.takeBroadcastPeak()
        gMonitorOutBuffers = 0
        seiren_dsp_set_gate(1, -20, 48000)
        let inputs = bufferList(count: 1, frames: 16, fill: 0.01)
        let outputs = bufferList(count: 1, frames: 16, fill: 1)

        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        XCTAssertEqual(samples(outputs, 0, frames: 16), [Float](repeating: 0, count: 16))
        XCTAssertEqual(engine.takeBroadcastPeak(), 0)
    }

    func testStudioDenoisesCallbacksLongerThanItsFrameBridgeAndLeavesTheMonitorUndelayed() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        engine.level = 0.25
        gMonitorOutBuffers = 1
        seiren_route_set_studio_96k(0)
        seiren_dsp_set_studio(1)
        defer { seiren_dsp_set_studio(0) }
        let frames = 2048
        let inputs = bufferList(count: 1, frames: frames, fill: 0)
        let mic = inputs[0].mData!.assumingMemoryBound(to: Float.self)
        let outputs = bufferList(count: 2, frames: frames, fill: 0)
        var n = 0
        for callback in 0..<24 {
            for f in 0..<frames {
                mic[f] = Float(0.35 * sin(2 * Double.pi * 700 * Double(n) / 48000))
                n += 1
            }
            let raw = samples(inputs, 0, frames: frames)
            XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
            XCTAssertEqual(samples(outputs, 0, frames: frames), raw.map { $0 * 0.25 },
                           "callback \(callback): the headphones hear the mic with no delay")
            XCTAssertNotEqual(samples(outputs, 1, frames: frames), raw,
                              "callback \(callback): Seiren FX must not get the unprocessed mic")
        }
    }

    /// While direct monitoring hands over to Seiren FX, both IOProcs run at
    /// once on their own HAL threads, and the menu may set the level and read
    /// diagnostics meanwhile. Every callback must count. Run under
    /// `swift test --sanitize=thread` to check these accesses for data races.
    func testOverlappingProcsCountEveryCallbackWhileTheLevelChanges() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        gMonitorOutBuffers = 0
        seiren_route_reset_diagnostics()
        let callbacksPerProc = 100_000
        let group = DispatchGroup()
        for proc in [monitorIOProc, routeIOProc] {
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                var mic: Float = 0.5, out: Float = 0
                withUnsafeMutablePointer(to: &mic) { micData in
                    withUnsafeMutablePointer(to: &out) { outData in
                        var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                            mNumberChannels: 1, mDataByteSize: 4, mData: micData))
                        var output = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                            mNumberChannels: 1, mDataByteSize: 4, mData: outData))
                        var time = AudioTimeStamp()
                        for _ in 0..<callbacksPerProc {
                            _ = proc(0, &time, &input, &time, &output, &time, nil)
                        }
                    }
                }
            }
        }
        var high = false
        while group.wait(timeout: .now()) == .timedOut {
            high.toggle()
            engine.level = high ? 0.75 : 0.25
            _ = engine.routeDiagnostics
        }
        XCTAssertEqual(engine.routeDiagnostics.callbacks, 2 * callbacksPerProc)
    }

    func testFirstNonzeroMicTimestampIgnoresSilenceAndOnlyRecordsOnce() {
        seiren_route_reset_diagnostics()
        defer { seiren_route_reset_diagnostics() }
        let inputs = bufferList(count: 1, frames: 16, fill: 0)
        let outputs = bufferList(count: 1, frames: 16, fill: 0)
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        XCTAssertEqual(seiren_route_first_input_time(), 0)

        let before = mach_absolute_time()
        inputs[0].mData!.assumingMemoryBound(to: Float.self)[15] = -0.25
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        let first = seiren_route_first_input_time()
        XCTAssertGreaterThanOrEqual(first, before)
        XCTAssertLessThanOrEqual(first, mach_absolute_time())
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        XCTAssertEqual(seiren_route_first_input_time(), first)
    }

    /// Samples that are not audio: not finite, or more than 12 dB above full scale.
    private let badSamples: [Float] = [
        .nan, .infinity, -.infinity,
        .greatestFiniteMagnitude, -.greatestFiniteMagnitude, 1e20, -1e20, 100, -100,
        Float(4).nextUp, -Float(4).nextUp,
    ]

    /// Runs a callback of silence holding one `bad` sample, then a callback of
    /// 0.25, through the Broadcast EQ, and returns both callbacks' outputs.
    private func runBadSampleThenSpeech(_ bad: Float, gate: Bool)
        -> (first: [[Float]], second: [[Float]]) {
        let frames = 512
        seiren_dsp_set_gate(gate ? 1 : 0, -50, 48000)
        let sections = EQCoefficients.sections(.broadcast, sampleRate: 48000)
        sections.withUnsafeBufferPointer { seiren_dsp_publish($0.baseAddress, Int32(sections.count / 5)) }
        seiren_dsp_reset()
        let inputs = bufferList(count: 1, frames: frames, fill: 0)
        let mic = inputs[0].mData!.assumingMemoryBound(to: Float.self)
        let outputs = bufferList(count: 2, frames: frames, fill: 0)
        mic[100] = bad
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        let first = [samples(outputs, 0, frames: frames), samples(outputs, 1, frames: frames)]
        for f in 0..<frames { mic[f] = 0.25 }
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        let second = [samples(outputs, 0, frames: frames), samples(outputs, 1, frames: frames)]
        return (first, second)
    }

    func testNonFiniteMicSampleCostsNoMoreThanItsOwnBuffer() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        engine.level = 0.5
        gMonitorOutBuffers = 1
        for gate in [false, true] {
            let clean = runBadSampleThenSpeech(0, gate: gate)
            // The preset's high-pass lets through only the start of a constant
            // input; a closed gate would leave Seiren FX at exactly zero.
            XCTAssertGreaterThan(clean.second[1].map(abs).max()!, 0.01, "gate \(gate): speech reaches Seiren FX")
            for bad in badSamples {
                let label = "\(bad), gate \(gate)"
                let hit = runBadSampleThenSpeech(bad, gate: gate)
                for buffer in hit.first + hit.second {
                    XCTAssertTrue(buffer.allSatisfy(\.isFinite), "\(label): every output sample is finite")
                }
                for (buffer, name) in [(0, "headphones"), (1, "Seiren FX")] {
                    let error = zip(hit.second[buffer], clean.second[buffer]).map { abs($0 - $1) }.max()!
                    XCTAssertLessThanOrEqual(error, 0.001,
                                             "\(label): \(name) after the bad buffer match a route that never saw it")
                }
            }
        }
    }

    func testDirectMonitorTurnsNonFiniteSamplesIntoSilence() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        engine.level = 0.5
        let inputs = bufferList(count: 1, frames: 4, fill: 0.5)
        let mic = inputs[0].mData!.assumingMemoryBound(to: Float.self)
        let outputs = bufferList(count: 1, frames: 4, fill: 0.9)
        for bad in badSamples {
            mic[1] = bad
            mic[3] = bad
            XCTAssertEqual(runDirectMonitor(inputs: inputs, outputs: outputs), noErr)
            XCTAssertEqual(samples(outputs, 0, frames: 4), [0.25, 0, 0.25, 0], "\(bad)")
        }
    }

    func testSamplesTwelveDecibelsAboveFullScalePassThroughBothProcs() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        engine.level = 0.5
        gMonitorOutBuffers = 1
        let inputs = bufferList(count: 1, frames: 4, fill: 4)
        let mic = inputs[0].mData!.assumingMemoryBound(to: Float.self)
        mic[1] = -4
        mic[3] = -4

        let routed = bufferList(count: 2, frames: 4, fill: 0)
        XCTAssertEqual(run(inputs: inputs, outputs: routed), noErr)
        XCTAssertEqual(samples(routed, 0, frames: 4), [2, -2, 2, -2], "headphones on the Seiren FX route")
        XCTAssertEqual(samples(routed, 1, frames: 4), [4, -4, 4, -4], "Seiren FX")

        let direct = bufferList(count: 1, frames: 4, fill: 0)
        XCTAssertEqual(runDirectMonitor(inputs: inputs, outputs: direct), noErr)
        XCTAssertEqual(samples(direct, 0, frames: 4), [2, -2, 2, -2], "headphones on the direct monitor")
    }

    // MARK: Level changes

    /// The largest step between two neighbouring headphone samples when the
    /// level moves between two callbacks, divided by the largest step of the
    /// same 200 Hz tone at the louder of the two levels. 1 is no click at all.
    /// The worst of 16 positions of the tone at the moment of the move.
    private func clickRatio(through proc: AudioDeviceIOProc, on engine: MonitorEngine,
                            from: Float, to: Float, rate: Double) -> Float {
        let frames = 128
        let inputs = bufferList(count: 1, frames: frames, fill: 0)
        let mic = inputs[0].mData!.assumingMemoryBound(to: Float.self)
        let outputs = bufferList(count: 2, frames: frames, fill: 0)
        var ts = AudioTimeStamp()
        var worst: Float = 0
        for position in 0..<16 {
            MonitorEngine.ensureScratch()
            engine.level = from
            var tone: [Float] = [], heard: [Float] = []
            for callback in 0..<4 {
                if callback == 2 { engine.level = to }
                for f in 0..<frames {
                    let cycles = 200 * Double(tone.count) / rate + Double(position) / 16
                    mic[f] = Float(pow(10, -12.0 / 20) * sin(2 * Double.pi * cycles))
                    tone.append(mic[f])
                }
                XCTAssertEqual(proc(0, &ts, inputs.unsafePointer, &ts, outputs.unsafeMutablePointer, &ts, nil), noErr)
                heard += samples(outputs, 0, frames: frames)
            }
            worst = max(worst, largestStep(heard) / (largestStep(tone) * max(from, to)))
        }
        return worst
    }

    private func largestStep(_ samples: [Float]) -> Float {
        zip(samples, samples.dropFirst()).map { abs($1 - $0) }.max()!
    }

    private func assertLevelMovesMakeNoClick(through proc: AudioDeviceIOProc) {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        gMonitorOutBuffers = 1
        for rate in [48000.0, 96000.0] {
            for (from, to) in [(0.7, 0.75), (0.5, 1), (0.7, 0)] as [(Float, Float)] {
                let ratio = clickRatio(through: proc, on: engine, from: from, to: to, rate: rate)
                XCTAssertLessThanOrEqual(ratio, 1.2, "\(from) to \(to) at \(rate) Hz")
            }
        }
    }

    func testLevelMoveMakesNoClickOnTheSeirenFXRoute() {
        assertLevelMovesMakeNoClick(through: routeIOProc)
    }

    func testLevelMoveMakesNoClickOnTheDirectMonitor() {
        assertLevelMovesMakeNoClick(through: monitorIOProc)
    }

    /// An unchanged level is a plain multiplication, and a move to 0 is over
    /// within one buffer: the buffer after the ramp holds only zeros.
    func testSteadyLevelScalesExactlyAndAMoveToZeroEndsInSilence() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        gMonitorOutBuffers = 1
        let frames = 128
        let inputs = bufferList(count: 1, frames: frames, fill: 0)
        let mic = inputs[0].mData!.assumingMemoryBound(to: Float.self)
        for f in 0..<frames { mic[f] = Float(0.35 * sin(Double(f) * 0.1 + 0.3)) }
        let raw = samples(inputs, 0, frames: frames)
        let outputs = bufferList(count: 2, frames: frames, fill: 0.9)
        for (callback, name) in [(run, "Seiren FX route"), (runDirectMonitor, "direct monitor")] {
            engine.level = 0.7
            MonitorEngine.ensureScratch()
            for _ in 0..<3 {
                XCTAssertEqual(callback(inputs, outputs), noErr)
                XCTAssertEqual(samples(outputs, 0, frames: frames), raw.map { $0 * 0.7 }, name)
            }
            engine.level = 0
            XCTAssertEqual(callback(inputs, outputs), noErr)
            XCTAssertEqual(callback(inputs, outputs), noErr)
            XCTAssertEqual(samples(outputs, 0, frames: frames), [Float](repeating: 0, count: frames), name)
        }
    }

    func testEveryMonitorChannelGetsTheSameGainWhileTheLevelMoves() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        gMonitorOutBuffers = 2
        let frames = 128
        let inputs = bufferList(count: 1, frames: frames, fill: 0.5)
        let outputs = bufferList(count: 2, frames: frames * 2, fill: 0)
        for i in 0..<2 { outputs[i].mNumberChannels = 2 }
        for (callback, name) in [(run, "Seiren FX route"), (runDirectMonitor, "direct monitor")] {
            MonitorEngine.ensureScratch()
            engine.level = 0.5
            XCTAssertEqual(callback(inputs, outputs), noErr)
            engine.level = 1
            XCTAssertEqual(callback(inputs, outputs), noErr)
            let first = samples(outputs, 0, frames: frames * 2)
            XCTAssertEqual(samples(outputs, 1, frames: frames * 2), first, "\(name): both buffers")
            let left = stride(from: 0, to: frames * 2, by: 2).map { first[$0] }
            let right = stride(from: 1, to: frames * 2, by: 2).map { first[$0] }
            XCTAssertEqual(left, right, "\(name): both channels")
            XCTAssertLessThan(left[0], left[frames - 1], "\(name): this buffer holds the ramp")
        }
    }

    func testLevelMoveLeavesSeirenFXUntouched() {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        defer { engine.shutdown() }
        gMonitorOutBuffers = 1
        let frames = 128
        let sections = EQCoefficients.sections(.broadcast, sampleRate: 48000)
        sections.withUnsafeBufferPointer { seiren_dsp_publish($0.baseAddress, Int32(sections.count / 5)) }
        let inputs = bufferList(count: 1, frames: frames, fill: 0)
        let mic = inputs[0].mData!.assumingMemoryBound(to: Float.self)
        let outputs = bufferList(count: 2, frames: frames, fill: 0)
        func broadcast(levels: [Float]) -> [UInt32] {
            seiren_dsp_reset()
            MonitorEngine.ensureScratch()
            var sent: [UInt32] = []
            for (callback, level) in levels.enumerated() {
                engine.level = level
                for f in 0..<frames { mic[f] = Float(0.35 * sin(Double(callback * frames + f) * 0.1)) }
                XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
                sent += samples(outputs, 1, frames: frames).map(\.bitPattern)
            }
            return sent
        }
        let steady = broadcast(levels: [0.5, 0.5, 0.5, 0.5])
        XCTAssertEqual(broadcast(levels: [0.5, 1, 0, 0.7]), steady)
    }

    private let seiren = FakeAudioHardware.Device(id: 10, uid: "seiren-uid", name: "Razer Seiren V3 Pro",
                                                  inputStreams: 1, outputStreams: 1)
    private let fx = FakeAudioHardware.Device(id: 20, uid: MonitorEngine.fxDeviceUID, name: "Seiren FX",
                                              inputStreams: 1, outputStreams: 1)

    /// The level can change while monitoring is off. The next start is at the
    /// new level from its first sample, not on its way there from the old one.
    func testFirstBufferAfterAStartIsAtTheCurrentLevel() {
        let frames = 128
        let inputs = bufferList(count: 1, frames: frames, fill: 0.5)
        let outputs = bufferList(count: 2, frames: frames, fill: 0)
        for (devices, callback, throughFX) in [([seiren, fx], run, true), ([seiren], runDirectMonitor, false)] {
            let clock = FakeClock()
            let engine = MonitorEngine(hardware: FakeAudioHardware(devices: devices, clock: clock), clock: clock)
            defer { engine.shutdown() }
            engine.level = 0.25
            engine.setMode(.always)
            XCTAssertEqual(engine.isRoutingThroughFX, throughFX)
            XCTAssertEqual(callback(inputs, outputs), noErr)
            XCTAssertEqual(samples(outputs, 0, frames: frames), [Float](repeating: 0.125, count: frames))

            engine.setMode(.off)
            engine.level = 0.75
            engine.setMode(.always)
            XCTAssertEqual(engine.state, .running)
            XCTAssertEqual(callback(inputs, outputs), noErr)
            XCTAssertEqual(samples(outputs, 0, frames: frames), [Float](repeating: 0.375, count: frames),
                           "through Seiren FX: \(throughFX)")
        }
    }

    /// A Seiren FX start is retried while direct monitoring runs. Seiren FX
    /// starts at the current level, and the direct monitor, which plays on
    /// until Seiren FX has taken over, still ramps from the level it was at.
    func testSeirenFXRetryStartsAtTheCurrentLevelAndTheDirectMonitorKeepsItsRamp() {
        let frames = 128
        let inputs = bufferList(count: 1, frames: frames, fill: 0.5)
        let outputs = bufferList(count: 2, frames: frames, fill: 0)
        let clock = FakeClock()
        let hardware = FakeAudioHardware(devices: [seiren, fx], clock: clock)
        hardware.startResults = [kAudioHardwareUnspecifiedError]
        let engine = MonitorEngine(hardware: hardware, clock: clock)
        defer { engine.shutdown() }
        engine.level = 0.25
        engine.setMode(.always)
        XCTAssertFalse(engine.isRoutingThroughFX)
        // The HAL can call an IOProc whose start then reports a failure.
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        XCTAssertEqual(runDirectMonitor(inputs: inputs, outputs: outputs), noErr)

        engine.level = 0.75
        clock.advance(by: 5)
        XCTAssertTrue(engine.isRoutingThroughFX)
        XCTAssertEqual(run(inputs: inputs, outputs: outputs), noErr)
        XCTAssertEqual(samples(outputs, 0, frames: frames), [Float](repeating: 0.375, count: frames))
        XCTAssertEqual(runDirectMonitor(inputs: inputs, outputs: outputs), noErr)
        XCTAssertLessThan(samples(outputs, 0, frames: frames)[0], 0.13)
    }

    func testStandbyZeroesEveryOutputBufferWithoutReadingInput() {
        let inputs = bufferList(count: 1, frames: 16, fill: 0.75)
        let outputs = bufferList(count: 3, frames: 32, fill: 0.5)
        // Disabled streams may have null storage; the callback must skip them.
        outputs[1].mData = nil
        var ts = AudioTimeStamp()
        XCTAssertEqual(standbyIOProc(0, &ts, inputs.unsafePointer, &ts,
                                     outputs.unsafeMutablePointer, &ts, nil), noErr)
        XCTAssertEqual(samples(outputs, 0, frames: 32), [Float](repeating: 0, count: 32))
        XCTAssertEqual(samples(outputs, 2, frames: 32), [Float](repeating: 0, count: 32))
        XCTAssertEqual(samples(inputs, 0, frames: 16), [Float](repeating: 0.75, count: 16))
    }
}
