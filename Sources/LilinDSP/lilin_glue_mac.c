// lilin_glue_mac.c — Mac glue for the current Lilin engine.
// Adapted from native/lilin_glue_ext5.c (Chrome extension v5), which
// carries the same pinning as lilin_glue_v10.c (player v10): NTF zeros
// at DC (zf=10/10/10 Hz), W with W5=0.24, gain scale 1.0, decimation
// deci_setup(4096, beta=12, cutoff 23500/22050). DSP source lilin_dsp.c
// is the unmodified 5-stage / hard-clamp engine (native/lilin_w5.c).
//
// AGC modes (set via lilin_mac_set_agc_mode):
//   0 = off       true bypass (steady-state gain exactly 1.0)
//   1 = standard  current AGC (expansionDepth 0.2; bit-identical to
//                 player v10 at excite 0.10 / oversample 128)
//   2 = leveling  compressor-style leveling law measured 2026-12-10
//                 (agc_curve_report.md): stereo-linked detector,
//                 level-up tau=1.5 s, level-down tau=4.0 s, peak
//                 tracker instant attack / release tau=2.0 s, target
//                 RMS -14 dBFS, correction 0.85, gain range
//                 -12..+8 dB (boost cap lowered from +12 dB in
//                 v0.3.3, variant B, same as extension v6; the
//                 pull-down side is unchanged), peak ceiling
//                 peak*gain <= 0.89, silence gate below -60 dBFS RMS
//                 (hold prior target; unity before first acquisition).
//
// Implementation without touching the DSP source (as in ext5):
//   - Standard mode calls lilin_process_simd directly.
//   - Off / leveling scale the input block here with a per-sample
//     smoothed gain (0.005 one-pole, same sequence as the DSP's own
//     applied-gain smoothing), then preset the DSP state so its
//     internal gain is exactly 1. The AGC in the DSP applies its gain
//     at the input, so glue-side input scaling is exactly where the
//     leveling gain belongs.
//   - Shadow copies of the standard AGC trackers are maintained from
//     the UNSCALED input while in off/leveling and written back on
//     entering standard. On any mode switch the applied gain
//     continues from its current value via the 0.005 smoothing
//     (no click step).
//
// Threading (Mac-specific): the setters may run on the main thread
// while lilin_mac_process runs on the audio thread. They only store
// to atomics; the mode transition itself is applied at the next
// block boundary inside lilin_mac_process, so all DSP state is only
// ever touched from the audio thread.
#include "lilin_dsp.h"
#include <stdint.h>
#include <string.h>
#include <math.h>
#include <stdatomic.h>

// State layout inside lilin_dsp.c (STATE_ADDR and slot offsets).
#define EXT_STATE_ADDR 16384
#define EXT_CURPEAK_OFF 128
#define EXT_LASTGAIN_OFF 144
#define EXT_CURRMS_OFF 176

#define AGC_OFF 0
#define AGC_STANDARD 1
#define AGC_LEVELING 2

// Leveling parameters (agc_curve_report.md, leveling v1).
#define LEV_TARGET_DB (-14.0)
#define LEV_CORRECTION 0.85
#define LEV_GAIN_MIN_DB (-12.0)
#define LEV_GAIN_MAX_DB 8.0
#define LEV_CEILING 0.89
#define LEV_TAU_ATTACK 1.5
#define LEV_TAU_RELEASE 4.0
#define LEV_TAU_PEAK_RELEASE 2.0
#define LEV_GATE_DB (-60.0)

