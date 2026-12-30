//
//  SeirenDSP.c — see SeirenDSP.h for the contract and rationale.
//

#include "SeirenDSP.h"
#include "rnnoise.h"

#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// --- Handoff of heap objects to the audio thread -----------------------------
// The configuring thread publishes immutable heap objects (EQ coefficient
// blocks, RNNoise states) for the one audio thread to use. Each object has
// exactly one owner at a time, and ownership moves only by an atomic exchange
// on `slot`:
//
//   publisher -> `slot`, tagged new -> audio thread (`current`)
//             -> `slot`, untagged   -> publisher
//
// Only the owner reads an object, and the publisher frees one only after taking
// it back out of the slot. The audio thread owns `current` from the exchange
// that took it until the exchange that gives it back, so an object it can still
// reach is never freed, however fast publishes come. The audio thread does at
// most one load and one exchange per call: no lock, allocation, free or retry.
typedef struct {
    // A published object the audio thread has not adopted yet (HANDOFF_NEW set;
    // a NULL pointer then means "turn off"), or the object the audio thread
    // gave back, or 0.
    _Atomic(uintptr_t) slot;
    void *current;  // audio thread only: the object in use; NULL ⇒ off
} rt_handoff;

// Tag in the low bit of `slot`, which heap pointers never use.
#define HANDOFF_NEW ((uintptr_t)1)

// Publisher side: make `next` (NULL ⇒ off) the object the audio thread adopts
// at the start of its next call.
static void handoff_publish(rt_handoff *h, void *next, void (*destroy)(void *))
{
    // What comes back was published and never adopted, or was given back by the
    // audio thread. Either way nothing else can reach it any more.
    uintptr_t old = atomic_exchange(&h->slot, (uintptr_t)next | HANDOFF_NEW);
    void *unreachable = (void *)(old & ~HANDOFF_NEW);
    if (unreachable != NULL) destroy(unreachable);
}

// Audio thread side: make the newly published object, if there is one,
// h->current. Returns nonzero when it adopted one.
static int handoff_adopt(rt_handoff *h)
{
    // Only this thread clears the tag, so once seen it is still set at the
    // exchange, which then takes a published object (the latest one) and leaves
    // the replaced one for the publisher to free.
    if (!(atomic_load(&h->slot) & HANDOFF_NEW)) return 0;
    uintptr_t next = atomic_exchange(&h->slot, (uintptr_t)h->current);
    h->current = (void *)(next & ~HANDOFF_NEW);
    return 1;
}

// An immutable, heap-allocated coefficient block. Once published it is never
// mutated; a change means publishing a brand-new block.
typedef struct {
    int   nSections;
    float c[SEIREN_DSP_MAX_SECTIONS][SEIREN_DSP_COEFFS_PER_SECTION]; // {b0,b1,b2,a1,a2}
} eq_block;

// The coefficient handoff. No current block ⇒ EQ disabled (passthrough).
static rt_handoff g_eq;
// Audio thread only: a copy of the block it last adopted, no sections for a
// bypass. The state banks below take it up from here, each in its own time.
static eq_block g_eq_newest;

// Per-channel, per-section biquad state (Direct Form II Transposed) of
// seiren_dsp_process: z1, z2.
// Owned exclusively by the RT thread, which zeroes it when it adopts an EQ bypass
// and zeroes the unused sections when it adopts an EQ with fewer of them
// (seiren_dsp_reset also zeroes it, between IO cycles). Fixed storage ⇒ no
// allocation on the audio thread.
static float g_z[SEIREN_DSP_MAX_CHANNELS][SEIREN_DSP_MAX_SECTIONS][2];
// Audio thread only: sections in the EQ it last adopted, 0 for a bypass. Kept
// here because the publisher may free the replaced block once it is handed back.
static int g_eq_sections = 0;

// Anything with magnitude below this in the EQ filter state or the gate's
// envelope and gain is flushed to zero to dodge subnormal-float CPU spikes
// during silence.
#define SEIREN_DENORMAL_EPS 1.0e-20f

// Raises `stored` to `value` if `value` is larger. The broadcast peak and the
// Stream Mixer's peaks have one writer, the IOProc that owns them. The meter's
// and the route's input peaks have two while direct monitoring hands over to
// Seiren FX, because `monitorIOProc` and `routeIOProc` then both run and both
// record them. A load and a separate store could let one writer overwrite the
// other's larger value, so a failed compare-and-exchange reloads the stored
// value and tries again until the stored value is not lower. A reader that
// lowers a peak (the meter exchanging it for zero, or a diagnostics reset) also
// makes the exchange fail, and the retry stores the new peak for the next
// reading. A NaN is never larger, so it is never stored. No lock, allocation or
// system call: on the audio thread a retry happens only when another writer
// changed the value.
static void publish_peak(_Atomic(float) *stored, float value) {
    float current = atomic_load_explicit(stored, memory_order_relaxed);
    while (value > current
           && !atomic_compare_exchange_weak_explicit(stored, &current, value,
                                                     memory_order_relaxed,
                                                     memory_order_relaxed)) {
    }
}

static _Atomic(float) g_broadcast_peak;

void seiren_dsp_record_broadcast_peak(float peak) {
    publish_peak(&g_broadcast_peak, peak);
}

