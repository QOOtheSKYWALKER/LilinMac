// lilin_dsp.c (LilinMac) — current Lilin engine, copied verbatim from
// native/lilin_w5.c (player v10 / extension v5 engine) except this header:
// 5-stage delta-sigma loop (stages 6-7 removed after the loop audit showed
// them functionally inert), hard state clamp +-10, 1-bit quantizer,
// W5=0.24, cascade interpolation (x8 then x(OSR/8)), V3 decimation.
// Parameter pinning (DC NTF zeros, decimation 4096/beta12/23.5k, W array)
// lives in lilin_glue_mac.c, mirroring lilin_glue_v10.c / lilin_glue_ext5.c.
// The i6/i7 state slots remain (zero) so the memory layout is unchanged.
// lilin_dsp.c — C port of processor.ts (AssemblyScript / Wasm SIMD)
// Porting rules: f32 arithmetic kept in float, f64 steps (Math.pow/sin/sqrt)
// kept in double, expression association preserved from the original.
// Build with -ffp-contract=off so mul+add is not fused into FMA
// (the Wasm module has separate mul/add; FMA would change the numbers).
#include "lilin_dsp.h"
#include <string.h>
#include <math.h>

typedef float f32x4 __attribute__((vector_size(16)));

typedef double f64x2 __attribute__((vector_size(16)));
static f64x2 ld_d128(const double *p) { f64x2 v; memcpy(&v, p, 16); return v; }
static double dlane(f64x2 v, int i) { return ((double *)&v)[i]; }
static f64x2 dzero2(void) { return (f64x2){0.0, 0.0}; }

#define DECI1_MEM_SIZE (1024 * 1024)
static uint8_t g_mem[DECI1_MEM_SIZE];
uint8_t *lilin_memory(void) { return g_mem; }

static float ld_f32(size_t addr) { float v; memcpy(&v, g_mem + addr, 4); return v; }
static void st_f32(size_t addr, float v) { memcpy(g_mem + addr, &v, 4); }
static int32_t ld_i32(size_t addr) { int32_t v; memcpy(&v, g_mem + addr, 4); return v; }
static void st_i32(size_t addr, int32_t v) { memcpy(g_mem + addr, &v, 4); }
static f32x4 ld_128(size_t addr) { f32x4 v; memcpy(&v, g_mem + addr, 16); return v; }
static void st_128(size_t addr, f32x4 v) { memcpy(g_mem + addr, &v, 16); }

static f32x4 splat(float x) { return (f32x4){x, x, x, x}; }
static float lane(f32x4 v, int i) { return ((float *)&v)[i]; }
// Lane-wise helpers with exact Wasm f32x4 semantics.
// (Apple Clang has no __builtin_elementwise_*, so these are portable C.)
// Wasm max/min: NaN propagates; max(-0,+0)=+0, min(-0,+0)=-0.
static float fmax_wasm(float a, float b) {
    if (isnan(a)) return a;
    if (isnan(b)) return b;
    if (a > b) return a;
    if (b > a) return b;
    if (a == 0.0f) return signbit(a) ? b : a; // differing zeros -> +0
    return a;
}
static float fmin_wasm(float a, float b) {
    if (isnan(a)) return a;
    if (isnan(b)) return b;
    if (a < b) return a;
    if (b < a) return b;
    if (a == 0.0f) return signbit(a) ? a : b; // differing zeros -> -0
    return a;
}
static f32x4 vabs4(f32x4 v) {
    return (f32x4){fabsf(lane(v,0)), fabsf(lane(v,1)), fabsf(lane(v,2)), fabsf(lane(v,3))};
}
static f32x4 vmax4(f32x4 a, f32x4 b) {
    return (f32x4){fmax_wasm(lane(a,0),lane(b,0)), fmax_wasm(lane(a,1),lane(b,1)),
                   fmax_wasm(lane(a,2),lane(b,2)), fmax_wasm(lane(a,3),lane(b,3))};
}
static f32x4 vmin4(f32x4 a, f32x4 b) {
    return (f32x4){fmin_wasm(lane(a,0),lane(b,0)), fmin_wasm(lane(a,1),lane(b,1)),
                   fmin_wasm(lane(a,2),lane(b,2)), fmin_wasm(lane(a,3),lane(b,3))};
}
static f32x4 vsqrt4(f32x4 v) {
    return (f32x4){sqrtf(lane(v,0)), sqrtf(lane(v,1)), sqrtf(lane(v,2)), sqrtf(lane(v,3))};
}