static int g_mode = AGC_STANDARD;
static _Atomic int g_pending_mode = -1;      // -1 = none
static _Atomic uint32_t g_excite_bits = 0;   // float bits; set in init
// DoP volume (v0.4.3), dB in -60..0, float bits. Default -20 dB so
// DoP never starts at full level before the app sets the persisted
// value. The modulator input scale is 0.5 * 10^(dB/20): volume in
// the modulator domain (see lilin_mac_process_dop).
static _Atomic uint32_t g_dop_volume_db_bits = 0xC1A00000u; // -20.0f
// DoP mute (v0.4.6): a separate gain stage multiplying the volume
// scale, ramped linearly to TRUE zero. v0.4.5 muted by driving
// the volume to its -60 dB floor, which was faintly audible at
// listening volume; zero modulator input is exact DSD silence
// (idle pattern, 0.5 density) while markers keep flowing.
static _Atomic int g_dop_muted = 0;
// PCM drive (v0.4.14, official; v0.4.13 listening trial adopted):
// modulator input scale 0.5 (same drive as DoP at 0 dB) with
// post-decimation makeup x1.8 (net -0.92 dB), permanently. Offline
// measurement (native/decimation_click_report.md): at the legacy
// drive 1.0 the AGC expansion pushes the modulator input past
// full scale, the state clamp engages constantly and its error
// pulses are the click noise heard in PCM; drive 0.5 cuts the HF
// residue by ~29 dB on gated transients, and the user confirmed
// the click noise completely gone in listening (2026-12-12), so
// the v0.4.13 A/B toggle was removed. Makeup x2.0 was
// level-matched but peak stats were materially worse than legacy
// (gated_sine peak 1.011 -> 1.090, samples >1.0 32732 -> 53710
// counting both channels); x1.8 keeps gated peaks below 1.0 and
// improves in_long peaks (1.155 -> 1.075, >1.0 samples
// 355 -> 140). PCM output is therefore no longer bit-identical
// to player v10 (expected and documented); DoP is unchanged.
#define PCM_DRIVE_SCALE 0.5f
#define PCM_MAKEUP_GAIN 1.8f
static double g_dop_mute_gain = 1.0;     // ramped gain (audio thread)
static double g_dop_scale_current = 0.0; // smoothed scale (audio thread)
static int g_dop_scale_started = 0;      // snap to target on 1st block
static float g_sample_rate = 44100.0f;
static int g_started = 0;                    // any block processed yet
static int g_dop_next_is_fa = 0;             // DoP marker phase

// PCM safety output gain (v0.4.8). Commands are published by the
// main thread through a sequence counter; the audio thread consumes
// each command at a block boundary. A begin command carries an
// explicit initial gain (normally 0 at PCM start); a set command
// starts from the gain current at consumption. The ramp itself is
// raised-cosine (smoothstep) per sample after decimation.
static _Atomic uint32_t g_pcm_gain_command_seq = 0;
// Fail silent (v0.4.12): the gain defaults to 0, not unity, so
// no block can sound before the Swift side publishes a safety
// ramp into a verified volume state.
static _Atomic uint32_t g_pcm_gain_initial_bits = 0; // 0.0f
static _Atomic uint32_t g_pcm_gain_target_bits = 0;  // 0.0f
static _Atomic uint32_t g_pcm_gain_seconds_bits = 0;
static _Atomic int g_pcm_gain_use_initial = 0;
static _Atomic uint32_t g_pcm_gain_current_bits = 0; // 0.0f
static _Atomic int g_pcm_gain_ramp_active = 0;
static uint32_t g_pcm_gain_consumed_seq = 0;
static double g_pcm_gain_current = 0.0;
static double g_pcm_gain_start = 0.0;
static double g_pcm_gain_target = 0.0;
static int64_t g_pcm_gain_elapsed = 0;
static int64_t g_pcm_gain_total = 0;

// Glue applied gain (off glide / leveling), stereo-linked.
static double g_gain = 1.0;
// Leveling detector state.
static int g_lev_acquired = 0;
static double g_lev_level_db = 0.0;
static double g_lev_peak = 0.0;
static double g_lev_target = 1.0;
// Shadow standard-AGC trackers, maintained while not in standard.
static int g_shadow_valid = 0;
static float g_shadow_peak[2];
static float g_shadow_rms[2];

static float *state_f32(int off) {
    return (float *)(lilin_memory() + EXT_STATE_ADDR + off);
}

static void snapshot_shadow(void) {
    float *peak = state_f32(EXT_CURPEAK_OFF);
    float *rms = state_f32(EXT_CURRMS_OFF);
    g_shadow_peak[0] = peak[0]; g_shadow_peak[1] = peak[1];
    g_shadow_rms[0] = rms[0]; g_shadow_rms[1] = rms[1];
    g_shadow_valid = 1;
}