float seiren_dsp_take_broadcast_peak(void) {
    return atomic_exchange_explicit(&g_broadcast_peak, 0, memory_order_relaxed);
}

static _Atomic(float) g_input_peak;

void seiren_dsp_record_input_peak(float peak) {
    publish_peak(&g_input_peak, peak);
}

float seiren_dsp_take_input_peak(void) {
    return atomic_exchange_explicit(&g_input_peak, 0, memory_order_relaxed);
}

// --- Route state --------------------------------------------------------------
// Each value is its own relaxed atomic: the readers need no ordering between
// them, only reads and writes that are never torn or lost.
static _Atomic(float)    g_route_monitor_level = 0.7f;
static _Atomic(int)      g_route_studio_96k;
static _Atomic(uint64_t) g_route_callbacks;
static _Atomic(uint32_t) g_route_input_buffers;
static _Atomic(uint32_t) g_route_output_buffers;
static _Atomic(float)    g_route_input_peak;
static _Atomic(uint64_t) g_route_first_input_time;

void seiren_route_set_monitor_level(float level) {
    atomic_store_explicit(&g_route_monitor_level, level, memory_order_relaxed);
}

float seiren_route_monitor_level(void) {
    return atomic_load_explicit(&g_route_monitor_level, memory_order_relaxed);
}

void seiren_route_set_studio_96k(int is96k) {
    atomic_store_explicit(&g_route_studio_96k, is96k, memory_order_relaxed);
}

int seiren_route_studio_96k(void) {
    return atomic_load_explicit(&g_route_studio_96k, memory_order_relaxed);
}

void seiren_route_record_callback(uint32_t inputBuffers, uint32_t outputBuffers) {
    atomic_fetch_add_explicit(&g_route_callbacks, 1, memory_order_relaxed);
    atomic_store_explicit(&g_route_input_buffers, inputBuffers, memory_order_relaxed);
    atomic_store_explicit(&g_route_output_buffers, outputBuffers, memory_order_relaxed);
}

void seiren_route_record_input_level(float peak) {
    publish_peak(&g_route_input_peak, peak);
}

void seiren_route_record_first_input(uint64_t hostTime) {
    uint64_t none = 0;
    atomic_compare_exchange_strong_explicit(&g_route_first_input_time, &none, hostTime,
                                            memory_order_relaxed, memory_order_relaxed);
}

void seiren_route_reset_diagnostics(void) {
    atomic_store_explicit(&g_route_callbacks, 0, memory_order_relaxed);
    atomic_store_explicit(&g_route_input_buffers, 0, memory_order_relaxed);
    atomic_store_explicit(&g_route_output_buffers, 0, memory_order_relaxed);
    atomic_store_explicit(&g_route_input_peak, 0, memory_order_relaxed);
    atomic_store_explicit(&g_route_first_input_time, 0, memory_order_relaxed);
}

uint64_t seiren_route_callbacks(void) {
    return atomic_load_explicit(&g_route_callbacks, memory_order_relaxed);
}

uint32_t seiren_route_input_buffers(void) {
    return atomic_load_explicit(&g_route_input_buffers, memory_order_relaxed);
}

uint32_t seiren_route_output_buffers(void) {
    return atomic_load_explicit(&g_route_output_buffers, memory_order_relaxed);
}

float seiren_route_input_level(void) {
    return atomic_load_explicit(&g_route_input_peak, memory_order_relaxed);
}

uint64_t seiren_route_first_input_time(void) {
    return atomic_load_explicit(&g_route_first_input_time, memory_order_relaxed);
}

// --- Peak limiter ------------------------------------------------------------
// Instant attack, one-pole 120 ms release toward unity, -1 dBFS ceiling. Shared
// by the voice EQ (one per state bank) and the Stream Mixer's bus. Without
// look-ahead the first over-level sample lands exactly on the ceiling and the
// gain then stays down for the release, so the following cycles are scaled
// instead of cut flat.
#define LIMITER_CEILING 0.891250938f  // -1 dBFS
// expf(-1 / (0.120 * 48000)): the release at 48 kHz, until a rate is set.
#define LIMITER_RELEASE_48K 0.999826404f

typedef struct {
    float gain;     // gain applied to the last frame, 0...1
    float release;  // per-frame one-pole coefficient for the 120 ms release
} peak_limiter;

static float limiter_release(double sampleRate)
{
    return expf(-1.0f / (0.120f * (float)(sampleRate > 0 ? sampleRate : 48000)));
}

// The gain for a frame whose largest magnitude across its channels is `peak`.
static float limiter_gain(peak_limiter *l, float peak)
{
    float required = peak > LIMITER_CEILING ? LIMITER_CEILING / peak : 1;
    l->gain = fminf(required, 1 - (1 - l->gain) * l->release);
    return l->gain;
}

static float limiter_clamp(float s)
{
    // Clamp rounding at the ceiling without changing the gain.
    return fmaxf(-LIMITER_CEILING, fminf(LIMITER_CEILING, s));
}

// The limiter of seiren_dsp_process, owned by the RT thread like g_z.
// The device sample rate sets the release between IO cycles.
static peak_limiter g_limiter = {1, LIMITER_RELEASE_48K};