// --- constants (processor.ts top) ---
static f32x4 W1, W2, W3, W4, W5, W6, W7;
static f32x4 G1, G2, G3, G4, G5, G6, G7;
static int g_const_ready = 0;
float sw_zf[3] = {8000.0f, 16000.0f, 24000.0f};
float sw_W[7] = {0.90f, 0.75f, 0.25f, 0.18f, 0.24f, 0.07f, 0.05f};
float sw_gs = 1.0f;
void sweep_setup(const float *zf, const float *W, float gs) {
    for (int i = 0; i < 3; i++) sw_zf[i] = zf[i];
    for (int i = 0; i < 7; i++) sw_W[i] = W[i];
    sw_gs = gs;
}
static void init_consts(void) {
    if (g_const_ready) return;
    W1 = splat(sw_W[0]); W2 = splat(sw_W[1]); W3 = splat(sw_W[2]);
    W4 = splat(sw_W[3]); W5 = splat(sw_W[4]); W6 = splat(sw_W[5]); W7 = splat(sw_W[6]);
    G1 = splat(1.20f * sw_gs);
    G2 = G1 * splat(0.80f);
    G3 = G2 * splat(0.60f);
    G4 = G3 * splat(0.40f);
    G5 = G4 * splat(0.20f);
    G6 = G5 * splat(0.15f);
    G7 = G6 * splat(0.10f);
    g_const_ready = 1;
}

static int32_t g_taps, g_tapsMask, g_oversample;
static float g_hpCoeff;
static f32x4 i1, i2, i3, i4, i5, i6, i7, fb;
static f32x4 b1, b2, b3, v_hpState;

#define STATE_ADDR 16384
static size_t HIST_L, HIST_R, FB_BUF_L, FB_BUF_R, DECI_PTR, SINC_PTR;
static int32_t g_deci_len = 4096;
static float g_deci_beta = 10.0f;
static float g_deci_cutoff = 23000.0f / 22050.0f;
void deci_setup(int32_t len, float beta, float cutoff_ratio) {
    g_deci_len = len; g_deci_beta = beta; g_deci_cutoff = cutoff_ratio;
}
#define DECI_LEN g_deci_len
static size_t DECI2_PTR, BITH_L, BITH_R;
static int32_t g_bitPos = 0;
// --- cascade interpolation state ---
static size_t SINC1_PTR, SINC2_PTR, SHIST_L, SHIST_R;
#define SHIST_LEN 256
#define SHIST_MASK (SHIST_LEN - 1)
static int32_t g_os1 = 8;   // stage-1 factor (always 8 in scope)
static int32_t g_os2 = 16;  // stage-2 factor = g_oversample / 8
static int32_t g_N2 = 112;  // stage-2 prototype length (final-rate taps)
static int32_t g_taps2 = 7; // stage-2 taps per phase = g_N2 / g_os2
static int32_t g_sPos = 0;  // stage-2 history write position
// Raw-bitstream capture for DoP output (v0.4.0); see lilin_dsp.h.
// Inert (NULL) on the PCM path.
static uint8_t *g_bit_capture = NULL;
static int32_t g_bit_capture_cap = 0;
static int32_t g_bit_capture_count = 0;
void lilin_set_bit_capture(uint8_t *buf, int32_t capacityBits) {
    g_bit_capture = buf;
    g_bit_capture_cap = capacityBits;
    g_bit_capture_count = 0;
}
int32_t lilin_bit_capture_count(void) { return g_bit_capture_count; }
// Post-AGC modulator input scale (v0.4.1, DoP level). 1.0 = exact
// identity on the PCM path; DoP sets 0.5 (see lilin_dsp.h).
static float g_input_scale = 1.0f;
void lilin_set_input_scale(float scale) { g_input_scale = scale; }