static void restore_shadow(void) {
    if (!g_shadow_valid) return;
    float *peak = state_f32(EXT_CURPEAK_OFF);
    float *rms = state_f32(EXT_CURRMS_OFF);
    peak[0] = g_shadow_peak[0]; peak[1] = g_shadow_peak[1];
    rms[0] = g_shadow_rms[0]; rms[1] = g_shadow_rms[1];
}

// Current applied gain, for click-free mode transitions.
static double current_applied_gain(void) {
    if (g_mode == AGC_STANDARD) {
        float *gain = state_f32(EXT_LASTGAIN_OFF);
        return 0.5 * ((double)gain[0] + (double)gain[1]);
    }
    return g_gain;
}

static void reset_glue_state(void) {
    g_shadow_valid = 0;
    g_lev_acquired = 0;
    g_lev_peak = 0.0;
    g_lev_target = 1.0;
    g_gain = 1.0;
    g_started = 0;
}

void lilin_mac_init(int32_t oversample, float sampleRate) {
    static const float zf[3] = {10.0f, 10.0f, 10.0f};
    static const float W[7] = {0.90f, 0.75f, 0.25f, 0.18f, 0.24f, 0.07f, 0.05f};
    sweep_setup(zf, W, 1.0f);
    deci_setup(4096, 12.0f, 23500.0f / 22050.0f);
    lilin_init(128, oversample, sampleRate);
    if (sampleRate > 0.0f) g_sample_rate = sampleRate;
    atomic_store(&g_pending_mode, -1);
    lilin_mac_set_excite(0.10f);
    g_dop_next_is_fa = 0;
    // First DoP block after init snaps to the set volume (no ramp
    // down from full level on entry). The volume value itself is
    // NOT reset here; it persists across pipeline restarts.
    g_dop_scale_started = 0;
    // A recreated PCM core starts SILENT (v0.4.12) until the
    // Swift side publishes the safety ramp for this pipeline
    // (it does so before the output unit starts, into a
    // verified volume state). Ignore commands left over from
    // a previous core instance.
    g_pcm_gain_consumed_seq = atomic_load(&g_pcm_gain_command_seq);
    g_pcm_gain_current = 0.0;
    g_pcm_gain_start = 0.0;
    g_pcm_gain_target = 0.0;
    g_pcm_gain_elapsed = 0;
    g_pcm_gain_total = 0;
    atomic_store(&g_pcm_gain_current_bits, 0);
    atomic_store(&g_pcm_gain_ramp_active, 0);
    reset_glue_state();
}

void lilin_mac_reset_state(void) {
    lilin_reset_state();
    reset_glue_state();
}

// Main-thread setters: atomic stores only.
void lilin_mac_set_agc_mode(int32_t mode) {
    if (mode < AGC_OFF) mode = AGC_OFF;
    if (mode > AGC_LEVELING) mode = AGC_LEVELING;
    atomic_store(&g_pending_mode, (int)mode);
}

void lilin_mac_set_excite(float amount) {
    if (!isfinite(amount)) amount = 0.10f;
    uint32_t bits;
    memcpy(&bits, &amount, sizeof(bits));
    atomic_store(&g_excite_bits, bits);
}

static float current_excite(void) {
    uint32_t bits = atomic_load(&g_excite_bits);
    float amount;
    memcpy(&amount, &bits, sizeof(amount));
    return amount;
}

// DoP volume setter (main thread, atomic store only). Clamped to
// -60..0 dB; 0 dB is the DSD reference level (50% modulation).
void lilin_mac_set_dop_volume_db(float db) {
    if (!isfinite(db)) db = -20.0f;
    if (db > 0.0f) db = 0.0f;
    if (db < -60.0f) db = -60.0f;
    uint32_t bits;
    memcpy(&bits, &db, sizeof(bits));
    atomic_store(&g_dop_volume_db_bits, bits);
}

static float current_dop_volume_db(void) {
    uint32_t bits = atomic_load(&g_dop_volume_db_bits);
    float db;
    memcpy(&db, &bits, sizeof(db));
    return db;
}

// DoP mute setter (main thread, atomic store only). The mute gain
// ramps to 0 / back to 1 over ~75 ms in lilin_mac_process_dop, on
// top of whatever the volume scale is, so the volume setting is
// untouched by muting (slider moves while muted just change the
// level unmute returns to).
void lilin_mac_set_dop_muted(int32_t muted) {
    atomic_store(&g_dop_muted, muted ? 1 : 0);
}

