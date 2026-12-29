import XCTest
@testable import SeirenKit
import SeirenDSP

/// Hardware-free verification of the EQ: publish coefficients to the C DSP core,
/// push a sine through `seiren_dsp_process`, and measure the realized gain. This
/// proves both the RBJ coefficient math (Swift) and the biquad processing (C).
final class EQEngineTests: XCTestCase {

    let fs = 48000.0

    override func setUp() {
        super.setUp()
        seiren_dsp_publish(nil, 0)   // start disabled
        seiren_dsp_reset()
    }

    override func tearDown() {
        seiren_dsp_publish(nil, 0)
        seiren_dsp_reset()
        super.tearDown()
    }

    /// Measured gain (dB) of the currently-published EQ at `freq`, using a small
    /// amplitude so boosts never reach the post-EQ limiter (which would distort
    /// the measurement). Skips a warm-up so the IIR settles before measuring.
    private func measureGainDB(at freq: Double, amp: Float = 0.02) -> Double {
        seiren_dsp_reset()
        let block = 128
        let blocks = Int(fs) / block           // ~1 second
        let warm = blocks / 4
        var phase = 0.0
        var sumIn = 0.0, sumOut = 0.0, count = 0.0
        var inb = [Float](repeating: 0, count: block)

        for bi in 0..<blocks {
            for k in 0..<block {
                inb[k] = Float(sin(phase)) * amp
                phase += 2.0 * Double.pi * freq / fs
                if phase > 2.0 * Double.pi { phase -= 2.0 * Double.pi }
            }
            var outb = inb
            outb.withUnsafeMutableBufferPointer { p in
                seiren_dsp_process(p.baseAddress, Int32(block), 1)
            }
            if bi >= warm {
                for k in 0..<block {
                    sumIn  += Double(inb[k])  * Double(inb[k])
                    sumOut += Double(outb[k]) * Double(outb[k])
                    count  += 1
                }
            }
        }
        let inRMS = (sumIn / count).squareRoot()
        let outRMS = (sumOut / count).squareRoot()
        return 20.0 * log10(outRMS / inRMS)
    }

    private func publish(_ sections: [Float]) {
        let n = sections.count / 5
        sections.withUnsafeBufferPointer { seiren_dsp_publish($0.baseAddress, Int32(n)) }
    }

    // MARK: Passthrough

    func testDisabledIsUnityGain() {
        seiren_dsp_publish(nil, 0)
        XCTAssertEqual(measureGainDB(at: 1000), 0, accuracy: 0.05)
        XCTAssertEqual(measureGainDB(at: 100), 0, accuracy: 0.05)
    }

    func testFlatPresetProducesNoSections() {
        XCTAssertTrue(EQCoefficients.sections(.flat, sampleRate: fs).isEmpty)
    }

    // MARK: Single bands

    func testPeakingBoostHitsTargetGainAtCenter() {
        let band = EQBand(type: .peaking, freq: 1000, gainDB: 6, q: 1.0)
        publish(EQCoefficients.biquad(band, sampleRate: fs)!)
        XCTAssertEqual(measureGainDB(at: 1000), 6.0, accuracy: 0.6, "boost at center")
        XCTAssertEqual(measureGainDB(at: 100),  0.0, accuracy: 0.6, "untouched far below")
        XCTAssertEqual(measureGainDB(at: 12000), 0.0, accuracy: 0.6, "untouched far above")
    }

    func testPeakingCutIsNegative() {
        let band = EQBand(type: .peaking, freq: 2000, gainDB: -8, q: 1.5)
        publish(EQCoefficients.biquad(band, sampleRate: fs)!)
        XCTAssertEqual(measureGainDB(at: 2000), -8.0, accuracy: 0.7)
    }

    func testHighpassAttenuatesLows() {
        let band = EQBand(type: .highpass, freq: 200, q: 0.707)
        publish(EQCoefficients.biquad(band, sampleRate: fs)!)
        XCTAssertLessThan(measureGainDB(at: 40), -10.0, "deep cut well below corner")
        XCTAssertEqual(measureGainDB(at: 2000), 0.0, accuracy: 0.6, "passband flat")
    }

    func testHighShelfLiftsHighs() {
        let band = EQBand(type: .highShelf, freq: 6000, gainDB: 6, q: 0.707)
        publish(EQCoefficients.biquad(band, sampleRate: fs)!)
        XCTAssertEqual(measureGainDB(at: 14000), 6.0, accuracy: 1.0, "shelf plateau")
        XCTAssertEqual(measureGainDB(at: 200), 0.0, accuracy: 0.6, "lows untouched")
    }

    // MARK: Presets

    func testPodcastPresetHasClearPresenceAndRumbleCut() {
        publish(EQCoefficients.sections(.podcast, sampleRate: fs))
        XCTAssertGreaterThan(measureGainDB(at: 3500), 3.0, "clearly audible presence lift")
        XCTAssertLessThan(measureGainDB(at: 40), -5.0, "rumble cut by the HPF")
        XCTAssertLessThan(measureGainDB(at: 300), -1.5, "boxiness dip")
    }