// --- Mono EQ state banks -------------------------------------------------------
// A bank crossfades from the EQ it runs to a new one, so that a switch makes no
// click. Both run side by side for the length of the fade, each with its own
// filter history and limiter. A bank keeps its own copy of the coefficients,
// because the publisher may free a replaced block while it still fades out.
typedef struct {
    eq_block eq;    // no sections ⇒ passthrough
    float z[SEIREN_DSP_MAX_SECTIONS][2];
    peak_limiter limiter;
} eq_runner;

// Audio thread only, except that seiren_dsp_reset and seiren_dsp_set_sample_rate
// write it between IO cycles. All zero ⇒ nothing played since the last reset.
typedef struct {
    eq_runner runner[2];
    int current;     // the runner in use, which fades in while a fade runs
    int started;     // whether the bank played anything since the last reset
    int fade_length; // samples in the running fade
    int fade_left;   // samples of it still to come, 0 ⇒ no fade
} eq_bank;

static eq_bank g_eq_bank[SEIREN_DSP_MAX_CHANNELS];

#define EQ_FADE_SECONDS 0.010
static int g_eq_fade_length = 480;  // at 48 kHz, until a rate is set

// --- Noise gate --------------------------------------------------------------
// Params are set off-thread and read on the RT thread as independent relaxed
// atomics: a buffer that overlaps a reconfigure may mix old and new values,
// which costs at most one slightly-off buffer and is inaudible. `enabled` is
// written last with release, so the first enable sees a complete set.
static _Atomic(int)   g_gate_enabled    = 0;
static _Atomic(float) g_gate_thresh     = 0.00316f;  // linear, ≈ -50 dBFS
static _Atomic(float) g_gate_open_coef  = 0.0f;      // gain smoothing when opening
static _Atomic(float) g_gate_close_coef = 0.0f;      // gain smoothing when closing
static _Atomic(float) g_gate_env_rel    = 0.0f;      // detector envelope release
static _Atomic(int)   g_gate_hold_samps = 0;
// Per-channel state.
static float g_gate_env[SEIREN_DSP_MAX_CHANNELS]  = {0};
static float g_gate_gain[SEIREN_DSP_MAX_CHANNELS] = {0};
static int   g_gate_hold[SEIREN_DSP_MAX_CHANNELS] = {0};
// Audio thread only: whether its last call found the gate enabled. A gate it
// finds enabled again after a bypass starts closed, from empty history.
static int   g_gate_active = 0;

// --- Studio (RNNoise) -------------------------------------------------------
// 31-tap linear-phase half-band low-pass (Kaiser β=5), used for BOTH 2:1
// decimation (anti-alias) and interpolation (anti-image). Same kernel → equal
// group delay each way, so it cancels over the round trip. DC gain 1.0.
// (Generated offline; see docs/RNNOISE_PLAN.md §2.1.)
#define HB_TAPS 31
static const float HB[HB_TAPS] = {
    -0.00077911f,  0.00000000f,  0.00294493f, -0.00000000f,
    -0.00720442f,  0.00000000f,  0.01467577f, -0.00000000f,
    -0.02725494f,  0.00000000f,  0.04936378f, -0.00000000f,
    -0.09696881f,  0.00000000f,  0.31519626f,  0.50005309f,
     0.31519626f,  0.00000000f, -0.09696881f, -0.00000000f,
     0.04936378f,  0.00000000f, -0.02725494f, -0.00000000f,
     0.01467577f,  0.00000000f, -0.00720442f, -0.00000000f,
     0.00294493f,  0.00000000f, -0.00077911f
};
static float g_ds_z[HB_TAPS] = {0};   // decimator delay line
static float g_us_z[HB_TAPS] = {0};   // interpolator delay line

// RNNoise frame bridge, all in the 48 kHz domain, RT-owned, never allocates.
#define STUDIO_FRAME 480              // RNNoise frame @ 48k (10 ms)
#define STUDIO_RING  (4 * STUDIO_FRAME)  // 1920: room for a chunk, a frame and the settled delay
static float g_in_ring[STUDIO_RING];  static int g_in_count  = 0;  // input accumulator
static float g_out_ring[STUDIO_RING]; static int g_out_count = 0;  // processed-output queue
static float g_st_tmp48[STUDIO_RING];                              // scratch (decimated in / drained out)
static float g_st_in[STUDIO_FRAME], g_st_out[STUDIO_FRAME];        // one RNNoise frame, scaled
static int   g_studio_primed = 0;     // drop RNNoise's first (warmup) output frame
// At 96 kHz two samples make one 48 kHz sample. After an odd number of them
// one input sample waits here for its pair, and one output sample for the
// next callback.
static float g_ds_hold; static int g_ds_held = 0;
static float g_us_hold; static int g_us_held = 0;

// Zeros queued ahead of the denoised signal when the bridge starts: one frame
// for the warmup frame that is dropped and one frame of delay. With these in
// front, a callback of any size finds its samples in the output queue.
#define STUDIO_LEAD_IN (2 * STUDIO_FRAME)

// Empties the frame bridge and the resampler history and queues the lead-in.
static void studio_bridge_restart(void)
{
    memset(g_ds_z, 0, sizeof(g_ds_z));
    memset(g_us_z, 0, sizeof(g_us_z));
    memset(g_out_ring, 0, STUDIO_LEAD_IN * sizeof(float));
    g_in_count = 0;
    g_out_count = STUDIO_LEAD_IN;
    g_studio_primed = 0;
    g_ds_held = 0;
    g_us_held = 0;
}