// Diagnostics: current applied gain (linear). Read-only; safe to call
// for logging, values may be one block stale while audio runs.
float lilin_mac_agc_gain(void) {
    return (float)current_applied_gain();
}

static float clamp_pcm_gain(float gain) {
    if (!(gain >= 0.0f)) return 0.0f; // also catches NaN
    if (gain > 1.0f) return 1.0f;
    return gain;
}

static void publish_pcm_gain_command(float initialGain,
                                     float targetGain,
                                     float seconds,
                                     int useInitial) {
    float initial = clamp_pcm_gain(initialGain);
    float target = clamp_pcm_gain(targetGain);
    float duration = seconds;
    if (!(duration >= 0.0f)) duration = 0.0f;
    if (duration > 10.0f) duration = 10.0f;
    uint32_t initialBits, targetBits, secondsBits;
    memcpy(&initialBits, &initial, sizeof(initialBits));
    memcpy(&targetBits, &target, sizeof(targetBits));
    memcpy(&secondsBits, &duration, sizeof(secondsBits));
    atomic_store(&g_pcm_gain_initial_bits, initialBits);
    atomic_store(&g_pcm_gain_target_bits, targetBits);
    atomic_store(&g_pcm_gain_seconds_bits, secondsBits);
    atomic_store(&g_pcm_gain_use_initial, useInitial ? 1 : 0);
    atomic_fetch_add_explicit(&g_pcm_gain_command_seq, 1,
                              memory_order_release);
}

// Begin a PCM safety ramp from an explicit initial gain. The Swift
// side uses initial=0 on every PCM start / DoP return / output-rate
// restart, with target=1 normally or the compensation ratio while
// the device volume is stuck at maximum.
void lilin_mac_begin_pcm_safety_ramp(float initialGain,
                                     float targetGain,
                                     float seconds) {
    publish_pcm_gain_command(initialGain, targetGain, seconds, 1);
}

// Move the PCM safety gain from wherever it currently is. Used to
// release compensation to unity once the device volume settles.
void lilin_mac_set_pcm_output_gain(float gain, float seconds) {
    publish_pcm_gain_command(1.0f, gain, seconds, 0);
}

float lilin_mac_pcm_output_gain(void) {
    uint32_t bits = atomic_load(&g_pcm_gain_current_bits);
    float gain;
    memcpy(&gain, &bits, sizeof(gain));
    return gain;
}

int32_t lilin_mac_pcm_safety_ramp_active(void) {
    return atomic_load(&g_pcm_gain_ramp_active) ? 1 : 0;
}

static void consume_pcm_gain_command(void) {
    uint32_t seq = atomic_load_explicit(&g_pcm_gain_command_seq,
                                        memory_order_acquire);
    if (seq == g_pcm_gain_consumed_seq) return;
    uint32_t initialBits = atomic_load(&g_pcm_gain_initial_bits);
    uint32_t targetBits = atomic_load(&g_pcm_gain_target_bits);
    uint32_t secondsBits = atomic_load(&g_pcm_gain_seconds_bits);
    int useInitial = atomic_load(&g_pcm_gain_use_initial);
    // If another command was published while reading, take the
    // newest complete set rather than mixing fields.
    uint32_t seq2 = atomic_load_explicit(&g_pcm_gain_command_seq,
                                         memory_order_acquire);
    if (seq2 != seq) {
        seq = seq2;
        initialBits = atomic_load(&g_pcm_gain_initial_bits);
        targetBits = atomic_load(&g_pcm_gain_target_bits);
        secondsBits = atomic_load(&g_pcm_gain_seconds_bits);
        useInitial = atomic_load(&g_pcm_gain_use_initial);
    }
    float initial, target, seconds;
    memcpy(&initial, &initialBits, sizeof(initial));
    memcpy(&target, &targetBits, sizeof(target));
    memcpy(&seconds, &secondsBits, sizeof(seconds));
    g_pcm_gain_consumed_seq = seq;
    g_pcm_gain_start = useInitial
        ? (double)clamp_pcm_gain(initial)
        : g_pcm_gain_current;
    g_pcm_gain_current = g_pcm_gain_start;
    g_pcm_gain_target = (double)clamp_pcm_gain(target);
    g_pcm_gain_elapsed = 0;
    g_pcm_gain_total = (int64_t)((double)seconds *
                                 (double)g_sample_rate + 0.5);
    if (g_pcm_gain_total <= 0 ||
        g_pcm_gain_start == g_pcm_gain_target) {
        g_pcm_gain_current = g_pcm_gain_target;
        g_pcm_gain_total = 0;
        atomic_store(&g_pcm_gain_ramp_active, 0);
    } else {
        atomic_store(&g_pcm_gain_ramp_active, 1);
    }
}

