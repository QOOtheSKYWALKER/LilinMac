// LilinDSP.swift — current Lilin engine (5-stage ΔΣ, hard clamp,
// W5=0.24; lilin_dsp.c + lilin_glue_mac.c, the unified core shared
// with player/extension v15 since v0.4.55) in the audio path.
// Blocks are 128 frames, mirroring the browser worklet:
//   - oversample selectable ×64 / ×128 / ×256 (engine re-init)
//   - exciter オフ / 0.1 / 0.2 and AGC オフ / 標準 / レベリング,
//     both applied live via the glue's atomic setters
//   - silence detection: block peak < 1e-4 counts as silence; after 3 s of
//     silent blocks the core sleeps (blocks pass through unprocessed);
//     on wake the integrator state is reset
//   - the DSP always runs (the ON/OFF menu item was removed in
//     v0.4.5; use the Lilin toggle to stop the pipeline, or mute)
import Foundation

final class LilinDSP {
    // Block size / buffer layout come from lilin_dsp.h
    // (the bridging header), the same constants the C
    // core and glue use -- no Swift-side copies of the
    // offsets or sizes (v0.4.64, judgement item 5).
    static let blockFrames = Int(LILIN_BLOCK_FRAMES)
    private static let channelBytes = Int(LILIN_BLOCK_CHANNEL_BYTES)
    private(set) var sleeping = false
    // PCM safety-gain target (v0.4.12): while it is below unity
    // (compensation or a silent hold), the silence-sleep
    // pass-through must not bypass the glue's safety gain.
    private var pcmSafetyGainTarget: Float = 0.0
    private(set) var processedBlocks = 0
    private var silenceBlocks = 0
    private let silenceLimit: Int
    private let mem: UnsafeMutablePointer<UInt8>
    private var inL = [Float](repeating: 0, count: LilinDSP.blockFrames)
    private var inR = [Float](repeating: 0, count: LilinDSP.blockFrames)
    private var outL = [Float](repeating: 0, count: LilinDSP.blockFrames)
    private var outR = [Float](repeating: 0, count: LilinDSP.blockFrames)
    // DoP: 128 input frames at 88.2 kHz -> 256 / 512 / 1024 DoP
    // frames for DSD64 / 128 / 256 (actual OSR 32 / 64 / 128).
    private var dopOut = [Int32](repeating: 0, count: 1024 * 2)

    init(sampleRate: Double, oversample: Int, excite: Float, agcMode: Int) {
        mem = lilin_memory()
        lilin_mac_init(Int32(oversample), Float(sampleRate))
        lilin_mac_set_excite(excite)
        lilin_mac_set_agc_mode(Int32(agcMode))
        silenceLimit = Int((sampleRate / Double(LilinDSP.blockFrames) * 3.0).rounded(.up))
        lilinLog("DSP init: 5-stage oversample=×\(oversample) rate=\(sampleRate) excite=\(excite) agcMode=\(agcMode) silenceLimit=\(silenceLimit) blocks")
    }

    // Live settings (atomic stores in the glue; picked up next block).
    func setExcite(_ amount: Float) {
        lilin_mac_set_excite(amount)
        lilinLog("DSP excite=\(amount)")
    }

    func setAGCMode(_ mode: Int) {
        lilin_mac_set_agc_mode(Int32(mode))
        lilinLog("DSP agcMode=\(mode) (0=off 1=standard 2=leveling)")
    }

    // DoP volume in dB (-60..0). Applied in the modulator domain
    // by the glue (atomic store, ~75 ms smoothing); called
    // continuously while the menu slider is dragged, so no log
    // here (the engine logs the value at DoP start).
    func setDoPVolumeDb(_ db: Double) {
        lilin_mac_set_dop_volume_db(Float(db))
    }

    // DoP mute (v0.4.6): separate gain stage in the glue, ramped
    // linearly to true zero over ~75 ms (exact DSD silence, idle
    // pattern, markers continue). Independent of the volume
    // setting, which unmute returns to.
    func setDoPMuted(_ muted: Bool) {
        lilin_mac_set_dop_muted(muted ? 1 : 0)
    }

    // PCM safety gain (v0.4.8), post-decimation in the glue.
    // Every PCM pipeline start ramps from 0 to the target over
    // about one second; the target is unity normally, or the
    // compensation ratio while the device volume is stuck at
    // maximum with a lower restore target pending. Releasing
    // compensation moves from the current gain to unity.
    func beginPCMSafetyRamp(targetGain: Float) {
        pcmSafetyGainTarget = targetGain
        lilin_mac_begin_pcm_safety_ramp(0.0, targetGain, 1.0)
        lilinLog("PCM safety ramp: 0 -> \(targetGain) over 1.0s")
    }

    func setPCMOutputGain(_ gain: Float, seconds: Float = 0.8) {
        pcmSafetyGainTarget = gain
        lilin_mac_set_pcm_output_gain(gain, seconds)
        lilinLog("PCM safety gain -> \(gain) over \(seconds)s")
    }