    func testBroadcastPresetIsBoldAndMoreAggressiveThanStudio() {
        publish(EQCoefficients.sections(.broadcast, sampleRate: fs))
        XCTAssertGreaterThan(measureGainDB(at: 4000), 4.5, "bold presence (~+6 dB)")
        // Warmth is intentionally mild: the +4 dB low-shelf is partly offset by
        // the 90 Hz HPF, so it adds body without boom (~+1 dB net near 150 Hz).
        XCTAssertGreaterThan(measureGainDB(at: 150), 0.8, "low-shelf warmth")
        XCTAssertLessThan(measureGainDB(at: 500), -2.0, "de-box dip")
        let broadcastPresence = measureGainDB(at: 4000)
        publish(EQCoefficients.sections(.studio, sampleRate: fs))
        XCTAssertGreaterThan(broadcastPresence, measureGainDB(at: 2500), "bolder than Studio")
    }

    // MARK: Safety

    /// The post-EQ limiter's ceiling, -1 dBFS.
    private let ceiling = Float(pow(10.0, -1.0 / 20))

    /// One EQ section that passes audio through unchanged, so the limiter's
    /// gain is the output divided by the input.
    private let unity: [Float] = [1, 0, 0, 0, 0]

    private func sine(_ freq: Double, amplitude: Float, count: Int) -> [Float] {
        (0..<count).map { Float(sin(2 * Double.pi * freq * Double($0) / fs)) * amplitude }
    }

    /// The published sections applied to `x` in Float with no limiter.
    private func eqOnly(_ x: [Float], sections: [Float]) -> [Float] {
        var z = [Float](repeating: 0, count: sections.count / 5 * 2)
        return eqOnly(x, sections: sections, history: &z)
    }

    /// The same, continuing from the filter history `z` and leaving it updated.
    private func eqOnly(_ x: [Float], sections: [Float], history z: inout [Float]) -> [Float] {
        x.map { input in
            var s = input
            for i in 0..<(sections.count / 5) {
                let c = Array(sections[(i * 5)..<(i * 5 + 5)])
                let y = c[0] * s + z[i * 2]
                z[i * 2] = c[1] * s - c[3] * y + z[i * 2 + 1]
                z[i * 2 + 1] = c[2] * s - c[4] * y
                s = y
            }
            return s
        }
    }

    private func processMono(_ x: inout [Float], bank: Int32) {
        x.withUnsafeMutableBufferPointer { seiren_dsp_process_mono($0.baseAddress, Int32($0.count), bank) }
    }

    func testBroadcastLimitsALoudToneWithoutCuttingItFlat() {
        publish(EQCoefficients.sections(.broadcast, sampleRate: fs))
        var out = sine(4000, amplitude: 0.9, count: Int(fs))
        processMono(&out, bank: 0)
        XCTAssertLessThanOrEqual(out.map(abs).max()!, ceiling + 0.000001)
        // A flat top is a run of samples held at the ceiling.
        var run = 0, longest = 0
        for sample in out.dropFirst(Int(fs * 0.005)) {
            run = abs(sample) >= ceiling - 0.00001 ? run + 1 : 0
            longest = max(longest, run)
        }
        XCTAssertLessThan(longest, 3)
    }

    func testQuietSpeechLevelPassesThroughBroadcastUnlimited() {
        let sections = EQCoefficients.sections(.broadcast, sampleRate: fs)
        publish(sections)
        let input = sine(4000, amplitude: 0.1, count: Int(fs))   // -20 dBFS
        var out = input
        processMono(&out, bank: 0)
        // The same EQ 24 dB lower, scaled back up: the float EQ scales exactly
        // by a power of two, so only a limiter acting at -20 dBFS differs.
        seiren_dsp_reset()
        var low = input.map { $0 / 16 }
        processMono(&low, bank: 0)
        for (actual, expected) in zip(out, low.map { $0 * 16 }) {
            XCTAssertEqual(actual, expected, accuracy: 0.000001)
        }
        // And that is the Broadcast EQ, to within the C compiler's choice of
        // fused multiply-adds.
        for (actual, expected) in zip(out, eqOnly(input, sections: sections)) {
            XCTAssertEqual(actual, expected, accuracy: 0.00001)
        }
    }

    func testMonoStateBanksLimitIndependently() {
        publish(unity)
        var loud = [Float](repeating: 2, count: 64) + [Float](repeating: 0.1, count: 64)
        var quiet = [Float](repeating: 0.1, count: 128)
        processMono(&loud, bank: 0)
        processMono(&quiet, bank: 1)
        XCTAssertEqual(loud[0], ceiling, accuracy: 0.000001)
        XCTAssertLessThan(loud.last!, 0.1 * ceiling / 1.9, "bank 0 is still releasing")
        XCTAssertEqual(quiet, [Float](repeating: 0.1, count: 128), "bank 1 never saw the burst")
    }

    func testInterleavedLimiterLinksTheChannelsOfAFrame() {
        publish(unity)
        var frame: [Float] = [2, 0.5]
        frame.withUnsafeMutableBufferPointer { seiren_dsp_process($0.baseAddress, 1, 2) }
        XCTAssertEqual(frame[0], ceiling, accuracy: 0.000001)
        XCTAssertEqual(frame[1], frame[0] / 4, accuracy: 0.000001)
    }