static void push_bit(float bl, float br, int32_t *w) {
    if (g_bit_capture && g_bit_capture_count < g_bit_capture_cap) {
        g_bit_capture[g_bit_capture_count * 2] = bl > 0.0f ? 1 : 0;
        g_bit_capture[g_bit_capture_count * 2 + 1] = br > 0.0f ? 1 : 0;
        g_bit_capture_count++;
    }
    st_f32(BITH_L + (size_t)(*w) * 4, bl);
    st_f32(BITH_L + (size_t)(*w + DECI_LEN) * 4, bl);
    st_f32(BITH_R + (size_t)(*w) * 4, br);
    st_f32(BITH_R + (size_t)(*w + DECI_LEN) * 4, br);
    *w = *w + 1; if (*w >= g_deci_len) *w = 0;
}
static size_t align16(size_t a) { return (a + 15) & ~(size_t)15; }

// --- tables (Kaiser / Bessel, same formulas as the original) ---
static float besselI0(float x) {
    float sum = 1.0f, term = 1.0f;
    float x_2 = x / 2.0f;
    float x_2_sq = x_2 * x_2;
    for (int k = 1; k <= 20; k++) {
        term *= x_2_sq / (float)(k * k);
        sum += term;
        if (term < 1e-6) break;
    }
    return sum;
}
static float kaiserWindow(int32_t i, int32_t N, float beta) {
    float n_f = (float)(N - 1);
    float x = (2.0f * (float)i) / n_f - 1.0f;
    float x2 = x * x;
    float arg = beta * (float)sqrt((double)(1.0f - (x2 > 1.0f ? 1.0f : x2)));
    return besselI0(arg) / besselI0(beta);
}
static void generateStage1Table(void) {
    // Stage 1 (x8): identical design to the v4 single-stage table, but at
    // the x8 rate: span g_taps base samples = g_taps*8 taps, continuous
    // Kaiser beta=8, cutoff at base Nyquist.
    const float cutoff = 1.0f;
    float center = (float)(g_taps - 1) / 2.0f;
    for (int32_t tap = 0; tap < g_taps; tap++) {
        for (int32_t phase = 0; phase < g_os1; phase++) {
            float xf = ((float)tap - center + (float)phase / (float)g_os1) * cutoff;
            float pix = (float)M_PI * xf;
            float window = kaiserWindow(tap * g_os1 + phase, g_taps * g_os1, 8.0f);
            float val;
            if (xf == 0.0f) {
                val = cutoff * window;
            } else {
                val = cutoff * ((float)sin((double)pix) / pix) * window;
            }
            st_f32(SINC1_PTR + (size_t)(tap * g_os1 + phase) * 4, val);
        }
    }
}
static void generateStage2Table(void) {
    // Stage 2 (x g_os2, input = stage-1 rate): prototype of g_N2 taps at
    // the final rate, cutoff at the stage-1 Nyquist (mid-transition
    // between the ~24kHz passband edge and the first image edge at
    // stage1Rate-24kHz), continuous Kaiser beta=8.
    float center = (float)(g_N2 - 1) / 2.0f;
    for (int32_t tap = 0; tap < g_taps2; tap++) {
        for (int32_t phase = 0; phase < g_os2; phase++) {
            int32_t m = tap * g_os2 + phase;
            float xf = ((float)m - center) / (float)g_os2;
            float pix = (float)M_PI * xf;
            float val;
            if (xf == 0.0f) {
                val = 1.0f;
            } else {
                val = (float)sin((double)pix) / pix;
            }
            val *= kaiserWindow(m, g_N2, 8.0f);
            st_f32(SINC2_PTR + (size_t)m * 4, val);
        }
    }
}
static void generateDecimationTable(void) {
    // Proper anti-alias decimation FIR: DECI_LEN hi-rate taps (32 base
    // samples), Kaiser beta=10 at continuous positions, cutoff
    // 23000/22050 x base Nyquist, stored reversed for the forward dot
    // product over the mirrored bit history.
    const float cutoffRatio = g_deci_cutoff;
    float center = (float)(DECI_LEN - 1) / 2.0f;
    float sum = 0.0f;
    for (int32_t n = 0; n < DECI_LEN; n++) {
        float xf = ((float)n - center) / (float)g_oversample * cutoffRatio;
        float pix = (float)M_PI * xf;
        float val;
        if (xf == 0.0f) val = 1.0f;
        else val = (float)sin((double)pix) / pix;
        val *= kaiserWindow(n, DECI_LEN, g_deci_beta);
        st_f32(DECI2_PTR + (size_t)(DECI_LEN - 1 - n) * 4, val);
        sum += val;
    }
    for (int32_t n = 0; n < DECI_LEN; n++) {
        st_f32(DECI2_PTR + (size_t)n * 4, ld_f32(DECI2_PTR + (size_t)n * 4) / sum);
    }
}

