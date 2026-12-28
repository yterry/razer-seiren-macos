import XCTest
import Accelerate
import RNNoise
import SeirenDSP

/// Hardware-free tests for the Studio (RNNoise) DSP plumbing: the 2:1 half-band
/// resampler (deterministic) and the ±32768 scaling guard around RNNoise.
final class StudioDSPTests: XCTestCase {

    override func setUp() { super.setUp(); seiren_dsp_set_studio(0); seiren_dsp_reset() }
    override func tearDown() { seiren_dsp_set_studio(0); seiren_dsp_reset(); super.tearDown() }

    private func rms(_ s: ArraySlice<Float>) -> Double {
        let sum = s.reduce(0.0) { $0 + Double($1) * Double($1) }
        return (sum / Double(s.count)).squareRoot()
    }

    /// A 1 kHz tone (well inside the 24 kHz passband) survives 96k→48k→96k.
    func testResamplerRoundTripPreservesVoiceBand() {
        seiren_dsp_reset()
        let n = 4096
        let x = (0..<n).map { Float(sin(2 * Double.pi * 1000.0 * Double($0) / 96000.0)) * 0.5 }
        var down = [Float](repeating: 0, count: n / 2)
        x.withUnsafeBufferPointer { ip in
            down.withUnsafeMutableBufferPointer { op in
                seiren_dsp_downsample2(ip.baseAddress, op.baseAddress, Int32(n / 2))
            }
        }
        var up = [Float](repeating: 0, count: n)
        down.withUnsafeBufferPointer { ip in
            up.withUnsafeMutableBufferPointer { op in
                seiren_dsp_upsample2(ip.baseAddress, op.baseAddress, Int32(n / 2))
            }
        }
        let inRMS = rms(x[1024..<(n - 64)])
        let outRMS = rms(up[1024..<(n - 64)])
        XCTAssertEqual(outRMS, inRMS, accuracy: inRMS * 0.1, "1 kHz preserved through 2:1 round trip")
    }

    /// A 30 kHz tone (above the 48k Nyquist) is filtered out before decimation,
    /// so it doesn't alias back into the voice band.
    func testResamplerRejectsAboveNyquist() {
        seiren_dsp_reset()
        let n = 4096
        let x = (0..<n).map { Float(sin(2 * Double.pi * 30000.0 * Double($0) / 96000.0)) * 0.5 }
        var down = [Float](repeating: 0, count: n / 2)
        x.withUnsafeBufferPointer { ip in
            down.withUnsafeMutableBufferPointer { op in
                seiren_dsp_downsample2(ip.baseAddress, op.baseAddress, Int32(n / 2))
            }
        }
        let inRMS = rms(x[0..<n])
        let outRMS = rms(down[256..<(n / 2)])
        XCTAssertLessThan(outRMS, inRMS * 0.05, "30 kHz attenuated >26 dB → no audible alias")
    }

    /// The ±32768 scaling around RNNoise must pair up: output stays in the ±1.0
    /// domain (a missed down-scale would blow up ~32768×). Verified at 48 kHz.
    func testStudioScalingStaysInUnitRange() {
        seiren_dsp_set_studio(1)
        seiren_dsp_reset()
        var maxAbs: Float = 0
        var phase = 0.0
        let block = 128
        for _ in 0..<60 {                              // ~7680 samples @ 48k (well past priming)
            var buf = [Float](repeating: 0, count: block)
            for k in 0..<block {
                buf[k] = Float(sin(phase)) * 0.5
                phase += 2 * Double.pi * 440.0 / 48000.0
                if phase > 2 * Double.pi { phase -= 2 * Double.pi }
            }
            buf.withUnsafeMutableBufferPointer {
                seiren_dsp_studio_process($0.baseAddress, Int32($0.count), 0)
            }
            for v in buf {
                XCTAssertTrue(v.isFinite, "studio output is finite")
                maxAbs = max(maxAbs, abs(v))
            }
        }
        XCTAssertLessThan(maxAbs, 2.0, "stays ~unit range — scaling pairs correctly (no ×32768 blowup)")
        seiren_dsp_set_studio(0)
    }

