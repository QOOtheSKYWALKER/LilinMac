// lilin_dsp.h — Lilin DSP core (current 5-stage engine) + Mac glue API.
// Same memory layout and core entry points as the Wasm module:
//   lilin_init(taps, oversample, sampleRate), lilin_reset_state(),
//   lilin_process_simd(len, expansionDepth, exciteAmount)
// Input/output buffers live at fixed offsets in lilin_memory()
// (128 frames per channel per block).
//
// The lilin_mac_* functions (lilin_glue_mac.c) are what the Swift side
// calls: parameter pinning (DC zeros / V3 decimation / W5=0.24), AGC
// modes (0=off true bypass, 1=standard, 2=leveling) and exciter amount.
// lilin_mac_set_agc_mode / lilin_mac_set_excite may be called from the
// main thread while audio runs; the change is picked up atomically at
// the next block boundary inside lilin_mac_process.
#ifndef LILIN_DSP_H
#define LILIN_DSP_H

#include <stdint.h>
#include <stddef.h>

/* DSP block size and the fixed input/output buffer offsets in
 * lilin_memory(). Single source of truth for the C core, the
 * Mac glue and the Swift side (this header is also the Swift
 * bridging header, and these plain integer macros import into
 * Swift as constants; v0.4.64, judgement item 5). The four
 * buffers are spaced LILIN_BLOCK_CHANNEL_BYTES apart
 * (128 frames * sizeof(float) = 512). */
#define LILIN_BLOCK_FRAMES        128
#define LILIN_BLOCK_CHANNEL_BYTES 512
#define LILIN_INPUT_L   8192
#define LILIN_INPUT_R   8704
#define LILIN_OUTPUT_L  9216
#define LILIN_OUTPUT_R  9728
#define LILIN_MEM_SIZE  (1024 * 1024)

uint8_t *lilin_memory(void);
void lilin_init(int32_t taps, int32_t oversample, float sampleRate);
void lilin_reset_state(void);
void lilin_process_simd(int32_t len, float expansionDepth, float exciteAmount);

// Parameter pins applied by the glue before lilin_init.
void sweep_setup(const float *zf, const float *W, float gs);
void deci_setup(int32_t len, float beta, float cutoff_ratio);

// Optional raw-bitstream capture (DoP output, v0.4.0). When a capture
// buffer is installed, every quantizer bit pair is appended to it as
// two bytes (L bit 0/1, R bit 0/1) in modulator order, and the
// decimation stage is skipped (its output is unused in DoP mode; the
// bitstream itself is unaffected). Pass NULL to disable capture; the
// PCM path is then exactly as before. capacityBits is per channel.
void lilin_set_bit_capture(uint8_t *buf, int32_t capacityBits);
int32_t lilin_bit_capture_count(void); // bits per channel captured

// Post-AGC input scale into the modulator (v0.4.1). Default 1.0,
// which is an exact float identity, so the PCM path is bit-identical
// to before. DoP mode sets 0.5: DSD's 0 dB reference is 50%
// modulation index, so a full-scale PCM signal must drive the
// modulator at half amplitude (density 0.75), not 100% (density
// pinned at 1.0, which overdrives the DAC's DSD path).
void lilin_set_input_scale(float scale);

// Unified core AGC (v0.4.55): modes 0=off, 1=standard, 2=leveling
// live in the core, shared with player/extension.
void lilin_set_agc_mode(int32_t mode);
void lilin_agc_reset(void);
void lilin_agc_guard(void);
void lilin_agc_set_sample_rate(float sr);
float lilin_agc_gain(void);