    func testOutputIsClampedToFullScale() {
        // A big boost on a full-scale sine must not exceed the ceiling at the output.
        let band = EQBand(type: .peaking, freq: 1000, gainDB: 12, q: 1.0)
        publish(EQCoefficients.biquad(band, sampleRate: fs)!)
        seiren_dsp_reset()
        var buf = [Float](repeating: 0, count: 2048)
        var phase = 0.0
        for k in 0..<buf.count {
            buf[k] = Float(sin(phase)) * 0.95
            phase += 2.0 * Double.pi * 1000.0 / fs
        }
        buf.withUnsafeMutableBufferPointer { seiren_dsp_process($0.baseAddress, Int32($0.count), 1) }
        XCTAssertLessThanOrEqual(buf.max() ?? 0, ceiling)
        XCTAssertGreaterThanOrEqual(buf.min() ?? 0, -ceiling)
    }

    // MARK: Engine API

    @MainActor
    func testEngineEnableDisableRoundTrips() {
        let eq = EQEngine()
        eq.setPreset(.podcast)
        eq.setEnabled(true)
        XCTAssertGreaterThan(measureGainDB(at: 4000), 1.0, "enabled → shaping")
        eq.setEnabled(false)
        XCTAssertEqual(measureGainDB(at: 4000), 0.0, accuracy: 0.05, "disabled → passthrough")
    }

    @MainActor
    func testDisablingEQClearsBothMonoBanks() {
        let eq = EQEngine()
        eq.setPreset(.podcast)
        eq.setEnabled(true)
        let silence = [Float](repeating: 0, count: 8)
        var freshSilence = silence
        processMono(&freshSilence, bank: 0)
        var freshQuiet: [Float] = [0.1]
        processMono(&freshQuiet, bank: 0)

        eq.reset()
        for bank: Int32 in [0, 1] {
            var impulse: [Float] = [2]
            processMono(&impulse, bank: bank)
        }
        eq.setEnabled(false)
        let silentFade = [Float](repeating: 0, count: 480)
        for bank: Int32 in [0, 1] {
            var fadeOut = silentFade
            processMono(&fadeOut, bank: bank)
            let input: [Float] = [-0.0, 0.25, -1]
            var bypassed = input
            processMono(&bypassed, bank: bank)
            XCTAssertEqual(bypassed.map(\.bitPattern), input.map(\.bitPattern))
        }

        eq.setEnabled(true)
        for bank: Int32 in [0, 1] {
            var fadeIn = silentFade
            processMono(&fadeIn, bank: bank)
            XCTAssertEqual(fadeIn, silentFade, "filter history in bank \(bank)")
            var tail = silence
            processMono(&tail, bank: bank)
            XCTAssertEqual(tail, freshSilence, "filter history in bank \(bank)")
            var quiet: [Float] = [0.1]
            processMono(&quiet, bank: bank)
            XCTAssertEqual(quiet, freshQuiet, "limiter gain in bank \(bank)")
        }
    }

    @MainActor
    func testFlatPresetRestoresInterleavedLimiterGain() {
        func processStereo(_ samples: inout [Float]) {
            samples.withUnsafeMutableBufferPointer {
                seiren_dsp_process($0.baseAddress, Int32($0.count / 2), 2)
            }
        }
        let eq = EQEngine()
        eq.setPreset(.podcast)
        eq.setEnabled(true)
        let quiet: [Float] = [0.1, -0.05, 0.05, 0.1]
        var fresh = quiet
        processStereo(&fresh)

        eq.reset()
        var loud: [Float] = [2, 0]
        processStereo(&loud)
        XCTAssertEqual(loud[0], ceiling, accuracy: 0.000001)
        eq.setPreset(.flat)
        let input: [Float] = [-0.0, 1, -1, 0.125]
        var bypassed = input
        processStereo(&bypassed)
        XCTAssertEqual(bypassed.map(\.bitPattern), input.map(\.bitPattern))

        eq.setPreset(.podcast)
        var resumed = quiet
        processStereo(&resumed)
        XCTAssertEqual(resumed, fresh)
    }

    @MainActor
    func testUninterruptedEQPreservesHistoryAcrossBlocks() {
        let eq = EQEngine()
        eq.setPreset(.podcast)
        eq.setEnabled(true)
        var impulse: [Float] = [0.25]
        var tail = [Float](repeating: 0, count: 8)
        var continuous = impulse + tail
        processMono(&continuous, bank: 0)
        XCTAssertTrue(continuous.dropFirst().contains { $0 != 0 })

        processMono(&impulse, bank: 1)
        processMono(&tail, bank: 1)
        XCTAssertEqual(impulse + tail, continuous)
    }