    /// One second of a tone in steady noise at `rate`.
    private func noisyTone(rate: Int) -> [Float] {
        var seed: UInt32 = 1
        return (0..<rate).map { n in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let noise = Float(seed >> 8) / Float(1 << 24) - 0.5
            return Float(0.3 * sin(2 * Double.pi * 440 * Double(n) / Double(rate))) + 0.05 * noise
        }
    }

    /// Studio's output for `signal` from a new state, fed in buffers that
    /// cycle through `sizes`.
    private func studio(_ signal: [Float], buffers sizes: [Int], is96k: Bool) -> [Float] {
        seiren_dsp_set_studio(0)
        seiren_dsp_set_studio(1)
        return feed(signal, buffers: sizes, is96k: is96k)
    }

    /// Studio's output for `signal` from the state it is in, fed in buffers
    /// that cycle through `sizes`.
    private func feed(_ signal: [Float], buffers sizes: [Int], is96k: Bool) -> [Float] {
        var out = signal
        out.withUnsafeMutableBufferPointer { samples in
            var start = 0
            for size in sizes.cycled() {
                guard start < samples.count else { break }
                let n = min(size, samples.count - start)
                seiren_dsp_studio_process(samples.baseAddress! + start, Int32(n), is96k ? 1 : 0)
                start += n
            }
        }
        return out
    }

    /// Long and uneven buffers are denoised exactly like 128-frame buffers:
    /// after startup the output is the small-buffer output at a fixed delay.
    func testStudioOutputDoesNotDependOnBufferSizeAt48And96kHz() throws {
        for (rate, small, partitions) in [
            (48000, 128, [[2048], [4000, 100, 480, 7, 1000]]),
            (96000, 256, [[4096], [6000, 200, 960, 2, 2000]]),
        ] {
            let signal = noisyTone(rate: rate)
            let reference = studio(signal, buffers: [small], is96k: rate == 96000)
            // The second half, less the widest delay difference searched.
            let maxDelay = 4000
            let compared = (rate / 2)..<(signal.count - maxDelay)
            XCTAssertNotEqual(Array(reference[compared]), Array(signal[compared]), "Studio processes the reference")
            for sizes in partitions {
                let output = studio(signal, buffers: sizes, is96k: rate == 96000)
                let delay = (-maxDelay...maxDelay).first { d in
                    compared.allSatisfy { output[$0] == reference[$0 - d] }
                }
                XCTAssertNotNil(delay, "\(rate) Hz in buffers of \(sizes)")
            }
        }
    }

    /// The zeros Studio puts ahead of the denoised signal at 48 kHz: one
    /// RNNoise frame for the frame it drops and one frame of delay.
    private let leadIn48k = 960

    /// The leading zeros of the 96 kHz output in 960-frame buffers before the
    /// lead-in was made the same at every buffer size.
    private let leadIn96kBefore = 960

    /// The 96 kHz buffer sizes compared with each other; the last one changes
    /// size at every callback and includes odd sizes.
    private let buffers96k = [[128], [256], [512], [960], [255], [255, 256, 1, 961]]

    /// RNNoise's own output for a 48 kHz `signal` from a new state: 480-sample
    /// frames from the first sample, scaled to ±32768 and back, without the
    /// first frame.
    private func rnnoise(_ signal: [Float]) throws -> [Float] {
        let state = try XCTUnwrap(rnnoise_create(nil))
        defer { rnnoise_destroy(state) }
        let frame = 480
        var input = [Float](repeating: 0, count: frame)
        var output = [Float](repeating: 0, count: frame)
        var denoised: [Float] = []
        for start in stride(from: 0, through: signal.count - frame, by: frame) {
            for i in 0..<frame { input[i] = signal[start + i] * 32768 }
            _ = rnnoise_process_frame(state, &output, &input)
            if start > 0 { denoised += output.map { $0 * (1 / 32768) } }
        }
        return denoised
    }