    // input/output: interleaved stereo, exactly 128 frames (256 floats)
    func processBlock(input: UnsafePointer<Float>, output: UnsafeMutablePointer<Float>) {
        var peak: Float = 0
        for i in 0..<(LilinDSP.blockFrames * 2) {
            let a = abs(input[i])
            if a > peak { peak = a }
        }
        if peak < 0.0001 && pcmSafetyGainTarget >= 0.999 {
            silenceBlocks += 1
            if silenceBlocks >= silenceLimit {
                if !sleeping {
                    sleeping = true
                    lilinLog("DSP sleep (silence)")
                }
                memcpy(output, input, LilinDSP.blockFrames * 2 * MemoryLayout<Float>.size)
                return
            }
        } else {
            if sleeping {
                sleeping = false
                lilin_mac_reset_state()
                lilinLog("DSP wake")
            }
            silenceBlocks = 0
        }
        // A safety hold/compensation arriving while asleep must
        // not leave the pass-through copy in place (v0.4.12).
        if sleeping && pcmSafetyGainTarget < 0.999 {
            sleeping = false
            silenceBlocks = 0
            lilinLog("DSP wake (PCM safety gain below unity)")
        }
        for i in 0..<LilinDSP.blockFrames {
            inL[i] = input[i * 2]
            inR[i] = input[i * 2 + 1]
        }
        _ = inL.withUnsafeBufferPointer { p in memcpy(mem + Int(LILIN_INPUT_L), p.baseAddress, LilinDSP.channelBytes) }
        _ = inR.withUnsafeBufferPointer { p in memcpy(mem + Int(LILIN_INPUT_R), p.baseAddress, LilinDSP.channelBytes) }
        lilin_mac_process(Int32(LilinDSP.blockFrames))
        _ = outL.withUnsafeMutableBufferPointer { p in memcpy(p.baseAddress, mem + Int(LILIN_OUTPUT_L), LilinDSP.channelBytes) }
        _ = outR.withUnsafeMutableBufferPointer { p in memcpy(p.baseAddress, mem + Int(LILIN_OUTPUT_R), LilinDSP.channelBytes) }
        for i in 0..<LilinDSP.blockFrames {
            output[i * 2] = outL[i]
            output[i * 2 + 1] = outR[i]
        }
        processedBlocks += 1
    }

    // DoP block: same AGC/exciter/modulator as processBlock, but the
    // raw 1-bit stream is packed into DoP frames (interleaved stereo
    // int32, frame in the top 24 bits). No silence sleep here: in
    // DoP mode the modulator always runs (silence becomes the
    // modulator's idle pattern; mute ramps a separate gain stage
    // to true zero instead of stopping anything, v0.4.6).
    // Input: 128 interleaved frames
    // at 88.2 kHz. Returns DoP frames written (256 / 512 / 1024
    // for DSD64 / 128 / 256).
    func processDoPBlock(input: UnsafePointer<Float>,
                         output: UnsafeMutablePointer<Int32>) -> Int {
        if sleeping { sleeping = false }
        silenceBlocks = 0
        for i in 0..<LilinDSP.blockFrames {
            inL[i] = input[i * 2]
            inR[i] = input[i * 2 + 1]
        }
        _ = inL.withUnsafeBufferPointer { p in memcpy(mem + Int(LILIN_INPUT_L), p.baseAddress, LilinDSP.channelBytes) }
        _ = inR.withUnsafeBufferPointer { p in memcpy(mem + Int(LILIN_INPUT_R), p.baseAddress, LilinDSP.channelBytes) }
        let frames = dopOut.withUnsafeMutableBufferPointer { p in
            lilin_mac_process_dop(Int32(LilinDSP.blockFrames), p.baseAddress, 1024)
        }
        let n = Int(frames)
        if n > 0 {
            _ = dopOut.withUnsafeBufferPointer { p in
                memcpy(output, p.baseAddress, n * 2 * MemoryLayout<Int32>.size)
            }
        }
        processedBlocks += 1
        return n
    }

    // DoP idle (silence) frames continuing the marker alternation,
    // for prefill / underrun / stop so the DAC keeps DSD lock.
    func dopIdle(output: UnsafeMutablePointer<Int32>, frames: Int) {
        _ = lilin_mac_dop_idle(output, Int32(frames))
    }

    // Sync the packer's next marker to follow the last frame actually
    // played (0x05 -> next 0xFA and vice versa), so idle fills after
    // a ring reset keep strict marker alternation.
    func dopSyncMarkerAfter(lastFrame: Int32) {
        let marker = (UInt32(bitPattern: lastFrame) >> 24) & 0xFF
        lilin_mac_dop_set_marker_phase(marker == 0x05 ? 1 : 0)
    }
}