    @MainActor
    func testReturningToAPresetWithMoreBandsStartsItsExtraBandsSilent() {
        XCTAssertLessThan(EQCoefficients.sections(.podcast, sampleRate: fs).count,
                          EQCoefficients.sections(.broadcast, sampleRate: fs).count)
        let eq = EQEngine()
        eq.setPreset(.broadcast)
        eq.setEnabled(true)
        for bank: Int32 in [0, 1] {
            var tone = sine(1000, amplitude: 0.5, count: 500)
            processMono(&tone, bank: bank)
            XCTAssertTrue(tone.contains { $0 != 0 })
        }

        eq.setPreset(.podcast)
        let silence = [Float](repeating: 0, count: 512)
        for bank: Int32 in [0, 1] {
            var block = silence, blocks = 0
            repeat {
                block = silence
                processMono(&block, bank: bank)
                blocks += 1
            } while block != silence && blocks < 1000
            XCTAssertEqual(block, silence, "Podcast settles to silence in bank \(bank)")
        }

        eq.setPreset(.broadcast)
        for bank: Int32 in [0, 1] {
            var resumed = [Float](repeating: 0, count: 8)
            processMono(&resumed, bank: bank)
            XCTAssertEqual(resumed, [Float](repeating: 0, count: 8), "stale history in bank \(bank)")
        }
    }

    func testSwitchingBetweenPresetsOfEqualLengthKeepsFilterHistory() {
        let studio = EQCoefficients.sections(.studio, sampleRate: fs)
        let broadcast = EQCoefficients.sections(.broadcast, sampleRate: fs)
        XCTAssertEqual(studio.count, broadcast.count)
        // The switch falls on a peak of the tone. Short blocks keep the rounding
        // differences between fused and separate multiply-adds from adding up.
        let input = sine(1000, amplitude: 0.1, count: 744)
        let before = Array(input[..<132]), after = Array(input[132...])
        // Studio keeps its history while it fades out, and Broadcast starts
        // from none. The last 132 samples are Broadcast alone.
        var history = [Float](repeating: 0, count: studio.count / 5 * 2)
        let beforeSwitch = eqOnly(before, sections: studio, history: &history)
        let fadingOut = eqOnly(after, sections: studio, history: &history)
        let fadingIn = eqOnly(after, sections: broadcast)
        let expected = beforeSwitch + zip(fadingOut, fadingIn).enumerated().map { i, pair in
            let share = min(Float(i) / 480, 1)
            return pair.0 * (1 - share) + pair.1 * share
        }

        for bank: Int32 in [0, 1] {
            publish(studio)
            seiren_dsp_reset()
            var first = before, second = after
            processMono(&first, bank: bank)
            publish(broadcast)
            processMono(&second, bank: bank)
            let error = zip(first + second, expected).map { abs($0 - $1) }.max()!
            XCTAssertLessThanOrEqual(error, 0.00001, "bank \(bank)")
        }
    }

    // MARK: Switching the Equalizer

    /// The Equalizer's settings, with nil for Off.
    private static let settings: [EQPreset?] = [nil, .podcast, .studio, .broadcast]

    private static let switches: [(from: EQPreset?, to: EQPreset?)] = settings.flatMap { from in
        settings.filter { $0 != from }.map { (from, $0) }
    }

    private func name(_ setting: EQPreset?) -> String { setting?.name ?? "Off" }

    private static func amplitude(dBFS: Double) -> Float { Float(pow(10, dBFS / 20)) }

    /// Plays a tone into the mic of the real `routeIOProc` in 128-frame buffers
    /// and records what the headphones and Seiren FX get. The monitor level is
    /// 1, so without the Equalizer both outputs equal the tone.
    @MainActor
    private final class ToneRoute {
        static let frames = 128
        let engine: MonitorEngine
        private let input = AudioBufferList.allocate(maximumBuffers: 1)
        private let output = AudioBufferList.allocate(maximumBuffers: 2)
        private var rate = 48000.0, frequency = 200.0, amplitude: Float = 0
        /// Frames of the tone played so far.
        private(set) var position = 0

        init(engine: MonitorEngine) {
            self.engine = engine
            engine.level = 1
            gMonitorEnabled = true
            gMonitorOutBuffers = 1
            func buffer() -> AudioBuffer {
                let samples = UnsafeMutablePointer<Float>.allocate(capacity: Self.frames)
                samples.initialize(repeating: 0, count: Self.frames)
                return AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(Self.frames * MemoryLayout<Float>.size),
                                   mData: samples)
            }
            input[0] = buffer()
            output[0] = buffer()
            output[1] = buffer()
        }

        func free() {
            for buffer in Array(input) + Array(output) { buffer.mData?.deallocate() }
            input.unsafeMutablePointer.deallocate()
            output.unsafeMutablePointer.deallocate()
        }

        func set(_ setting: EQPreset?) {
            if let setting { engine.setEQPreset(setting) }
            engine.setEQEnabled(setting != nil)
        }

        /// Starts the route over with `setting`, `position` frames into the tone.
        func start(_ setting: EQPreset?, rate: Double, frequency: Double, amplitude: Float, position: Int = 0) {
            (self.rate, self.frequency, self.amplitude, self.position) = (rate, frequency, amplitude, position)
            set(setting)
            engine.configureSampleRate(rate)   // also resets the DSP
            MonitorEngine.ensureScratch()
        }

        /// Plays whole buffers for at least `seconds`: [headphones, Seiren FX].
        func play(seconds: Double) -> [[Float]] {
            play(buffers: Int((seconds * rate / Double(Self.frames)).rounded(.up)))
        }

