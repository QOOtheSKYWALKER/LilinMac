// ProcessTap.swift — Core Audio Process Tap (macOS 14.2+), the only
// input path since v0.3.0. Taps the system output mix directly,
// excluding our own
// process so our processed playback is not re-captured. The tap feeds a
// private aggregate device, which the existing AUHAL pipeline then uses
// exactly like a hardware input device.
// muteBehavior = .mutedWhenTapped: while the aggregate runs, the original
// (untapped) output is muted, so only our processed playback is heard.
import Foundation
import CoreAudio

final class TapSession {
    let tapID: AudioObjectID
    let aggregateID: AudioObjectID
    let format: AudioStreamBasicDescription

    private init(tapID: AudioObjectID, aggregateID: AudioObjectID, format: AudioStreamBasicDescription) {
        self.tapID = tapID
        self.aggregateID = aggregateID
        self.format = format
    }

    // targetRate: nominal rate of the user-selected physical output
    // device. The private aggregate is explicitly set to this rate
    // (see below) so the tap mix is delivered at that rate and the
    // pipeline runs there. Pass 0 if unknown.
    static func create(targetRate: Double) -> (session: TapSession?, error: StartError?) {
        // Our own process object, to exclude from the tap (feedback guard)
        var pid = getpid()
        var procAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var procObj: AudioObjectID = 0
        var sz = UInt32(MemoryLayout<AudioObjectID>.size)
        var st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &procAddr,
                                            UInt32(MemoryLayout<pid_t>.size), &pid, &sz, &procObj)
        lilinLog("tap: translate own PID \(pid) -> process object \(procObj): OSStatus \(st)")
        if st != noErr || procObj == 0 {
            return (nil, StartError(String(
                format: L("error.selfProcess"), st), osStatus: st))
        }

        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [procObj])
        desc.name = "LilinTap"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped

        var tapID: AudioObjectID = 0
        st = AudioHardwareCreateProcessTap(desc, &tapID)
        lilinLog("tap: AudioHardwareCreateProcessTap -> tap \(tapID): OSStatus \(st)")
        if st != noErr || tapID == 0 {
            return (nil, StartError(String(
                format: L("error.processTapFailedPermission"), st), osStatus: st))
        }

        // Tap UID + format
        var uidAddr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyUID,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var tapUID: CFString = "" as CFString
        sz = UInt32(MemoryLayout<CFString>.size)
        st = withUnsafeMutablePointer(to: &tapUID) {
            AudioObjectGetPropertyData(tapID, &uidAddr, 0, nil, &sz, $0)
        }
        lilinLog("tap: UID query: OSStatus \(st) uid=\(tapUID as String)")
        if st != noErr {
            AudioHardwareDestroyProcessTap(tapID)
            return (nil, StartError(String(
                format: L("error.tapUID"), st), osStatus: st))
        }

        var fmtAddr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var asbd = AudioStreamBasicDescription()
        sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        st = AudioObjectGetPropertyData(tapID, &fmtAddr, 0, nil, &sz, &asbd)
        lilinLog("tap: format rate=\(asbd.mSampleRate) ch=\(asbd.mChannelsPerFrame) flags=\(asbd.mFormatFlags) bits=\(asbd.mBitsPerChannel): OSStatus \(st)")
        if st != noErr || asbd.mSampleRate <= 0 {
            AudioHardwareDestroyProcessTap(tapID)
            return (nil, StartError(String(
                format: L("error.tapFormat"), st), osStatus: st))
        }

        // Private aggregate device wrapping the tap. The UID is
        // unique per session (v0.4.17): a previous session's
        // aggregate may still be tearing down when the next one
        // is created during a pipeline transition, and two
        // aggregates cannot share a UID. (The overlapping second
        // "guard" tap of v0.4.17 was removed in v0.4.19; the
        // bystander-device mute guard replaced it.)
        let aggUID = "com.qoo.lilinmac.tapagg.\(pid).\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "LilinTapAggregate",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [
                [kAudioSubTapUIDKey as String: tapUID as String,
                 kAudioSubTapDriftCompensationKey as String: true]
            ],
        ]
        var aggID: AudioObjectID = 0
        st = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        lilinLog("tap: AudioHardwareCreateAggregateDevice -> \(aggID): OSStatus \(st)")
        if st != noErr || aggID == 0 {
            AudioHardwareDestroyProcessTap(tapID)
            return (nil, StartError(String(
                format: L("error.aggregateCreate"), st), osStatus: st))
        }

        // The tap's declared format rate is not reliable: it commonly
        // reports 48000 regardless of the actual rate. Worse, the
        // private aggregate wrapping only the tap has no physical
        // clock of its own, so its nominal rate simply defaults to
        // that same 48000 (v0.3.1 log evidence: aggregate nominal
        // rate=48000 even with the output device set to 88.2 kHz) —
        // it does NOT follow the system output device by itself.
        // So explicitly set the AGGREGATE's nominal rate to the
        // selected output device's rate. This aggregate is our own
        // private device; setting its rate is legitimate and does
        // not touch the physical output device's setting (physical
        // rate writes happen only on explicit user action: a menu
        // rate pick, or entering/leaving DoP mode). Core Audio
        // then delivers the tap mix at the aggregate rate.
        var rateAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var aggRateBefore: Float64 = 0
        sz = UInt32(MemoryLayout<Float64>.size)
        st = AudioObjectGetPropertyData(aggID, &rateAddr, 0, nil, &sz, &aggRateBefore)
        lilinLog("tap: aggregate nominal rate before=\(aggRateBefore) (tap format rate=\(asbd.mSampleRate), target rate=\(targetRate)): OSStatus \(st)")

        var setSt: OSStatus = noErr
        if targetRate > 0 && abs(targetRate - aggRateBefore) > 1.0 {
            var wantRate = Float64(targetRate)
            setSt = AudioObjectSetPropertyData(aggID, &rateAddr, 0, nil,
                                               UInt32(MemoryLayout<Float64>.size), &wantRate)
            lilinLog("tap: set aggregate nominal rate to \(wantRate): OSStatus \(setSt)")
            if setSt != noErr {
                lilinLog("tap: WARNING aggregate rate set failed; pipeline will run at the read-back rate below")
            }
        }

        var aggRate: Float64 = 0
        sz = UInt32(MemoryLayout<Float64>.size)
        // Rate changes settle asynchronously; poll the read-back so
        // the pipeline (and the menu status) start from the settled
        // rate instead of a stale one (v0.4.0).
        for _ in 0..<50 {
            st = AudioObjectGetPropertyData(aggID, &rateAddr, 0, nil, &sz, &aggRate)
            if targetRate <= 0 || abs(aggRate - targetRate) < 1.0 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        lilinLog("tap: aggregate nominal rate=\(aggRate) (before=\(aggRateBefore), target=\(targetRate), tap format rate=\(asbd.mSampleRate)): set OSStatus \(setSt), read OSStatus \(st)")
        if st == noErr && aggRate > 0 {
            if targetRate > 0 && abs(aggRate - targetRate) > 1.0 {
                lilinLog("tap: WARNING aggregate rate \(aggRate) != target \(targetRate); pipeline runs at \(aggRate)Hz, output stage resamples")
            }
            asbd.mSampleRate = aggRate
        }
        return (TapSession(tapID: tapID, aggregateID: aggID, format: asbd), nil)
    }

    func destroy() {
        var st = AudioHardwareDestroyAggregateDevice(aggregateID)
        lilinLog("tap: destroy aggregate \(aggregateID): OSStatus \(st)")
        st = AudioHardwareDestroyProcessTap(tapID)
        lilinLog("tap: destroy tap \(tapID): OSStatus \(st)")
    }
}