static void apply_pcm_safety_gain(int32_t len) {
    consume_pcm_gain_command();
    if (g_pcm_gain_total <= 0 && g_pcm_gain_current == 1.0) {
        uint32_t bits = 0x3F800000u;
        atomic_store(&g_pcm_gain_current_bits, bits);
        return; // exact bypass: steady-state bit-identity
    }
    float *outL = (float *)(lilin_memory() + LILIN_OUTPUT_L);
    float *outR = (float *)(lilin_memory() + LILIN_OUTPUT_R);
    for (int32_t i = 0; i < len; i++) {
        if (g_pcm_gain_total > 0) {
            g_pcm_gain_elapsed++;
            double t = (double)g_pcm_gain_elapsed /
                       (double)g_pcm_gain_total;
            if (t >= 1.0) {
                t = 1.0;
                g_pcm_gain_current = g_pcm_gain_target;
                g_pcm_gain_total = 0;
                atomic_store(&g_pcm_gain_ramp_active, 0);
            } else {
                double smooth = t * t * (3.0 - 2.0 * t);
                g_pcm_gain_current = g_pcm_gain_start +
                    (g_pcm_gain_target - g_pcm_gain_start) * smooth;
            }
        }
        float gain = (float)g_pcm_gain_current;
        outL[i] *= gain;
        outR[i] *= gain;
    }
    float current = (float)g_pcm_gain_current;
    uint32_t bits;
    memcpy(&bits, &current, sizeof(bits));
    atomic_store(&g_pcm_gain_current_bits, bits);
}

// Apply a pending mode change (audio thread, block boundary).
static void apply_pending_mode(void) {
    int mode = atomic_exchange(&g_pending_mode, -1);
    if (mode < 0 || mode == g_mode) return;
    if (!g_started) {
        // No audio yet: switch directly, no gain to glide from.
        g_mode = mode;
        g_gain = 1.0;
        return;
    }
    double applied = current_applied_gain();
    if (g_mode == AGC_STANDARD) snapshot_shadow();
    if (mode == AGC_STANDARD) {
        restore_shadow();
        float *gain = state_f32(EXT_LASTGAIN_OFF);
        gain[0] = (float)applied; gain[1] = (float)applied;
        gain[2] = 0.0f; gain[3] = 0.0f;
    } else {
        // Continue the applied gain from where it is; the 0.005
        // smoothing glides it to the new mode's target.
        g_gain = applied;
    }
    g_mode = mode;
}


// --- NaN/Inf hardening (v0.4.14) ---
// Insurance found by the dropout probe
// (native/lowdrive_dropout_report.md): 128 NaN/Inf input samples
// poisoned the AGC gain state permanently (output latched at
// full-scale DC, never recovering). Real tap audio should never
// contain non-finite samples, but the cost of guarding is nil:
// finite samples pass through untouched (bit-identical), and any
// recursive state that somehow becomes non-finite is reset to
// its power-on value instead of latching.
static float sanitize_sample(float x) {
    return isfinite(x) ? x : 0.0f;
}

// Zero non-finite input samples in place (both channels).
static void sanitize_input(int32_t len) {
    float *inL = (float *)(lilin_memory() + LILIN_INPUT_L);
    float *inR = (float *)(lilin_memory() + LILIN_INPUT_R);
    for (int32_t i = 0; i < len; i++) {
        inL[i] = sanitize_sample(inL[i]);
        inR[i] = sanitize_sample(inR[i]);
    }
}