void lilin_reset_state(void) {
    memset(g_mem + STATE_ADDR, 0, 200);
    memset(g_mem + HIST_L, 0, (size_t)g_taps * 4);
    memset(g_mem + HIST_R, 0, (size_t)g_taps * 4);
    memset(g_mem + FB_BUF_L, 0, (size_t)g_oversample * 4);
    memset(g_mem + FB_BUF_R, 0, (size_t)g_oversample * 4);
    memset(g_mem + BITH_L, 0, (size_t)(2 * DECI_LEN) * 4);
    memset(g_mem + BITH_R, 0, (size_t)(2 * DECI_LEN) * 4);
    memset(g_mem + SHIST_L, 0, (size_t)SHIST_LEN * 4);
    memset(g_mem + SHIST_R, 0, (size_t)SHIST_LEN * 4);
    g_bitPos = 0;
    g_sPos = 0;
}

void lilin_init(int32_t taps, int32_t oversample, float sampleRate) {
    init_consts();
    g_taps = taps;
    g_tapsMask = taps - 1;

    float baseRate = (fmodf(sampleRate, 44100.0f) == 0.0f) ? 44100.0f : 48000.0f;
    float targetRate = baseRate * (float)oversample;
    int32_t raw = (int32_t)round((double)(targetRate / sampleRate));
    g_oversample = ((raw + 3) >> 2) << 2;

    size_t ptr = align16(STATE_ADDR + 200);
    HIST_L = ptr; ptr = align16(ptr + (size_t)g_taps * 4);
    HIST_R = ptr; ptr = align16(ptr + (size_t)g_taps * 4);
    FB_BUF_L = ptr; ptr = align16(ptr + (size_t)g_oversample * 4);
    FB_BUF_R = ptr; ptr = align16(ptr + (size_t)g_oversample * 4);
    DECI_PTR = ptr; ptr = align16(ptr + (size_t)g_oversample * 4);
    DECI2_PTR = ptr; ptr = align16(ptr + (size_t)DECI_LEN * 4);
    BITH_L = ptr; ptr = align16(ptr + (size_t)(2 * DECI_LEN) * 4);
    BITH_R = ptr; ptr = align16(ptr + (size_t)(2 * DECI_LEN) * 4);
    SINC_PTR = ptr;
    SHIST_L = ptr; ptr = align16(ptr + (size_t)SHIST_LEN * 4);
    SHIST_R = ptr; ptr = align16(ptr + (size_t)SHIST_LEN * 4);
    SINC1_PTR = ptr; ptr = align16(ptr + (size_t)(g_taps * g_os1) * 4);
    // Stage-2 sizing (matches casc_design.py measurements at 44.1k;
    // the design is normalized, so the same rule holds for 48k family):
    // smallest multiple of g_os2 that is >= 96, but at least 7 taps/phase
    // so the combined stopband stays <= -80 dB at high ratios.
    g_os2 = g_oversample / g_os1;
    {
        int32_t n2a = ((96 + g_os2 - 1) / g_os2) * g_os2;
        int32_t n2b = 7 * g_os2;
        g_N2 = n2a > n2b ? n2a : n2b;
        g_taps2 = g_N2 / g_os2;
    }
    SINC2_PTR = ptr; ptr = align16(ptr + (size_t)g_N2 * 4);

    float in1 = ((float)M_PI * sw_zf[0]) / sampleRate;
    float in2 = ((float)M_PI * sw_zf[1]) / sampleRate;
    float in3 = ((float)M_PI * sw_zf[2]) / sampleRate;
    b1 = splat((float)pow((double)in1, 2.0));
    b2 = splat((float)pow((double)in2, 2.0));
    b3 = splat((float)pow((double)in3, 2.0));

    g_hpCoeff = 1.0f - (float)M_PI * 2000.0f / (sampleRate * (float)g_oversample);

    generateStage1Table();
    generateStage2Table();
    generateDecimationTable();
    lilin_reset_state();
}