    /// The number of exact zeros `output` starts with.
    private func leadingZeros(_ output: [Float]) -> Int {
        output.firstIndex { $0 != 0 } ?? output.count
    }

    /// Where the first run of `length` exact zeros starts after the first
    /// non-zero sample of `output`.
    private func zeroRun(of length: Int, in output: [Float]) -> Int? {
        var run = 0
        for i in leadingZeros(output)..<output.count {
            run = output[i] == 0 ? run + 1 : 0
            if run == length { return i - length + 1 }
        }
        return nil
    }

    /// Fails unless Studio's 48 kHz output for buffers that cycle through
    /// `sizes` is the lead-in followed by RNNoise's own output, to its end.
    private func assertStudioIsRNNoiseAfterTheLeadIn(buffers sizes: [Int], line: UInt = #line) throws {
        let signal = noisyTone(rate: 48000)
        let reference = try rnnoise(signal)
        let output = studio(signal, buffers: sizes, is96k: false)
        let differs = output.indices.first { i in
            i < leadIn48k ? output[i] != 0 : abs(output[i] - reference[i - leadIn48k]) > 1e-6
        }
        if let i = differs {
            let expected = i < leadIn48k ? 0 : reference[i - leadIn48k]
            XCTFail("48 kHz in buffers of \(sizes): sample \(i) is \(output[i]), expected \(expected)", line: line)
        }
    }

    /// At 48 kHz every buffer size gives the same stream: a fixed run of
    /// zeros, then RNNoise's output with nothing inserted.
    func testStudioAt48kHzIsRNNoiseAfterAFixedLeadInAtEveryBufferSize() throws {
        for size in [64, 128, 256, 480, 512, 1024, 2048] {
            try assertStudioIsRNNoiseAfterTheLeadIn(buffers: [size])
        }
    }

    /// Buffers that change size from one callback to the next give that same
    /// stream.
    func testStudioAt48kHzIsRNNoiseAfterAFixedLeadInWithMixedBufferSizes() throws {
        try assertStudioIsRNNoiseAfterTheLeadIn(buffers: [64, 480, 128, 512])
    }

    /// At 96 kHz every buffer size, odd ones included, gives the same stream,
    /// and nothing is inserted once the signal has started.
    func testStudioAt96kHzIsTheSameStreamAtEveryBufferSize() {
        let signal = noisyTone(rate: 96000)
        let outputs = buffers96k.map { studio(signal, buffers: $0, is96k: true) }
        for (sizes, output) in zip(buffers96k, outputs) {
            let differs = output.indices.first { abs(output[$0] - outputs[0][$0]) > 1e-6 }
            if let i = differs {
                XCTFail("96 kHz in buffers of \(sizes): sample \(i) is \(output[i]), "
                    + "\(outputs[0][i]) in buffers of \(buffers96k[0])")
            }
            if let start = zeroRun(of: 8, in: output) {
                XCTFail("96 kHz in buffers of \(sizes): zeros from sample \(start), after the signal started")
            }
        }
    }

    /// The 96 kHz output is not the input delayed by the lead-in.
    func testStudioAt96kHzChangesTheSignal() {
        let signal = noisyTone(rate: 96000)
        let output = studio(signal, buffers: [128], is96k: true)
        let lead = leadingZeros(output)
        XCTAssertTrue((lead..<output.count).contains { abs(output[$0] - signal[$0 - lead]) > 1e-3 },
                      "the output is the input \(lead) samples later")
    }

    /// The 96 kHz lead-in is the same at every buffer size and at most 1000
    /// samples longer than it was in 960-frame buffers.
    func testStudioLeadInAt96kHzIsTheSameAtEveryBufferSize() {
        let signal = noisyTone(rate: 96000)
        let leads = buffers96k.map { leadingZeros(studio(signal, buffers: $0, is96k: true)) }
        for (sizes, lead) in zip(buffers96k, leads) {
            XCTAssertEqual(lead, leads[0], "96 kHz in buffers of \(sizes)")
            XCTAssertLessThanOrEqual(lead, leadIn96kBefore + 1000, "96 kHz in buffers of \(sizes)")
        }
    }