// Reset any non-finite recursive state to its power-on value:
// the DSP's standard-AGC trackers (curPeak / lastGain / curRMS,
// lanes 0/1; reset state is all-zero, see lilin_reset_state),
// the shadow trackers, the glue applied gain and the leveling
// detector. Runs once per block; finite state is untouched.
static void guard_recursive_state(void) {
    float *peak = state_f32(EXT_CURPEAK_OFF);
    float *gain = state_f32(EXT_LASTGAIN_OFF);
    float *rms = state_f32(EXT_CURRMS_OFF);
    for (int c = 0; c < 2; c++) {
        if (!isfinite(peak[c])) peak[c] = 0.0f;
        if (!isfinite(gain[c])) gain[c] = 0.0f;
        if (!isfinite(rms[c])) rms[c] = 0.0f;
        if (!isfinite(g_shadow_peak[c])) g_shadow_peak[c] = 0.0f;
        if (!isfinite(g_shadow_rms[c])) g_shadow_rms[c] = 0.0f;
    }
    if (!isfinite(g_gain)) g_gain = 1.0;
    if (!isfinite(g_lev_level_db) || !isfinite(g_lev_peak) ||
        !isfinite(g_lev_target)) {
        g_lev_acquired = 0;
        g_lev_level_db = 0.0;
        g_lev_peak = 0.0;
        g_lev_target = 1.0;
    }
}

static void process_internal(int32_t len) {
    sanitize_input(len);
    guard_recursive_state();
    apply_pending_mode();
    g_started = 1;
    float exciteAmount = current_excite();
    if (g_mode == AGC_STANDARD) {
        lilin_process_simd(len, 0.2f, exciteAmount);
        return;
    }

    float *inL = (float *)(lilin_memory() + LILIN_INPUT_L);
    float *inR = (float *)(lilin_memory() + LILIN_INPUT_R);

    // Block statistics from the UNSCALED input.
    double accL = 0.0, accR = 0.0;
    float peakL = 0.0f, peakR = 0.0f;
    for (int32_t i = 0; i < len; i++) {
        float l = inL[i], r = inR[i];
        accL += (double)l * (double)l;
        accR += (double)r * (double)r;
        float al = fabsf(l), ar = fabsf(r);
        if (al > peakL) peakL = al;
        if (ar > peakR) peakR = ar;
    }
    float blockPeak[2] = {peakL, peakR};
    float blockRms[2] = {
        (float)sqrt(accL / (double)len),
        (float)sqrt(accR / (double)len)
    };

    // Maintain shadow standard trackers (exact DSP update rules).
    if (!g_shadow_valid) snapshot_shadow();
    for (int c = 0; c < 2; c++) {
        float prel = g_shadow_peak[c] +
            (blockPeak[c] - g_shadow_peak[c]) * 0.0001f;
        g_shadow_peak[c] = blockPeak[c] > prel ? blockPeak[c] : prel;
        float rrel = g_shadow_rms[c] +
            (blockRms[c] - g_shadow_rms[c]) * 0.00005f;
        g_shadow_rms[c] = blockRms[c] > rrel ? blockRms[c] : rrel;
    }

    // Target gain for this block.
    double target;
    if (g_mode == AGC_OFF) {
        target = 1.0;
    } else {
        // Stereo-linked leveling detector (harness law, verbatim).
        double linkedRms = sqrt((accL + accR) / (2.0 * (double)len));
        double linkedPeak = peakL > peakR ? (double)peakL : (double)peakR;
        double levelDb = 20.0 * log10(linkedRms > 1e-30 ? linkedRms : 1e-30);
        if (levelDb >= LEV_GATE_DB) {
            double dt = (double)len / (double)g_sample_rate;
            if (!g_lev_acquired) {
                g_lev_level_db = levelDb;
                g_lev_acquired = 1;
            } else {
                double tau = levelDb > g_lev_level_db
                    ? LEV_TAU_ATTACK : LEV_TAU_RELEASE;
                double alpha = 1.0 - exp(-dt / tau);
                g_lev_level_db += (levelDb - g_lev_level_db) * alpha;
            }
            if (linkedPeak >= g_lev_peak) {
                g_lev_peak = linkedPeak;
            } else {
                double alpha = 1.0 - exp(-dt / LEV_TAU_PEAK_RELEASE);
                g_lev_peak += (linkedPeak - g_lev_peak) * alpha;
            }
            double gainDb = LEV_CORRECTION * (LEV_TARGET_DB - g_lev_level_db);
            if (gainDb > LEV_GAIN_MAX_DB) gainDb = LEV_GAIN_MAX_DB;
            if (gainDb < LEV_GAIN_MIN_DB) gainDb = LEV_GAIN_MIN_DB;
            double peakRef = g_lev_peak > 1e-30 ? g_lev_peak : 1e-30;
            double ceilingDb = 20.0 * log10(LEV_CEILING / peakRef);
            if (ceilingDb < gainDb) gainDb = ceilingDb;
            g_lev_target = pow(10.0, gainDb / 20.0);
        }
        // Below the silence gate: hold prior target (unity pre-acquire).
        target = g_lev_target;
    }

    // Per-sample smoothed input scaling (0.005 one-pole, same
    // sequence as the DSP's applied-gain smoothing). In off mode,
    // once the glide reaches unity, scaling stops entirely and the
    // bypass is exact.
    if (!(g_mode == AGC_OFF && g_gain == 1.0)) {
        for (int32_t i = 0; i < len; i++) {
            g_gain += (target - g_gain) * 0.005;
            float g = (float)g_gain;
            inL[i] *= g;
            inR[i] *= g;
        }
        if (g_mode == AGC_OFF && fabs(g_gain - 1.0) < 1e-6) g_gain = 1.0;
    }

    // Preset DSP state so its internal gain is exactly 1.
    float *rms = state_f32(EXT_CURRMS_OFF);
    float *gain = state_f32(EXT_LASTGAIN_OFF);
    rms[0] = 10.0f; rms[1] = 10.0f; rms[2] = 0.0f; rms[3] = 0.0f;
    gain[0] = 1.0f; gain[1] = 1.0f; gain[2] = 0.0f; gain[3] = 0.0f;
    lilin_process_simd(len, 0.0f, exciteAmount);
}