static f32x4 pack2(float l, float r) { return (f32x4){l, r, 0.0f, 0.0f}; }

static float clamp1_(float x) { return x > 10.0f ? 10.0f : (x < -10.0f ? -10.0f : x); }
static f32x4 clamp10_(f32x4 v) { return (f32x4){ clamp1_(v[0]), clamp1_(v[1]), 0.0f, 0.0f }; }
static void processDeltaSigmaPhase(f32x4 v_x, float exciteAmount) {
    f32x4 v_hp = v_x - v_hpState;
    v_hpState = v_hpState * splat(g_hpCoeff) + v_x * splat(1.0f - g_hpCoeff);
    f32x4 v_xEx = v_x + v_hp * splat(exciteAmount);

    f32x4 v_delta = v_xEx - fb;
    i1 = i1 + v_delta * G1;
    i2 = i2 + (i1 - i3 * b1) * G2;
    i3 = i3 + i2 * G3;
    i4 = i4 + (i3 - i5 * b2) * G4;
    i5 = i5 + i4 * G5;
    // --- stages 6-7 removed (see header): no state updates, no
    // resonator coupling, no fb terms. ---
    // --- variant Q: state clamp +-10, then quantize fb to +-1 ---
    i1 = clamp10_(i1); i2 = clamp10_(i2); i3 = clamp10_(i3); i4 = clamp10_(i4);
    i5 = clamp10_(i5);
    fb = (i1 * W1 + (i2 * W2 + i3 * W3)) +
         (i4 * W4 + i5 * W5);
    fb = (f32x4){ fb[0] >= 0 ? 1.0f : -1.0f, fb[1] >= 0 ? 1.0f : -1.0f, 0.0f, 0.0f };
}