// DenoiseState handoff (same as the EQ coeffs). No current state ⇒ passthrough.
static rt_handoff g_studio;

void seiren_dsp_publish(const float *coeffs, int nSections)
{
    eq_block *nb = NULL;

    if (coeffs != NULL && nSections > 0) {
        if (nSections > SEIREN_DSP_MAX_SECTIONS) {
            nSections = SEIREN_DSP_MAX_SECTIONS;
        }
        nb = (eq_block *)malloc(sizeof(eq_block));
        if (nb == NULL) {
            return; // out of memory: leave the current EQ in place
        }
        memset(nb, 0, sizeof(*nb));
        nb->nSections = nSections;
        for (int i = 0; i < nSections; i++) {
            for (int k = 0; k < SEIREN_DSP_COEFFS_PER_SECTION; k++) {
                nb->c[i][k] = coeffs[i * SEIREN_DSP_COEFFS_PER_SECTION + k];
            }
        }
    }

    handoff_publish(&g_eq, nb, free);
}

static void reset_eq_state(void)
{
    memset(g_z, 0, sizeof(g_z));
    g_limiter.gain = 1;
}

static const eq_block *adopt_eq(void)
{
    if (!handoff_adopt(&g_eq)) return g_eq.current;
    const eq_block *b = g_eq.current;
    g_eq_newest = b != NULL ? *b : (eq_block){0};
    const int sections = g_eq_newest.nSections;
    if (sections == 0 && g_eq_sections > 0) reset_eq_state();
    // Sections the new EQ does not run would keep their history and add it to
    // the output, as a click, when a longer EQ uses them again.
    for (int c = 0; c < SEIREN_DSP_MAX_CHANNELS; c++) {
        for (int i = sections; i < g_eq_sections; i++) g_z[c][i][0] = g_z[c][i][1] = 0;
    }
    g_eq_sections = sections;
    return b;
}

void seiren_dsp_process(float *interleaved, int frames, int channels)
{
    const eq_block *b = adopt_eq();
    if (b == NULL || b->nSections <= 0 || interleaved == NULL || frames <= 0) {
        return; // EQ disabled → passthrough
    }
    if (channels > SEIREN_DSP_MAX_CHANNELS) channels = SEIREN_DSP_MAX_CHANNELS;
    if (channels <= 0) return;

    const int ns = b->nSections;

    for (int f = 0; f < frames; f++) {
        float peak = 0;
        for (int c = 0; c < channels; c++) {
            float s = interleaved[f * channels + c];

            for (int i = 0; i < ns; i++) {
                const float b0 = b->c[i][0];
                const float b1 = b->c[i][1];
                const float b2 = b->c[i][2];
                const float a1 = b->c[i][3];
                const float a2 = b->c[i][4];

                float z1 = g_z[c][i][0];
                float z2 = g_z[c][i][1];

                // Direct Form II Transposed.
                const float y = b0 * s + z1;
                z1 = b1 * s - a1 * y + z2;
                z2 = b2 * s - a2 * y;

                // Flush denormal state to zero (silence CPU-spike guard).
                if (z1 < SEIREN_DENORMAL_EPS && z1 > -SEIREN_DENORMAL_EPS) z1 = 0.0f;
                if (z2 < SEIREN_DENORMAL_EPS && z2 > -SEIREN_DENORMAL_EPS) z2 = 0.0f;

                g_z[c][i][0] = z1;
                g_z[c][i][1] = z2;
                s = y;
            }

            interleaved[f * channels + c] = s;
            peak = fmaxf(peak, fabsf(s));
        }
        // Post-EQ limiter, linked across the frame's channels, so a boost is
        // turned down instead of being cut flat.
        const float gain = limiter_gain(&g_limiter, peak);
        for (int c = 0; c < channels; c++) {
            float *s = &interleaved[f * channels + c];
            *s = limiter_clamp(*s * gain);
        }
    }
}

// Makes the newest EQ the one the bank runs, from cleared state. A running fade
// finishes first. An EQ equal to the one in use changes nothing.
static void eq_bank_take_up_newest(eq_bank *bank)
{
    if (bank->fade_left > 0) return;
    if (bank->started) {
        const eq_block *running = &bank->runner[bank->current].eq;
        if (memcmp(running, &g_eq_newest, sizeof(g_eq_newest)) == 0) return;
        bank->current = !bank->current;
        bank->fade_length = bank->fade_left = g_eq_fade_length;
    }
    bank->started = 1;
    bank->runner[bank->current] = (eq_runner){
        .eq = g_eq_newest, .limiter = {1, g_limiter.release},
    };
}

// One sample through the filters and their limiter.
static float eq_runner_process(eq_runner *r, float s)
{
    const int ns = r->eq.nSections;
    if (ns <= 0) return s;
    for (int i = 0; i < ns; i++) {
        const float b0 = r->eq.c[i][0];
        const float b1 = r->eq.c[i][1];
        const float b2 = r->eq.c[i][2];
        const float a1 = r->eq.c[i][3];
        const float a2 = r->eq.c[i][4];

        float z1 = r->z[i][0];
        float z2 = r->z[i][1];

        const float y = b0 * s + z1;
        z1 = b1 * s - a1 * y + z2;
        z2 = b2 * s - a2 * y;

        if (z1 < SEIREN_DENORMAL_EPS && z1 > -SEIREN_DENORMAL_EPS) z1 = 0.0f;
        if (z2 < SEIREN_DENORMAL_EPS && z2 > -SEIREN_DENORMAL_EPS) z2 = 0.0f;

        r->z[i][0] = z1;
        r->z[i][1] = z2;
        s = y;
    }
    return limiter_clamp(s * limiter_gain(&r->limiter, fabsf(s)));
}