void lilin_mac_process(int32_t len) {
    // Permanent PCM drive 0.5 + makeup x1.8 (v0.4.14; see the
    // PCM_DRIVE_SCALE comment above). The makeup is a constant
    // per-sample multiply (the v0.4.13 toggle ramp evaluated
    // pow(1.8, t) per sample; that cost is gone).
    lilin_set_input_scale(PCM_DRIVE_SCALE);
    process_internal(len);
    lilin_set_input_scale(1.0f);
    float *outL = (float *)(lilin_memory() + LILIN_OUTPUT_L);
    float *outR = (float *)(lilin_memory() + LILIN_OUTPUT_R);
    for (int32_t i = 0; i < len; i++) {
        outL[i] *= PCM_MAKEUP_GAIN;
        outR[i] *= PCM_MAKEUP_GAIN;
    }
    apply_pcm_safety_gain(len);
}

// --- DoP (DSD over PCM) output, v0.4.0 ---
// The modulator runs exactly as in PCM mode (same AGC / exciter /
// interpolation / 5-stage loop); instead of decimating, the raw
// quantizer bits are captured and packed into DoP frames: 24-bit
// samples at carrier rate = DSD rate / 16, top byte = marker
// alternating 0x05 / 0xFA per frame, low 16 bits = 16 consecutive
// DSD bits, MSB first (first modulator bit is the MSB). Stereo
// frames are interleaved L/R with markers in phase. Samples are
// returned as int32 with the 24-bit frame in the top bits
// (frame << 8), ready for an int32 device format; the float32
// representation (sample / 2^31) is also exact.
// Level (v0.4.1): modulator input scaled by 0.5 (-6.02 dB),
// applied post-AGC inside the DSP core (lilin_set_input_scale), so
// AGC/exciter character is unchanged and full-scale PCM maps to
// 50% modulation index — the DSD 0 dB reference (SACD maximum is
// ~71% modulation). v0.4.0 used scale 1.0 (100% modulation at
// full scale, density pinned) and the user reported weird/
// overdriven sound on a FiiO KA11 despite correct DoP lock.
// Volume (v0.4.3): in DoP mode the device is hog-locked at unity
// volume for bit-perfect delivery, so neither system volume nor
// Audio MIDI Setup can change the level. Scaling after packing
// would destroy the markers/bits. Volume is therefore done in
// the modulator domain: scale = 0.5 * 10^(volume_dB/20), i.e. a
// lower modulation index is simply quieter valid DSD. The scale
// is smoothed with a ~75 ms one-pole per block so slider drags
// do not click or zipper; the first block after init snaps to
// the set value so entry never blasts at full level.
// Mute (v0.4.6) is a separate gain multiplying that scale,
// ramped LINEARLY to true zero over ~75 ms (a one-pole would
// only approach zero asymptotically, and the -60 dB volume
// floor used in v0.4.5 was faintly audible). Zero input gives
// the modulator idle pattern (0.5 density = DSD silence) with
// markers continuing, so the DAC keeps DSD lock (LED green).
#define DOP_MAX_BITS 32768 // len 128 * OSR 256 worst case
static uint8_t g_dop_bits[DOP_MAX_BITS * 2];