    /// A reset in the middle of a frame starts the lead-in again, with
    /// nothing inserted after it.
    func testStudioStartsAgainWithTheSameLeadInAfterReset() {
        let signal = noisyTone(rate: 48000)
        for size in [128, 480, 512] {
            _ = studio(Array(signal[..<1000]), buffers: [size], is96k: false)
            seiren_dsp_reset()
            let output = feed(signal, buffers: [size], is96k: false)
            XCTAssertEqual(leadingZeros(output), leadIn48k, "48 kHz in buffers of \(size)")
            XCTAssertNil(zeroRun(of: 8, in: output), "48 kHz in buffers of \(size)")
        }
    }

    /// Four seconds of a buzzing voice with pauses: pulses whose pitch wanders
    /// between about 75 and 225 Hz, each ringing at two vocal tract resonances.
    /// RNNoise keeps it, as it does speech, and because the pitch never stays
    /// the same, the signal does not match itself a few pulses later.
    private func wanderingVoice(rate: Int) -> [Float] {
        var phase = 0.0   // 0 at a pulse, 1 at the next one
        var sincePulse = 0.0
        return (0..<(4 * rate)).map { n in
            let t = Double(n) / Double(rate)
            let pitch = 150 + 50 * sin(2 * Double.pi * 0.9 * t) + 25 * sin(2 * Double.pi * 2.3 * t)
            phase += pitch / Double(rate)
            sincePulse += 1 / Double(rate)
            if phase >= 1 {
                phase -= 1
                sincePulse = phase / pitch
            }
            let ringing = sin(2 * Double.pi * 600 * sincePulse) + 0.5 * sin(2 * Double.pi * 1500 * sincePulse)
            let loudness = max(0, sin(2 * Double.pi * 1.5 * t))   // silent every other third of a second
            return Float(0.3 * loudness * exp(-300 * sincePulse) * ringing)
        }
    }

    /// The lag from 0 to 60 ms, in samples, at which `output` matches `input`
    /// best, and the normalized correlation there (1 = the same waveform).
    private func bestMatch(of output: [Float], to input: [Float], rate: Int) -> (lag: Int, correlation: Float) {
        let maxLag = rate * 60 / 1000
        let compared = input.count - maxLag
        let inputPower = vDSP.sumOfSquares(input[..<compared])
        let correlations = (0...maxLag).map { lag in
            let delayed = output[lag..<(lag + compared)]
            return vDSP.dot(input[..<compared], delayed) / (inputPower * vDSP.sumOfSquares(delayed)).squareRoot()
        }
        let lag = correlations.indices.max { correlations[$0] < correlations[$1] }!
        return (lag, correlations[lag])
    }

    /// Studio delays the voice by the 30 ms the README and the Voice menu
    /// state: 20 ms inside RNNoise and 10 ms to collect its frames.
    func testStudioDelaysTheVoiceByTheDocumented30Milliseconds() {
        let documented = 30.0
        for (rate, buffer) in [(48000, 128), (96000, 256)] {
            let voice = wanderingVoice(rate: rate)
            let output = studio(voice, buffers: [buffer], is96k: rate == 96000)
            let (lag, correlation) = bestMatch(of: output, to: voice, rate: rate)
            let delay = Double(lag) * 1000 / Double(rate)
            print("Studio Denoise delay at \(rate) Hz in \(buffer)-frame buffers: \(lag) samples, "
                + String(format: "%.1f ms, correlation %.3f", delay, correlation))
            XCTAssertGreaterThanOrEqual(correlation, 0.9, "\(rate) Hz: the output matches the voice")
            XCTAssertEqual(delay, documented, accuracy: 1, "\(rate) Hz: delay in ms")
        }
    }
}

private extension Array {
    /// The elements in order, repeated forever.
    func cycled() -> UnfoldSequence<Element, Int> {
        sequence(state: 0) { index in
            defer { index = (index + 1) % count }
            return self[index]
        }
    }
}