void seiren_dsp_process_mono(float *x, int frames, int stateIndex)
{
    adopt_eq();
    if (x == NULL || frames <= 0) return;
    if (stateIndex < 0 || stateIndex >= SEIREN_DSP_MAX_CHANNELS) stateIndex = 0;

    eq_bank *bank = &g_eq_bank[stateIndex];
    eq_bank_take_up_newest(bank);
    eq_runner *current = &bank->runner[bank->current];
    eq_runner *previous = &bank->runner[!bank->current];

    int f = 0;
    for (; f < frames && bank->fade_left > 0; f++, bank->fade_left--) {
        const float from = eq_runner_process(previous, x[f]);
        const float to = eq_runner_process(current, x[f]);
        const float share = (float)bank->fade_left / (float)bank->fade_length;
        x[f] = from * share + to * (1 - share);
    }
    if (current->eq.nSections <= 0) return;  // EQ off → passthrough
    for (; f < frames; f++) x[f] = eq_runner_process(current, x[f]);
}

void seiren_dsp_set_sample_rate(double sampleRate)
{
    g_limiter.release = limiter_release(sampleRate);
    for (int c = 0; c < SEIREN_DSP_MAX_CHANNELS; c++) {
        for (int i = 0; i < 2; i++) g_eq_bank[c].runner[i].limiter.release = g_limiter.release;
    }
    g_eq_fade_length = (int)lround((sampleRate > 0 ? sampleRate : 48000) * EQ_FADE_SECONDS);
}

void seiren_dsp_reset(void)
{
    reset_eq_state();
    memset(g_eq_bank, 0, sizeof(g_eq_bank));
    memset(g_gate_env, 0, sizeof(g_gate_env));
    memset(g_gate_gain, 0, sizeof(g_gate_gain));
    memset(g_gate_hold, 0, sizeof(g_gate_hold));
    // Studio bridge + resampler delay lines (not the RNNoise state itself).
    studio_bridge_restart();
}

// --- 2:1 half-band resamplers (mono, RT-safe; delay lines cleared by reset) --

void seiren_dsp_downsample2(const float *in, float *out, int outFrames)
{
    int idx = 0;
    for (int k = 0; k < outFrames; k++) {
        // Shift in two new input samples, emit one filtered output (decimate).
        for (int t = 0; t < 2; t++) {
            memmove(&g_ds_z[1], &g_ds_z[0], (HB_TAPS - 1) * sizeof(float));
            g_ds_z[0] = in[idx++];
        }
        float acc = 0.0f;
        for (int i = 0; i < HB_TAPS; i++) acc += HB[i] * g_ds_z[i];
        out[k] = acc;
    }
}

void seiren_dsp_upsample2(const float *in, float *out, int inFrames)
{
    int o = 0;
    for (int k = 0; k < inFrames; k++) {
        // Phase 0: real sample. (×2 restores energy lost to zero-stuffing.)
        memmove(&g_us_z[1], &g_us_z[0], (HB_TAPS - 1) * sizeof(float));
        g_us_z[0] = in[k];
        float a0 = 0.0f;
        for (int i = 0; i < HB_TAPS; i++) a0 += HB[i] * g_us_z[i];
        out[o++] = 2.0f * a0;
        // Phase 1: zero sample.
        memmove(&g_us_z[1], &g_us_z[0], (HB_TAPS - 1) * sizeof(float));
        g_us_z[0] = 0.0f;
        float a1 = 0.0f;
        for (int i = 0; i < HB_TAPS; i++) a1 += HB[i] * g_us_z[i];
        out[o++] = 2.0f * a1;
    }
}

// --- Studio (RNNoise) -------------------------------------------------------

static void studio_destroy(void *st) { rnnoise_destroy((DenoiseState *)st); }

void seiren_dsp_set_studio(int enabled)
{
    void *publish = NULL;
    if (enabled) {
        DenoiseState *st = rnnoise_create(NULL);   // ALLOCATES — caller is off the RT thread
        if (st == NULL) return;                     // leave current state untouched
        publish = st;
    }
    handoff_publish(&g_studio, publish, studio_destroy);
}

// 96 kHz in: decimates x[0..frames) to out48 in pairs, the sample held from
// the previous call first, and holds the last sample when it has no pair yet.
// Returns the number of 48 kHz samples written.
static int studio_decimate(const float *x, int frames, float *out48)
{
    int taken = 0, n48 = 0;
    if (g_ds_held) {
        const float pair[2] = { g_ds_hold, x[0] };
        seiren_dsp_downsample2(pair, out48, 1);
        g_ds_held = 0;
        taken = 1;
        n48 = 1;
    }
    const int pairs = (frames - taken) / 2;
    seiren_dsp_downsample2(x + taken, out48 + n48, pairs);
    taken += 2 * pairs;
    if (taken < frames) { g_ds_hold = x[taken]; g_ds_held = 1; }
    return n48 + pairs;
}

