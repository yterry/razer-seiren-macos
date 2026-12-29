//
//  SeirenDSP.h
//  Real-time-safe audio DSP primitives for seiren-mac, written in C.
//
//  WHY C: the processing functions run on Core Audio's real-time IOProc thread,
//  where the Swift/ObjC runtimes are forbidden (no ARC, no witness tables, no
//  allocation, no locks). Doing the per-sample math and the coefficient handoff
//  in C makes that guarantee structural rather than hopeful — there is simply no
//  Swift object to touch. Swift computes the filter coefficients off-thread and
//  publishes them here; the IOProc calls seiren_dsp_process().
//
//  The coefficient handoff is lock-free: a new immutable coefficient block is
//  published into a C11 atomic slot, and the RT thread takes it out with an
//  atomic exchange at the start of its next call. From then on the RT thread
//  owns the block, and the same exchange leaves the block it replaces in the
//  slot for the publishing thread to free on its next publish. A block is
//  therefore freed only after the RT thread has given it up, however fast
//  blocks are published, and the RT thread never frees, allocates or waits.
//  The RNNoise state for Studio is handed over the same way. (We target
//  macOS 13, so Swift's Synchronization.Atomic — macOS 15+ — is unavailable;
//  C11 <stdatomic.h> is the portable choice.)
//

#ifndef SEIREN_DSP_H
#define SEIREN_DSP_H

#include <CoreAudio/CoreAudio.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Max biquad sections in an EQ cascade (one per band).
#define SEIREN_DSP_MAX_SECTIONS 12
/// Max audio channels processed in place.
#define SEIREN_DSP_MAX_CHANNELS 2
/// Coefficients per biquad section: {b0, b1, b2, a1, a2}, normalized by a0.
#define SEIREN_DSP_COEFFS_PER_SECTION 5

/// Publish a new EQ coefficient set. Call OFF the real-time thread (e.g. the
/// main thread when the user changes a preset or the sample rate changes).
///
/// @param coeffs    Pointer to (nSections * 5) floats, laid out per section as
///                  {b0, b1, b2, a1, a2} already normalized by a0. May be NULL.
/// @param nSections Number of biquad sections. Pass 0 (or coeffs == NULL) to
///                  disable the EQ, which then passes audio through untouched.
///
/// seiren_dsp_process_mono crossfades to the new EQ, which starts from cleared
/// filter and limiter state. Publishing the coefficients already in use changes
/// nothing there. seiren_dsp_process switches at once: a bypass clears its
/// filter history and limiter, and an EQ with fewer sections than before clears
/// the history of the unused ones.
///
/// Thread-safety: safe to call concurrently with seiren_dsp_process() and
/// seiren_dsp_process_mono() running on one RT thread, at any rate. Internally
/// allocates a new block and publishes it for the RT thread to pick up at the
/// start of its next call. Frees the block that was waiting in its place:
/// either one the RT thread never picked up, or the one it last handed back.
void seiren_dsp_publish(const float *coeffs, int nSections);

/// Apply the currently-published EQ to an interleaved float buffer, in place.
/// REAL-TIME SAFE: no allocation, no locks, no system calls. If the EQ is
/// disabled (nothing published, or published NULL), returns immediately leaving
/// the buffer unchanged.
///
/// @param interleaved Interleaved float samples (channel-interleaved).
/// @param frames      Number of frames (sample groups).
/// @param channels    Channels per frame (clamped to SEIREN_DSP_MAX_CHANNELS).
///
/// Per-channel biquad state persists across calls. A peak limiter linked
/// across each frame's channels (instant attack, 120 ms release, -1 dBFS
/// ceiling) follows the EQ, so a boost turns loud speech down instead of
/// cutting it flat. Denormal filter state is flushed to zero to avoid CPU
/// spikes during silence.
void seiren_dsp_process(float *interleaved, int frames, int channels);