// Mac glue API (lilin_glue_mac.c). oversample is the OSR multiplier
// relative to the 44.1/48 kHz base family (64 / 128 / 256), exactly as
// in the player/extension; it is NOT the device sample rate.
void lilin_mac_init(int32_t oversample, float sampleRate);
void lilin_mac_reset_state(void);
void lilin_mac_process(int32_t len);
// DoP: process len input frames like lilin_mac_process (same AGC /
// exciter), but emit the raw 1-bit stream packed as DoP frames:
// interleaved stereo int32 samples whose top 24 bits are the DoP
// frame (marker byte alternating 0x05/0xFA, then 16 DSD bits MSB
// first). Returns the number of DoP frames written to out
// (len * actualOSR / 16; e.g. len=128 at 88.2 kHz in / OSR 64 gives
// 512 frames for the 352.8 kHz carrier). Level: the modulator
// input is scaled by 0.5 * 10^(volume_dB/20) so that at volume
// 0 dB full-scale PCM maps to 50% modulation index, the DSD 0 dB
// reference (v0.4.1; v0.4.0 used scale 1.0 and overdriven/weird
// sound was reported on a KA11).
int32_t lilin_mac_process_dop(int32_t len, int32_t *out, int32_t maxFrames);
// DoP volume (v0.4.3), -60..0 dB, default -20 dB. In DoP mode the
// device is hog-locked at unity volume, so level is set in the
// modulator domain (lower modulation index = quieter valid DSD).
// Main-thread safe (atomic store); changes are smoothed over
// ~75 ms in the audio path, and the first DoP block after
// lilin_mac_init starts exactly at the set value.
void lilin_mac_set_dop_volume_db(float db);
// DoP mute (v0.4.6): separate gain stage on top of the volume
// scale, ramped linearly to TRUE zero over ~75 ms (zero input =
// modulator idle pattern = exact DSD silence, markers continue,
// DAC keeps lock). v0.4.5 muted via the -60 dB volume floor,
// which was faintly audible. Main-thread safe (atomic store);
// the volume setting is untouched, so unmute returns to it.
void lilin_mac_set_dop_muted(int32_t muted);
// DoP idle (silence) frames continuing the marker alternation:
// DSD silence pattern 0x6969 in both channels. For prefill,
// underrun fill and stop ramps so the DAC keeps DSD lock.
int32_t lilin_mac_dop_idle(int32_t *out, int32_t frames);
// Force the next marker (0 = 0x05 next, 1 = 0xFA next). Used to keep
// marker alternation continuous across underrun/stop idle fills.
void lilin_mac_dop_set_marker_phase(int32_t nextIsFA);
void lilin_mac_set_agc_mode(int32_t mode);   // 0=off, 1=standard, 2=leveling
// PCM drive (v0.4.14, official): the PCM path permanently runs
// modulator input scale 0.5 (same drive as DoP at 0 dB) with
// post-decimation makeup x1.8 (net -0.92 dB). The legacy drive
// 1.0 let the AGC expansion push the modulator past full scale,
// engaging the state clamp constantly; its error pulses were the
// PCM click noise (offline measurement; records in the Lilin
// repository, not in this one). Drive 0.5 cuts that HF residue
// by ~29 dB and the user confirmed the noise gone, so the
// v0.4.13 A/B toggle was removed. PCM output is not
// bit-identical to the player/extension path (expected). DoP
// output is unaffected. Input samples are sanitized (non-finite
// -> 0) and recursive AGC/leveling state is guarded against
// non-finite latching (v0.4.14 insurance).
void lilin_mac_set_excite(float amount);     // 0 / 0.1 / 0.2
float lilin_mac_agc_gain(void);              // diagnostics; applied gain (linear)
// PCM safety gain (v0.4.8), applied AFTER decimation so it cannot
// disturb the modulator/AGC state. The Swift side starts every PCM
// pipeline (start, return from DoP, output-rate change restart)
// with a raised-cosine ramp from 0 to the target gain over about
// one second. If the device volume is stuck at maximum while a
// lower restore target is pending, the target is the compensation
// ratio (desired/current, normally desired/1.0); once the device
// volume settles, set_pcm_output_gain ramps it back to unity.
// At steady-state gain exactly 1.0 the multiplication is skipped,
// preserving exact steady-state gain. Main-thread safe.
void lilin_mac_begin_pcm_safety_ramp(float initialGain,
                                     float targetGain,
                                     float seconds);
void lilin_mac_set_pcm_output_gain(float gain, float seconds);

#endif