// 96 kHz out: writes x[0..frames), the sample held from the previous call
// first and then in48 interpolated, and holds the second sample of the last
// pair when the buffer ends in the middle of it.
static void studio_interpolate(const float *in48, float *x, int frames)
{
    int written = 0;
    if (g_us_held) { x[written++] = g_us_hold; g_us_held = 0; }
    const int pairs = (frames - written) / 2;
    seiren_dsp_upsample2(in48, x + written, pairs);
    written += 2 * pairs;
    if (written < frames) {
        float pair[2];
        seiren_dsp_upsample2(in48 + pairs, pair, 1);
        x[written] = pair[0];
        g_us_hold = pair[1];
        g_us_held = 1;
    }
}

// Runs one chunk of at most STUDIO_FRAME samples at 48 kHz (twice that at
// 96 kHz) through the frame bridge.
static void studio_process_chunk(DenoiseState *st, float *x, int frames, int rateIs96k)
{
    // 1. Push input into the 48 kHz accumulator (decimate first at 96 kHz).
    const int n48 = rateIs96k ? studio_decimate(x, frames, g_st_tmp48) : frames;
    const float *push = rateIs96k ? g_st_tmp48 : x;
    if (g_in_count + n48 > STUDIO_RING) { g_in_count = 0; return; }  // overflow guard (shouldn't happen)
    for (int i = 0; i < n48; i++) g_in_ring[g_in_count + i] = push[i];
    g_in_count += n48;

    // 2. Process every complete 480-sample frame (scale to ±32768 around RNNoise).
    while (g_in_count >= STUDIO_FRAME) {
        for (int i = 0; i < STUDIO_FRAME; i++) g_st_in[i] = g_in_ring[i] * 32768.0f;
        rnnoise_process_frame(st, g_st_out, g_st_in);
        for (int i = 0; i < STUDIO_FRAME; i++) g_st_out[i] *= (1.0f / 32768.0f);
        memmove(g_in_ring, g_in_ring + STUDIO_FRAME, (g_in_count - STUDIO_FRAME) * sizeof(float));
        g_in_count -= STUDIO_FRAME;
        if (!g_studio_primed) { g_studio_primed = 1; continue; }  // drop the warmup frame
        if (g_out_count + STUDIO_FRAME <= STUDIO_RING) {
            for (int i = 0; i < STUDIO_FRAME; i++) g_out_ring[g_out_count + i] = g_st_out[i];
            g_out_count += STUDIO_FRAME;
        }
    }

    // 3. Drain the 48 kHz samples this chunk's output needs. The lead-in keeps
    //    the queue supplied, so the zero-fill is a guard (shouldn't happen).
    const int need = rateIs96k ? (frames - g_us_held + 1) / 2 : frames;
    if (g_out_count >= need) {
        for (int i = 0; i < need; i++) g_st_tmp48[i] = g_out_ring[i];
        memmove(g_out_ring, g_out_ring + need, (g_out_count - need) * sizeof(float));
        g_out_count -= need;
    } else {
        for (int i = 0; i < need; i++) g_st_tmp48[i] = 0.0f;
    }

    // 4. Write back to x (interpolate to 96 kHz if needed).
    if (rateIs96k) {
        studio_interpolate(g_st_tmp48, x, frames);
    } else {
        for (int i = 0; i < frames; i++) x[i] = g_st_tmp48[i];
    }
}

void seiren_dsp_studio_process(float *x, int frames, int rateIs96k)
{
    // A new state starts from an empty frame bridge and resampler history.
    // Both belong to this thread, so it restarts them as it adopts the state.
    if (handoff_adopt(&g_studio) && g_studio.current != NULL) studio_bridge_restart();
    DenoiseState *st = (DenoiseState *)g_studio.current;
    if (st == NULL || x == NULL || frames <= 0) return;        // disabled → passthrough

    // A buffer longer than one RNNoise frame goes through the bridge one
    // frame's worth at a time, so it fits the fixed storage at any length.
    const int chunk = rateIs96k ? 2 * STUDIO_FRAME : STUDIO_FRAME;
    for (int start = 0; start < frames; start += chunk) {
        const int left = frames - start;
        studio_process_chunk(st, x + start, left < chunk ? left : chunk, rateIs96k);
    }
}

void seiren_dsp_set_gate(int enabled, float threshold_db, float sample_rate)
{
    float fs = (sample_rate > 0.0f) ? sample_rate : 48000.0f;
    atomic_store_explicit(&g_gate_thresh, powf(10.0f, threshold_db / 20.0f), memory_order_relaxed);
    // One-pole smoothing coefficients: gain opens fast (~3 ms), closes gently
    // (~150 ms) to avoid chatter; the detector envelope releases over ~60 ms.
    atomic_store_explicit(&g_gate_open_coef, 1.0f - expf(-1.0f / (fs * 0.003f)), memory_order_relaxed);
    atomic_store_explicit(&g_gate_close_coef, 1.0f - expf(-1.0f / (fs * 0.150f)), memory_order_relaxed);
    atomic_store_explicit(&g_gate_env_rel, expf(-1.0f / (fs * 0.060f)), memory_order_relaxed);
    atomic_store_explicit(&g_gate_hold_samps, (int)(fs * 0.200f), memory_order_relaxed);
    atomic_store_explicit(&g_gate_enabled, enabled, memory_order_release); // publish last
}