static int32_t dop_pack(int32_t *out, int32_t frames,
                        const uint8_t *bits) {
    for (int32_t f = 0; f < frames; f++) {
        uint32_t marker = g_dop_next_is_fa ? 0xFAu : 0x05u;
        g_dop_next_is_fa ^= 1;
        for (int ch = 0; ch < 2; ch++) {
            uint32_t b16 = 0;
            if (bits) {
                for (int b = 0; b < 16; b++) {
                    b16 = (b16 << 1) |
                          (uint32_t)bits[(f * 16 + b) * 2 + ch];
                }
            } else {
                b16 = 0x6969u; // DSD silence pattern (idle)
            }
            uint32_t frame24 = (marker << 16) | b16;
            out[f * 2 + ch] = (int32_t)(frame24 << 8);
        }
    }
    return frames;
}

int32_t lilin_mac_process_dop(int32_t len, int32_t *out,
                              int32_t maxFrames) {
    // Modulator-domain volume: 0 dB -> scale 0.5 (DSD reference,
    // 50% modulation); -60 dB -> scale 0.0005.
    double target = 0.5 * pow(10.0,
        (double)current_dop_volume_db() / 20.0);
    double muteTarget = atomic_load(&g_dop_muted) ? 0.0 : 1.0;
    if (!g_dop_scale_started) {
        g_dop_scale_current = target;
        g_dop_mute_gain = muteTarget;
        g_dop_scale_started = 1;
    } else {
        double dt = (double)len / (double)g_sample_rate;
        double alpha = 1.0 - exp(-dt / 0.075); // ~75 ms smoothing
        g_dop_scale_current += (target - g_dop_scale_current) * alpha;
        if (fabs(target - g_dop_scale_current) < 1e-7)
            g_dop_scale_current = target;
        // Mute gain: linear ramp reaching exactly 0 (or 1) in
        // ~75 ms, click-free and truly silent when muted.
        double step = dt / 0.075;
        if (g_dop_mute_gain < muteTarget) {
            g_dop_mute_gain += step;
            if (g_dop_mute_gain > muteTarget)
                g_dop_mute_gain = muteTarget;
        } else if (g_dop_mute_gain > muteTarget) {
            g_dop_mute_gain -= step;
            if (g_dop_mute_gain < muteTarget)
                g_dop_mute_gain = muteTarget;
        }
    }
    lilin_set_bit_capture(g_dop_bits, DOP_MAX_BITS);
    lilin_set_input_scale(
        (float)(g_dop_scale_current * g_dop_mute_gain));
    process_internal(len);
    lilin_set_input_scale(1.0f);
    int32_t bits = lilin_bit_capture_count();
    lilin_set_bit_capture(NULL, 0);
    int32_t frames = bits / 16;
    if (frames > maxFrames) frames = maxFrames;
    if (frames < 0) frames = 0;
    return dop_pack(out, frames, g_dop_bits);
}

int32_t lilin_mac_dop_idle(int32_t *out, int32_t frames) {
    if (frames < 0) frames = 0;
    return dop_pack(out, frames, NULL);
}

void lilin_mac_dop_set_marker_phase(int32_t nextIsFA) {
    g_dop_next_is_fa = nextIsFA ? 1 : 0;
}