/// Apply the published EQ to a MONO buffer using an independent filter-state
/// bank selected by `stateIndex` (0..SEIREN_DSP_MAX_CHANNELS-1). Lets two mono
/// signals (e.g. a low-latency monitor and a denoised broadcast) run the same
/// EQ with separate history, each bank with its own limiter. RT-safe; same
/// coefficients and limiter as seiren_dsp_process.
///
/// When a new EQ was published, the bank runs the old one on next to it for
/// 10 ms and fades linearly from the old output, limiter included, to the new.
/// "Off" takes part in this as an EQ that passes audio through. The banks fade
/// independently. A bank in the middle of a fade finishes it, and its next call
/// after that takes up the EQ published last. A bank that has played nothing
/// since the last seiren_dsp_reset starts with the published EQ at once.
void seiren_dsp_process_mono(float *mono, int frames, int stateIndex);

/// Set the device sample rate, which times the EQ limiter's 120 ms release and
/// the 10 ms fade between EQs (48 kHz until called). Call between IO cycles,
/// like seiren_dsp_reset.
void seiren_dsp_set_sample_rate(double sampleRate);

/// Zero all per-channel filter and limiter state and end a running fade between
/// EQs, leaving the published one. Call when the stream/format
/// changes (e.g. sample-rate change or device switch) so stale history doesn't
/// ring. Cheap; safe to call from the main thread between IO cycles.
void seiren_dsp_reset(void);

/// Publish the largest magnitude written to Seiren FX this callback. RT-safe.
void seiren_dsp_record_broadcast_peak(float peak);
/// Atomically read and clear the maximum since the last read.
float seiren_dsp_take_broadcast_peak(void);
/// Publish the largest raw microphone magnitude this callback, before the
/// gate, EQ and limiter. RT-safe.
void seiren_dsp_record_input_peak(float peak);
/// Atomically read and clear the maximum since the last read.
float seiren_dsp_take_input_peak(void);

// MARK: - Route state
//
// The values the monitor and route IOProcs share with the main thread, each a
// lock-free C11 atomic. Any function here is safe on any thread at any time.

/// Headphone monitor gain, 0...1 (0.7 until set).
void seiren_route_set_monitor_level(float level);
float seiren_route_monitor_level(void);

/// Whether Studio resamples 2:1 because the route runs at 96 kHz.
void seiren_route_set_studio_96k(int is96k);
int seiren_route_studio_96k(void);

/// Diagnostics since the last reset. The IOProcs record one callback with its
/// buffer counts, the raw microphone's largest magnitude, and the host time of
/// the first non-zero microphone sample (later times are ignored).
void seiren_route_record_callback(uint32_t inputBuffers, uint32_t outputBuffers);
void seiren_route_record_input_level(float peak);
void seiren_route_record_first_input(uint64_t hostTime);
void seiren_route_reset_diagnostics(void);
uint64_t seiren_route_callbacks(void);
uint32_t seiren_route_input_buffers(void);
uint32_t seiren_route_output_buffers(void);
float seiren_route_input_level(void);
uint64_t seiren_route_first_input_time(void);

// MARK: - Noise gate
//
// A simple, zero-added-latency downward gate: when the input sits below a
// threshold (room hiss, fan, keyboard between words) it smoothly mutes; speech
// opens it instantly. This is the always-available, dependency-free noise
// option (RNNoise "Studio" mode comes separately). Apply it BEFORE the EQ.

/// Configure the gate. Call OFF the real-time thread.
/// @param enabled     0 = bypass, non-zero = active.
/// @param thresholdDB open above this input level (dBFS, e.g. -50), gate below.
/// @param sampleRate  device sample rate, for the attack/hold/release timings.
void seiren_dsp_set_gate(int enabled, float thresholdDB, float sampleRate);

/// Apply the gate in place to an interleaved float buffer. REAL-TIME SAFE; a
/// no-op when disabled. Per-channel envelope/gain state persists across calls
/// while the gate stays enabled; the first call that finds it enabled again
/// after a disabled call starts from a closed gate with empty history.
void seiren_dsp_gate(float *interleaved, int frames, int channels);

// MARK: - Studio noise suppression (RNNoise)
//
// A neural denoiser (RNNoise) for steady broadband noise (fan / AC / hum /
// computer). Heavier than the gate and ~30 ms latency, so it is opt-in and
// off by default. RNNoise runs at 48 kHz with fixed 480-sample frames; at
// 96 kHz the processor resamples 2:1 each way, other rates bypass (no-op).