void seiren_dsp_gate(float *x, int frames, int channels)
{
    if (!atomic_load_explicit(&g_gate_enabled, memory_order_acquire)) {
        g_gate_active = 0;
        return;
    }
    if (!g_gate_active) {
        memset(g_gate_env, 0, sizeof(g_gate_env));
        memset(g_gate_gain, 0, sizeof(g_gate_gain));
        memset(g_gate_hold, 0, sizeof(g_gate_hold));
        g_gate_active = 1;
    }
    if (x == NULL || frames <= 0) return;
    if (channels > SEIREN_DSP_MAX_CHANNELS) channels = SEIREN_DSP_MAX_CHANNELS;
    if (channels <= 0) return;

    const float thresh    = atomic_load_explicit(&g_gate_thresh, memory_order_relaxed);
    const float openCoef  = atomic_load_explicit(&g_gate_open_coef, memory_order_relaxed);
    const float closeCoef = atomic_load_explicit(&g_gate_close_coef, memory_order_relaxed);
    const float envRel    = atomic_load_explicit(&g_gate_env_rel, memory_order_relaxed);
    const int   holdN     = atomic_load_explicit(&g_gate_hold_samps, memory_order_relaxed);

    for (int f = 0; f < frames; f++) {
        for (int c = 0; c < channels; c++) {
            const float s = x[f * channels + c];
            const float a = fabsf(s);

            // Detector envelope: instant attack, smooth release.
            float env = g_gate_env[c];
            env = (a > env) ? a : (a + (env - a) * envRel);
            if (env < SEIREN_DENORMAL_EPS) env = 0.0f;   // never negative
            g_gate_env[c] = env;

            // Target gain: open above threshold; hold open briefly after.
            float target;
            if (env >= thresh) { g_gate_hold[c] = holdN; target = 1.0f; }
            else if (g_gate_hold[c] > 0) { g_gate_hold[c]--; target = 1.0f; }
            else { target = 0.0f; }

            float g = g_gate_gain[c];
            g += (target > g ? openCoef : closeCoef) * (target - g);
            // A closed gate's gain decays toward zero without reaching it;
            // flush it like the EQ state so it never goes subnormal.
            if (g < SEIREN_DENORMAL_EPS) g = 0.0f;       // never negative
            g_gate_gain[c] = g;

            x[f * channels + c] = s * g;
        }
    }
}

// --- Stream mixer ------------------------------------------------------------

_Static_assert(ATOMIC_INT_LOCK_FREE == 2 && ATOMIC_LLONG_LOCK_FREE == 2 &&
               __atomic_always_lock_free(sizeof(float), 0),
               "Mixer atomics must be lock-free on the audio thread");

struct SeirenMixer {
    int inputChannels[SEIREN_MIXER_MAX_INPUTS];
    int mixOutput;
    _Atomic(float) targets[SEIREN_MIXER_MAX_CHANNELS];
    float previous[SEIREN_MIXER_MAX_CHANNELS];
    peak_limiter limiter;
    _Atomic(uint64_t) callbacks;
    _Atomic(uint32_t) inputBuffers, outputBuffers;
    _Atomic(float) inputPeaks[SEIREN_MIXER_MAX_INPUTS];
    _Atomic(float) channelPeaks[SEIREN_MIXER_MAX_CHANNELS];
    _Atomic(float) outputPeak;
};

SeirenMixer *seiren_mixer_create(double sampleRate, int mixOutput) {
    SeirenMixer *m = calloc(1, sizeof(*m));
    if (!m) return NULL;
    for (int i = 0; i < SEIREN_MIXER_MAX_INPUTS; ++i) {
        m->inputChannels[i] = -1;
        atomic_init(&m->inputPeaks[i], 0);
    }
    for (int i = 0; i < SEIREN_MIXER_MAX_CHANNELS; ++i) {
        atomic_init(&m->targets[i], 0);
        atomic_init(&m->channelPeaks[i], 0);
    }
    atomic_init(&m->callbacks, 0);
    atomic_init(&m->inputBuffers, 0);
    atomic_init(&m->outputBuffers, 0);
    atomic_init(&m->outputPeak, 0);
    m->mixOutput = mixOutput;
    m->limiter = (peak_limiter){1, limiter_release(sampleRate)};
    return m;
}

void seiren_mixer_destroy(SeirenMixer *m) { free(m); }

void seiren_mixer_map_input(SeirenMixer *m, int input, int channel) {
    if (m && input >= 0 && input < SEIREN_MIXER_MAX_INPUTS &&
        channel >= 0 && channel < SEIREN_MIXER_MAX_CHANNELS)
        m->inputChannels[input] = channel;
}

void seiren_mixer_set_gain(SeirenMixer *m, int channel, float gain) {
    if (!m || channel < 0 || channel >= SEIREN_MIXER_MAX_CHANNELS) return;
    if (!isfinite(gain)) gain = 0;
    atomic_store_explicit(&m->targets[channel], fminf(1, fmaxf(0, gain)), memory_order_relaxed);
}