        func play(buffers: Int) -> [[Float]] {
            let mic = input[0].mData!.assumingMemoryBound(to: Float.self)
            var heard: [[Float]] = [[], []]
            var time = AudioTimeStamp()
            for _ in 0..<buffers {
                for f in 0..<Self.frames {
                    let cycles = frequency * Double(position + f) / rate
                    mic[f] = Float(sin(2 * Double.pi * cycles)) * amplitude
                }
                position += Self.frames
                XCTAssertEqual(routeIOProc(0, &time, input.unsafePointer, &time,
                                           output.unsafeMutablePointer, &time, nil), noErr)
                for i in 0..<2 {
                    let samples = output[i].mData!.assumingMemoryBound(to: Float.self)
                    heard[i].append(contentsOf: UnsafeBufferPointer(start: samples, count: Self.frames))
                }
            }
            return heard
        }
    }

    @MainActor
    private func makeToneRoute() -> ToneRoute {
        let route = ToneRoute(engine: makeGateEngine())
        addTeardownBlock { @MainActor in
            route.free()
            gMonitorOutBuffers = 1
        }
        return route
    }

    private func largestStep(_ samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { s in
            var largest: Float = 0
            for i in 1..<s.count { largest = max(largest, abs(s[i] - s[i - 1])) }
            return largest
        }
    }

    private func largestDifference(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>) -> Float {
        XCTAssertEqual(a.count, b.count)
        return zip(a, b).map { abs($0 - $1) }.max() ?? .infinity
    }

    /// The largest step between two samples in the 60 ms after the first of the
    /// changes `to`, which come one buffer apart, divided by the largest step
    /// the settled tone makes with any of the settings involved. 1 is no click
    /// at all. The worst of 16 positions of the tone at the change, for
    /// [headphones, Seiren FX].
    @MainActor
    private func clickRatios(on route: ToneRoute, from: EQPreset?, to: [EQPreset?],
                             frequency: Double, rate: Double) -> [Float] {
        let amplitude = Self.amplitude(dBFS: -12)
        var settled: [Float] = [0, 0]
        for setting in [from] + to {
            route.start(setting, rate: rate, frequency: frequency, amplitude: amplitude)
            _ = route.play(seconds: 0.1)
            settled = zip(settled, route.play(seconds: 0.03).map(largestStep)).map { max($0, $1) }
        }
        var worst: [Float] = [0, 0]
        for phase in 0..<16 {
            let offset = Int((rate / frequency * Double(phase) / 16).rounded())
            route.start(from, rate: rate, frequency: frequency, amplitude: amplitude, position: offset)
            var heard = route.play(seconds: 0.04).map { [$0.last!] }
            for (i, setting) in to.enumerated() {
                route.set(setting)
                let part = i < to.count - 1 ? route.play(buffers: 1) : route.play(seconds: 0.06)
                for output in 0..<2 { heard[output] += part[output] }
            }
            for output in 0..<2 { worst[output] = max(worst[output], largestStep(heard[output]) / settled[output]) }
        }
        return worst
    }

    @MainActor
    func testSwitchingTheEqualizerMakesNoClick() {
        let route = makeToneRoute()
        for rate in [48000.0, 96000] {
            for (from, to) in Self.switches {
                for frequency in [100.0, 200, 1000, 3000] {
                    let ratios = clickRatios(on: route, from: from, to: [to], frequency: frequency, rate: rate)
                    for (ratio, output) in zip(ratios, ["headphones", "Seiren FX"]) {
                        XCTAssertLessThanOrEqual(ratio, 1.2, "\(name(from)) to \(name(to)), "
                            + "\(frequency) Hz at \(rate) Hz, \(output)")
                    }
                }
            }
        }
    }

    /// Three changes within one 10 ms fade, with a buffer on both outputs after
    /// each, so that every publish after the first frees a block that was in
    /// use. The address sanitizer then finds a fade that still reads one.
    @MainActor
    func testThreeChangesWithinAFadeMakeNoClickAndTheLastOneStays() {
        let route = makeToneRoute()
        let warm = EQPreset(name: "Warm", bands: [EQBand(type: .lowShelf, freq: 200, gainDB: 6)])
        let changes: [EQPreset] = [.podcast, .studio, .broadcast]
        for rate in [48000.0, 96000] {
            for frequency in [100.0, 200, 1000, 3000] {
                let ratios = clickRatios(on: route, from: warm, to: changes, frequency: frequency, rate: rate)
                for (ratio, output) in zip(ratios, ["headphones", "Seiren FX"]) {
                    XCTAssertLessThanOrEqual(ratio, 1.2, "\(frequency) Hz at \(rate) Hz, \(output)")
                }
            }

            let amplitude = Self.amplitude(dBFS: -12)
            route.start(warm, rate: rate, frequency: 200, amplitude: amplitude)
            _ = route.play(seconds: 0.04)
            // Broadcast arrives during the 10 ms fade to Podcast, so the banks
            // take it up from cleared state with the first buffer after that
            // fade. A Broadcast started there runs the same filters on the same
            // state and input, where one that played longer would differ by
            // float rounding of up to 0.0001 at 96 kHz.
            let fadeBuffers = Int((rate * 0.01 / Double(ToneRoute.frames)).rounded(.up))
            let takeUp = route.position + fadeBuffers * ToneRoute.frames
            for change in changes {
                route.set(change)
                _ = route.play(buffers: 1)
            }
            _ = route.play(seconds: 0.1)
            let position = route.position
            let last = route.play(seconds: 0.02)
            route.start(.broadcast, rate: rate, frequency: 200, amplitude: amplitude, position: takeUp)
            while route.position < position { _ = route.play(buffers: 1) }
            let broadcast = route.play(seconds: 0.02)
            for output in 0..<2 {
                XCTAssertLessThanOrEqual(largestDifference(last[output][...], broadcast[output][...]), 0.0001,
                                         "\(rate) Hz, output \(output)")
            }
        }
    }

    func testABankThatPlaysAloneTakesUpASecondChange() {
        func tone(from start: Int, count: Int) -> [Float] {
            Array(sine(200, amplitude: 0.25, count: start + count)[start...])
        }
        publish(EQCoefficients.sections(.podcast, sampleRate: fs))
        var podcast = tone(from: 0, count: 1000)
        processMono(&podcast, bank: 1)
        publish(EQCoefficients.sections(.studio, sampleRate: fs))
        var studio = tone(from: 1000, count: 1000)
        processMono(&studio, bank: 1)
        publish(EQCoefficients.sections(.broadcast, sampleRate: fs))
        var broadcast = tone(from: 2000, count: 6000)
        processMono(&broadcast, bank: 1)

        seiren_dsp_reset()
        var fresh = tone(from: 2000, count: 6000)
        processMono(&fresh, bank: 1)
        XCTAssertLessThanOrEqual(largestDifference(broadcast[4800...], fresh[4800...]), 0.0001)
    }

    @MainActor
    func testASwitchSettlesToTheNewEqualizerWithin100Milliseconds() {
        let route = makeToneRoute()
        for (from, to) in Self.switches {
            for amplitude in [Self.amplitude(dBFS: -12), 1] {
                route.start(from, rate: fs, frequency: 200, amplitude: amplitude)
                _ = route.play(seconds: 0.04)
                let change = route.position
                route.set(to)
                let switched = route.play(seconds: 0.12)
                route.start(to, rate: fs, frequency: 200, amplitude: amplitude, position: change)
                let fresh = route.play(seconds: 0.12)
                for output in 0..<2 {
                    XCTAssertLessThanOrEqual(
                        largestDifference(switched[output][4800...], fresh[output][4800...]), 0.0001,
                        "\(name(from)) to \(name(to)) at \(amplitude), output \(output)")
                }
            }
        }
    }

    func testPublishingTheSameCoefficientsAgainChangesNothing() {
        let podcast = EQCoefficients.sections(.podcast, sampleRate: fs)
        let broadcast = EQCoefficients.sections(.broadcast, sampleRate: fs)
        // Loud enough for the limiter to hold the level down throughout.
        let tone = sine(4000, amplitude: 0.9, count: 40 * 128)
        func play(republishing: Bool) -> [[UInt32]] {
            publish(podcast)
            seiren_dsp_reset()
            var out: [[UInt32]] = [[], []]
            for buffer in 0..<40 {
                // The switch comes at buffer 20, so some of the repeats fall in its fade.
                if republishing || buffer == 20 { publish(buffer < 20 ? podcast : broadcast) }
                for bank in 0..<2 {
                    var block = Array(tone[(buffer * 128)..<((buffer + 1) * 128)])
                    processMono(&block, bank: Int32(bank))
                    out[bank] += block.map(\.bitPattern)
                }
            }
            return out
        }
        XCTAssertEqual(play(republishing: true), play(republishing: false))
    }

    @MainActor
    func testAFadeStaysBelowTheLimiterCeiling() {
        let route = makeToneRoute()
        for (from, to) in Self.switches {
            // Off has no limiter, so with it the input stays at the ceiling.
            let amplitude = from == nil || to == nil ? ceiling : 1
            for frequency in [200.0, 4000] {
                route.start(from, rate: fs, frequency: frequency, amplitude: amplitude)
                _ = route.play(seconds: 0.04)
                route.set(to)
                for (output, heard) in route.play(seconds: 0.02).enumerated() {
                    XCTAssertLessThanOrEqual(heard.map(abs).max()!, ceiling + 0.000001,
                                             "\(name(from)) to \(name(to)), \(frequency) Hz, output \(output)")
                }
            }
        }
    }

    func testAResetDuringAFadeLeavesNoTraceOfTheOldEqualizer() {
        let tone = sine(200, amplitude: 0.9, count: 1024)
        for new in [EQCoefficients.sections(.podcast, sampleRate: fs), []] {
            publish(new)
            seiren_dsp_reset()
            var fresh = tone
            processMono(&fresh, bank: 0)

            publish(EQCoefficients.sections(.broadcast, sampleRate: fs))
            seiren_dsp_reset()
            for bank: Int32 in [0, 1] {
                var block = tone
                processMono(&block, bank: bank)
            }
            publish(new)
            for bank: Int32 in [0, 1] {
                var block = Array(tone[..<128])
                processMono(&block, bank: bank)
            }
            seiren_dsp_reset()
            for bank: Int32 in [0, 1] {
                var after = tone
                processMono(&after, bank: bank)
                XCTAssertEqual(after.map(\.bitPattern), fresh.map(\.bitPattern),
                               "bank \(bank), \(new.count / 5) sections")
            }
        }
    }

    func testOffPassesEverySampleThroughOnceItHasFadedIn() {
        for bank: Int32 in [0, 1] {
            publish(EQCoefficients.sections(.broadcast, sampleRate: fs))
            seiren_dsp_reset()
            var loud = sine(200, amplitude: 1, count: 1024)
            processMono(&loud, bank: bank)
            publish([])
            var fade = sine(200, amplitude: 1, count: 480)
            processMono(&fade, bank: bank)
            let input: [Float] = [-0.0, 0.1, 1, -1, 1.5, .leastNonzeroMagnitude] + sine(3000, amplitude: 1, count: 1024)
            var out = input
            processMono(&out, bank: bank)
            XCTAssertEqual(out.map(\.bitPattern), input.map(\.bitPattern), "bank \(bank)")
        }
    }

    func testTheFadeIsLinearAndTakesTenMillisecondsAtEveryRate() {
        addTeardownBlock { seiren_dsp_set_sample_rate(48000) }
        for (rate, length) in [(48000.0, 480), (96000, 960)] {
            seiren_dsp_set_sample_rate(rate)
            for bank: Int32 in [0, 1] {
                publish(unity)
                seiren_dsp_reset()
                var before: [Float] = [0.5]
                processMono(&before, bank: bank)
                publish([0.5, 0, 0, 0, 0])
                var fade = [Float](repeating: 0.5, count: length + 100)
                processMono(&fade, bank: bank)
                XCTAssertEqual(fade.firstIndex(of: 0.25), length, "\(rate) Hz, bank \(bank)")
                for (i, sample) in fade.enumerated() {
                    let expected = 0.5 - 0.25 * min(Float(i) / Float(length), 1)
                    XCTAssertEqual(sample, expected, accuracy: 0.000001, "sample \(i) at \(rate) Hz")
                }
            }
        }
    }

    // MARK: Noise gate

    /// RMS of a tone after the gate, at a given amplitude, after letting the
    /// gate settle. Tone is well above the gate's detection band.
    private func gatedRMS(amp: Float, seconds: Double = 0.6) -> Double {
        seiren_dsp_reset()
        let block = 128
        let blocks = Int(fs * seconds) / block
        let warm = blocks * 2 / 3
        var phase = 0.0, sum = 0.0, n = 0.0
        var buf = [Float](repeating: 0, count: block)
        for bi in 0..<blocks {
            for k in 0..<block {
                buf[k] = Float(sin(phase)) * amp
                phase += 2.0 * Double.pi * 1000.0 / fs
                if phase > 2.0 * Double.pi { phase -= 2.0 * Double.pi }
            }
            buf.withUnsafeMutableBufferPointer { seiren_dsp_gate($0.baseAddress, Int32($0.count), 1) }
            if bi >= warm { for k in 0..<block { sum += Double(buf[k]*buf[k]); n += 1 } }
        }
        return (sum / n).squareRoot()
    }

    func testGateDisabledIsPassthrough() {
        seiren_dsp_set_gate(0, -50, Float(fs))
        let amp: Float = 0.0005   // well below a -50 dB threshold
        XCTAssertEqual(gatedRMS(amp: amp), Double(amp) / 2.0.squareRoot(), accuracy: 0.0002)
    }

    func testGateMutesBelowThresholdAndPassesAbove() {
        seiren_dsp_set_gate(1, -50, Float(fs))   // threshold ≈ 0.00316 linear
        // Loud tone (−6 dBFS): gate opens, signal passes near unity.
        let loud = gatedRMS(amp: 0.5)
        XCTAssertGreaterThan(loud, 0.3, "speech-level signal passes the gate")
        // Quiet tone (≈ −66 dBFS): below threshold, gated to near silence.
        let quiet = gatedRMS(amp: 0.0005)
        XCTAssertLessThan(quiet, 0.00005, "sub-threshold noise is muted")
    }

    private func assertTone(_ dBFS: Float, passes: Bool, _ message: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        let amp = pow(10, dBFS / 20)
        let rms = gatedRMS(amp: amp)
        if passes {
            XCTAssertGreaterThanOrEqual(rms, 0.9 * Double(amp) / 2.0.squareRoot(), message, file: file, line: line)
        } else {
            XCTAssertLessThan(rms, 1e-5, message, file: file, line: line)
        }
    }

    /// Puts the process-wide gate, denoiser and sample rate back when the test ends.
    @MainActor
    private func makeGateEngine() -> MonitorEngine {
        let clock = FakeClock()
        let engine = MonitorEngine(hardware: FakeAudioHardware(clock: clock), clock: clock)
        addTeardownBlock { @MainActor in
            engine.setNoiseSuppression(.off)
            engine.configureSampleRate(48000)
            engine.shutdown()
        }
        return engine
    }

    @MainActor
    func testEngineGateThresholdDecidesWhichTonesPass() {
        let engine = makeGateEngine()
        engine.setNoiseSuppression(.gate)

        engine.setGateThreshold(-60)
        assertTone(-55, passes: true, "-55 dBFS at the quiet room threshold")
        engine.setGateThreshold(-50)
        assertTone(-55, passes: false, "-55 dBFS at the normal room threshold")
        assertTone(-45, passes: true, "-45 dBFS at the normal room threshold")
        engine.setGateThreshold(-40)
        assertTone(-45, passes: false, "-45 dBFS at the noisy room threshold")
    }

    @MainActor
    func testEngineGateThresholdAppliesWhileTheGateStandsInForStudioDenoise() {
        let engine = makeGateEngine()
        engine.setNoiseSuppression(.studio)
        engine.configureSampleRate(44100)
        XCTAssertFalse(engine.studioAvailable)

        engine.setGateThreshold(-60)
        assertTone(-55, passes: true, "-55 dBFS at the quiet room threshold")
        engine.setGateThreshold(-50)
        assertTone(-55, passes: false, "-55 dBFS at the normal room threshold")
    }

    /// Gates `blocks` blocks of 128 samples at a constant `level` and
    /// returns the last block.
    private func gateConstant(_ level: Float, blocks: Int) -> [Float] {
        var buf = [Float]()
        for _ in 0..<blocks {
            buf = [Float](repeating: level, count: 128)
            buf.withUnsafeMutableBufferPointer { seiren_dsp_gate($0.baseAddress, Int32($0.count), 1) }
        }
        return buf
    }

    func testGateTurnedBackOnDuringQuietInputStartsClosed() {
        seiren_dsp_reset()
        seiren_dsp_set_gate(1, -50, Float(fs))
        XCTAssertEqual(gateConstant(0.3, blocks: 48).last ?? 0, 0.3, accuracy: 0.001, "speech opens the gate")
        seiren_dsp_set_gate(0, -50, Float(fs))
        XCTAssertEqual(gateConstant(0.001, blocks: 375), [Float](repeating: 0.001, count: 128),
                       "a second of quiet room noise passes while the gate is off")
        seiren_dsp_set_gate(1, -50, Float(fs))
        XCTAssertEqual(gateConstant(0.001, blocks: 1), [Float](repeating: 0, count: 128),
                       "the gate comes back closed, like a new one")
        XCTAssertGreaterThan(gateConstant(0.3, blocks: 4).last ?? 0, 0.28, "speech still opens it within 11 ms")
    }

    func testGateLeftOnHoldsOpenThroughAShortPauseAndThenCloses() {
        seiren_dsp_reset()
        seiren_dsp_set_gate(1, -50, Float(fs))
        _ = gateConstant(0.3, blocks: 48)
        // Hold keeps the gate open for 200 ms after the envelope falls below the threshold.
        XCTAssertGreaterThan(gateConstant(0.001, blocks: 1).first ?? 0, 0.00099)
        XCTAssertLessThan(gateConstant(0.001, blocks: 375).last ?? 1, 0.0001, "closed a second later")
    }

    func testClosedGateSettlesToExactZeroInsteadOfSubnormalValues() {
        seiren_dsp_reset()
        seiren_dsp_set_gate(1, -50, Float(fs))
        _ = gateConstant(0.3, blocks: 48)
        // 20 s of room noise below the threshold: 7500 blocks of 128 frames at 48 kHz.
        XCTAssertEqual(gateConstant(0.001, blocks: 7500), [Float](repeating: 0, count: 128))
    }

    /// The mono EQ (state bank 1, used by the broadcast branch) must match the
    /// proven interleaved EQ (bank 0) sample-for-sample on the same input — the
    /// split monitor/broadcast routing relies on the two banks being identical.
    func testProcessMonoMatchesInterleaved() {
        let c = EQCoefficients.biquad(EQBand(type: .peaking, freq: 1000, gainDB: 6, q: 1.0),
                                      sampleRate: fs)!
        func sine(_ n: Int) -> [Float] {
            var ph = 0.0
            return (0..<n).map { _ -> Float in
                let v = Float(sin(ph)) * 0.1
                ph += 2 * Double.pi * 1000.0 / fs
                return v
            }
        }
        publish(c); seiren_dsp_reset()
        var a = sine(2048)
        a.withUnsafeMutableBufferPointer { seiren_dsp_process($0.baseAddress, Int32($0.count), 1) }

        seiren_dsp_reset()
        var b = sine(2048)
        b.withUnsafeMutableBufferPointer { seiren_dsp_process_mono($0.baseAddress, Int32($0.count), 1) }

        for i in 0..<a.count { XCTAssertEqual(a[i], b[i], accuracy: 1e-5) }
    }

    func testPresetsAreCodableRoundTrip() throws {
        for p in EQPreset.builtIns {
            let data = try JSONEncoder().encode(p)
            let back = try JSONDecoder().decode(EQPreset.self, from: data)
            XCTAssertEqual(p, back)
        }
    }

    func testCustomPresetKeepsItsNameAndBandsThroughCodable() throws {
        let json = #"{"name":"Low pass","bands":[{"type":"lowpass","freq":8000,"gainDB":0,"q":0.5}]}"#
        let preset = EQPreset(name: "Low pass", bands: [EQBand(type: .lowpass, freq: 8000, gainDB: 0, q: 0.5)])

        let decoded = try JSONDecoder().decode(EQPreset.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, preset)
        XCTAssertNil(decoded.builtIn)

        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(preset)) as? NSDictionary
        let expected = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary
        XCTAssertEqual(encoded, expected)
    }
}