/// 2:1 half-band decimate (anti-alias): reads 2*outFrames samples, writes
/// outFrames. Mono, RT-safe; delay line cleared by seiren_dsp_reset.
void seiren_dsp_downsample2(const float *in, float *out, int outFrames);

/// 2:1 half-band interpolate (anti-image): reads inFrames samples, writes
/// 2*inFrames. Mono, RT-safe; delay line cleared by seiren_dsp_reset.
void seiren_dsp_upsample2(const float *in, float *out, int inFrames);

/// Enable/disable Studio (RNNoise) NS. Call OFF the real-time thread — it
/// allocates/frees the RNNoise state. Hands the state to the RT thread the same
/// way as seiren_dsp_publish, so it is safe at any rate; the RT processor is a
/// no-op until it picks up a state, and again once it picks up the disable.
void seiren_dsp_set_studio(int enabled);

/// Apply Studio NS in place to a mono buffer. REAL-TIME SAFE; a no-op when
/// disabled. `rateIs96k` != 0 runs the 2:1 resampler (the buffer is 96 kHz);
/// 0 means the buffer is already 48 kHz. Maintains an internal 480-sample
/// frame bridge, restarted by reset and by this function when it picks up a
/// newly enabled state. From there the output is one stream whatever the
/// buffer lengths are, odd lengths at 96 kHz included: 960 zeros at 48 kHz
/// (1920 at 96 kHz), which stand for the RNNoise frame the bridge drops and
/// one frame (10 ms) of delay, then the denoised signal with nothing inserted.
/// RNNoise's own delay of about 20 ms comes on top.
void seiren_dsp_studio_process(float *mono, int frames, int rateIs96k);

// MARK: - Stream mixer

#define SEIREN_MIXER_MAX_CHANNELS 8
#define SEIREN_MIXER_MAX_INPUTS 32

/// Per-engine C storage: fixed input map, RT gain/limiter history, atomic target
/// gains and diagnostic counters. Create/free OFF the audio thread, with the
/// IOProc stopped. The sample rate controls the bus limiter's 120 ms release.
typedef struct SeirenMixer SeirenMixer;
SeirenMixer *seiren_mixer_create(double sampleRate, int mixOutput);
void seiren_mixer_destroy(SeirenMixer *mixer);

/// Map an input AudioBuffer to a channel (0 = voice, 1 = desktop, 2...7 = apps).
/// Unmapped buffers are ignored, including Stream Mix's loopback input. All
/// output buffers except mixOutput are silenced, including Seiren FX's output.
/// Call only while stopped. Input indices must be < SEIREN_MIXER_MAX_INPUTS.
void seiren_mixer_map_input(SeirenMixer *mixer, int input, int channel);

/// Publish linear gain (clamped to 0...1) with C11 atomics. Safe concurrently
/// with processing. Each buffer ramps from the preceding gain to this target.
void seiren_mixer_set_gain(SeirenMixer *mixer, int channel, float gain);

/// Mix Float32 mono/stereo inputs into the selected output. Mono duplicates to
/// stereo; missing/short input is silence. A stereo-linked limiter has instant
/// attack and a -1 dBFS ceiling. REAL-TIME SAFE: no allocation, locks, system or
/// Swift/ObjC runtime calls. One audio-thread writer per mixer.
void seiren_mixer_process(SeirenMixer *mixer, const AudioBufferList *input,
                          AudioBufferList *output);

/// Core Audio entry point; clientData is the SeirenMixer allocated above.
AudioDeviceIOProc seiren_mixer_proc(void);

/// Lock-free cumulative diagnostics since creation. Safe on the main thread;
/// counters/peaks are individually atomic, not a coherent multi-field snapshot.
uint64_t seiren_mixer_callbacks(const SeirenMixer *mixer);
uint32_t seiren_mixer_input_buffers(const SeirenMixer *mixer);
uint32_t seiren_mixer_output_buffers(const SeirenMixer *mixer);
float seiren_mixer_input_peak(const SeirenMixer *mixer, int input);
float seiren_mixer_channel_peak(const SeirenMixer *mixer, int channel);
float seiren_mixer_output_peak(const SeirenMixer *mixer);

#ifdef __cplusplus
}
#endif

#endif /* SEIREN_DSP_H */