void seiren_mixer_process(SeirenMixer *m, const AudioBufferList *input, AudioBufferList *output) {
    if (!m || !input || !output) return;
    atomic_fetch_add_explicit(&m->callbacks, 1, memory_order_relaxed);
    atomic_store_explicit(&m->inputBuffers, input->mNumberBuffers, memory_order_relaxed);
    atomic_store_explicit(&m->outputBuffers, output->mNumberBuffers, memory_order_relaxed);
    for (UInt32 b = 0; b < output->mNumberBuffers; ++b)
        if (output->mBuffers[b].mData)
            memset(output->mBuffers[b].mData, 0, output->mBuffers[b].mDataByteSize);

    // Meter all observed inputs, even the explicitly ignored loopback buffer.
    UInt32 inputs = input->mNumberBuffers < SEIREN_MIXER_MAX_INPUTS
        ? input->mNumberBuffers : SEIREN_MIXER_MAX_INPUTS;
    for (UInt32 b = 0; b < inputs; ++b) {
        const AudioBuffer *in = &input->mBuffers[b];
        if (!in->mData) continue;
        const float *samples = in->mData;
        float peak = 0;
        for (UInt32 i = 0; i < in->mDataByteSize / sizeof(float); ++i)
            if (isfinite(samples[i])) peak = fmaxf(peak, fabsf(samples[i]));
        publish_peak(&m->inputPeaks[b], peak);
        int channel = m->inputChannels[b];
        if (channel >= 0) publish_peak(&m->channelPeaks[channel], peak);
    }
    if (m->mixOutput < 0 || (UInt32)m->mixOutput >= output->mNumberBuffers) return;
    AudioBuffer *out = &output->mBuffers[m->mixOutput];
    if (!out->mData || out->mNumberChannels == 0) return;
    UInt32 frames = out->mDataByteSize / (sizeof(float) * out->mNumberChannels);
    if (!frames) return;
    float targets[SEIREN_MIXER_MAX_CHANNELS];
    for (int c = 0; c < SEIREN_MIXER_MAX_CHANNELS; ++c)
        targets[c] = atomic_load_explicit(&m->targets[c], memory_order_relaxed);
    float *dest = out->mData;
    float outputPeak = 0;
    for (UInt32 f = 0; f < frames; ++f) {
        float left = 0, right = 0;
        float progress = (float)(f + 1) / (float)frames;
        for (UInt32 b = 0; b < inputs; ++b) {
            int c = m->inputChannels[b];
            const AudioBuffer *in = &input->mBuffers[b];
            if (c < 0 || !in->mData || !in->mNumberChannels) continue;
            UInt32 channels = in->mNumberChannels;
            if (f >= in->mDataByteSize / (sizeof(float) * channels)) continue;
            const float *src = in->mData;
            float gain = m->previous[c] + (targets[c] - m->previous[c]) * progress;
            float l = src[f * channels], r = src[f * channels + (channels > 1 ? 1 : 0)];
            left += (isfinite(l) ? l : 0) * gain;
            right += (isfinite(r) ? r : 0) * gain;
        }
        float gain = limiter_gain(&m->limiter, fmaxf(fabsf(left), fabsf(right)));
        left = limiter_clamp(left * gain);
        right = limiter_clamp(right * gain);
        dest[f * out->mNumberChannels] = left;
        if (out->mNumberChannels > 1) dest[f * out->mNumberChannels + 1] = right;
        outputPeak = fmaxf(outputPeak, fmaxf(fabsf(left), fabsf(right)));
    }
    for (int c = 0; c < SEIREN_MIXER_MAX_CHANNELS; ++c) m->previous[c] = targets[c];
    publish_peak(&m->outputPeak, outputPeak);
}

OSStatus seiren_mixer_io_proc(AudioObjectID device, const AudioTimeStamp *now,
    const AudioBufferList *input, const AudioTimeStamp *inputTime,
    AudioBufferList *output, const AudioTimeStamp *outputTime, void *clientData) {
    seiren_mixer_process(clientData, input, output);
    return noErr;
}

AudioDeviceIOProc seiren_mixer_proc(void) { return seiren_mixer_io_proc; }

uint64_t seiren_mixer_callbacks(const SeirenMixer *m) {
    return m ? atomic_load_explicit(&m->callbacks, memory_order_relaxed) : 0;
}
uint32_t seiren_mixer_input_buffers(const SeirenMixer *m) {
    return m ? atomic_load_explicit(&m->inputBuffers, memory_order_relaxed) : 0;
}
uint32_t seiren_mixer_output_buffers(const SeirenMixer *m) {
    return m ? atomic_load_explicit(&m->outputBuffers, memory_order_relaxed) : 0;
}
float seiren_mixer_input_peak(const SeirenMixer *m, int input) {
    return m && input >= 0 && input < SEIREN_MIXER_MAX_INPUTS
        ? atomic_load_explicit(&m->inputPeaks[input], memory_order_relaxed) : 0;
}
float seiren_mixer_channel_peak(const SeirenMixer *m, int channel) {
    return m && channel >= 0 && channel < SEIREN_MIXER_MAX_CHANNELS
        ? atomic_load_explicit(&m->channelPeaks[channel], memory_order_relaxed) : 0;
}
float seiren_mixer_output_peak(const SeirenMixer *m) {
    return m ? atomic_load_explicit(&m->outputPeak, memory_order_relaxed) : 0;
}