void lilin_process_simd(int32_t len, float expansionDepth, float exciteAmount) {
    i1 = ld_128(STATE_ADDR + 0);
    i2 = ld_128(STATE_ADDR + 16);
    i3 = ld_128(STATE_ADDR + 32);
    i4 = ld_128(STATE_ADDR + 48);
    i5 = ld_128(STATE_ADDR + 64);
    i6 = ld_128(STATE_ADDR + 80);
    i7 = ld_128(STATE_ADDR + 96);
    fb = ld_128(STATE_ADDR + 112);
    f32x4 v_curPeak = ld_128(STATE_ADDR + 128);
    f32x4 v_lastGain = ld_128(STATE_ADDR + 144);
    v_hpState = ld_128(STATE_ADDR + 160);
    f32x4 v_curRMS = ld_128(STATE_ADDR + 176);
    int32_t bitW = g_bitPos;
    int32_t writePos_L = ld_i32(STATE_ADDR + 192);
    int32_t writePos_R = ld_i32(STATE_ADDR + 196);

    // Block AGC
    f32x4 v_blockPeak = splat(0.0f);
    f32x4 v_blockRMS = splat(0.0f);
    for (int32_t i = 0; i < len; i++) {
        f32x4 v_s = pack2(ld_f32(LILIN_INPUT_L + (size_t)i * 4),
                          ld_f32(LILIN_INPUT_R + (size_t)i * 4));
        f32x4 v_a = vabs4(v_s);
        v_blockPeak = vmax4(v_blockPeak, v_a);
        v_blockRMS = v_blockRMS + v_s * v_s;
    }
    v_blockRMS = vsqrt4(v_blockRMS / splat((float)len));

    f32x4 v_peakRel = v_curPeak + (v_blockPeak - v_curPeak) * splat(0.0001f);
    v_curPeak = vmax4(v_blockPeak, v_peakRel);
    f32x4 v_rmsRel = v_curRMS + (v_blockRMS - v_curRMS) * splat(0.00005f);
    v_curRMS = vmax4(v_blockRMS, v_rmsRel);

    float expL = (float)pow((double)(lane(v_curPeak, 0) / 0.8f), (double)expansionDepth);
    float expR = (float)pow((double)(lane(v_curPeak, 1) / 0.8f), (double)expansionDepth);
    f32x4 v_rmsBoostRaw = splat(0.25f) / v_curRMS;
    f32x4 v_rmsBoost = vmax4(splat(1.0f), vmin4(v_rmsBoostRaw, splat(2.0f)));
    f32x4 v_currentGain = pack2(expL, expR) * v_rmsBoost;

    for (int32_t i = 0; i < len; i++) {
        v_lastGain = v_lastGain + (v_currentGain - v_lastGain) * splat(0.005f);
        f32x4 v_in = pack2(ld_f32(LILIN_INPUT_L + (size_t)i * 4),
                           ld_f32(LILIN_INPUT_R + (size_t)i * 4)) * v_lastGain
                      * splat(g_input_scale);
        st_f32(HIST_L + (size_t)writePos_L * 4, lane(v_in, 0));
        st_f32(HIST_R + (size_t)writePos_R * 4, lane(v_in, 1));
        int32_t nPL = writePos_L, nPR = writePos_R;
        writePos_L = (writePos_L + 1) & g_tapsMask;
        writePos_R = (writePos_R + 1) & g_tapsMask;

        // Two-stage cascade interpolation: stage 1 (x8) from the base
        // history, then each stage-1 sample feeds stage 2 (x g_os2).
        for (int32_t j1 = 0; j1 < g_os1; j1 += 4) {
            f32x4 v_aL = splat(0.0f), v_aR = splat(0.0f);
            for (int32_t k = 0; k < g_taps; k++) {
                float hL = ld_f32(HIST_L + (size_t)((nPL - k + g_taps) & g_tapsMask) * 4);
                float hR = ld_f32(HIST_R + (size_t)((nPR - k + g_taps) & g_tapsMask) * 4);
                f32x4 v_c = ld_128(SINC1_PTR + (size_t)(k * g_os1 + j1) * 4);
                v_aL = v_aL + splat(hL) * v_c;
                v_aR = v_aR + splat(hR) * v_c;
            }
            for (int32_t s = 0; s < 4; s++) {
                st_f32(SHIST_L + (size_t)g_sPos * 4, lane(v_aL, s));
                st_f32(SHIST_R + (size_t)g_sPos * 4, lane(v_aR, s));
                int32_t nS = g_sPos;
                g_sPos = (g_sPos + 1) & SHIST_MASK;
                for (int32_t j2 = 0; j2 < g_os2; j2 += 4) {
                    f32x4 v_bL = splat(0.0f), v_bR = splat(0.0f);
                    for (int32_t k2 = 0; k2 < g_taps2; k2++) {
                        float sL = ld_f32(SHIST_L + (size_t)((nS - k2 + SHIST_LEN) & SHIST_MASK) * 4);
                        float sR = ld_f32(SHIST_R + (size_t)((nS - k2 + SHIST_LEN) & SHIST_MASK) * 4);
                        f32x4 v_c2 = ld_128(SINC2_PTR + (size_t)(k2 * g_os2 + j2) * 4);
                        v_bL = v_bL + splat(sL) * v_c2;
                        v_bR = v_bR + splat(sR) * v_c2;
                    }
                    processDeltaSigmaPhase(pack2(lane(v_bL, 0), lane(v_bR, 0)), exciteAmount);
                    push_bit(lane(fb, 0), lane(fb, 1), &bitW);
                    processDeltaSigmaPhase(pack2(lane(v_bL, 1), lane(v_bR, 1)), exciteAmount);
                    push_bit(lane(fb, 0), lane(fb, 1), &bitW);
                    processDeltaSigmaPhase(pack2(lane(v_bL, 2), lane(v_bR, 2)), exciteAmount);
                    push_bit(lane(fb, 0), lane(fb, 1), &bitW);
                    processDeltaSigmaPhase(pack2(lane(v_bL, 3), lane(v_bR, 3)), exciteAmount);
                    push_bit(lane(fb, 0), lane(fb, 1), &bitW);
                }
            }
        }

        if (isnan(lane(i1, 0)) || isnan(lane(i1, 1))) {
            i1 = i2 = i3 = i4 = i5 = i6 = i7 = fb = v_hpState = splat(0.0f);
        }

        // DoP capture mode: the decimated PCM output is unused, so
        // skip the (expensive) decimation; the bitstream above is
        // identical either way.
        if (g_bit_capture) {
            st_f32(LILIN_OUTPUT_L + (size_t)i * 4, 0.0f);
            st_f32(LILIN_OUTPUT_R + (size_t)i * 4, 0.0f);
            continue;
        }

        // V3: blocked float32 accumulation. 64-tap blocks are summed in
        // f32x4 exactly as V0 does, then the per-block lane sums are
        // combined in float64 (64 partials per output sample).
        double totL = 0.0, totR = 0.0;
        for (int32_t b0 = 0; b0 < DECI_LEN; b0 += 64) {
            f32x4 v_sumL = splat(0.0f), v_sumR = splat(0.0f);
            for (int32_t n = b0; n < b0 + 64; n += 4) {
                f32x4 v_d = ld_128(DECI2_PTR + (size_t)n * 4);
                v_sumL = v_sumL + ld_128(BITH_L + (size_t)(bitW + n) * 4) * v_d;
                v_sumR = v_sumR + ld_128(BITH_R + (size_t)(bitW + n) * 4) * v_d;
            }
            totL += (double)lane(v_sumL, 0) + (double)lane(v_sumL, 1)
                  + (double)lane(v_sumL, 2) + (double)lane(v_sumL, 3);
            totR += (double)lane(v_sumR, 0) + (double)lane(v_sumR, 1)
                  + (double)lane(v_sumR, 2) + (double)lane(v_sumR, 3);
        }
        st_f32(LILIN_OUTPUT_L + (size_t)i * 4, (float)totL);
        st_f32(LILIN_OUTPUT_R + (size_t)i * 4, (float)totR);
    }

    g_bitPos = bitW;
    st_128(STATE_ADDR + 0, i1);
    st_128(STATE_ADDR + 16, i2);
    st_128(STATE_ADDR + 32, i3);
    st_128(STATE_ADDR + 48, i4);
    st_128(STATE_ADDR + 64, i5);
    st_128(STATE_ADDR + 80, i6);
    st_128(STATE_ADDR + 96, i7);
    st_128(STATE_ADDR + 112, fb);
    st_128(STATE_ADDR + 128, v_curPeak);
    st_128(STATE_ADDR + 144, v_lastGain);
    st_128(STATE_ADDR + 160, v_hpState);
    st_128(STATE_ADDR + 176, v_curRMS);
    st_i32(STATE_ADDR + 192, writePos_L);
    st_i32(STATE_ADDR + 196, writePos_R);
}
