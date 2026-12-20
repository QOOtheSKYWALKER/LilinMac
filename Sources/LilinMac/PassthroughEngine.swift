// PassthroughEngine.swift — raw-AudioUnit passthrough
import Foundation
import CoreAudio
import AudioToolbox

// Output mode (v0.4.0): PCM (decimated engine output, shared device)
// or DoP (DSD over PCM: raw modulator bitstream packed into carrier
// frames, hog-mode exclusive bit-perfect output). DSD rate selectable
// since v0.4.9: DSD64 / DSD128 / DSD256, carriers 176.4 / 352.8 /
// 705.6 kHz (= DSD rate / 16). The tap aggregate stays at 88.2 kHz;
// the engine oversample parameter 64 / 128 / 256 then gives actual
// OSR 32 / 64 / 128, i.e. modulator 2.8224 / 5.6448 / 11.2896 MHz.
enum OutputMode: Int {
    case pcm = 0
    case dop = 1
}

// Teardown flavor (state-design stage 1, v0.4.77):
// .normal restores rate/format as before; .sleep is the
// pre-sleep descent -- IO stop, tap destroy,
// verified volume restore and hog release only, with no
// PCM start and no nominal-rate / physical-format write
// during the IOKit sleep hold. Naming the two flavors
// does not change either sequence in this stage.
enum TeardownFlavor {
    case normal
    case sleep
}

// A pipeline-start failure: the user-facing message plus the
// OSStatus that caused it, when there is one. The wake-reconnect
// sequence keys on OSStatus 35 specifically, so the status is
// propagated as a number end to end instead of being recovered
// by searching the message text (a device name or another status
// containing "35" must not trigger the relaunch path).
struct StartError {
    let message: String
    let osStatus: OSStatus?
    init(_ message: String, osStatus: OSStatus? = nil) {
        self.message = message
        self.osStatus = osStatus
    }
}

// DoP carrier rate for a DSD rate (64 / 128 / 256), 0 if unknown.
func dopCarrierRateHz(forDSDRate rate: Int) -> Double {
    switch rate {
    case 64: return 176400.0
    case 128: return 352800.0
    case 256: return 705600.0
    default: return 0
    }
}

// True for any DoP carrier rate (device left in a DoP state).
func isDoPCarrierRate(_ rate: Double) -> Bool {
    return abs(rate - 176400.0) < 1.0
        || abs(rate - 352800.0) < 1.0
        || abs(rate - 705600.0) < 1.0
}

// Settled engine state for the menu (v0.4.59, multithreading
// phase 3). Menu construction on the main thread used to read
// running / dopActive / dsdRate / safetyNotice etc. directly
// while the engine queue could be mid-staircase, so a rebuild
// could catch a half-finished transition (running=false
// between the PCM stop and the DoP start, and so on) and the
// display flickered. The menu now reads only this snapshot,
// captured as one value when state settles -- at the end of a
// staircase, on a state-change notification, or after a
// main-thread restart -- and handed to main asynchronously.
// sequence increases with every capture (across engine
// instances, so a snapshot queued by a replaced engine cannot
// overwrite a newer one); AppDelegate applies a snapshot only
// if its sequence is newer than the one it already shows.
struct EngineStateSnapshot {
    let running: Bool
    let dopActive: Bool
    let dsdRate: Int
    let muted: Bool
    let safetyNotice: String?
    let outputDevice: AudioDeviceInfo?
    let pipelineSampleRate: Double
    let sequence: Int
}

final class PassthroughEngine {
    private(set) var running = false
    private(set) var inputDevice: AudioDeviceInfo?
    private(set) var outputDevice: AudioDeviceInfo?
    var onStateChange: ((EngineStateSnapshot) -> Void)?
    // Set by AppDelegate (v0.4.58, multithreading phase 2):
    // the same serial queue that runs the layer staircase.
    // The PCM property listeners, the DoP device-alive
    // listener and the safety timers (delayed volume
    // restore, PCM safety monitor, transition-guard end)
    // now run on it instead of main, so their repair work
    // (zeroing, write-back, read-back, sleeps) no longer
    // stops the UI, and they are serialized with the
    // staircase by queue order -- an event that lands
    // mid-staircase is handled after it settles, exactly
    // as when everything ran on main. The volume-key
    // watcher stays on main (UI-adjacent; AppDelegate).
    // Defaults to main only so an unwired engine behaves
    // as before; wireEngineCallbacks always sets it before
    // any start, including after wholesale replacement.
    var engineQueue: DispatchQueue = DispatchQueue.main
    // Set by AppDelegate (v0.4.57, multithreading phase 1):
    // true while a layer staircase executes on the engine
    // queue. Safety work now shares that queue, so it
    // cannot fire into the middle of a staircase; the
    // defer checks below remain as a guard for work that
    // was queued just before a staircase was dispatched
    // (restoring bystander volumes early, or zeroing the
    // DoP unity pin, would break the fail-silent order).
    var isTransitionWorkRunning: (() -> Bool)?

    // Snapshot sequence (v0.4.59): static so it keeps
    // increasing when the engine is replaced wholesale after
    // an OSStatus 35 poisoning; the lock only guards the
    // counter, which is bumped from the engine queue and
    // from main (main-thread restarts / mute).
    private static let snapshotLock = NSLock()
    private static var snapshotSequence = 0

    // Capture the menu-facing state as one value. Callers
    // capture at settled points (staircase end, state-change
    // notification, after a synchronous main-thread restart);
    // the fields themselves are read without a lock, as
    // before -- the point is that the menu shows one
    // consistent capture instead of re-reading live fields
    // while the engine queue moves them.
    // Race scope (v0.4.63, judgement item 2): a capture that
    // races a lightweight setter (DoP volume / mute gain,
    // written from main) can at worst show a one-step-stale
    // value in the menu until the next capture; the audible
    // state itself lives in the C glue's atomics, and every
    // safety-relevant sequence (zero / read back / restore /
    // unmute) runs serially on the engine queue, so no
    // safety decision ever reads this snapshot. Full
    // synchronization of the Swift-side fields would buy
    // display exactness only, at the cost of locking around
    // the IO-adjacent setters, so it is deliberately not
    // done. The DoP heartbeat log likewise no longer reads
    // dopVolumeDb from the IO thread.
    func makeStateSnapshot() -> EngineStateSnapshot {
        PassthroughEngine.snapshotLock.lock()
        PassthroughEngine.snapshotSequence += 1
        let sequence = PassthroughEngine.snapshotSequence
        PassthroughEngine.snapshotLock.unlock()
        return EngineStateSnapshot(
            running: running,
            dopActive: dopActive,
            dsdRate: dsdRate,
            muted: muted,
            safetyNotice: safetyNotice,
            outputDevice: outputDevice,
            pipelineSampleRate: pipelineSampleRate,
            sequence: sequence)
    }

    private var inputUnit: AudioUnit?
    private var outputUnit: AudioUnit?
    private var ring: RingBuffer?
    private var outRing: RingBuffer?
    private var dopRing: RingBufferInt32?
    private var dopScratch: UnsafeMutablePointer<Int32>?
    private let dopScratchFrames = 8192
    private var dsp: LilinDSP?
    private var tapSession: TapSession?
    // Transition mute guard (v0.4.17, reworked v0.4.19): while a
    // pipeline transition runs, every output device except
    // Lilin's selected one is muted (prior state captured and
    // restored afterwards). Without it, stop() destroying the
    // tap unmutes the original system mix until the new tap's
    // IO starts (~1 s); across a DoP entry / exit the OS
    // default output has meanwhile moved to the built-in
    // speakers (hog mode pushes the default off the hogged
    // device), so that second of unprocessed music leaks from
    // the speakers.
    // v0.4.17 instead overlapped a second discard-only tap, but
    // two mutedWhenTapped taps interact: the main tap then
    // captures silence for seconds after every restart
    // (2026-12-12 log: peakIn=0.0 after each DoP restart, where
    // pre-guard restarts had signal immediately). Muting the
    // bystander devices avoids a second tap entirely. The
    // selected device is never touched here, so the v0.4.12
    // fail-silent volume invariant on it is unaffected; the
    // bystanders are restored to exactly their prior state,
    // and only once the new tap mutes the original mix again
    // (or the OS default has settled back), so restoring them
    // cannot leak either.
    private struct GuardMutedDevice {
        let id: AudioDeviceID
        var name: String
        var priorVolumes: [(element: UInt32, volume: Float32)]
        var priorVirtualMain: Float32?
        // Mute state before the guard silenced the device
        // (v0.4.67): a bystander the user had muted must
        // still be muted after the guard ends, not
        // unconditionally unmuted. Captured once, when the
        // device is first recorded -- on a re-scan the
        // device is already guard-muted, so re-reading it
        // would record the guard's own mute (the selected
        // device's pendingRestoreMute keeps its first
        // record the same way).
        var priorMute: Bool
    }
    private var guardActive = false
    private var guardMutedDevices: [GuardMutedDevice] = []
    private var guardGeneration = 0
    private var dspIn: UnsafeMutablePointer<Float>?
    private var dspOut: UnsafeMutablePointer<Float>?
    private var sampleRate: Double = 48000
    private var inputNonInterleaved = true
    private var scratch: UnsafeMutablePointer<Float>?
    private let scratchFrames = 8192
    // Preallocated input-callback buffers: the IO thread must
    // not allocate (no malloc, no array creation per callback).
    // inputScratch is the AudioUnitRender destination (two
    // channel planes when non-interleaved), inputInterleaved
    // the interleaved copy handed to the ring, and
    // inputBufferList the AudioBufferList for the render call
    // (sized for the 2-buffer non-interleaved case). Separate
    // from scratch so the input and output IO threads do not
    // share a buffer.
    private var inputScratch: UnsafeMutablePointer<Float>?
    private var inputInterleaved: UnsafeMutablePointer<Float>?
    private var inputBufferList: UnsafeMutableRawPointer?
    private var underrunCount = 0
    private var inputCallbackCount = 0
    private var renderErrorCount = 0
    private var totalInFrames = 0
    private var totalOutFrames = 0
    private var heartbeatCount = 0

    init() {
        scratch = UnsafeMutablePointer<Float>.allocate(capacity: scratchFrames * 2)
        dspIn = UnsafeMutablePointer<Float>.allocate(capacity: LilinDSP.blockFrames * 2)
        dspOut = UnsafeMutablePointer<Float>.allocate(capacity: LilinDSP.blockFrames * 2)
        dopScratch = UnsafeMutablePointer<Int32>.allocate(capacity: dopScratchFrames * 2)
        inputScratch = UnsafeMutablePointer<Float>.allocate(capacity: scratchFrames * 2)
        inputInterleaved = UnsafeMutablePointer<Float>.allocate(capacity: scratchFrames * 2)
        inputBufferList = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<AudioBufferList>.size
                + MemoryLayout<AudioBuffer>.size,
            alignment: MemoryLayout<AudioBufferList>.alignment)
    }

    deinit {
        // Lifetime invariant (v0.4.64, judgement item 3):
        // the AU render callbacks below hold this engine
        // via Unmanaged.passUnretained, so deinit must
        // never run while a unit could still call back.
        // That holds because AppDelegate is the sole
        // owner and releases an engine only after stop()
        // (wholesale replacement in startTapPassthrough;
        // otherwise the process exits). stop() ->
        // cleanup() stops, uninitializes and disposes
        // both units, so no callback can fire after it
        // returns. Do not release an engine without
        // stop() first; deinit deliberately does not
        // stop the units itself (the fail-silent exit
        // sequence in stop() must run in order).
        scratch?.deallocate()
        dspIn?.deallocate()
        dspOut?.deallocate()
        dopScratch?.deallocate()
        inputScratch?.deallocate()
        inputInterleaved?.deallocate()
        inputBufferList?.deallocate()
    }

    // User settings (persisted by the app delegate in UserDefaults).
    // Oversample is the OSR multiplier (×64/×128/×256), applied when
    // the DSP core is (re)created at start; exciter and AGC mode are
    // applied live through the glue's atomic setters.
    private(set) var oversample = 128
    private(set) var excite: Float = 0.10
    private(set) var agcMode = 1 // 0=off, 1=standard, 2=leveling
    func setOversample(_ value: Int) {
        oversample = value
        lilinLog("setting oversample=×\(value) (applies at next start)")
    }

    func setExcite(_ amount: Float) {
        excite = amount
        dsp?.setExcite(amount)
    }

    func setAGCMode(_ mode: Int) {
        agcMode = mode
        dsp?.setAGCMode(mode)
    }

    // Output mode requested for the next start (persisted by the app
    // delegate). dopActive is true while a DoP pipeline is prepared
    // or running (hog mode held / device rate at carrier), so
    // stop() knows to restore the device.
    private(set) var outputMode: OutputMode = .pcm
    private(set) var dopActive = false
    // Selected DSD rate for DoP mode (64 / 128 / 256, default 128;
    // persisted by the app delegate). If the selected device does
    // not support its carrier, startTapDoP falls back to the
    // highest supported rate and updates this value, so the menu
    // checkmark always shows the effective rate.
    private(set) var dsdRate = 128

    func setDSDRate(_ rate: Int) {
        if rate == 64 || rate == 128 || rate == 256 {
            dsdRate = rate
            lilinLog("setting DSD rate=DSD\(rate) (carrier \(Int(dopCarrierRateHz(forDSDRate: rate)))Hz)")
        }
    }
    var onDoPFallback: ((String) -> Void)?

    func setOutputMode(_ mode: OutputMode) {
        outputMode = mode
        // Mute is a live state only (v0.4.5): a mode switch clears
        // it, so sound never stays silently muted across PCM/DoP.
        muted = false
        lilinLog("setting output mode=\(mode == .dop ? "DoP (DSD\(dsdRate))" : "PCM")")
    }

    // DoP volume (v0.4.3), dB in -60..0, default -20 (safety: DoP
    // pins the device at unity volume under hog mode, which is
    // very loud). Persisted by the app delegate; applied live via
    // the glue's atomic setter and re-applied when the DSP core is
    // recreated at DoP start. Level is set in the modulator
    // domain, so markers/bits stay bit-perfect at any volume.
    private(set) var dopVolumeDb: Double = -20

    func setDoPVolumeDb(_ db: Double) {
        var value = db
        if value > 0 { value = 0 }
        if value < -60 { value = -60 }
        dopVolumeDb = value
        // Mute is a separate gain stage in the glue (v0.4.6), so
        // the volume can be applied as-is even while muted: the
        // output stays truly silent, and unmute returns to this
        // setting.
        dsp?.setDoPVolumeDb(value)
    }

    // PCM device-volume persistence (v0.4.7, hardened v0.4.8).
    // The v0.4.4 restore wrote only per-element scalars and read
    // back 1.0; v0.4.7 writes BOTH vmvc and elements, persists
    // the last known PCM volume plus any pending restore target,
    // repairs at PCM start, and retries after the HAL settles.
    // The v0.4.8 log exposed the next hole: after a reconnect /
    // re-enumeration the KA11 UID changed only in its USB
    // location segment (…:1100000:2 -> …:100000:2), its rate and
    // volume had reset to 44.1 kHz / maximum, and the app
    // auto-started in persisted DoP mode. The exact-UID lookup
    // missed the saved 0.1837 target, capture accepted maximum
    // as the user's PCM level, and persisted target=1.0. Volume
    // records therefore use a stable identity with the USB
    // location segment removed, and legacy exact-UID records are
    // migrated by matching that stable identity.
    private func stableVolumeIdentity(_ uid: String) -> String {
        let parts: [String] = uid.split(separator: ":").map(String.init)
        if parts.count >= 5 && parts[0] == "AppleUSBAudioEngine" {
            var stable: [String] = []
            for index in 0..<parts.count {
                if index != parts.count - 2 {
                    stable.append(parts[index])
                }
            }
            return stable.joined(separator: ":")
        }
        return uid
    }

    private func volumeKeyPrefix(_ pending: Bool) -> String {
        if pending { return "lilin.pendingVolumeRestore." }
        return "lilin.pcmVolume."
    }

    private func volumeKey(_ uid: String, pending: Bool) -> String {
        return volumeKeyPrefix(pending) + stableVolumeIdentity(uid)
    }

    private func persistedVolumeForDevice(
        _ uid: String, pending: Bool) -> Float32? {
        let defaults: UserDefaults = UserDefaults.standard
        let key: String = volumeKey(uid, pending: pending)
        if defaults.object(forKey: key) != nil {
            let value: Double = defaults.double(forKey: key)
            if value >= 0.0 && value <= 1.0 { return Float32(value) }
        }
        // Legacy v0.4.7 records were keyed by the full UID,
        // including the volatile USB location segment.
        let prefix: String = volumeKeyPrefix(pending)
        let identity: String = stableVolumeIdentity(uid)
        let all: [String: Any] = defaults.dictionaryRepresentation()
        for (storedKey, storedValue) in all {
            if !storedKey.hasPrefix(prefix) { continue }
            let storedUID: String = String(storedKey.dropFirst(prefix.count))
            if stableVolumeIdentity(storedUID) != identity { continue }
            if let number = storedValue as? NSNumber {
                let value: Double = number.doubleValue
                if value >= 0.0 && value <= 1.0 {
                    return Float32(value)
                }
            }
        }
        return nil
    }

    private func savePersistedVolumeForDevice(
        _ uid: String, pending: Bool, _ volume: Float32) {
        // An immediate (safety-path) save supersedes any
        // coalesced drag save still waiting for this device,
        // so the older drag value cannot land afterwards.
        if !pending {
            pendingPCMVolumeSaveLock.lock()
            if let waiting = pendingPCMVolumeSave,
               waiting.uid == uid {
                pendingPCMVolumeSave = nil
                pendingPCMVolumeSaveGeneration += 1
            }
            pendingPCMVolumeSaveLock.unlock()
        }
        UserDefaults.standard.set(
            Double(volume), forKey: volumeKey(uid, pending: pending))
        // A representative-only save supersedes any older
        // per-element record: keeping it would resurrect a
        // stale balance on the next repair (v0.4.82).
        // Callers that know the channel state save it with
        // savePersistedVolumeStateForDevice instead.
        UserDefaults.standard.removeObject(
            forKey: volumeStateKey(uid, pending: pending))
    }

    // Per-element volume state (v0.4.82). The scalar records
    // above remember only the representative level; a user
    // with a non-centred balance (or a multichannel setup)
    // lost it whenever a repair flattened every channel to
    // that scalar, and a dropped per-channel restore write
    // (KA11 element 2 staying 0 after a rate change) was
    // invisible to representative-only verification. The
    // full state -- every exposed element scalar plus the
    // virtual main volume -- is therefore persisted
    // alongside the scalar, under its own key prefix so
    // the scalar prefix scans above never see it.
    private func volumeStateKey(
        _ uid: String, pending: Bool) -> String {
        let prefix: String = pending
            ? "lilin.pendingVolumeRestoreState."
            : "lilin.pcmVolumeState."
        return prefix + stableVolumeIdentity(uid)
    }

    private func persistedVolumeStateForDevice(
        _ uid: String, pending: Bool)
        -> (volumes: [(element: UInt32, volume: Float32)],
            virtualMain: Float32?)? {
        let defaults: UserDefaults = UserDefaults.standard
        var stored: [String: Any]? =
            defaults.dictionary(
                forKey: volumeStateKey(uid, pending: pending))
        if stored == nil {
            // Legacy records were keyed by the full UID,
            // like the scalar ones.
            let prefix: String = pending
                ? "lilin.pendingVolumeRestoreState."
                : "lilin.pcmVolumeState."
            let identity: String = stableVolumeIdentity(uid)
            for (storedKey, storedValue) in
                defaults.dictionaryRepresentation() {
                if !storedKey.hasPrefix(prefix) { continue }
                let storedUID: String =
                    String(storedKey.dropFirst(prefix.count))
                if stableVolumeIdentity(storedUID) != identity {
                    continue
                }
                stored = storedValue as? [String: Any]
                if stored != nil { break }
            }
        }
        guard let record = stored else { return nil }
        var volumes: [(element: UInt32, volume: Float32)] = []
        var virtualMain: Float32? = nil
        for (field, raw) in record {
            guard let number = raw as? NSNumber else { continue }
            let value: Double = number.doubleValue
            if value < 0.0 || value > 1.0 { continue }
            if field == "vmvc" {
                virtualMain = Float32(value)
            } else if let element = UInt32(field) {
                volumes.append((element, Float32(value)))
            }
        }
        volumes.sort { $0.element < $1.element }
        if volumes.isEmpty && virtualMain == nil { return nil }
        return (volumes, virtualMain)
    }

    private func savePersistedVolumeStateForDevice(
        _ uid: String, pending: Bool,
        volumes: [(element: UInt32, volume: Float32)],
        virtualMain: Float32?) {
        if volumes.isEmpty && virtualMain == nil { return }
        if !pending {
            pendingPCMVolumeSaveLock.lock()
            if let waiting = pendingPCMVolumeSave,
               waiting.uid == uid {
                pendingPCMVolumeSave = nil
                pendingPCMVolumeSaveGeneration += 1
            }
            pendingPCMVolumeSaveLock.unlock()
        }
        var record: [String: Double] = [:]
        for entry in volumes {
            record[String(entry.element)] = Double(entry.volume)
        }
        if let virtualMain = virtualMain {
            record["vmvc"] = Double(virtualMain)
        }
        let defaults: UserDefaults = UserDefaults.standard
        defaults.set(record,
                     forKey: volumeStateKey(uid, pending: pending))
        // Keep the representative scalar in step for the
        // paths (and older builds) that read only it.
        if let representative =
            representativeVolume(volumes, virtualMain) {
            defaults.set(Double(representative),
                         forKey: volumeKey(uid, pending: pending))
        }
    }

    // Coalesced save for deliberate PCM volume changes
    // (v0.4.66): a slider drag fires the property listener
    // per step (and per property), and each event used to
    // write UserDefaults. The safety judgement in
    // pcmPropertyChanged still runs immediately on every
    // event; only the persistence of the settled level is
    // debounced. Flushed synchronously on stop / start so
    // a transition or quit cannot lose the last value.
    private var pendingPCMVolumeSave:
        (uid: String, volume: Float32,
         volumes: [(element: UInt32, volume: Float32)],
         virtualMain: Float32?)?
    private var pendingPCMVolumeSaveGeneration: Int = 0
    // The listener/scheduler run on the engine queue while
    // flush (stop/startTap) can arrive from the main
    // thread (menu rate/bit-depth picks), so the pending
    // state above is lock-guarded.
    private let pendingPCMVolumeSaveLock = NSLock()

    private func schedulePersistedPCMVolumeSave(
        uid: String, volume: Float32,
        volumes: [(element: UInt32, volume: Float32)] = [],
        virtualMain: Float32? = nil) {
        pendingPCMVolumeSaveLock.lock()
        pendingPCMVolumeSave = (uid: uid, volume: volume,
                                volumes: volumes,
                                virtualMain: virtualMain)
        pendingPCMVolumeSaveGeneration += 1
        let generation: Int = pendingPCMVolumeSaveGeneration
        pendingPCMVolumeSaveLock.unlock()
        engineQueue.asyncAfter(deadline: .now() + 0.3) {
            [weak self] in
            guard let self = self else { return }
            self.pendingPCMVolumeSaveLock.lock()
            let current: Int =
                self.pendingPCMVolumeSaveGeneration
            self.pendingPCMVolumeSaveLock.unlock()
            if current != generation { return }
            self.flushPendingPCMVolumeSave()
        }
    }

    private func flushPendingPCMVolumeSave() {
        pendingPCMVolumeSaveLock.lock()
        let waiting = pendingPCMVolumeSave
        pendingPCMVolumeSave = nil
        pendingPCMVolumeSaveGeneration += 1
        pendingPCMVolumeSaveLock.unlock()
        guard let waiting = waiting else { return }
        if waiting.volumes.isEmpty
            && waiting.virtualMain == nil {
            UserDefaults.standard.set(
                Double(waiting.volume),
                forKey: volumeKey(waiting.uid, pending: false))
        } else {
            savePersistedVolumeStateForDevice(
                waiting.uid, pending: false,
                volumes: waiting.volumes,
                virtualMain: waiting.virtualMain)
        }
    }

    private func clearPersistedVolumeForDevice(
        _ uid: String, pending: Bool) {
        let defaults: UserDefaults = UserDefaults.standard
        let prefix: String = volumeKeyPrefix(pending)
        let identity: String = stableVolumeIdentity(uid)
        let all: [String: Any] = defaults.dictionaryRepresentation()
        for storedKey in all.keys {
            if !storedKey.hasPrefix(prefix) { continue }
            let storedUID: String = String(storedKey.dropFirst(prefix.count))
            if stableVolumeIdentity(storedUID) == identity {
                defaults.removeObject(forKey: storedKey)
            }
        }
        let statePrefix: String = pending
            ? "lilin.pendingVolumeRestoreState."
            : "lilin.pcmVolumeState."
        for storedKey in all.keys {
            if !storedKey.hasPrefix(statePrefix) { continue }
            let storedUID: String =
                String(storedKey.dropFirst(statePrefix.count))
            if stableVolumeIdentity(storedUID) == identity {
                defaults.removeObject(forKey: storedKey)
            }
        }
    }

    // Obligation ledger / baseline (state-design stage 2,
    // v0.4.77). The .sleep teardown deliberately does not
    // restore the nominal rate or physical format, so the
    // values to restore are persisted per device (stable
    // identity, USB location segment removed) at the
    // first DoP acquisition and kept until a complete
    // normal restore verifies. Without this, a wake PCM
    // build ran at the carrier rate and the next DoP
    // entry captured 352.8 kHz as its "prior rate", so
    // the drift became permanent. A carrier rate is
    // never recorded as a baseline: with no ledger and
    // the device already at a carrier, the baseline is
    // inferred only from a non-carrier rate observed
    // during PCM playback on this device in this launch,
    // otherwise recording is deferred until a non-carrier
    // acquisition. PCM volume target and the default-
    // output owner are recorded alongside; the pending
    // volume restore above remains the volume obligation
    // itself.
    private struct DeviceBaseline {
        var rate: Double
        var format: AudioStreamBasicDescription?
        var pcmVolume: Float32?
        // Full per-element state (v0.4.82), so discharging
        // the ledger restores the balance, not a flattened
        // representative level.
        var pcmVolumes: [(element: UInt32, volume: Float32)] = []
        var pcmVirtualMain: Float32?
        var defaultOutputUID: String?
    }

    private func baselineKey(_ uid: String, _ field: String)
        -> String {
        return "lilin.baseline."
            + stableVolumeIdentity(uid) + "." + field
    }

    private func loadBaseline(_ uid: String) -> DeviceBaseline? {
        let d = UserDefaults.standard
        guard d.object(forKey: baselineKey(uid, "rate")) != nil
        else { return nil }
        let rate = d.double(forKey: baselineKey(uid, "rate"))
        guard rate > 0, !isDoPCarrierRate(rate) else {
            // A carrier-rate ledger can only be corrupt or
            // from a future format change; never honor it
            // as the rate to restore to.
            lilinLog("baseline: ignoring invalid stored baseline rate \(rate)Hz for uid=\(uid)")
            return nil
        }
        var format: AudioStreamBasicDescription? = nil
        if d.object(forKey: baselineKey(uid, "formatID")) != nil {
            var f = AudioStreamBasicDescription()
            f.mSampleRate = rate
            f.mFormatID = UInt32(
                d.integer(forKey: baselineKey(uid, "formatID")))
            f.mFormatFlags = UInt32(
                d.integer(forKey: baselineKey(uid, "formatFlags")))
            f.mBytesPerPacket = UInt32(
                d.integer(forKey: baselineKey(uid, "bytesPerPacket")))
            f.mFramesPerPacket = UInt32(
                d.integer(forKey: baselineKey(uid, "framesPerPacket")))
            f.mBytesPerFrame = UInt32(
                d.integer(forKey: baselineKey(uid, "bytesPerFrame")))
            f.mChannelsPerFrame = UInt32(
                d.integer(forKey: baselineKey(uid, "channelsPerFrame")))
            f.mBitsPerChannel = UInt32(
                d.integer(forKey: baselineKey(uid, "bitsPerChannel")))
            f.mReserved = 0
            format = f
        }
        var pcmVolume: Float32? = nil
        if d.object(forKey: baselineKey(uid, "pcmVolume")) != nil {
            let v = d.double(forKey: baselineKey(uid, "pcmVolume"))
            if v >= 0, v <= 1 { pcmVolume = Float32(v) }
        }
        var pcmVolumes: [(element: UInt32, volume: Float32)] = []
        let elementPrefix: String =
            baselineKey(uid, "pcmVolumeElement.")
        for (key, raw) in d.dictionaryRepresentation() {
            if !key.hasPrefix(elementPrefix) { continue }
            let field: String =
                String(key.dropFirst(elementPrefix.count))
            guard let element = UInt32(field),
                  let number = raw as? NSNumber else { continue }
            let v: Double = number.doubleValue
            if v >= 0, v <= 1 {
                pcmVolumes.append((element, Float32(v)))
            }
        }
        pcmVolumes.sort { $0.element < $1.element }
        var pcmVirtualMain: Float32? = nil
        if d.object(forKey: baselineKey(uid, "pcmVirtualMainVolume")) != nil {
            let v = d.double(
                forKey: baselineKey(uid, "pcmVirtualMainVolume"))
            if v >= 0, v <= 1 { pcmVirtualMain = Float32(v) }
        }
        let defaultUID = d.string(
            forKey: baselineKey(uid, "defaultOutputUID"))
        return DeviceBaseline(rate: rate, format: format,
                              pcmVolume: pcmVolume,
                              pcmVolumes: pcmVolumes,
                              pcmVirtualMain: pcmVirtualMain,
                              defaultOutputUID: defaultUID)
    }

    private func saveBaseline(_ uid: String,
                              _ baseline: DeviceBaseline) {
        let d = UserDefaults.standard
        d.set(baseline.rate, forKey: baselineKey(uid, "rate"))
        if let f = baseline.format {
            d.set(Int(f.mFormatID),
                  forKey: baselineKey(uid, "formatID"))
            d.set(Int(f.mFormatFlags),
                  forKey: baselineKey(uid, "formatFlags"))
            d.set(Int(f.mBytesPerPacket),
                  forKey: baselineKey(uid, "bytesPerPacket"))
            d.set(Int(f.mFramesPerPacket),
                  forKey: baselineKey(uid, "framesPerPacket"))
            d.set(Int(f.mBytesPerFrame),
                  forKey: baselineKey(uid, "bytesPerFrame"))
            d.set(Int(f.mChannelsPerFrame),
                  forKey: baselineKey(uid, "channelsPerFrame"))
            d.set(Int(f.mBitsPerChannel),
                  forKey: baselineKey(uid, "bitsPerChannel"))
        } else {
            for field in ["formatID", "formatFlags",
                          "bytesPerPacket", "framesPerPacket",
                          "bytesPerFrame", "channelsPerFrame",
                          "bitsPerChannel"] {
                d.removeObject(forKey: baselineKey(uid, field))
            }
        }
        if let v = baseline.pcmVolume {
            d.set(Double(v), forKey: baselineKey(uid, "pcmVolume"))
        } else {
            d.removeObject(forKey: baselineKey(uid, "pcmVolume"))
        }
        let elementPrefix: String =
            baselineKey(uid, "pcmVolumeElement.")
        for key in d.dictionaryRepresentation().keys {
            if key.hasPrefix(elementPrefix) {
                d.removeObject(forKey: key)
            }
        }
        for entry in baseline.pcmVolumes {
            d.set(Double(entry.volume),
                  forKey: elementPrefix + String(entry.element))
        }
        if let v = baseline.pcmVirtualMain {
            d.set(Double(v),
                  forKey: baselineKey(uid, "pcmVirtualMainVolume"))
        } else {
            d.removeObject(
                forKey: baselineKey(uid, "pcmVirtualMainVolume"))
        }
        if let owner = baseline.defaultOutputUID {
            d.set(owner,
                  forKey: baselineKey(uid, "defaultOutputUID"))
        } else {
            d.removeObject(
                forKey: baselineKey(uid, "defaultOutputUID"))
        }
    }

    private func clearBaseline(_ uid: String, reason: String) {
        if loadBaseline(uid) == nil { return }
        let d = UserDefaults.standard
        for field in ["rate", "formatID", "formatFlags",
                      "bytesPerPacket", "framesPerPacket",
                      "bytesPerFrame", "channelsPerFrame",
                      "bitsPerChannel", "pcmVolume",
                      "pcmVirtualMainVolume",
                      "defaultOutputUID"] {
            d.removeObject(forKey: baselineKey(uid, field))
        }
        let elementPrefix: String =
            baselineKey(uid, "pcmVolumeElement.")
        for key in d.dictionaryRepresentation().keys {
            if key.hasPrefix(elementPrefix) {
                d.removeObject(forKey: key)
            }
        }
        lilinLog("baseline: obligation cleared for uid=\(uid) (\(reason))")
    }

    // An explicit menu rate / bit-depth pick supersedes
    // any outstanding ledger for that device: the user
    // has just chosen the configuration themselves, so
    // the next PCM start must not undo it by applying
    // the baseline.
    func clearBaselineForUserConfiguration(uid: String,
                                           reason: String) {
        clearBaseline(uid, reason: reason)
    }

    private func baselineFormatMatches(
        _ current: AudioStreamBasicDescription?,
        _ baseline: AudioStreamBasicDescription?) -> Bool {
        guard let baseline = baseline else { return true }
        guard let current = current else { return false }
        return abs(current.mSampleRate - baseline.mSampleRate) < 1.0
            && current.mFormatID == baseline.mFormatID
            && current.mFormatFlags == baseline.mFormatFlags
            && current.mBitsPerChannel == baseline.mBitsPerChannel
            && current.mChannelsPerFrame
                == baseline.mChannelsPerFrame
    }

    private func representativeVolume(
        _ volumes: [(element: UInt32, volume: Float32)],
        _ virtualMain: Float32?) -> Float32? {
        if let virtualMain = virtualMain { return virtualMain }
        if volumes.isEmpty { return nil }
        return volumes[0].volume
    }

    // Highest scalar across vmvc and every element. The
    // fail-silent checks must look at this, not the
    // representative: one channel left at maximum (or at
    // zero) is exactly the failure shape a representative
    // read-back cannot see (v0.4.82).
    private func maximumVolume(
        _ volumes: [(element: UInt32, volume: Float32)],
        _ virtualMain: Float32?) -> Float32? {
        var result: Float32? = virtualMain
        for v in volumes {
            if let current = result {
                if v.volume > current { result = v.volume }
            } else {
                result = v.volume
            }
        }
        return result
    }

    private func volumeStateIsZero(
        _ volumes: [(element: UInt32, volume: Float32)],
        _ virtualMain: Float32?) -> Bool {
        guard let maximum = maximumVolume(volumes, virtualMain)
        else { return false }
        return maximum <= 0.001
    }

    // True only when EVERY target element and the vmvc read
    // back within tolerance, and no currently exposed
    // element is missing from the target. A single dropped
    // channel write therefore fails verification instead
    // of passing on the vmvc alone (the KA11 one-ear bug,
    // v0.4.82).
    private func volumeStateMatches(
        currentVolumes: [(element: UInt32, volume: Float32)],
        currentMain: Float32?,
        targetVolumes: [(element: UInt32, volume: Float32)],
        targetMain: Float32?) -> Bool {
        for target in targetVolumes {
            var readBack: Float32? = nil
            for current in currentVolumes {
                if current.element == target.element {
                    readBack = current.volume
                }
            }
            guard let value = readBack else { return false }
            if abs(value - target.volume) > 0.01 { return false }
        }
        // Elements missing from the target are expected
        // at the representative level, matching what
        // applyDeviceVolume writes for them.
        let representative: Float32 =
            representativeVolume(targetVolumes, targetMain)
            ?? 0.25
        for current in currentVolumes {
            var known: Bool = false
            for target in targetVolumes {
                if target.element == current.element {
                    known = true
                }
            }
            if !known
                && abs(current.volume - representative) > 0.01 {
                return false
            }
        }
        if let targetMain = targetMain {
            guard let currentMain = currentMain else {
                return false
            }
            if abs(currentMain - targetMain) > 0.01 {
                return false
            }
        }
        return true
    }

    // Target volumes for the elements the device exposes
    // now, taken from a captured/persisted state where it
    // has the element and from the representative scalar
    // where it does not (channel count changed, or a
    // legacy scalar-only record). This is what keeps a
    // repair from flattening a balance it knows, while
    // still covering channels it does not.
    private func targetVolumesForCurrent(
        currentVolumes: [(element: UInt32, volume: Float32)],
        stateVolumes: [(element: UInt32, volume: Float32)],
        scalar: Float32)
        -> [(element: UInt32, volume: Float32)] {
        var result: [(element: UInt32, volume: Float32)] = []
        for current in currentVolumes {
            var value: Float32 = scalar
            for state in stateVolumes {
                if state.element == current.element {
                    value = state.volume
                }
            }
            result.append((current.element, value))
        }
        if result.isEmpty { result = stateVolumes }
        return result
    }

    // Write vmvc AND every element scalar. Either one alone may
    // be the value the HAL actually honors for a given device,
    // and the v0.4.4 log proved element-only writes do not move
    // the KA11's effective volume promptly. Elements the
    // device exposes now but the target does not list (the
    // channel count changed across a format switch, or the
    // capture predates a channel appearing) are written at
    // the representative level too, so no channel is left
    // at a transition reset value. The element writes run
    // after the vmvc write, and once more after a vmvc
    // re-write if the first vmvc write did not stick, so
    // the last writes on every channel are the target
    // values themselves (v0.4.82).
    private func applyDeviceVolume(
        _ device: AudioDeviceID,
        _ volumes: [(element: UInt32, volume: Float32)],
        _ virtualMain: Float32?) {
        let representative: Float32 =
            representativeVolume(volumes, virtualMain) ?? 0.25
        let completed: [(element: UInt32, volume: Float32)] =
            targetVolumesForCurrent(
                currentVolumes: deviceOutputVolumes(device),
                stateVolumes: volumes, scalar: representative)
        if let virtualMain = virtualMain {
            setDeviceVirtualMainVolume(device, volume: virtualMain)
        }
        for v in completed {
            setDeviceOutputVolume(device, element: v.element, volume: v.volume)
        }
        if let virtualMain = virtualMain {
            let readBack: Float32? =
                deviceVirtualMainVolume(device)
            var vmvcMatches: Bool = false
            if let readBackValue = readBack {
                if abs(readBackValue - virtualMain) <= 0.01 {
                    vmvcMatches = true
                }
            }
            if !vmvcMatches {
                setDeviceVirtualMainVolume(
                    device, volume: virtualMain)
                for v in completed {
                    setDeviceOutputVolume(
                        device, element: v.element,
                        volume: v.volume)
                }
            }
        }
    }

    private func deviceVolumeMatches(
        _ device: AudioDeviceID,
        _ volumes: [(element: UInt32, volume: Float32)],
        _ virtualMain: Float32?,
        logLabel: String) -> Bool {
        var allMatch: Bool = true
        let current: [(element: UInt32, volume: Float32)] =
            deviceOutputVolumes(device)
        // Every exposed element must match (v0.4.82): an
        // element the target does not list could be
        // sitting at a reset maximum (or zero) that no
        // target read-back would show. applyDeviceVolume
        // writes such elements at the representative
        // level, so that is their expected value here.
        let representative: Float32 =
            representativeVolume(volumes, virtualMain) ?? 0.25
        for c in current {
            var known: Bool = false
            for v in volumes {
                if v.element == c.element { known = true }
            }
            if !known {
                lilinLog("DoP: \(logLabel) volume element \(c.element): target=\(representative) (representative, element not in captured state) read-back=\(c.volume)")
                if abs(c.volume - representative) > 0.01 {
                    allMatch = false
                }
            }
        }
        for v in volumes {
            var readBack: Float32 = -1
            for c in current {
                if c.element == v.element { readBack = c.volume }
            }
            lilinLog("DoP: \(logLabel) volume element \(v.element): target=\(v.volume) read-back=\(readBack)")
            if abs(readBack - v.volume) > 0.01 { allMatch = false }
        }
        if let virtualMain = virtualMain {
            let readBack: Float32? = deviceVirtualMainVolume(device)
            lilinLog("DoP: \(logLabel) virtual main volume: target=\(virtualMain) read-back=\(String(describing: readBack))")
            if let readBackValue = readBack {
                if abs(readBackValue - virtualMain) > 0.01 {
                    allMatch = false
                }
            } else {
                allMatch = false
            }
        }
        return allMatch
    }

    // Fail-safe volume guard (v0.4.12). The 2026-12-12 log showed
    // the DoP exit itself restoring correctly (target 0.1837 read
    // back confirmed), but the exit sequence restored the rate /
    // physical format (crossing a bit-depth change: s16 -> s32
    // read-back) and released hog mode BEFORE writing the volume
    // back, leaving a window where the device sat at the DoP unity
    // pin with the system mix free to play through it at maximum.
    // A format change can also reset the device volume to maximum
    // after our restore has already verified. The guard therefore
    // zeroes the device volume (vmvc + elements, plus device mute)
    // BEFORE any rate / format / hog transition, restores the
    // target only after the transition, verifies by read-back,
    // and only then ramps DSP gain up. If the volume state cannot
    // be verified, output stays silent (DSP gain 0, device volume
    // 0 / muted) with a menu notice; the user recovers by setting
    // a non-maximum system volume or unmuting from the menu
    // (v0.4.67: both paths are wired to the recovery below).
    // Never blast.
    private(set) var safetyNotice: String?
    private var safetyHoldDeviceID: AudioDeviceID = 0
    private var safetyHoldDeviceUID: String = ""
    private var safetyWatchUntil: Date = Date.distantPast
    private var safetyWatchTargetVolume: Float32?
    // Per-element form of the watch target (v0.4.82), so a
    // late-reset repair restores the balance instead of
    // flattening every channel to the representative.
    private var safetyWatchTargetVolumes:
        [(element: UInt32, volume: Float32)] = []
    private var safetyWatchTargetMain: Float32?
    private var safetyRepairInProgress: Bool = false
    private var pendingRestoreMute: Bool?
    private var pendingRestoreMuteDeviceID: AudioDeviceID = 0

    private func currentRepresentativeVolume(
        _ device: AudioDeviceID) -> Float32? {
        let volumes: [(element: UInt32, volume: Float32)] =
            deviceOutputVolumes(device)
        let virtualMain: Float32? = deviceVirtualMainVolume(device)
        return representativeVolume(volumes, virtualMain)
    }

    // Drive the device volume to true zero (vmvc + every element)
    // and mute the device, then verify by read-back. Returns true
    // only when the read-back confirms zero. A device with no
    // volume control at all returns false (nothing was zeroed).
    // Most callers discard the result (`_ = zeroDeviceVolume(...)`,
    // v0.4.64 judgement item 4) -- that is not a swallowed error:
    // the read-back verification and its log line happen inside
    // this function, and each caller re-verifies before anything
    // can become audible (the target restore is checked with
    // deviceVolumeMatches, mute is restored only after that
    // verification, and an unverified state stays silent via
    // device mute / DSP gain 0 / safety hold plus delayed
    // retries). Representative sites are commented as such.
    private func zeroDeviceVolume(
        _ device: AudioDeviceID, label: String) -> Bool {
        let volumes: [(element: UInt32, volume: Float32)] =
            deviceOutputVolumes(device)
        let virtualMain: Float32? = deviceVirtualMainVolume(device)
        if volumes.isEmpty && virtualMain == nil {
            lilinLog("safety guard: \(label): device \(device) has no volume control to zero")
            return false
        }
        var zeroVolumes: [(element: UInt32, volume: Float32)] = []
        for v in volumes {
            zeroVolumes.append((v.element, Float32(0.0)))
        }
        var zeroMain: Float32? = nil
        if virtualMain != nil { zeroMain = 0.0 }
        lilinLog("safety guard: \(label): zeroing device \(device) volume before transition")
        applyDeviceVolume(device, zeroVolumes, zeroMain)
        setDeviceOutputMute(device, muted: true)
        Thread.sleep(forTimeInterval: 0.05)
        let matched: Bool = deviceVolumeMatches(
            device, zeroVolumes, zeroMain,
            logLabel: "zero (\(label))")
        lilinLog("safety guard: \(label): device \(device) volume zero verified=\(matched)")
        return matched
    }

    private func setSafetyHold(
        device: AudioDeviceID, uid: String, reason: String) {
        safetyHoldDeviceID = device
        safetyHoldDeviceUID = uid
        safetyNotice =
            "音量を確認できないため無音で保持しています（システム音量を設定するかミュートを解除すると再開します）"
        lilinLog("safety guard: HOLD silent on device \(device): \(reason)")
        onStateChange?(makeStateSnapshot())
    }

    private func clearSafetyHold(reason: String) {
        if safetyHoldDeviceID == 0 && safetyNotice == nil { return }
        safetyHoldDeviceID = 0
        safetyHoldDeviceUID = ""
        safetyNotice = nil
        lilinLog("safety guard: hold released: \(reason)")
        onStateChange?(makeStateSnapshot())
    }

    // The guard mutes the device during transitions; the prior
    // mute state is restored only after the volume read-back has
    // verified, so an unverified maximum can never become audible
    // through the system mix. If verification never lands, the
    // device simply stays muted (fail silent).
    private func rememberDeviceMuteBeforeGuardZero(
        _ device: AudioDeviceID) {
        if pendingRestoreMute != nil &&
            pendingRestoreMuteDeviceID == device { return }
        pendingRestoreMute = deviceOutputMute(device) ?? false
        pendingRestoreMuteDeviceID = device
    }

    private func restorePendingDeviceMute(_ device: AudioDeviceID) {
        guard let mute = pendingRestoreMute else { return }
        if pendingRestoreMuteDeviceID != 0 &&
            pendingRestoreMuteDeviceID != device { return }
        pendingRestoreMute = nil
        pendingRestoreMuteDeviceID = 0
        setDeviceOutputMute(device, muted: mute)
        lilinLog("safety guard: device \(device) mute restored to \(mute) after volume verification")
    }

    // User-initiated safety-hold recovery (v0.4.67): the
    // user just set a volume (slider / volume keys, which
    // unmute) or pressed unmute in the menu, so their
    // latest intent is "audible at this level". Restoring
    // the recorded prior mute there would undo that --
    // e.g. the slider handler unmuted the device, then
    // the property-listener recovery re-muted it because
    // the device had been muted before the guard zeroed
    // it. Drop the pending record instead and make sure
    // the device is unmuted, so the promised recovery
    // actually resumes. Automatic verified restores
    // (delayed restore, PCM-start repair, guarded device
    // change) keep restorePendingDeviceMute above: no
    // user intent intervenes there.
    private func discardPendingDeviceMuteForUserRecovery(
        _ device: AudioDeviceID) {
        if pendingRestoreMuteDeviceID == 0 ||
            pendingRestoreMuteDeviceID == device {
            pendingRestoreMute = nil
            pendingRestoreMuteDeviceID = 0
        }
        setDeviceOutputMute(device, muted: false)
    }

    // Delayed restore retries (v0.4.7): the HAL may apply its own
    // stored volume after our immediate write, or settle the
    // rate/format restore late. Only rescue the specific failure
    // shape (still at maximum while the target is lower) so a
    // volume the user deliberately set after leaving DoP is
    // never fought. A new DoP entry bumps the generation and
    // cancels these retries; the pending target stays persisted
    // for the capture sanity check there.
    private func scheduleDelayedVolumeRestore(
        device: AudioDeviceID,
        uid: String,
        volumes: [(element: UInt32, volume: Float32)],
        virtualMain: Float32?,
        generation: Int) {
        let delays: [Double] = [0.5, 1.5, 3.0]
        for delay in delays {
            engineQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self else { return }
                self.delayedVolumeRestoreTick(
                    device: device, uid: uid, volumes: volumes,
                    virtualMain: virtualMain,
                    generation: generation)
            }
        }
    }

    private func delayedVolumeRestoreTick(
        device: AudioDeviceID,
        uid: String,
        volumes: [(element: UInt32, volume: Float32)],
        virtualMain: Float32?,
        generation: Int) {
        if generation != volumeRestoreGeneration { return }
        if isTransitionWorkRunning?() == true {
            // Defer, not drop (v0.4.57): the restore
            // must land after the staircase settles;
            // the guard holds silence meanwhile.
            engineQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self else { return }
                self.delayedVolumeRestoreTick(
                    device: device, uid: uid,
                    volumes: volumes,
                    virtualMain: virtualMain,
                    generation: generation)
            }
            return
        }
        if dopActive { return }
        if deviceHogOwner(device) == getpid() { return }
        var rate: Float64 = 0
        let rateOK: Bool = getDeviceProperty(
            device, kAudioDevicePropertyNominalSampleRate, &rate)
        if !rateOK || rate <= 0 {
            lilinLog("DoP: delayed volume restore skipped, device \(device) unavailable; pending target kept")
            return
        }
        if isDoPCarrierRate(rate) { return }
        let target: Float32? =
            representativeVolume(volumes, virtualMain)
        let currentVolumes: [(element: UInt32, volume: Float32)] =
            deviceOutputVolumes(device)
        let currentMain: Float32? = deviceVirtualMainVolume(device)
        let current: Float32? =
            representativeVolume(currentVolumes, currentMain)
        guard let targetValue = target else { return }
        guard let currentValue = current else { return }
        // Confirm only when EVERY channel matches
        // (v0.4.82). The representative alone confirmed
        // the KA11 one-ear state: vmvc read back at the
        // target while element 2 stayed 0 after a rate
        // change dropped its restore write.
        if volumeStateMatches(
            currentVolumes: currentVolumes,
            currentMain: currentMain,
            targetVolumes: volumes, targetMain: virtualMain) {
            clearPersistedVolumeForDevice(uid, pending: true)
            savePersistedVolumeStateForDevice(
                uid, pending: false,
                volumes: currentVolumes,
                virtualMain: currentMain)
            lilinLog("DoP: delayed volume restore confirmed at \(currentValue) on device \(device) (all channels verified); pending target cleared")
            restorePendingDeviceMute(device)
            clearSafetyHold(
                reason: "delayed restore confirmed at \(currentValue)")
            return
        }
        // Stand down only for a deliberate level: some
        // channel above its target (but none at maximum
        // the target does not call for) means the user
        // set a new level/balance after the unverified
        // restore. A mismatch made only of channels at
        // or below target is a dropped restore write --
        // re-apply below instead of respecting it. Zero
        // everywhere is our own guard state (v0.4.12).
        let currentMaximum: Float32 =
            maximumVolume(currentVolumes, currentMain) ?? 0
        let targetMaximum: Float32 =
            maximumVolume(volumes, virtualMain) ?? 0
        var deliberateAboveTarget: Bool = false
        for currentEntry in currentVolumes {
            var targetEntry: Float32 = targetValue
            for entry in volumes {
                if entry.element == currentEntry.element {
                    targetEntry = entry.volume
                }
            }
            if currentEntry.volume > targetEntry + 0.05
                && currentEntry.volume < 0.99 {
                deliberateAboveTarget = true
            }
        }
        if let currentMainValue = currentMain,
           let targetMainValue = virtualMain,
           currentMainValue > targetMainValue + 0.05
            && currentMainValue < 0.99 {
            deliberateAboveTarget = true
        }
        let resetToMaximum: Bool =
            currentMaximum >= 0.99 && targetMaximum < 0.99
        if deliberateAboveTarget && !resetToMaximum
            && !volumeStateIsZero(currentVolumes, currentMain) {
            clearPersistedVolumeForDevice(uid, pending: true)
            savePersistedVolumeStateForDevice(
                uid, pending: false,
                volumes: currentVolumes,
                virtualMain: currentMain)
            lilinLog("DoP: delayed volume restore stood down, current=\(currentValue) target=\(targetValue); respecting current per-channel level")
            restorePendingDeviceMute(device)
            clearSafetyHold(
                reason: "delayed restore stands down at verified volume \(currentValue)")
            return
        }
        if targetMaximum >= 0.99 && !resetToMaximum
            && !volumeStateIsZero(currentVolumes, currentMain) {
            return
        }
        lilinLog("DoP: delayed volume restore re-applying target=\(targetValue) on device \(device) (current=\(currentValue))")
        // Return discarded: the target apply right below
        // is verified by deviceVolumeMatches, and the
        // device stays muted until that passes.
        _ = zeroDeviceVolume(
            device, label: "delayed restore")
        applyDeviceVolume(device, volumes, virtualMain)
        Thread.sleep(forTimeInterval: 0.05)
        if deviceVolumeMatches(
            device, volumes, virtualMain,
            logLabel: "delayed restore") {
            clearPersistedVolumeForDevice(uid, pending: true)
            savePersistedVolumeStateForDevice(
                uid, pending: false,
                volumes: deviceOutputVolumes(device),
                virtualMain: deviceVirtualMainVolume(device))
            restorePendingDeviceMute(device)
            clearSafetyHold(
                reason: "delayed restore confirmed after zero-first re-apply")
        }
    }

    // PCM safety state (v0.4.8). lastPCMObserved* distinguishes a
    // deliberate maximum (seen during PCM playback) from an OS /
    // reconnect reset to maximum. pcmSafetyDesiredVolume is set
    // only while the device volume is stuck at maximum with a
    // lower restore target; the DSP then holds compensation gain
    // desired/current until the device volume settles below max.
    private var lastPCMObservedUID: String = ""
    private var lastPCMObservedRate: Double = 0
    private var pcmMaximumObservedThisLaunch: Bool = false
    private var pcmSafetyTargetGain: Float = 1.0
    private var pcmSafetyDesiredVolume: Float32?
    private var pcmSafetyDeviceID: AudioDeviceID = 0
    private var pcmSafetyDeviceUID: String = ""
    private var pcmSafetyGeneration: Int = 0
    private var pcmPropertyListeners:
        [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var pcmPropertyListenerDeviceID: AudioDeviceID = 0
    // One deferred pcmPropertyChanged re-check at a time
    // (v0.4.57); it re-reads fresh state, so coalescing
    // events that arrive during a staircase loses nothing.
    private var pcmPropertyRecheckPending: Bool = false

    // Observe the PCM volume at PCM start (v0.4.7/v0.4.8, fail-safe
    // rework v0.4.12): remember it as the last known good level for
    // this device, repair a pending / reconnect-reset maximum
    // BEFORE audio starts, and return the DSP safety-ramp target
    // gain. Invariant: the ramp target is unity only into a
    // verified volume state (a read-back non-maximum level, a
    // verified repair, or a maximum the user deliberately set
    // during PCM playback on this device/rate, or a persisted
    // pending target of maximum from a deliberate DoP capture).
    // An unknown maximum with no restore target is zeroed and the
    // output held silent (gain 0) until the user sets a volume.
    private func observeAndRepairPCMVolume(output: AudioDeviceInfo) -> Float {
        pcmSafetyDesiredVolume = nil
        pcmSafetyTargetGain = 1.0
        pcmSafetyDeviceID = output.id
        pcmSafetyDeviceUID = output.uid
        var freshRate: Float64 = 0
        _ = getDeviceProperty(
            output.id, kAudioDevicePropertyNominalSampleRate, &freshRate)
        let rate: Double = freshRate > 0 ? freshRate : output.sampleRate
        let volumes: [(element: UInt32, volume: Float32)] =
            deviceOutputVolumes(output.id)
        let virtualMain: Float32? = deviceVirtualMainVolume(output.id)
        let current: Float32? = representativeVolume(volumes, virtualMain)
        guard let currentValue = current else {
            // No volume control at all: a fixed-level device. The
            // safety ramp still fades in from zero; there is no
            // device volume state to verify or to blast through.
            lilinLog("PCM volume observed on \(output.name): no volume control (fixed-level device); safety ramp only")
            lastPCMObservedUID = output.uid
            lastPCMObservedRate = rate
            return 1.0
        }
        let pending: Float32? =
            persistedVolumeForDevice(output.uid, pending: true)
        let lastGood: Float32? =
            persistedVolumeForDevice(output.uid, pending: false)
        let pendingState =
            persistedVolumeStateForDevice(output.uid, pending: true)
        let lastGoodState =
            persistedVolumeStateForDevice(output.uid, pending: false)
        let currentMaximum: Float32 =
            maximumVolume(volumes, virtualMain) ?? currentValue
        let currentIsZero: Bool =
            volumeStateIsZero(volumes, virtualMain)
        let discontinuity: Bool =
            lastPCMObservedUID.isEmpty ||
            lastPCMObservedUID != output.uid ||
            abs(lastPCMObservedRate - rate) > 1.0
        lilinLog("PCM volume observed on \(output.name): current=\(currentValue) pendingRestore=\(String(describing: pending)) lastGood=\(String(describing: lastGood)) uid=\(output.uid) stable=\(stableVolumeIdentity(output.uid)) rate=\(rate) discontinuity=\(discontinuity)")
        // A maximum is deliberate only if the user was seen setting
        // it during PCM playback on this same device and rate, or
        // a pending DoP-exit target says maximum was captured.
        var deliberateMaximum: Bool = false
        if pcmMaximumObservedThisLaunch && !discontinuity {
            deliberateMaximum = true
        }
        if let pendingValue = pending {
            if pendingValue >= 0.99 { deliberateMaximum = true }
        }
        var desired: Float32? = nil
        var desiredVolumes:
            [(element: UInt32, volume: Float32)] = []
        var desiredMain: Float32? = nil
        if let pendingValue = pending {
            if pendingValue < 0.99 {
                desired = pendingValue
                desiredVolumes = pendingState?.volumes ?? []
                desiredMain = pendingState?.virtualMain
                    ?? pendingValue
            }
        }
        if desired == nil && currentMaximum >= 0.99
            && !deliberateMaximum {
            if let lastGoodValue = lastGood {
                if lastGoodValue < 0.99 {
                    desired = lastGoodValue
                    desiredVolumes = lastGoodState?.volumes ?? []
                    desiredMain = lastGoodState?.virtualMain
                        ?? lastGoodValue
                    savePersistedVolumeStateForDevice(
                        output.uid, pending: true,
                        volumes: targetVolumesForCurrent(
                            currentVolumes: volumes,
                            stateVolumes: desiredVolumes,
                            scalar: lastGoodValue),
                        virtualMain: desiredMain)
                    lilinLog("PCM safety: unknown maximum on some channel; using persisted PCM volume \(lastGoodValue) instead of maximum")
                }
            }
        }
        // Dropped per-channel write with no pending record
        // left (v0.4.82): the vmvc still reads at the last
        // known level but a channel sits below its recorded
        // value -- the KA11 one-ear shape, whose pending
        // record an earlier representative-only check had
        // already cleared. Repair to the recorded balance.
        // A deliberate overall level change moves the vmvc
        // too, so it does not match this signature.
        if desired == nil, let lastGoodValue = lastGood,
           let state = lastGoodState,
           lastGoodValue < 0.99, !currentIsZero {
            let stateMain: Float32 =
                state.virtualMain ?? lastGoodValue
            var vmvcAtRecordedLevel: Bool = false
            if let virtualMainValue = virtualMain {
                if abs(virtualMainValue - stateMain) <= 0.01 {
                    vmvcAtRecordedLevel = true
                }
            }
            let targetVolumes = targetVolumesForCurrent(
                currentVolumes: volumes,
                stateVolumes: state.volumes,
                scalar: lastGoodValue)
            var channelDropped: Bool = false
            var channelAbove: Bool = false
            for currentEntry in volumes {
                for targetEntry in targetVolumes {
                    if targetEntry.element != currentEntry.element {
                        continue
                    }
                    if currentEntry.volume
                        < targetEntry.volume - 0.05 {
                        channelDropped = true
                    }
                    if currentEntry.volume
                        > targetEntry.volume + 0.05 {
                        channelAbove = true
                    }
                }
            }
            if vmvcAtRecordedLevel && channelDropped
                && !channelAbove {
                desired = lastGoodValue
                desiredVolumes = state.volumes
                desiredMain = stateMain
                savePersistedVolumeStateForDevice(
                    output.uid, pending: true,
                    volumes: targetVolumes,
                    virtualMain: desiredMain)
                lilinLog("PCM safety: per-channel volume below recorded balance at unchanged vmvc; repairing dropped channel write to recorded state")
            }
        }
        if let desiredValue = desired {
            let repairVolumes = targetVolumesForCurrent(
                currentVolumes: volumes,
                stateVolumes: desiredVolumes,
                scalar: desiredValue)
            let repairMain: Float32 = desiredMain ?? desiredValue
            // Repair when any channel sits above its target,
            // at our own guard zero, or below its target
            // while the vmvc is at the target (a dropped
            // per-channel write). A level between zero and
            // the target with the vmvc also below target is
            // a deliberate quieter choice: respect it.
            var channelAboveTarget: Bool = false
            var channelBelowTarget: Bool = false
            for currentEntry in volumes {
                for targetEntry in repairVolumes {
                    if targetEntry.element != currentEntry.element {
                        continue
                    }
                    if currentEntry.volume
                        > targetEntry.volume + 0.05 {
                        channelAboveTarget = true
                    }
                    if currentEntry.volume
                        < targetEntry.volume - 0.05 {
                        channelBelowTarget = true
                    }
                }
            }
            var vmvcAtTarget: Bool = false
            if let virtualMainValue = virtualMain {
                if abs(virtualMainValue - repairMain) <= 0.01 {
                    vmvcAtTarget = true
                }
            }
            let needsRepair: Bool =
                channelAboveTarget || currentIsZero
                || (channelBelowTarget && vmvcAtTarget)
                || currentMaximum >= 0.99
                    && (maximumVolume(repairVolumes, repairMain)
                        ?? desiredValue) < 0.99
            if needsRepair {
                // Watch for a late HAL reset to maximum after the
                // repair verifies (bit-depth crossing, v0.4.12).
                safetyWatchUntil = Date().addingTimeInterval(5.0)
                safetyWatchTargetVolume = desiredValue
                safetyWatchTargetVolumes = repairVolumes
                safetyWatchTargetMain = repairMain
                rememberDeviceMuteBeforeGuardZero(output.id)
                // Return discarded: the repair target is
                // verified by deviceVolumeMatches below;
                // unverified means DSP compensation/hold,
                // never a ramp into an unknown level.
                _ = zeroDeviceVolume(
                    output.id, label: "PCM-start repair")
                lilinLog("safety guard: PCM-start repair target=\(desiredValue) on device \(output.id) (was \(currentValue))")
                applyDeviceVolume(output.id, repairVolumes, repairMain)
                Thread.sleep(forTimeInterval: 0.05)
                let matched: Bool = deviceVolumeMatches(
                    output.id, repairVolumes, repairMain,
                    logLabel: "PCM-start repair")
                if matched {
                    clearPersistedVolumeForDevice(output.uid, pending: true)
                    savePersistedVolumeStateForDevice(
                        output.uid, pending: false,
                        volumes: deviceOutputVolumes(output.id),
                        virtualMain: deviceVirtualMainVolume(output.id))
                    restorePendingDeviceMute(output.id)
                    clearSafetyHold(
                        reason: "PCM-start repair verified at \(desiredValue)")
                    lastPCMObservedUID = output.uid
                    lastPCMObservedRate = rate
                    lilinLog("safety guard: PCM-start volume verified at \(desiredValue); ramp 0 -> 1")
                    return 1.0
                }
                // Unverified. If the zero held, stay silent; if the
                // device is stuck at a known level, hold DSP
                // compensation desired/current. Never ramp to full
                // into an unverified maximum. Delayed restore and
                // the safety monitor keep working on it.
                let after: Float32? = maximumVolume(
                    deviceOutputVolumes(output.id),
                    deviceVirtualMainVolume(output.id))
                pcmSafetyDesiredVolume = desiredValue
                if let afterValue = after {
                    if afterValue <= 0.001 {
                        pcmSafetyTargetGain = 0.0
                    } else {
                        pcmSafetyTargetGain =
                            min(Float(1.0), Float(desiredValue / afterValue))
                    }
                } else {
                    pcmSafetyTargetGain = 0.0
                }
                volumeRestoreGeneration += 1
                scheduleDelayedVolumeRestore(
                    device: output.id, uid: output.uid,
                    volumes: repairVolumes, virtualMain: repairMain,
                    generation: volumeRestoreGeneration)
                setSafetyHold(
                    device: output.id, uid: output.uid,
                    reason: "PCM-start repair unverified (target=\(desiredValue) current=\(String(describing: after))); DSP gain held at \(pcmSafetyTargetGain)")
                lastPCMObservedUID = output.uid
                lastPCMObservedRate = rate
                return pcmSafetyTargetGain
            }
            // Settled at (or deliberately moved to) a verified
            // non-maximum level: the pending restore is done.
            clearPersistedVolumeForDevice(output.uid, pending: true)
        } else if pending != nil {
            clearPersistedVolumeForDevice(output.uid, pending: true)
        }
        if safetyHoldDeviceID == output.id && currentIsZero {
            // Our own guard zero with no restore target: keep
            // holding silent across the PCM start until the user
            // sets a volume or toggles mute (v0.4.12).
            pcmSafetyTargetGain = 0.0
            lilinLog("safety guard: PCM start on guard-zeroed device with no restore target; holding silent")
            lastPCMObservedUID = output.uid
            lastPCMObservedRate = rate
            return 0.0
        }
        if currentMaximum >= 0.99 && !deliberateMaximum {
            // Unknown maximum (on any channel) and no
            // restore target: fail silent.
            // Zero the device, hold DSP gain at 0, and wait for
            // the user to set a volume (property listener) or
            // unmute from the menu (setMuted recovery,
            // v0.4.67). This is the never-blast invariant.
            safetyWatchUntil = Date().addingTimeInterval(5.0)
            safetyWatchTargetVolume = nil
            safetyWatchTargetVolumes = []
            safetyWatchTargetMain = nil
            rememberDeviceMuteBeforeGuardZero(output.id)
            // Return discarded: DSP gain is held at 0 and
            // the safety hold/monitor re-checks the volume
            // regardless of whether this zero landed.
            _ = zeroDeviceVolume(
                output.id, label: "unknown maximum at PCM start")
            pcmSafetyTargetGain = 0.0
            setSafetyHold(
                device: output.id, uid: output.uid,
                reason: "unknown maximum at PCM start with no restore target; device zeroed, DSP gain 0")
            lastPCMObservedUID = output.uid
            lastPCMObservedRate = rate
            return 0.0
        }
        // Verified volume state: a non-maximum read-back, or a
        // deliberate maximum. Ramp up into it.
        if !currentIsZero {
            savePersistedVolumeStateForDevice(
                output.uid, pending: false,
                volumes: volumes, virtualMain: virtualMain)
        }
        if currentMaximum >= 0.99 {
            pcmMaximumObservedThisLaunch = true
            lilinLog("safety guard: deliberate maximum verified on \(output.name); ramp 0 -> 1")
        } else {
            lilinLog("safety guard: PCM volume verified at \(currentValue) on \(output.name); ramp 0 -> 1")
        }
        restorePendingDeviceMute(output.id)
        clearSafetyHold(
            reason: "PCM start volume verified at \(currentValue)")
        lastPCMObservedUID = output.uid
        lastPCMObservedRate = rate
        return 1.0
    }

    // While compensation is held, watch for the device volume to
    // settle below maximum (delayed restore landing, or the user
    // lowering it), then ramp DSP gain back to unity. Checks are
    // cheap and stop on stop()/mode switch via the generation.
    private func schedulePCMSafetyMonitor(generation: Int) {
        engineQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }
            self.pcmSafetyMonitorTick(generation: generation)
        }
    }

    private func pcmSafetyMonitorTick(generation: Int) {
        if generation != pcmSafetyGeneration { return }
        if isTransitionWorkRunning?() == true {
            // Defer (v0.4.57): releasing the hold mid-staircase
            // could unmute into an unsettled route; staying
            // silent until it settles is the safe direction.
            schedulePCMSafetyMonitor(generation: generation)
            return
        }
        if !running || dopActive { return }
        guard let desiredValue = pcmSafetyDesiredVolume else { return }
        let device: AudioDeviceID = pcmSafetyDeviceID
        let uid: String = pcmSafetyDeviceUID
        if device == 0 { return }
        if let output = outputDevice {
            if output.id != device { return }
        }
        let volumes: [(element: UInt32, volume: Float32)] =
            deviceOutputVolumes(device)
        let virtualMain: Float32? = deviceVirtualMainVolume(device)
        let current: Float32? = representativeVolume(volumes, virtualMain)
        guard let currentValue = current else {
            schedulePCMSafetyMonitor(generation: generation)
            return
        }
        // Release only into a verified non-maximum, non-zero
        // level on EVERY channel (v0.4.82): a representative
        // below maximum can hide a channel still at maximum.
        // Zero everywhere is our guard state: releasing DSP
        // gain to unity there would make a later delayed
        // restore land at full gain with no fade (v0.4.12).
        let currentMaximum: Float32 =
            maximumVolume(volumes, virtualMain) ?? currentValue
        if !volumeStateIsZero(volumes, virtualMain)
            && currentMaximum < 0.99 {
            lilinLog("PCM safety: device volume settled at \(currentValue) (desired \(desiredValue)); releasing DSP compensation to unity")
            pcmSafetyDesiredVolume = nil
            pcmSafetyTargetGain = 1.0
            dsp?.setPCMOutputGain(1.0)
            clearPersistedVolumeForDevice(uid, pending: true)
            savePersistedVolumeStateForDevice(
                uid, pending: false,
                volumes: volumes, virtualMain: virtualMain)
            restorePendingDeviceMute(device)
            clearSafetyHold(
                reason: "device volume settled at \(currentValue)")
            return
        }
        engineQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self else { return }
            self.pcmSafetyMonitorTick(generation: generation)
        }
    }

    // Observe PCM volume / rate changes while running (v0.4.8).
    // A deliberate volume change updates the last known PCM level
    // (including a deliberate maximum, which DoP capture then
    // honors). An external rate change re-arms the safety ramp;
    // if it also reset the volume to maximum, compensation is
    // held until the restore settles.
    private func registerPCMPropertyListeners(output: AudioDeviceInfo) {
        unregisterPCMPropertyListeners()
        pcmPropertyListenerDeviceID = output.id
        let deviceID: AudioDeviceID = output.id
        let uid: String = output.uid
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self else { return }
            self.pcmPropertyChanged(deviceID: deviceID, uid: uid)
        }
        var addresses: [AudioObjectPropertyAddress] = []
        addresses.append(AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: 0))
        addresses.append(AudioObjectPropertyAddress(
            mSelector: virtualMainVolumeSelector,
            mScope: kAudioObjectPropertyScopeOutput, mElement: 0))
        for element: UInt32 in deviceVolumeElements(deviceID) {
            addresses.append(AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element))
        }
        for var address in addresses {
            let st = AudioObjectAddPropertyListenerBlock(
                deviceID, &address, engineQueue, block)
            if st == noErr {
                pcmPropertyListeners.append((address, block))
            } else {
                lilinLog("PCM safety: property listener add failed selector=\(address.mSelector) element=\(address.mElement): OSStatus \(st)")
            }
        }
    }

    private func unregisterPCMPropertyListeners() {
        let deviceID: AudioDeviceID = pcmPropertyListenerDeviceID
        if deviceID != 0 {
            for entry in pcmPropertyListeners {
                var address: AudioObjectPropertyAddress = entry.0
                _ = AudioObjectRemovePropertyListenerBlock(
                    deviceID, &address, engineQueue, entry.1)
            }
        }
        pcmPropertyListeners = []
        pcmPropertyListenerDeviceID = 0
    }

    private func pcmPropertyChanged(deviceID: AudioDeviceID,
                                    uid: String,
                                    deferred: Bool = false) {
        // Defer while a staircase runs (v0.4.57), like the
        // other safety timers: the volume/rate writes it
        // makes (zeroing, the DoP unity pin, restores) are
        // its own, and reacting to them here -- e.g. zeroing
        // a unity pin as a "late reset" -- would fight the
        // fail-silent sequence. But dropping the event
        // entirely would also drop an external rate change
        // (with its volume-to-maximum reset) that landed
        // mid-staircase, so re-check 0.5 s later against
        // fresh state; the dopActive/running checks below
        // then decide, as they did when this listener queued
        // behind the old synchronous transition. Coalesced:
        // one pending re-check covers every event meanwhile.
        if isTransitionWorkRunning?() == true {
            // The deferred re-check reschedules itself;
            // fresh events coalesce into it.
            if deferred || !pcmPropertyRecheckPending {
                pcmPropertyRecheckPending = true
                engineQueue.asyncAfter(
                    deadline: .now() + 0.5) { [weak self] in
                    guard let self = self else { return }
                    self.pcmPropertyChanged(deviceID: deviceID,
                                            uid: uid,
                                            deferred: true)
                }
            }
            return
        }
        pcmPropertyRecheckPending = false
        // A block queued before unregisterPCMPropertyListeners
        // ran (stop / engine replacement) must not repair
        // against a pipeline that has moved on (v0.4.58).
        if pcmPropertyListenerDeviceID != deviceID { return }
        if !running || dopActive { return }
        if safetyRepairInProgress { return }
        if let output = outputDevice {
            if output.id != deviceID { return }
        }
        var freshRate: Float64 = 0
        _ = getDeviceProperty(
            deviceID, kAudioDevicePropertyNominalSampleRate, &freshRate)
        let volumes: [(element: UInt32, volume: Float32)] =
            deviceOutputVolumes(deviceID)
        let virtualMain: Float32? = deviceVirtualMainVolume(deviceID)
        let current: Float32? = representativeVolume(volumes, virtualMain)
        guard let currentValue = current else { return }
        let currentMaximum: Float32 =
            maximumVolume(volumes, virtualMain) ?? currentValue
        let currentIsZero: Bool =
            volumeStateIsZero(volumes, virtualMain)
        if freshRate > 0 && abs(freshRate - lastPCMObservedRate) > 1.0 {
            // External rate change while running: DSP gain drops
            // to zero first, then ramps only into a verified
            // volume (v0.4.12). An unknown maximum with no
            // restore target is zeroed and held silent.
            let oldRate: Double = lastPCMObservedRate
            lastPCMObservedRate = freshRate
            lastPCMObservedUID = uid
            safetyWatchUntil = Date().addingTimeInterval(5.0)
            lilinLog("PCM safety: external output rate change \(oldRate) -> \(freshRate)Hz, volume=\(currentValue); DSP gain to zero, re-verifying volume")
            dsp?.setPCMOutputGain(0.0, seconds: 0.05)
            if currentMaximum >= 0.99 {
                let lastGood: Float32? =
                    persistedVolumeForDevice(uid, pending: false)
                let lastGoodState =
                    persistedVolumeStateForDevice(uid, pending: false)
                var target: Float32? = nil
                if let lastGoodValue = lastGood {
                    if lastGoodValue < 0.99 { target = lastGoodValue }
                }
                safetyWatchTargetVolume = target
                if let targetValue = target {
                    safetyWatchTargetVolumes =
                        targetVolumesForCurrent(
                            currentVolumes: volumes,
                            stateVolumes: lastGoodState?.volumes ?? [],
                            scalar: targetValue)
                    safetyWatchTargetMain =
                        lastGoodState?.virtualMain ?? targetValue
                } else {
                    safetyWatchTargetVolumes = []
                    safetyWatchTargetMain = nil
                }
                safetyRepairInProgress = true
                rememberDeviceMuteBeforeGuardZero(deviceID)
                _ = zeroDeviceVolume(
                    deviceID, label: "external rate change")
                safetyRepairInProgress = false
                if let targetValue = target {
                    pcmSafetyDesiredVolume = targetValue
                    pcmSafetyTargetGain = 0.0
                    pcmSafetyDeviceID = deviceID
                    pcmSafetyDeviceUID = uid
                    let repairVolumes = targetVolumesForCurrent(
                        currentVolumes: volumes,
                        stateVolumes: lastGoodState?.volumes ?? [],
                        scalar: targetValue)
                    let repairMain: Float32 =
                        lastGoodState?.virtualMain ?? targetValue
                    savePersistedVolumeStateForDevice(
                        uid, pending: true,
                        volumes: repairVolumes,
                        virtualMain: repairMain)
                    volumeRestoreGeneration += 1
                    scheduleDelayedVolumeRestore(
                        device: deviceID, uid: uid,
                        volumes: repairVolumes,
                        virtualMain: repairMain,
                        generation: volumeRestoreGeneration)
                    pcmSafetyGeneration += 1
                    schedulePCMSafetyMonitor(
                        generation: pcmSafetyGeneration)
                    setSafetyHold(
                        device: deviceID, uid: uid,
                        reason: "external rate change reset volume to maximum; restoring \(targetValue)")
                } else {
                    pcmSafetyTargetGain = 0.0
                    setSafetyHold(
                        device: deviceID, uid: uid,
                        reason: "external rate change, unknown maximum, no restore target")
                }
                return
            }
            // A rate change can also drop one channel's
            // volume write without resetting to maximum
            // (the KA11 one-ear shape). If the vmvc is at
            // the recorded level but a channel is below
            // its recorded value, schedule the delayed
            // restore to re-apply the recorded balance;
            // the fade below is safe either way because
            // nothing is above the recorded level.
            if let lastGoodValue =
                persistedVolumeForDevice(uid, pending: false),
               let state = persistedVolumeStateForDevice(
                uid, pending: false),
               lastGoodValue < 0.99, !currentIsZero {
                let stateMain: Float32 =
                    state.virtualMain ?? lastGoodValue
                var vmvcAtRecordedLevel: Bool = false
                if let virtualMainValue = virtualMain {
                    if abs(virtualMainValue - stateMain) <= 0.01 {
                        vmvcAtRecordedLevel = true
                    }
                }
                let targetVolumes = targetVolumesForCurrent(
                    currentVolumes: volumes,
                    stateVolumes: state.volumes,
                    scalar: lastGoodValue)
                if vmvcAtRecordedLevel
                    && !volumeStateMatches(
                        currentVolumes: volumes,
                        currentMain: virtualMain,
                        targetVolumes: targetVolumes,
                        targetMain: stateMain) {
                    lilinLog("PCM safety: external rate change left per-channel volume below recorded balance; scheduling delayed restore of recorded state")
                    savePersistedVolumeStateForDevice(
                        uid, pending: true,
                        volumes: targetVolumes,
                        virtualMain: stateMain)
                    volumeRestoreGeneration += 1
                    scheduleDelayedVolumeRestore(
                        device: deviceID, uid: uid,
                        volumes: targetVolumes,
                        virtualMain: stateMain,
                        generation: volumeRestoreGeneration)
                }
            }
            // Verified non-maximum: fade back in.
            pcmSafetyTargetGain = 1.0
            dsp?.beginPCMSafetyRamp(targetGain: 1.0)
            return
        }
        // Safety hold recovery (v0.4.12): the user setting a
        // non-maximum, non-zero volume releases the hold. A jump
        // straight back to maximum is treated as an OS reset,
        // not a user action (volume keys pass through
        // intermediate values), and is zeroed again.
        if safetyHoldDeviceID == deviceID {
            if !currentIsZero && currentMaximum < 0.99 {
                lilinLog("safety guard: user set volume \(currentValue); releasing hold, ramp DSP gain to unity")
                pcmSafetyDesiredVolume = nil
                pcmSafetyTargetGain = 1.0
                savePersistedVolumeStateForDevice(
                    uid, pending: false,
                    volumes: volumes, virtualMain: virtualMain)
                clearPersistedVolumeForDevice(uid, pending: true)
                // User recovery (v0.4.67): do not restore
                // the prior mute over the unmute the
                // slider / volume keys just performed.
                discardPendingDeviceMuteForUserRecovery(
                    deviceID)
                clearSafetyHold(
                    reason: "user set volume \(currentValue)")
                dsp?.setPCMOutputGain(1.0)
                lastPCMObservedUID = uid
                if freshRate > 0 { lastPCMObservedRate = freshRate }
            } else if currentMaximum >= 0.99 {
                lilinLog("safety guard: volume jumped to maximum during hold; zeroing again")
                dsp?.setPCMOutputGain(0.0, seconds: 0.05)
                safetyRepairInProgress = true
                _ = zeroDeviceVolume(
                    deviceID, label: "maximum during safety hold")
                safetyRepairInProgress = false
            }
            return
        }
        // Late HAL reset watch (v0.4.12): within a few seconds of
        // a guarded transition, a jump to maximum above the
        // verified target is an OS/format reset, not the user.
        // Drop DSP gain, zero, repair to the target, re-verify.
        if Date() < safetyWatchUntil && currentMaximum >= 0.99 {
            if let targetValue = safetyWatchTargetVolume {
                if targetValue < 0.99 {
                    lilinLog("safety guard: late volume reset to maximum within watch window (target=\(targetValue)); DSP gain to zero, repairing")
                    dsp?.setPCMOutputGain(0.0, seconds: 0.05)
                    safetyRepairInProgress = true
                    rememberDeviceMuteBeforeGuardZero(deviceID)
                    _ = zeroDeviceVolume(
                        deviceID, label: "late maximum reset")
                    let repairVolumes = targetVolumesForCurrent(
                        currentVolumes: volumes,
                        stateVolumes: safetyWatchTargetVolumes,
                        scalar: targetValue)
                    let repairMain: Float32 =
                        safetyWatchTargetMain ?? targetValue
                    applyDeviceVolume(
                        deviceID, repairVolumes, repairMain)
                    Thread.sleep(forTimeInterval: 0.05)
                    let matched: Bool = deviceVolumeMatches(
                        deviceID, repairVolumes, repairMain,
                        logLabel: "late-reset repair")
                    safetyRepairInProgress = false
                    if matched {
                        restorePendingDeviceMute(deviceID)
                        dsp?.beginPCMSafetyRamp(targetGain: 1.0)
                        lilinLog("safety guard: late-reset repair verified at \(targetValue); ramp 0 -> 1")
                    } else {
                        pcmSafetyDesiredVolume = targetValue
                        pcmSafetyTargetGain = 0.0
                        pcmSafetyDeviceID = deviceID
                        pcmSafetyDeviceUID = uid
                        savePersistedVolumeStateForDevice(
                            uid, pending: true,
                            volumes: repairVolumes,
                            virtualMain: repairMain)
                        volumeRestoreGeneration += 1
                        scheduleDelayedVolumeRestore(
                            device: deviceID, uid: uid,
                            volumes: repairVolumes,
                            virtualMain: repairMain,
                            generation: volumeRestoreGeneration)
                        pcmSafetyGeneration += 1
                        schedulePCMSafetyMonitor(
                            generation: pcmSafetyGeneration)
                        setSafetyHold(
                            device: deviceID, uid: uid,
                            reason: "late maximum reset, repair unverified (target=\(targetValue))")
                    }
                    return
                }
            }
        }
        if pcmSafetyDesiredVolume != nil {
            if !currentIsZero && currentMaximum < 0.99 {
                pcmSafetyMonitorTick(generation: pcmSafetyGeneration)
            }
            return
        }
        // Deliberate PCM volume change: remember it. A maximum
        // reached this way is honored by the next DoP capture.
        // Persistence is coalesced (v0.4.66); everything above
        // this point (rate-change, hold, late-reset safety
        // judgement) already ran immediately on this event.
        if !currentIsZero {
            schedulePersistedPCMVolumeSave(
                uid: uid, volume: currentValue,
                volumes: volumes, virtualMain: virtualMain)
        }
        if currentMaximum >= 0.99 {
            pcmMaximumObservedThisLaunch = true
        }
        lastPCMObservedUID = uid
        if freshRate > 0 { lastPCMObservedRate = freshRate }
    }

    // DoP device state to restore on stop/leave.
    private var dopDeviceID: AudioDeviceID = 0
    private var dopDeviceUID: String = ""
    private var dopCarrierRate: Double = 0 // carrier in use while dopActive
    private var volumeRestoreGeneration: Int = 0
    private var dopPriorRate: Double = 0
    private var dopHogHeld = false
    private var dopPriorVolumes: [(element: UInt32, volume: Float32)] = []
    private var dopPriorVirtualMainVolume: Float32?
    private var dopPriorMute: Bool?
    private var dopIdleOnly = false
    private var dopLastFrame: Int32 = 0
    private var dopFloatFormat = false
    private var dopNonInterleaved = false
    // Integer physical format state (v0.4.1): stream whose physical
    // format we changed, and its prior format to restore on stop.
    private var dopStreamID: AudioObjectID = 0
    private var dopPriorPhysicalFormat: AudioStreamBasicDescription?
    // DoP diagnostics: peak input sample since last heartbeat, and
    // a one-shot log of the first render callback's buffer layout.
    private var dopPeakIn: Float = 0
    private var dopFirstCallbackLogged = false
    private var dopCapFillCount = 0
    // Last teardown audit for assertOff() (stage 1). The
    // DoP fields above are cleared by stop(), so the
    // device identity / restore verdict are captured here
    // before clearing. assertOff is log-only in this
    // stage: it never blocks sleep acknowledgement, quit,
    // or a following build.
    private var lastTeardownFlavor: TeardownFlavor = .normal
    private var lastTeardownDeviceID: AudioDeviceID = 0
    private var lastTeardownDeviceUID: String = ""
    private var lastTeardownVolumeVerified: Bool? = nil
    private var assertOffPendingGuardEnd = false
    private var deviceAliveListener: AudioObjectPropertyListenerBlock?

    // Mute (v0.4.5: available in both modes). Live state only —
    // cleared on start/stop and on mode switch, never persisted.
    // PCM: stop ONLY the output unit while the tap and input keep
    // running (also the Phase 3 diagnostic: if the original sound
    // is truly muted by the tap, the room goes silent).
    // DoP: pausing the output unit would break the bitstream and
    // drop the DAC's DSD lock, so instead a separate mute gain
    // stage in the glue ramps the modulator input to TRUE zero
    // over ~75 ms (v0.4.6; v0.4.5 used the -60 dB volume floor,
    // which was faintly audible). Zero input is exact DSD
    // silence: the idle pattern keeps flowing, markers continue,
    // LED stays green; unmute ramps back to the DoP volume
    // setting, which muting never touches.
    private(set) var muted = false
    func setMuted(_ mute: Bool) {
        // PCM safety-hold recovery is reachable through
        // setMuted(false) even when the engine mute flag
        // is already false (v0.4.67): during a hold the
        // DEVICE is muted by the guard while this flag
        // stays false, and the menu's unmute press is
        // routed here (see muteAction). Before this, the
        // PCM branch below -- including its hold recovery
        // -- was unreachable from the menu, which toggled
        // the device mute directly, so the notice's
        // "unmute to resume" guidance never resumed.
        guard running,
              mute != muted ||
              (!mute && !dopActive && safetyHoldDeviceID != 0)
        else { return }
        if dopActive {
            muted = mute
            dsp?.setDoPMuted(mute)
            lilinLog("DoP mute \(mute ? "ON (modulator input ramped to true zero; idle pattern continues)" : "OFF (back to \(dopVolumeDb) dB)")")
            onStateChange?(makeStateSnapshot())
            return
        }
        guard let outU = outputUnit else { return }
        if mute {
            AudioOutputUnitStop(outU)
        } else {
            // Safety-hold recovery (v0.4.12): unmuting re-verifies
            // the device volume. A verified non-maximum level
            // releases the hold and ramps DSP gain back; a still
            // unknown maximum is zeroed again and stays silent.
            if safetyHoldDeviceID != 0 {
                let device: AudioDeviceID = safetyHoldDeviceID
                let uid: String = safetyHoldDeviceUID
                let currentVolumes =
                    deviceOutputVolumes(device)
                let currentMain =
                    deviceVirtualMainVolume(device)
                let current: Float32? =
                    representativeVolume(currentVolumes, currentMain)
                if let currentValue = current {
                    let currentMaximum: Float32 =
                        maximumVolume(currentVolumes, currentMain)
                        ?? currentValue
                    if currentMaximum < 0.99 {
                        lilinLog("safety guard: mute toggle re-verified volume \(currentValue) (all channels below maximum); releasing hold")
                        pcmSafetyDesiredVolume = nil
                        pcmSafetyTargetGain = 1.0
                        if !volumeStateIsZero(
                            currentVolumes, currentMain) {
                            savePersistedVolumeStateForDevice(
                                uid, pending: false,
                                volumes: currentVolumes,
                                virtualMain: currentMain)
                        }
                        clearPersistedVolumeForDevice(
                            uid, pending: true)
                        // User pressed unmute (v0.4.67):
                        // the prior mute must not be
                        // restored over it.
                        discardPendingDeviceMuteForUserRecovery(
                            device)
                        clearSafetyHold(
                            reason: "mute toggle, volume verified at \(currentValue)")
                        dsp?.setPCMOutputGain(1.0)
                    } else {
                        lilinLog("safety guard: mute toggle found volume still at maximum; zeroing, hold continues")
                        dsp?.setPCMOutputGain(0.0, seconds: 0.05)
                        _ = zeroDeviceVolume(
                            device, label: "mute toggle re-check")
                    }
                }
            }
            // Drop whatever accumulated while muted, so playback resumes
            // at live latency instead of trailing the backlog.
            // Only when the unit was actually stopped
            // (v0.4.67): a safety-hold unmute with the flag
            // already false finds the unit running (DSP
            // gain was the silence), and resetting the
            // rings / restarting it would only add a gap.
            if muted {
                ring?.reset()
                outRing?.reset()
                AudioOutputUnitStart(outU)
            }
        }
        muted = mute
        lilinLog("output unit \(mute ? "MUTED (input still running)" : "UNMUTED")")
        onStateChange?(makeStateSnapshot())
    }

    // Guarded rate / bit-depth change from the menu (v0.4.12).
    // Changing the nominal rate or the physical format can reset
    // the device volume to maximum, and the window between the
    // format write and the pipeline restart is exactly where the
    // system mix could blast. So: capture the current volume,
    // zero + mute the device, perform the change, re-zero if the
    // change reset the volume, then restore the captured target
    // and verify by read-back before unmuting. An unknown maximum
    // with no persisted target is left at zero / muted with a
    // menu notice; the next PCM start holds silent until the
    // user sets a volume. Callers stop() the pipeline first.
    func performGuardedDeviceChange(
        output: AudioDeviceInfo, label: String,
        change: () -> Bool) -> Bool {
        let device: AudioDeviceID = output.id
        let uid: String = output.uid
        let volumes: [(element: UInt32, volume: Float32)] =
            deviceOutputVolumes(device)
        let virtualMain: Float32? = deviceVirtualMainVolume(device)
        let current: Float32? =
            representativeVolume(volumes, virtualMain)
        var target: Float32? = nil
        var targetStateVolumes:
            [(element: UInt32, volume: Float32)] = []
        var targetMain: Float32? = nil
        var deliberateMaximum: Bool = false
        let currentMaximum: Float32 =
            maximumVolume(volumes, virtualMain) ?? 0
        if let currentValue = current {
            if !volumeStateIsZero(volumes, virtualMain)
                && currentMaximum < 0.99 {
                // Capture the whole per-channel state
                // (v0.4.82), not just the representative:
                // restoring a flattened scalar after the
                // change would erase the user's balance.
                target = currentValue
                targetStateVolumes = volumes
                targetMain = virtualMain
            } else if currentMaximum >= 0.99 &&
                pcmMaximumObservedThisLaunch &&
                lastPCMObservedUID == uid {
                target = currentValue
                targetStateVolumes = volumes
                targetMain = virtualMain
                deliberateMaximum = true
            }
        }
        if target == nil {
            let pending: Float32? =
                persistedVolumeForDevice(uid, pending: true)
            let lastGood: Float32? =
                persistedVolumeForDevice(uid, pending: false)
            if let pendingValue = pending {
                if pendingValue < 0.99 {
                    target = pendingValue
                    let state = persistedVolumeStateForDevice(
                        uid, pending: true)
                    targetStateVolumes = state?.volumes ?? []
                    targetMain = state?.virtualMain ?? pendingValue
                }
            }
            if target == nil {
                if let lastGoodValue = lastGood {
                    if lastGoodValue < 0.99 {
                        target = lastGoodValue
                        let state =
                            persistedVolumeStateForDevice(
                                uid, pending: false)
                        targetStateVolumes = state?.volumes ?? []
                        targetMain = state?.virtualMain
                            ?? lastGoodValue
                    }
                }
            }
        }
        lilinLog("safety guard: \(label) on \(output.name): current=\(String(describing: current)) target=\(String(describing: target)) deliberateMaximum=\(deliberateMaximum)")
        safetyWatchUntil = Date().addingTimeInterval(5.0)
        safetyWatchTargetVolume = target
        safetyWatchTargetVolumes = targetStateVolumes
        safetyWatchTargetMain = targetMain
        let hadVolumeControl: Bool =
            !volumes.isEmpty || virtualMain != nil
        if hadVolumeControl {
            rememberDeviceMuteBeforeGuardZero(device)
            _ = zeroDeviceVolume(device, label: label)
        }
        let ok: Bool = change()
        if !hadVolumeControl {
            lilinLog("safety guard: \(label): no volume control; change result=\(ok)")
            return ok
        }
        // The format/rate write may have reset the volume
        // (on any channel, v0.4.82).
        let afterVolumes = deviceOutputVolumes(device)
        let afterMain = deviceVirtualMainVolume(device)
        let after: Float32? =
            maximumVolume(afterVolumes, afterMain)
        if let afterValue = after {
            if afterValue > 0.001 && !deliberateMaximum {
                lilinLog("safety guard: \(label): volume reset to \(afterValue) by format/rate change; zeroing again")
                _ = zeroDeviceVolume(
                    device, label: label + " post-change")
            }
        }
        guard let targetValue = target else {
            setSafetyHold(
                device: device, uid: uid,
                reason: "\(label): unknown maximum, no restore target; left at zero/muted")
            return ok
        }
        // Elements are re-read after the change: the
        // channel count may differ at the new rate/format.
        let targetVolumes = targetVolumesForCurrent(
            currentVolumes: deviceOutputVolumes(device),
            stateVolumes: targetStateVolumes,
            scalar: targetValue)
        let restoreMain: Float32 = targetMain ?? targetValue
        lilinLog("safety guard: \(label): restoring per-channel volume target=\(targetValue) after change")
        applyDeviceVolume(device, targetVolumes, restoreMain)
        Thread.sleep(forTimeInterval: 0.05)
        let matched: Bool = deviceVolumeMatches(
            device, targetVolumes, restoreMain,
            logLabel: label + " restore")
        if matched {
            if targetValue > 0.001 && targetValue < 0.99 {
                savePersistedVolumeStateForDevice(
                    uid, pending: false,
                    volumes: deviceOutputVolumes(device),
                    virtualMain: deviceVirtualMainVolume(device))
            }
            clearPersistedVolumeForDevice(uid, pending: true)
            restorePendingDeviceMute(device)
            clearSafetyHold(
                reason: "\(label) volume verified at \(targetValue)")
        } else {
            savePersistedVolumeStateForDevice(
                uid, pending: true,
                volumes: targetVolumes, virtualMain: restoreMain)
            volumeRestoreGeneration += 1
            scheduleDelayedVolumeRestore(
                device: device, uid: uid,
                volumes: targetVolumes, virtualMain: restoreMain,
                generation: volumeRestoreGeneration)
            setSafetyHold(
                device: device, uid: uid,
                reason: "\(label): volume restore unverified (target=\(targetValue)); device left muted")
        }
        return ok
    }

    // Discharge the baseline obligation before a PCM
    // build (state-design stage 2, build(PCM) step 1).
    // Called from startTapPCM after stop(), before the
    // default-output sync and volume repair, so the PCM
    // pipeline is built at the baseline rate instead of
    // the carrier rate a .sleep teardown left behind.
    // The rate/format writes go through the guarded
    // change (zero + mute, re-zero, verified restore),
    // because a rate/format write can reset the device
    // volume to maximum. A non-carrier rate different
    // from the baseline is adopted as an external
    // configuration change (Audio MIDI Setup) rather
    // than fought; an explicit menu pick clears the
    // ledger before this can run. The ledger is cleared
    // only when rate and format read back as baseline.
    private func applyBaselineBeforePCMStart(
        output: AudioDeviceInfo) {
        guard var baseline = loadBaseline(output.uid) else {
            return
        }
        if UserDefaults.standard.bool(
            forKey: "lilin.wakeReconnectPending") {
            // Countdown PCM build before a wake DoP attempt:
            // do not add a carrier -> baseline -> carrier
            // rate round trip right after wake. The ledger already
            // keeps the DoP entry's prior rate at baseline
            // and the normal DoP exit discharges it; a
            // PCM-intent restore (no pending sequence)
            // applies it below.
            lilinLog("baseline: wake DoP reconnect pending; deferring ledger discharge to DoP entry/exit (baseline rate=\(baseline.rate)Hz)")
            return
        }
        var currentRate: Float64 = 0
        _ = getDeviceProperty(
            output.id, kAudioDevicePropertyNominalSampleRate,
            &currentRate)
        let stream = deviceFirstOutputStream(output.id,
                                             quiet: true)
        var currentFormat: AudioStreamBasicDescription? = nil
        if let stream = stream {
            currentFormat = streamPhysicalFormat(stream,
                                                 quiet: true)
        }
        if currentRate > 0, !isDoPCarrierRate(currentRate),
           abs(currentRate - baseline.rate) > 1.0 {
            baseline.rate = currentRate
            baseline.format = currentFormat
            saveBaseline(output.uid, baseline)
            lilinLog("baseline: adopted external PCM configuration rate=\(currentRate)Hz for uid=\(output.uid); ledger updated, not fought")
            clearBaseline(
                output.uid,
                reason: "external PCM configuration adopted")
            return
        }
        let rateOK: Bool =
            abs(currentRate - baseline.rate) < 1.0
        let formatOK: Bool = baselineFormatMatches(
            currentFormat, baseline.format)
        if rateOK && formatOK {
            clearBaseline(
                output.uid,
                reason: "PCM start found rate/format already at baseline \(baseline.rate)Hz")
            return
        }
        lilinLog("baseline: applying obligation before PCM start on \(output.name): current rate=\(currentRate)Hz format=\(currentFormat.map { describeFormat($0) } ?? "unknown"), baseline rate=\(baseline.rate)Hz format=\(baseline.format.map { describeFormat($0) } ?? "unknown")")
        let baselineRate: Double = baseline.rate
        let baselineFormat = baseline.format
        let ok: Bool = performGuardedDeviceChange(
            output: output,
            label: "baseline restore before PCM start") {
            var changeOK: Bool = true
            if abs(currentRate - baselineRate) > 1.0 {
                changeOK = setDeviceNominalSampleRate(
                    output.id, baselineRate).ok && changeOK
            }
            if let wanted = baselineFormat,
               let stream = deviceFirstOutputStream(
                   output.id, quiet: true) {
                var restore = wanted
                restore.mSampleRate = baselineRate
                let back = setStreamPhysicalFormat(
                    stream: stream, format: restore)
                changeOK = baselineFormatMatches(back, restore)
                    && changeOK
            }
            return changeOK
        }
        var readBackRate: Float64 = 0
        _ = getDeviceProperty(
            output.id, kAudioDevicePropertyNominalSampleRate,
            &readBackRate)
        var readBackFormat: AudioStreamBasicDescription? = nil
        if let stream = deviceFirstOutputStream(output.id,
                                                quiet: true) {
            readBackFormat = streamPhysicalFormat(stream,
                                                  quiet: true)
        }
        if ok, abs(readBackRate - baseline.rate) < 1.0,
           baselineFormatMatches(readBackFormat,
                                 baseline.format) {
            clearBaseline(
                output.uid,
                reason: "rate/format restored and read back before PCM start")
        } else {
            lilinLog("baseline: WARNING obligation not discharged before PCM start (change ok=\(ok), read-back rate=\(readBackRate)Hz); ledger kept")
        }
    }

    // Pipeline base rate. Read the tap aggregate's nominal rate live
    // (v0.4.0) so the status reflects a rate change immediately
    // instead of showing the value cached at start.
    var pipelineSampleRate: Double {
        if let tap = tapSession {
            var rate: Float64 = 0
            if getDeviceProperty(tap.aggregateID, kAudioDevicePropertyNominalSampleRate, &rate),
               rate > 0 {
                return rate
            }
        }
        return sampleRate
    }

    // Silence every bystander output device by zeroing its
    // volume (v0.4.19; volume-zero instead of the mute property
    // since v0.4.20, because muting/unmuting the system default
    // device can make the Music app pause or skip tracks).
    // Called by startTap() around every (re)start, by the
    // menu's rate / bit-depth handlers before their stop(), and
    // by stop() itself when the OS default is not Lilin's
    // device. The selected device is excepted: it is where the
    // processed audio goes, and its volume state belongs to
    // the safety guard alone.
    // The silence is HELD for the whole DoP session (v0.4.20):
    // hog mode puts the OS default on the built-in speakers,
    // and keeping them at volume zero throughout means DSD
    // rate changes and other DoP-internal restarts cause no
    // mute/unmute or volume churn on the default device at
    // all, and nothing can leak from it at any transition.
    // The tradeoff, accepted by the user: notification sounds
    // (and any other bystander-device audio) are silent while
    // DoP plays. Prior volumes are restored exactly when the
    // guard ends (PCM running again, or stopped and settled).
    // Restore a guard-silenced device's per-channel
    // volume and verify every channel (v0.4.82), retrying
    // once while the guard mute still holds: a dropped
    // channel write here would leave the bystander
    // one-eared after the guard ends, with no later
    // repair path watching it.
    private func restoreGuardDeviceVolume(
        _ entry: GuardMutedDevice) {
        applyDeviceVolume(entry.id, entry.priorVolumes,
                          entry.priorVirtualMain)
        Thread.sleep(forTimeInterval: 0.05)
        if !deviceVolumeMatches(
            entry.id, entry.priorVolumes,
            entry.priorVirtualMain,
            logLabel: "transition guard restore \(entry.name)") {
            lilinLog("transition guard: bystander \(entry.name) volume restore unverified; re-applying per-channel state")
            applyDeviceVolume(entry.id, entry.priorVolumes,
                              entry.priorVirtualMain)
            Thread.sleep(forTimeInterval: 0.05)
            _ = deviceVolumeMatches(
                entry.id, entry.priorVolumes,
                entry.priorVirtualMain,
                logLabel: "transition guard restore retry \(entry.name)")
        }
    }

    func beginTransitionGuard(exceptDeviceID: AudioDeviceID) {
        guardGeneration += 1
        if !guardActive {
            guardActive = true
            guardMutedDevices = []
        }
        // If the excepted device was silenced as a bystander
        // earlier (device switch), restore it before use.
        // Volume first, while the guard mute still holds,
        // then the prior mute state (v0.4.67) -- a device
        // the user had muted stays muted as the selected
        // device too; its mute then belongs to the user /
        // safety guard, exactly as if it had never been a
        // bystander.
        var kept: [GuardMutedDevice] = []
        for entry in guardMutedDevices {
            if entry.id == exceptDeviceID {
                restoreGuardDeviceVolume(entry)
                setDeviceOutputMute(entry.id,
                                    muted: entry.priorMute)
                lilinLog("transition guard: restored newly selected device \(entry.name) (id \(entry.id)) volume, mute=\(entry.priorMute)")
            } else {
                kept.append(entry)
            }
        }
        guardMutedDevices = kept
        for device in allAudioDevices() {
            if device.outputChannels == 0 { continue }
            if device.id == exceptDeviceID { continue }
            if device.isTapAggregate { continue }
            if device.isBlackHole { continue }
            let volumes: [(element: UInt32, volume: Float32)] =
                deviceOutputVolumes(device.id)
            let virtualMain: Float32? =
                deviceVirtualMainVolume(device.id)
            let current: Float32? =
                representativeVolume(volumes, virtualMain)
            let currentMaximum: Float32? =
                maximumVolume(volumes, virtualMain)
            guard let currentValue = current,
                  let maximumValue = currentMaximum,
                  maximumValue > 0.001 else {
                continue // already silent on every channel
            }
            var zeroed: [(element: UInt32, volume: Float32)] = []
            for v in volumes {
                zeroed.append((v.element, 0))
            }
            // Capture the prior mute before silencing
            // (v0.4.67); only used when the device is first
            // recorded (see GuardMutedDevice.priorMute).
            let priorMute: Bool =
                deviceOutputMute(device.id) ?? false
            applyDeviceVolume(device.id, zeroed, 0)
            setDeviceOutputMute(device.id, muted: true)
            // Record the current values as the restore target.
            // On a re-scan during a held DoP silence this also
            // picks up a volume the user raised meanwhile (the
            // volume keys target the speakers during DoP), so
            // it is re-zeroed for the transition and restored
            // to the raised value afterwards. The prior mute
            // is NOT re-recorded then: the device is already
            // guard-muted, and the first record is the user's
            // own state (v0.4.67).
            var recorded = false
            for i in guardMutedDevices.indices {
                if guardMutedDevices[i].id == device.id {
                    guardMutedDevices[i].name = device.name
                    guardMutedDevices[i].priorVolumes = volumes
                    guardMutedDevices[i].priorVirtualMain = virtualMain
                    recorded = true
                }
            }
            if !recorded {
                guardMutedDevices.append(GuardMutedDevice(
                    id: device.id, name: device.name,
                    priorVolumes: volumes,
                    priorVirtualMain: virtualMain,
                    priorMute: priorMute))
            }
            lilinLog("transition guard: zeroed bystander device \(device.name) (id \(device.id), prior volume \(currentValue))")
        }
        lilinLog("transition guard: active (\(guardMutedDevices.count) bystander device(s) at volume zero)")
    }

    // End the guard shortly after a transition completes, giving
    // the OS default-output migration time to settle while the
    // bystanders are still silent. A newer beginTransitionGuard()
    // (generation bump) cancels the pending end. Not scheduled
    // after a successful DoP start: the silence is held for the
    // whole DoP session (v0.4.20).
    private func scheduleEndTransitionGuard() {
        let generation = guardGeneration
        engineQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }
            self.endTransitionGuardTick(generation: generation)
        }
    }

    private func endTransitionGuardTick(generation: Int) {
        if generation != guardGeneration { return }
        if isTransitionWorkRunning?() == true {
            // Defer (v0.4.57): bystanders stay silent until
            // the staircase settles and the OS default has
            // migrated, as when this timer was serialized
            // behind the synchronous transition on main.
            engineQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self else { return }
                self.endTransitionGuardTick(generation: generation)
            }
            return
        }
        endTransitionGuardNow()
    }

    func endTransitionGuardNow() {
        guardGeneration += 1
        if !guardActive { return }
        guardActive = false
        for entry in guardMutedDevices {
            // Volume first, while the guard mute still
            // holds, then the prior mute state (v0.4.67):
            // a bystander the user had muted is restored
            // muted, never unconditionally unmuted.
            restoreGuardDeviceVolume(entry)
            setDeviceOutputMute(entry.id,
                                muted: entry.priorMute)
            lilinLog("transition guard: restored bystander device \(entry.name) (id \(entry.id)) volume, mute=\(entry.priorMute)")
        }
        guardMutedDevices = []
        lilinLog("transition guard: ended")
        if assertOffPendingGuardEnd && !running && !dopActive {
            assertOffPendingGuardEnd = false
            assertOff(context: "transition guard ended")
        }
    }

    // Mainline: the input is a Process Tap's aggregate device. System
    // output stays on the physical device; the tap mutes the original
    // mix while running. (The legacy BlackHole route was removed in
    // v0.3.0; Tap is the only input path.)
    func startTap(output: AudioDeviceInfo) -> StartError? {
        flushPendingPCMVolumeSave()
        // Guard the whole (re)start (v0.4.17): from before the old
        // tap is destroyed / hog mode moves the OS default, until
        // the new pipeline is running and settled.
        beginTransitionGuard(exceptDeviceID: output.id)
        let result: StartError?
        if outputMode == .dop {
            result = startTapDoP(output: output)
        } else {
            result = startTapPCM(output: output)
        }
        if outputMode == .dop && result == nil && dopActive {
            // Hold the bystander silence for the whole DoP
            // session (v0.4.20); it ends on DoP exit / stop.
            lilinLog("transition guard: holding bystander silence during DoP")
        } else {
            scheduleEndTransitionGuard()
        }
        return result
    }

    private func startTapPCM(output: AudioDeviceInfo) -> StartError? {
        stop(fromTransition: true)
        // Baseline obligation (stage 2): if a .sleep
        // teardown left this device at a DoP carrier
        // rate/format, restore the ledger values before
        // building PCM, so PCM and the next DoP entry see
        // the baseline rate, not the carrier.
        applyBaselineBeforePCMStart(output: output)
        // Re-sync the OS default output to the selected device
        // (v0.4.17): leaving DoP, hog release usually restores
        // the pre-DoP default by itself, but do not rely on it —
        // the PCM output unit follows the OS default. The guard
        // tap keeps the original mix muted while this settles.
        // Return discarded: setSystemDefaultOutputDevice
        // verifies by read-back internally (logged), and
        // logSystemDefaultOutput below re-reads the result.
        _ = setSystemDefaultOutputDevice(output.id)
        // Remember/repair the PCM device volume before audio
        // starts (v0.4.7): a pending DoP-exit restore that left
        // the device at maximum is fixed here, not after the
        // first loud PCM sound.
        pcmSafetyTargetGain = observeAndRepairPCMVolume(output: output)
        // Re-read the selected output's CURRENT nominal rate (the
        // menu snapshot may predate an Audio MIDI Setup change) and
        // log both it and the system default output for diagnosis.
        // The aggregate is set to this rate so the pipeline runs at
        // the rate the user configured on the output device; the
        // physical device's own setting is never written.
        var freshRate: Float64 = 0
        _ = getDeviceProperty(output.id, kAudioDevicePropertyNominalSampleRate, &freshRate)
        let selectedRate = freshRate > 0 ? freshRate : output.sampleRate
        logSystemDefaultOutput()
        lilinLog("selected output device: \(output.name) (id \(output.id)) nominal rate=\(selectedRate)")
        let freshOutput = AudioDeviceInfo(id: output.id, name: output.name, uid: output.uid,
                                          inputChannels: output.inputChannels,
                                          outputChannels: output.outputChannels,
                                          sampleRate: selectedRate)
        let (session, error) = TapSession.create(targetRate: selectedRate)
        if let error = error { lilinLog("startTap failed: \(error.message)"); return error }
        guard let session = session else { return StartError("Process Tapの作成に失敗しました") }
        let synth = AudioDeviceInfo(id: session.aggregateID, name: "Process Tap（システム全体）",
                                    uid: "tap-aggregate", inputChannels: 2, outputChannels: 0,
                                    sampleRate: session.format.mSampleRate)
        if let err = startPipeline(input: synth, output: freshOutput) {
            session.destroy()
            pcmSafetyDesiredVolume = nil
            pcmSafetyTargetGain = 1.0
            return err
        }
        tapSession = session // assign only after startPipeline() (its internal stop() must not kill the new tap)
        registerPCMPropertyListeners(output: freshOutput)
        if pcmSafetyDesiredVolume != nil {
            pcmSafetyGeneration += 1
            schedulePCMSafetyMonitor(generation: pcmSafetyGeneration)
        }
        return nil
    }

    // DoP mode (v0.4.0, DSD rate selectable v0.4.9): input shared /
    // output exclusive.
    // Input: tap aggregate at 88.2 kHz base; the OS resamples the tap
    // mix to 88.2 kHz (44.1 kHz-family content exact, 48 kHz-family
    // cross-converted by the OS — the accepted tradeoff from
    // DOP_DESIGN_NOTES.md, a design record in the Lilin
    // repository, not in this one). The engine oversample
    // parameter equals the DSD rate number (64 / 128 / 256);
    // at an 88.2 kHz base the
    // actual OSR is half that (32 / 64 / 128), so the modulator
    // runs at 2.8224 / 5.6448 / 11.2896 MHz = DSD64 / 128 / 256.
    // (88.2 kHz base chosen over 44.1 kHz: same modulator rates, and
    // the aggregate rate matches what the user already uses for PCM
    // listening. Cascade interpolation supports OSR 32: stage1 x8,
    // stage2 x4.)
    // Output: hog mode on the selected device, nominal rate set to
    // the DoP carrier (176.4 / 352.8 / 705.6 kHz), unity volume,
    // AUHAL client format matched to the device format —
    // bit-perfect delivery. Switching DSD rate while running goes
    // through stop() + full re-entry (idle pattern on exit, volume
    // re-captured/restored by the usual paths, saved DoP volume
    // re-applied), so no blast and no stale device state.
    // Entering DoP is an explicit user action; the prior device rate
    // and volumes are remembered and restored by stop().
    private func startTapDoP(output: AudioDeviceInfo) -> StartError? {
        stop(fromTransition: true) // also restores any previous DoP device state
        // Deliberately NO system-default sync here (v0.4.24).
        // v0.4.17 pointed the OS default at the DoP device before
        // hog mode, but hogging immediately pushes the default to
        // another device (typically the built-in speakers), so
        // every DoP (re)start churned the default output twice
        // (speakers -> DoP device -> speakers). That route churn
        // made the Music app pause/skip after DSD-rate changes
        // and similar restarts; before v0.4.16 the default simply
        // stayed on the speakers for the whole DoP session and
        // playback was stable. Menu device selection still syncs
        // the default (user intent), and PCM start re-syncs it.
        let rates = availableSampleRates(output.id)
        lilinLog("DoP: device \(output.name) (id \(output.id)) available rates=\(rates.map { Int($0) })")
        // DSD rate: the requested rate (dsdRate, set from the
        // DoP device submenu, v0.4.25) when the device supports
        // its carrier, otherwise the highest supported rate.
        // Rate/device switching during DoP was removed in
        // v0.4.21 because restarts churned the system default
        // output and disturbed the Music app; v0.4.24 removed
        // that churn at the root, so selection is back.
        var bestRate = 0
        for candidate in [256, 128, 64] {
            let candidateCarrier = dopCarrierRateHz(forDSDRate: candidate)
            if rates.contains(where: { abs($0 - candidateCarrier) < 1.0 }) {
                bestRate = candidate
                break
            }
        }
        guard bestRate != 0 else {
            return StartError("選択デバイスはDoPキャリア（176.4/352.8/705.6kHz）に対応していません")
        }
        let requestedCarrier = dopCarrierRateHz(forDSDRate: dsdRate)
        let chosenRate: Int
        if rates.contains(where: { abs($0 - requestedCarrier) < 1.0 }) {
            chosenRate = dsdRate
        } else {
            chosenRate = bestRate
        }
        dsdRate = chosenRate
        let carrierRate = dopCarrierRateHz(forDSDRate: chosenRate)
        lilinLog("DoP: using DSD\(chosenRate) (carrier \(Int(carrierRate))Hz) on \(output.name)")
        var currentRate: Float64 = 0
        _ = getDeviceProperty(output.id, kAudioDevicePropertyNominalSampleRate, &currentRate)
        // Baseline ledger (stage 2): the rate/format to
        // restore on exit come from the ledger when one
        // is outstanding (a .sleep teardown left the
        // device at the carrier), never from the carrier
        // rate the device happens to sit at now. With no
        // ledger, a non-carrier current rate becomes the
        // baseline; at a carrier rate with no ledger the
        // baseline is inferred only from a non-carrier
        // rate observed during PCM playback on this
        // device in this launch, otherwise recording is
        // deferred -- a carrier rate is never recorded.
        var entryFormat: AudioStreamBasicDescription? = nil
        if let entryStream = deviceFirstOutputStream(
            output.id, quiet: true) {
            entryFormat = streamPhysicalFormat(entryStream,
                                               quiet: true)
        }
        var baseline: DeviceBaseline? = loadBaseline(output.uid)
        var priorRate: Float64 = currentRate
        if var existing = baseline {
            if currentRate > 0,
               !isDoPCarrierRate(currentRate),
               abs(currentRate - existing.rate) > 1.0 {
                existing.rate = currentRate
                existing.format = entryFormat
                baseline = existing
                lilinLog("baseline: adopted external configuration rate=\(currentRate)Hz at DoP entry for uid=\(output.uid); ledger updated")
            }
            priorRate = existing.rate
            lilinLog("baseline: ledger present for uid=\(output.uid): baseline rate=\(existing.rate)Hz format=\(existing.format.map { describeFormat($0) } ?? "unknown"), current rate=\(currentRate)Hz; prior rate kept at baseline")
        } else if currentRate > 0,
                  !isDoPCarrierRate(currentRate) {
            baseline = DeviceBaseline(
                rate: currentRate, format: entryFormat,
                pcmVolume: nil, defaultOutputUID: output.uid)
            lilinLog("baseline: recording first-acquisition baseline rate=\(currentRate)Hz format=\(entryFormat.map { describeFormat($0) } ?? "unknown") for uid=\(output.uid)")
        } else if stableVolumeIdentity(lastPCMObservedUID)
                    == stableVolumeIdentity(output.uid),
                  lastPCMObservedRate > 0,
                  !isDoPCarrierRate(lastPCMObservedRate) {
            baseline = DeviceBaseline(
                rate: lastPCMObservedRate, format: nil,
                pcmVolume: nil, defaultOutputUID: output.uid)
            priorRate = lastPCMObservedRate
            lilinLog("baseline: device at carrier rate \(currentRate)Hz with no ledger; inferred baseline rate=\(lastPCMObservedRate)Hz from PCM observation this launch for uid=\(output.uid) (format unknown)")
        } else {
            lilinLog("baseline: WARNING device at carrier rate \(currentRate)Hz with no ledger and no PCM-observed rate; baseline recording deferred, carrier rate NOT recorded for uid=\(output.uid)")
        }
        logSystemDefaultOutput()
        lilinLog("DoP: entering on \(output.name) (id \(output.id)), prior rate=\(priorRate)Hz (current rate=\(currentRate)Hz)")

        // Capture the device volume/mute NOW, before hog mode, the
        // carrier rate change and the integer physical-format
        // change (v0.4.4). Until v0.4.3 the capture happened after
        // all three, by which point the HAL/device may already
        // have reset the volume to unity — so the "restored" value
        // on return to PCM was maximum. Capturing first records
        // the level the user was actually listening at in PCM.
        let freshVolumes = deviceOutputVolumes(output.id)
        let freshVirtualMainVolume = deviceVirtualMainVolume(output.id)
        let capturedMute = deviceOutputMute(output.id)
        let freshText: String = freshVolumes
            .map { "element \($0.element)=\($0.volume)" }
            .joined(separator: ", ")
        lilinLog("DoP: captured pre-DoP volume [\(freshText)] virtualMain=\(String(describing: freshVirtualMainVolume)) mute=\(String(describing: capturedMute))")
        // Capture sanity check (v0.4.7): a fresh capture at
        // maximum is not always the user's PCM level. If a
        // previous DoP exit left a restore pending, or the
        // device is still sitting at a DoP carrier rate
        // from an earlier DoP session (quit/crash), the unity
        // value is our own pin, not the user's level — prefer
        // the persisted target then. A deliberate maximum with
        // no pending restore and a normal prior rate is honored.
        var capturedVolumes = freshVolumes
        var capturedVirtualMainVolume = freshVirtualMainVolume
        let freshRepresentative: Float32? =
            representativeVolume(freshVolumes, freshVirtualMainVolume)
        let pendingTarget: Float32? =
            persistedVolumeForDevice(output.uid, pending: true)
        let lastGood: Float32? =
            persistedVolumeForDevice(output.uid, pending: false)
        var sanityTarget: Float32? = nil
        var sanityVolumes:
            [(element: UInt32, volume: Float32)] = []
        var sanityMain: Float32? = nil
        if let pendingValue = pendingTarget {
            if pendingValue < 0.99 {
                sanityTarget = pendingValue
                let state = persistedVolumeStateForDevice(
                    output.uid, pending: true)
                sanityVolumes = state?.volumes ?? []
                sanityMain = state?.virtualMain ?? pendingValue
            }
        }
        // v0.4.8: also distrust a maximum capture after a
        // reconnect/rate discontinuity, or when no deliberate
        // maximum was observed during PCM playback this launch.
        // The 2026-12-12 log was exactly this: UID location and
        // rate changed while the app was away, volume reset to
        // maximum, persisted DoP auto-started, and capture
        // overwrote the saved target with 1.0.
        let discontinuity: Bool =
            lastPCMObservedUID.isEmpty ||
            lastPCMObservedUID != output.uid ||
            abs(lastPCMObservedRate - priorRate) > 1.0
        if sanityTarget == nil {
            if isDoPCarrierRate(priorRate) || discontinuity ||
                !pcmMaximumObservedThisLaunch {
                if let lastGoodValue = lastGood {
                    if lastGoodValue < 0.99 {
                        sanityTarget = lastGoodValue
                        let state =
                            persistedVolumeStateForDevice(
                                output.uid, pending: false)
                        sanityVolumes = state?.volumes ?? []
                        sanityMain = state?.virtualMain
                            ?? lastGoodValue
                    }
                }
            }
        }
        // A capture at zero is our own safety-guard state
        // (v0.4.12), not the user's PCM level: prefer the
        // persisted target so returning to PCM restores it.
        if freshRepresentative != nil {
            if volumeStateIsZero(
                freshVolumes, freshVirtualMainVolume)
                && sanityTarget == nil {
                if let lastGoodValue = lastGood {
                    if lastGoodValue > 0.001 && lastGoodValue < 0.99 {
                        sanityTarget = lastGoodValue
                        let state =
                            persistedVolumeStateForDevice(
                                output.uid, pending: false)
                        sanityVolumes = state?.volumes ?? []
                        sanityMain = state?.virtualMain
                            ?? lastGoodValue
                    }
                }
            }
        }
        let freshMaximum: Float32 =
            maximumVolume(freshVolumes, freshVirtualMainVolume)
            ?? 0
        if let freshValue = freshRepresentative {
            if freshMaximum >= 0.99
                || volumeStateIsZero(
                    freshVolumes, freshVirtualMainVolume) {
                if let targetValue = sanityTarget {
                    // Restore the recorded balance, not a
                    // flattened scalar (v0.4.82).
                    capturedVolumes = targetVolumesForCurrent(
                        currentVolumes: freshVolumes,
                        stateVolumes: sanityVolumes,
                        scalar: targetValue)
                    capturedVirtualMainVolume =
                        sanityMain ?? targetValue
                    lilinLog("DoP: capture sanity check replaced capture \(freshValue) with persisted per-channel PCM volume target=\(targetValue) (pending=\(String(describing: pendingTarget)) lastGood=\(String(describing: lastGood)) priorRate=\(priorRate) discontinuity=\(discontinuity) maximumObserved=\(pcmMaximumObservedThisLaunch) stable=\(stableVolumeIdentity(output.uid)))")
                }
            } else if pendingTarget != nil,
                      let targetValue = sanityTarget {
                // A pending restore with a channel below
                // its recorded value is a dropped write
                // (one-ear state): capture the recorded
                // balance so DoP exit restores it instead
                // of re-saving the broken state.
                let recordedVolumes = targetVolumesForCurrent(
                    currentVolumes: freshVolumes,
                    stateVolumes: sanityVolumes,
                    scalar: targetValue)
                let recordedMain: Float32 =
                    sanityMain ?? targetValue
                if !volumeStateMatches(
                    currentVolumes: freshVolumes,
                    currentMain: freshVirtualMainVolume,
                    targetVolumes: recordedVolumes,
                    targetMain: recordedMain) {
                    capturedVolumes = recordedVolumes
                    capturedVirtualMainVolume = recordedMain
                    lilinLog("DoP: capture sanity check replaced incomplete per-channel capture with pending recorded balance target=\(targetValue)")
                }
            }
        }
        let chosenRepresentative: Float32? =
            representativeVolume(capturedVolumes, capturedVirtualMainVolume)
        if let chosenValue = chosenRepresentative {
            // Persist before hog/rate/format changes so quit,
            // crash, or disconnect mid-DoP still leaves a
            // restore target for the next launch.
            savePersistedVolumeStateForDevice(
                output.uid, pending: true,
                volumes: capturedVolumes,
                virtualMain: capturedVirtualMainVolume)
            savePersistedVolumeStateForDevice(
                output.uid, pending: false,
                volumes: capturedVolumes,
                virtualMain: capturedVirtualMainVolume)
            lilinLog("DoP: persisted PCM volume target=\(chosenValue) for device uid=\(output.uid)")
        }
        if capturedVolumes.isEmpty && capturedVirtualMainVolume == nil {
            lilinLog("DoP: WARNING could not capture device volume; PCM return will restore a safe fallback level instead of unity")
        }
        // Persist the ledger before hog/rate/format
        // changes (stage 2), with the PCM volume target
        // just captured; an existing ledger keeps its
        // rate/format and only the volume target (and a
        // missing default-output owner) is refreshed.
        if var ledger = baseline {
            if let chosenValue = chosenRepresentative {
                ledger.pcmVolume = chosenValue
                ledger.pcmVolumes = capturedVolumes
                ledger.pcmVirtualMain = capturedVirtualMainVolume
            }
            if ledger.defaultOutputUID == nil {
                ledger.defaultOutputUID = output.uid
            }
            baseline = ledger
            saveBaseline(output.uid, ledger)
            lilinLog("baseline: ledger saved for uid=\(output.uid): rate=\(ledger.rate)Hz pcmVolume=\(String(describing: ledger.pcmVolume)) defaultOutputUID=\(ledger.defaultOutputUID ?? "unknown")")
        }
        // Invalidate delayed retries from a previous DoP exit;
        // the pending target above supersedes them.
        volumeRestoreGeneration += 1

        // Park the system default on a bystander before hogging
        // (v0.4.26). macOS remembers the pre-hog default and
        // restores it on hog release; when that was the DoP
        // device itself (menu/PCM sync had set it), every DoP
        // restart churned the default twice (release -> DoP
        // device, acquire -> speakers) and the Music app paused
        // or skipped. Parking it on a bystander (preferably the
        // built-in speakers, already silenced by the transition
        // guard) makes release/acquire default-neutral for the
        // whole DoP session.
        if defaultOutputDeviceID() == output.id {
            var parked: AudioDeviceInfo? = nil
            for device in allAudioDevices() {
                if device.outputChannels == 0 { continue }
                if device.id == output.id { continue }
                if device.isTapAggregate { continue }
                if device.isBlackHole { continue }
                if parked == nil { parked = device }
                if device.name.contains("スピーカー")
                    || device.name.contains("Speaker") {
                    parked = device
                    break
                }
            }
            if let target = parked {
                lilinLog("DoP: parking system default output on bystander \(target.name) (id \(target.id)) before hog mode")
                _ = setSystemDefaultOutputDevice(target.id)
            }
        }

        // Hog mode first, so no other client can mix into the stream
        // while we change the rate.
        let owner = deviceHogOwner(output.id)
        if owner != -1 && owner != getpid() {
            return StartError("出力デバイスは他のアプリが排他使用中です (pid \(owner))")
        }
        let hogResult = setDeviceHogMode(output.id, owner: getpid())
        guard hogResult.ok else {
            return StartError("出力デバイスの排他取得（hog mode）に失敗しました（ログ参照）",
                              osStatus: hogResult.osStatus == noErr ? nil : hogResult.osStatus)
        }
        dopDeviceID = output.id
        dopDeviceUID = output.uid
        dopCarrierRate = carrierRate
        dopPriorRate = priorRate
        dopPriorVolumes = capturedVolumes
        dopPriorVirtualMainVolume = capturedVirtualMainVolume
        dopPriorMute = capturedMute
        dopHogHeld = true
        dopActive = true // from here stop() restores the device
        // Fail-safe entry (v0.4.12): with hog mode held, zero the
        // device volume before the carrier-rate and physical
        // format changes, so no transition window can play the
        // system mix at an unverified level. Unity is pinned only
        // at the last moment, after the tap exists and just
        // before the DoP stream starts.
        // Return discarded: hog mode is held and no
        // stream is running yet; unity is pinned only
        // just before the DoP stream starts, and any
        // failure path goes through stop()'s verified
        // exit sequence.
        _ = zeroDeviceVolume(output.id, label: "DoP entry")

        if abs(currentRate - carrierRate) > 1.0 {
            let rateResult = setDeviceNominalSampleRate(output.id, carrierRate)
            guard rateResult.ok else {
                stop(fromTransition: true)
                return StartError("デバイスを\(Int(carrierRate / 1000))kHzに設定できませんでした（ログ参照）",
                                  osStatus: rateResult.osStatus == noErr ? nil : rateResult.osStatus)
            }
        }
        // Integer physical format (v0.4.1): without this the virtual
        // format stays float32 and the HAL's float->integer
        // conversion sits in the path — markers survive (DAC shows
        // DSD lock) but the DSD bits are not guaranteed intact.
        // Remember the prior physical format for stop() to restore.
        if let stream = deviceFirstOutputStream(output.id) {
            dopStreamID = stream
            let capturedFormat = streamPhysicalFormat(stream)
            // Ledger format wins (stage 2): the format
            // captured here after the carrier-rate write
            // may already be the leftover integer format
            // from a .sleep teardown.
            if let ledgerFormat = baseline?.format {
                var restoreFormat = ledgerFormat
                restoreFormat.mSampleRate = priorRate
                dopPriorPhysicalFormat = restoreFormat
            } else {
                dopPriorPhysicalFormat = capturedFormat
            }
            if let set = setIntegerPhysicalFormat(stream: stream,
                                                  carrierRate: carrierRate) {
                lilinLog("DoP: integer physical format active: \(describeFormat(set))")
            } else {
                lilinLog("DoP: WARNING integer physical format unavailable; continuing on float path (not bit-perfect)")
            }
            // Setting the physical format must not have moved the rate.
            var rateNow: Float64 = 0
            _ = getDeviceProperty(output.id, kAudioDevicePropertyNominalSampleRate, &rateNow)
            if abs(rateNow - carrierRate) > 1.0 {
                lilinLog("DoP: rate moved to \(rateNow)Hz after physical format set; resetting to \(carrierRate)Hz")
                let rateResult = setDeviceNominalSampleRate(output.id, carrierRate)
                guard rateResult.ok else {
                    stop(fromTransition: true)
                    return StartError("デバイスを\(Int(carrierRate / 1000))kHzに設定できませんでした（ログ参照）",
                                      osStatus: rateResult.osStatus == noErr ? nil : rateResult.osStatus)
                }
            }
        } else {
            lilinLog("DoP: WARNING no output stream found; continuing on float path (not bit-perfect)")
        }
        let (session, error) = TapSession.create(targetRate: 88200)
        if let error = error {
            lilinLog("DoP: tap create failed: \(error.message)")
            stop(fromTransition: true)
            return error
        }
        guard let session = session else {
            stop(fromTransition: true)
            return StartError("Process Tapの作成に失敗しました")
        }
        guard abs(session.format.mSampleRate - 88200) < 1.0 else {
            lilinLog("DoP: aggregate rate \(session.format.mSampleRate)Hz != 88200Hz; aborting DoP")
            session.destroy()
            stop(fromTransition: true)
            return StartError("入力集約デバイスが88.2kHzになりませんでした（ログ参照）")
        }
        let synth = AudioDeviceInfo(id: session.aggregateID, name: "Process Tap（システム全体）",
                                    uid: "tap-aggregate", inputChannels: 2, outputChannels: 0,
                                    sampleRate: session.format.mSampleRate)
        // Unity gain, pinned only now (v0.4.12): hog held, carrier
        // rate and integer format settled, tap created, DoP
        // stream about to start at the saved modulator volume.
        // Pin BOTH the virtual main volume and the per-element
        // scalars to 1.0 and unmute (v0.4.7: writing only one of
        // them left the other at the PCM level or, on exit, at
        // unity — the KA11 log showed element-only writes never
        // moving the effective volume). Until this moment the
        // device volume has been zero since hog acquisition, so
        // the entry transition cannot blast. If the pipeline
        // fails to start, stop() zeroes again before restoring.
        let pinVolumes = deviceOutputVolumes(output.id)
        let pinMain = deviceVirtualMainVolume(output.id)
        if pinVolumes.isEmpty && pinMain == nil
            && dopPriorVolumes.isEmpty
            && dopPriorVirtualMainVolume == nil {
            lilinLog("DoP: WARNING no device volume control found to pin at unity")
        } else {
            // Pin EVERY exposed channel (v0.4.82), not
            // only the ones captured before the carrier
            // format change: a channel appearing at the
            // carrier format must not sit below unity and
            // scale one side of the DSD stream.
            var unityVolumes: [(element: UInt32, volume: Float32)] = []
            for v in pinVolumes {
                unityVolumes.append((v.element, Float32(1.0)))
            }
            for v in dopPriorVolumes {
                var known: Bool = false
                for entry in unityVolumes {
                    if entry.element == v.element {
                        known = true
                    }
                }
                if !known {
                    unityVolumes.append((v.element, Float32(1.0)))
                }
            }
            var unityMain: Float32? = nil
            if pinMain != nil
                || dopPriorVirtualMainVolume != nil {
                unityMain = 1.0
            }
            applyDeviceVolume(output.id, unityVolumes, unityMain)
            lilinLog("safety guard: DoP entry pinning device volume to unity (hog held, stream starting at saved DoP volume \(dopVolumeDb) dB)")
        }
        setDeviceOutputMute(output.id, muted: false)
        let dopOutput = AudioDeviceInfo(id: output.id, name: output.name, uid: output.uid,
                                        inputChannels: output.inputChannels,
                                        outputChannels: output.outputChannels,
                                        sampleRate: carrierRate)
        if let err = startPipeline(input: synth, output: dopOutput, dop: true) {
            session.destroy()
            stop(fromTransition: true)
            return err
        }
        tapSession = session
        registerDeviceAliveListener(deviceID: output.id)
        lilinLog("DoP: running (DSD\(dsdRate), carrier \(Int(carrierRate))Hz, input aggregate \(session.format.mSampleRate)Hz)")
        return nil
    }

    // If the DoP device disappears (unplug), fall back to PCM mode.
    private func registerDeviceAliveListener(deviceID: AudioDeviceID) {
        unregisterDeviceAliveListener()
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            // Same stale-block guard as the PCM listener:
            // after unregister (stop / replacement) or a
            // re-register for another device, a queued block
            // must not trigger a fallback (v0.4.58).
            guard let self = self, self.dopActive,
                  self.deviceAliveListener != nil,
                  self.dopDeviceID == deviceID else { return }
            var alive: UInt32 = 1
            _ = getDeviceProperty(deviceID, kAudioDevicePropertyDeviceIsAlive, &alive)
            lilinLog("DoP: device \(deviceID) alive=\(alive)")
            if alive == 0 {
                self.onDoPFallback?("DoPデバイスが切断されたためPCMに戻しました")
            }
        }
        deviceAliveListener = block
        let st = AudioObjectAddPropertyListenerBlock(deviceID, &address,
                                                     engineQueue, block)
        lilinLog("DoP: device-alive listener on \(deviceID): OSStatus \(st)")
    }

    private func unregisterDeviceAliveListener() {
        guard let block = deviceAliveListener, dopDeviceID != 0 else {
            deviceAliveListener = nil
            return
        }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        _ = AudioObjectRemovePropertyListenerBlock(dopDeviceID, &address,
                                                   engineQueue, block)
        deviceAliveListener = nil
    }

    private func startPipeline(input: AudioDeviceInfo, output: AudioDeviceInfo,
                               dop: Bool = false) -> StartError? {
        // Callers stop() first (startTapPCM / startTapDoP); in DoP
        // mode the device is already prepared (hog + carrier rate) and
        // must not be torn down here.
        lilinLog("start(raw AU): input=\(input.name) id=\(input.id) rate=\(input.sampleRate) / output=\(output.name) id=\(output.id) rate=\(output.sampleRate)")
        if input.id == output.id {
            return StartError("入力と出力に同じデバイスは選べません（フィードバックになります）")
        }
        inputDevice = input
        outputDevice = output
        sampleRate = input.sampleRate
        logSystemDefaultOutput()

        // The engine never rewrites the physical output device's
        // nominal rate: the user may have set it (e.g. 88.2 kHz) in
        // Audio MIDI Setup, and selecting the output here must
        // preserve that setting. (The one exception is the menu's
        // explicit per-device rate submenu, v0.3.3, which writes the
        // rate only when the user picks one, then restarts the
        // pipeline so the aggregate follows.)
        // Instead the private tap aggregate was explicitly set to the
        // selected output's rate in TapSession.create (v0.3.2; before
        // that it defaulted to 48 kHz), so the pipeline normally runs
        // at the output device's rate. If the aggregate read-back rate
        // still differs, the output AudioUnit's client format stays at
        // the pipeline rate and Core Audio resamples to the device
        // rate at the output stage.
        if !dop && abs(output.sampleRate - input.sampleRate) > 1.0 {
            lilinLog("output device rate \(output.sampleRate)Hz != pipeline rate \(input.sampleRate)Hz; leaving device rate untouched (Core Audio resamples at output)")
        }

        ring = RingBuffer(capacityFrames: Int(sampleRate)) // 1 second
        outRing = RingBuffer(capacityFrames: Int(sampleRate))
        dopRing = dop ? RingBufferInt32(capacityFrames: Int(output.sampleRate)) : nil // 1 s of carrier
        dopIdleOnly = false

        // ---- input unit (AUHAL) ----
        let (inUnit, inUnitStatus) = makeUnit(subType: kAudioUnitSubType_HALOutput)
        guard let inU = inUnit else {
            return StartError("入力ユニットを作成できませんでした", osStatus: inUnitStatus)
        }
        inputUnit = inU
        var enable: UInt32 = 1
        var st = AudioUnitSetProperty(inU, kAudioOutputUnitProperty_EnableIO,
                                      kAudioUnitScope_Input, 1, &enable,
                                      UInt32(MemoryLayout<UInt32>.size))
        lilinLog("AUHAL enable input IO: OSStatus \(st)")
        var disable: UInt32 = 0
        st = AudioUnitSetProperty(inU, kAudioOutputUnitProperty_EnableIO,
                                  kAudioUnitScope_Output, 0, &disable,
                                  UInt32(MemoryLayout<UInt32>.size))
        lilinLog("AUHAL disable output IO: OSStatus \(st)")
        let inputDeviceStatus = setCurrentDevice(inU, input.id, label: "input")
        if inputDeviceStatus != noErr {
            cleanup()
            return StartError("入力デバイスを設定できませんでした（ログ参照）", osStatus: inputDeviceStatus)
        }
        // Pin the input bus format to the device's nominal rate/format.
        // (Reading it back without setting it returned a stale 44100 default,
        //  while the device actually ran at its nominal rate — a rate mismatch
        //  between the ring's producer and consumer.)
        var wantFmt = AudioStreamBasicDescription(
            mSampleRate: input.sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        st = AudioUnitSetProperty(inU, kAudioUnitProperty_StreamFormat,
                                  kAudioUnitScope_Output, 1, &wantFmt,
                                  UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        lilinLog("AUHAL set input format (\(input.sampleRate)Hz f32 non-interleaved): OSStatus \(st)")
        // Read back the input stream format (output side of the input bus)
        var asbd = AudioStreamBasicDescription()
        var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        st = AudioUnitGetProperty(inU, kAudioUnitProperty_StreamFormat,
                                  kAudioUnitScope_Output, 1, &asbd, &sz)
        lilinLog("AUHAL input format: rate=\(asbd.mSampleRate) ch=\(asbd.mChannelsPerFrame) flags=\(asbd.mFormatFlags) bits=\(asbd.mBitsPerChannel) OSStatus \(st)")
        guard st == noErr, asbd.mSampleRate > 0, asbd.mChannelsPerFrame >= 1,
              asbd.mFormatID == kAudioFormatLinearPCM,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0, asbd.mBitsPerChannel == 32 else {
            cleanup()
            return StartError("入力フォーマットが想定外です（ログ参照）", osStatus: st == noErr ? nil : st)
        }
        inputNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        if asbd.mSampleRate != sampleRate { sampleRate = asbd.mSampleRate }
        if dop && abs(asbd.mSampleRate - 88200) > 1.0 {
            cleanup()
            return StartError("DoP入力が88.2kHzではありません (\(Int(asbd.mSampleRate))Hz)")
        }

        // passUnretained (not retained): the engine
        // outlives its units -- AppDelegate owns it and
        // releases it only after stop()/cleanup() has
        // disposed both units (v0.4.64, judgement item 3;
        // see deinit/cleanup). Retaining here would form
        // a cycle through the unit for no benefit.
        var inputCb = AURenderCallbackStruct(inputProc: inputRenderCallback,
                                             inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        st = AudioUnitSetProperty(inU, kAudioOutputUnitProperty_SetInputCallback,
                                  kAudioUnitScope_Global, 0, &inputCb,
                                  UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        lilinLog("AUHAL set input callback: OSStatus \(st)")

        // ---- output unit ----
        // PCM: DefaultOutput as before. DoP: AUHAL direct to the
        // hogged device, client format matched to the device format
        // at the carrier rate so no SRC/dither/mixing can intervene.
        let (outUnit, outUnitStatus) = makeUnit(
            subType: dop ? kAudioUnitSubType_HALOutput
                         : kAudioUnitSubType_DefaultOutput)
        guard let outU = outUnit else {
            cleanup()
            return StartError("出力ユニットを作成できませんでした", osStatus: outUnitStatus)
        }
        outputUnit = outU
        if dop {
            var enableOut: UInt32 = 1
            st = AudioUnitSetProperty(outU, kAudioOutputUnitProperty_EnableIO,
                                      kAudioUnitScope_Output, 0, &enableOut,
                                      UInt32(MemoryLayout<UInt32>.size))
            lilinLog("DoP AUHAL enable output IO: OSStatus \(st)")
            var disableIn: UInt32 = 0
            st = AudioUnitSetProperty(outU, kAudioOutputUnitProperty_EnableIO,
                                      kAudioUnitScope_Input, 1, &disableIn,
                                      UInt32(MemoryLayout<UInt32>.size))
            lilinLog("DoP AUHAL disable input IO: OSStatus \(st)")
        }
        let outputDeviceStatus = setCurrentDevice(outU, output.id, label: "output")
        if outputDeviceStatus != noErr {
            cleanup()
            return StartError("出力デバイスを設定できませんでした（ログ参照）", osStatus: outputDeviceStatus)
        }
        if dop {
            guard let devFmt = deviceOutputStreamFormat(output.id) else {
                cleanup(); return StartError("デバイスの出力フォーマットを取得できませんでした（ログ参照）")
            }
            let isFloat: Bool = (devFmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            let isInt: Bool = (devFmt.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
            let bitsOK: Bool =
                devFmt.mBitsPerChannel == 32 || devFmt.mBitsPerChannel == 24
            guard devFmt.mFormatID == kAudioFormatLinearPCM,
                  bitsOK, isFloat != isInt else {
                cleanup()
                return StartError("DoP非対応のデバイスフォーマットです (bits=\(devFmt.mBitsPerChannel) flags=\(devFmt.mFormatFlags))")
            }
            // Integer virtual format (the normal case after the
            // physical format was set integer in startTapDoP): the
            // client format is s32, so samples reach the wire
            // untouched. Float virtual format only as a fallback
            // when the device offers no integer physical format;
            // that path is not bit-perfect (see main.swift).
            dopFloatFormat = isFloat
            if isFloat {
                lilinLog("DoP: WARNING virtual format is float (\(describeFormat(devFmt))); HAL float->int conversion is in the path")
            } else {
                lilinLog("DoP: integer virtual format (\(describeFormat(devFmt))); s32 client format, bit-perfect path")
            }
            dopNonInterleaved = (devFmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
            var flags: AudioFormatFlags = kAudioFormatFlagIsPacked
                | (isFloat ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger)
            if dopNonInterleaved { flags |= kAudioFormatFlagIsNonInterleaved }
            let bytesPerFrame: UInt32 = dopNonInterleaved ? 4 : 8
            var outFmt = AudioStreamBasicDescription(
                mSampleRate: output.sampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: flags,
                mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1,
                mBytesPerFrame: bytesPerFrame,
                mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
            st = AudioUnitSetProperty(outU, kAudioUnitProperty_StreamFormat,
                                      kAudioUnitScope_Input, 0, &outFmt,
                                      UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
            lilinLog("DoP AUHAL set client format (\(Int(output.sampleRate))Hz \(isFloat ? "f32" : "s32") \(dopNonInterleaved ? "non-interleaved" : "interleaved")): OSStatus \(st)")
            if st != noErr { cleanup(); return StartError("DoP出力フォーマットを設定できませんでした [OSStatus \(st)]", osStatus: st) }
            var readFmt = AudioStreamBasicDescription()
            var readSz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            st = AudioUnitGetProperty(outU, kAudioUnitProperty_StreamFormat,
                                      kAudioUnitScope_Input, 0, &readFmt, &readSz)
            lilinLog("DoP AUHAL client format read-back: rate=\(readFmt.mSampleRate) ch=\(readFmt.mChannelsPerFrame) flags=\(readFmt.mFormatFlags) bits=\(readFmt.mBitsPerChannel): OSStatus \(st)")
            guard st == noErr, abs(readFmt.mSampleRate - output.sampleRate) < 1.0,
                  readFmt.mChannelsPerFrame == 2 else {
                cleanup()
                return StartError("DoP出力フォーマットがキャリアレートになりませんでした（ログ参照）", osStatus: st == noErr ? nil : st)
            }
            // Bound the render callback slice to our scratch size.
            var maxFrames: UInt32 = 4096
            st = AudioUnitSetProperty(outU, kAudioUnitProperty_MaximumFramesPerSlice,
                                      kAudioUnitScope_Global, 0, &maxFrames,
                                      UInt32(MemoryLayout<UInt32>.size))
            lilinLog("DoP AUHAL maximum frames per slice 4096: OSStatus \(st)")
        } else {
            var outFmt = AudioStreamBasicDescription(
                mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
            st = AudioUnitSetProperty(outU, kAudioUnitProperty_StreamFormat,
                                      kAudioUnitScope_Input, 0, &outFmt,
                                      UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
            lilinLog("DefaultOutput set stream format (\(sampleRate)Hz f32 non-interleaved): OSStatus \(st)")
            if st != noErr { cleanup(); return StartError("出力フォーマットを設定できませんでした [OSStatus \(st)]", osStatus: st) }
        }

        // passUnretained: same lifetime argument as the
        // input callback above (engine released only
        // after stop() disposes both units).
        var outputCb = AURenderCallbackStruct(inputProc: outputRenderCallback,
                                              inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        st = AudioUnitSetProperty(outU, kAudioUnitProperty_SetRenderCallback,
                                  kAudioUnitScope_Input, 0, &outputCb,
                                  UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        lilinLog("\(dop ? "DoP AUHAL" : "DefaultOutput") set render callback: OSStatus \(st)")

        // Create the DSP core at the final (read-back) sample rate,
        // with the current user settings. In DoP mode the base is
        // 88.2 kHz and the oversample parameter is the DSD rate
        // number (64 / 128 / 256; actual OSR 32 / 64 / 128 ->
        // modulator 2.8224 / 5.6448 / 11.2896 MHz), regardless of
        // the menu oversample setting.
        if dop {
            dsp = LilinDSP(sampleRate: 88200, oversample: dsdRate,
                           excite: excite, agcMode: agcMode)
            dsp?.setDoPVolumeDb(dopVolumeDb)
            dsp?.setDoPMuted(muted)
            lilinLog("DoP: volume \(dopVolumeDb) dB (modulator-domain; device pinned at unity under hog mode)")
            // Prefill ~46 ms of DSD idle so the DAC locks onto a
            // valid DoP stream from the first frame.
            if let dsp = dsp, let dopRing = dopRing, let dopScratch = dopScratch {
                var remaining = Int(output.sampleRate / 352800.0 * 16384.0)
                while remaining > 0 {
                    let chunk = min(remaining, dopScratchFrames)
                    dsp.dopIdle(output: dopScratch, frames: chunk)
                    dopRing.write(dopScratch, frames: chunk)
                    remaining -= chunk
                }
                dopLastFrame = dopScratch[(min(Int(output.sampleRate / 352800.0 * 16384.0), dopScratchFrames) - 1) * 2]
            }
        } else {
            dsp = LilinDSP(sampleRate: sampleRate, oversample: oversample,
                           excite: excite, agcMode: agcMode)
            // Safety fade-in (v0.4.8) on every PCM start: return
            // from DoP, menu output-rate change restart, device
            // switch and plain start all pass through here. The
            // target is unity, or the compensation ratio while
            // the device volume is stuck at maximum.
            dsp?.beginPCMSafetyRamp(targetGain: pcmSafetyTargetGain)
        }

        st = AudioUnitInitialize(inU); lilinLog("AudioUnitInitialize(input): OSStatus \(st)")
        if st != noErr { cleanup(); return StartError("入力ユニットの初期化に失敗 [OSStatus \(st)]", osStatus: st) }
        st = AudioUnitInitialize(outU); lilinLog("AudioUnitInitialize(output): OSStatus \(st)")
        if st != noErr { cleanup(); return StartError("出力ユニットの初期化に失敗 [OSStatus \(st)]", osStatus: st) }
        st = AudioOutputUnitStart(outU); lilinLog("AudioOutputUnitStart(output): OSStatus \(st)")
        if st != noErr { cleanup(); return StartError("出力の開始に失敗 [OSStatus \(st)]", osStatus: st) }
        st = AudioOutputUnitStart(inU); lilinLog("AudioOutputUnitStart(input): OSStatus \(st)")
        if st != noErr { cleanup(); return StartError("入力の開始に失敗 [OSStatus \(st)]", osStatus: st) }

        running = true
        lilinLog("passthrough running (raw AU)")
        onStateChange?(makeStateSnapshot())
        return nil
    }

    // Stop/uninitialize/dispose both units. This is what
    // makes the passUnretained render callbacks safe
    // (v0.4.64, judgement item 3): once a unit is stopped
    // and disposed it can no longer invoke its callback,
    // so after cleanup() returns nothing can call into
    // this engine from an IO thread. The startPipeline
    // failure paths call cleanup() before returning, and stop()
    // calls it before the fail-silent device restore;
    // the engine itself is released only after stop()
    // (see deinit).
    private func cleanup() {
        if let u = inputUnit { AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u); inputUnit = nil }
        if let u = outputUnit { AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u); outputUnit = nil }
    }

    // Restore the pre-DoP device volume captured in startTapDoP.
    // Called from stop() after the device volume has been zeroed
    // and muted, the rate and physical format restored (with a
    // re-zero if the format change reset the volume), and hog
    // mode released — so every exit path (DoP off, Lilin off,
    // quit, disconnect fallback) goes through here with the
    // device silent until the restore verifies (v0.4.12).
    // v0.4.7 writes BOTH the virtual main volume and the
    // per-element scalars and verifies both: the v0.4.4
    // element-only restore returned OSStatus 0 on every write
    // yet read back 1.0 every time on the KA11, and the device
    // stayed at maximum. The prior mute state is restored only
    // after read-back verification; if the immediate restore
    // does not stick, the device stays muted, the target stays
    // persisted as pending, and delayed retries plus the
    // PCM-start repair keep working on it. Capture failure
    // restores a safe 0.25, never unity.
    @discardableResult
    private func restoreDoPDeviceVolume() -> Bool {
        let device: AudioDeviceID = dopDeviceID
        let uid: String = dopDeviceUID
        guard device != 0 else { return false }
        var volumes: [(element: UInt32, volume: Float32)] = dopPriorVolumes
        var virtualMain: Float32? = dopPriorVirtualMainVolume
        if volumes.isEmpty && virtualMain == nil {
            let fallback: Float32 = 0.25
            lilinLog("DoP: WARNING no captured volume; restoring safe fallback \(fallback) on device \(device)")
            volumes = deviceOutputVolumes(device).map {
                ($0.element, fallback)
            }
            if volumes.isEmpty {
                volumes = [(0, fallback), (1, fallback),
                           (2, fallback)]
            }
            virtualMain = fallback
        }
        let target: Float32? = representativeVolume(volumes, virtualMain)
        if let targetValue = target {
            if !uid.isEmpty {
                savePersistedVolumeStateForDevice(
                    uid, pending: true,
                    volumes: volumes, virtualMain: virtualMain)
            }
            lilinLog("safety guard: DoP exit restoring per-channel PCM volume target=\(targetValue) on device \(device) uid=\(uid) (device zeroed/muted until verified)")
            safetyWatchUntil = Date().addingTimeInterval(5.0)
            if targetValue < 0.99 {
                safetyWatchTargetVolume = targetValue
                safetyWatchTargetVolumes = volumes
                safetyWatchTargetMain = virtualMain
            } else {
                safetyWatchTargetVolume = nil
                safetyWatchTargetVolumes = []
                safetyWatchTargetMain = nil
            }
        }
        pendingRestoreMute = dopPriorMute ?? false
        pendingRestoreMuteDeviceID = device
        volumeRestoreGeneration += 1
        let generation: Int = volumeRestoreGeneration
        let delays: [Double] = [0.05, 0.15]
        for attempt in 0..<2 {
            // Re-zero before each attempt: a late format settle
            // may have reset the volume to maximum again, and
            // the target write must never race an audible max.
            _ = zeroDeviceVolume(
                device, label: "DoP exit restore attempt \(attempt + 1)")
            applyDeviceVolume(device, volumes, virtualMain)
            Thread.sleep(forTimeInterval: delays[attempt])
            let matched: Bool = deviceVolumeMatches(
                device, volumes, virtualMain,
                logLabel: "restore attempt \(attempt + 1)")
            if matched {
                if !uid.isEmpty {
                    clearPersistedVolumeForDevice(uid, pending: true)
                    if let targetValue = target {
                        if targetValue > 0.001 {
                            savePersistedVolumeStateForDevice(
                                uid, pending: false,
                                volumes: deviceOutputVolumes(device),
                                virtualMain: deviceVirtualMainVolume(device))
                        }
                    }
                }
                lilinLog("safety guard: DoP exit volume restore verified on device \(device); unmuting")
                restorePendingDeviceMute(device)
                clearSafetyHold(
                    reason: "DoP exit volume verified")
                return true
            }
        }
        lilinLog("safety guard: DoP exit volume read-back still differs from target on device \(device); device left muted, scheduling delayed retries, pending target kept")
        setSafetyHold(
            device: device, uid: uid,
            reason: "DoP exit volume restore unverified; device left muted")
        if !uid.isEmpty {
            scheduleDelayedVolumeRestore(
                device: device, uid: uid, volumes: volumes,
                virtualMain: virtualMain, generation: generation)
        }
        return false
    }

    // Off post-condition check (state-design stage 1).
    // Log-only by design in this stage: a violation is
    // evidence for the next stage, never a reason to
    // hold sleep, quit, or a build. Core resources and
    // hog ownership are checked here; bystander/default
    // restoration is only checked once the transition
    // guard has ended (guardDeferred), because during a
    // restart the guard deliberately still holds the
    // bystanders silent and the default parked. The
    // .sleep flavor likewise leaves rate/format (and, at
    // engine level, the parked default) for the wake
    // sequence, so those are reported, not violations.
    func assertOff(context: String) {
        var violations: [String] = []
        if running { violations.append("running=true") }
        if inputUnit != nil { violations.append("inputUnit present") }
        if outputUnit != nil { violations.append("outputUnit present") }
        if tapSession != nil { violations.append("tapSession present") }
        if dopActive { violations.append("dopActive=true") }
        if dopHogHeld { violations.append("dopHogHeld=true") }
        var hogOwner: pid_t = -1
        if lastTeardownDeviceID != 0 {
            hogOwner = deviceHogOwner(lastTeardownDeviceID)
            if hogOwner == getpid() {
                violations.append(
                    "hog still held by this process on device \(lastTeardownDeviceID)")
            }
        }
        if let verified = lastTeardownVolumeVerified,
           !verified {
            violations.append(
                "device volume restore not verified (device left muted, delayed restore pending)")
        }
        let guardDeferred: Bool = guardActive
        if violations.isEmpty {
            lilinLog("assertOff: ok (context=\(context), flavor=\(lastTeardownFlavor), device=\(lastTeardownDeviceID), hogOwner=\(hogOwner), guardDeferred=\(guardDeferred))")
        } else {
            lilinLog("assertOff: VIOLATION (context=\(context), flavor=\(lastTeardownFlavor), device=\(lastTeardownDeviceID), hogOwner=\(hogOwner), guardDeferred=\(guardDeferred)): \(violations.joined(separator: "; "))")
        }
    }

    // fromTransition: true for the internal stops inside a
    // (re)start, which must not drop the transition mute guard
    // (v0.4.17).
    // A user-initiated stop (Lilin off, quit) normally ends the
    // guard immediately so the original mix resumes at once —
    // except when the OS default output is not Lilin's device,
    // above all during DoP, where hog mode has pushed the
    // default to the built-in speakers (v0.4.18). Then the stop
    // sequence itself (tap teardown, volume zero, rate/format
    // restore, hog release, volume restore, ~1 s) would leak
    // the original mix from the speakers, so the mute guard
    // covers the stop as well and is released only after the
    // default has settled back onto Lilin's device; the music
    // then resumes there after a brief silence. On quit the
    // wait is synchronous, since the process (and with it the
    // mute guard) is about to disappear.
    // teardownFlavor .sleep (pre-sleep descent only):
    // stop the IO units, destroy the tap, zero/mute,
    // release hog mode and restore the device volume --
    // and nothing else on the DAC. In particular no
    // nominal-rate write and no physical-format write:
    // the device is left at the DoP carrier rate in its
    // integer physical format, with the PCM volume
    // restored and verified; the baseline ledger (stage
    // 2) carries the rate/format obligation to the next
    // build. Touching IO start or device configuration
    // during the IOKit sleep hold overlapped the driver
    // config change across DarkWake -> FullWake and the
    // wake cold start then hit OSStatus 35 before
    // coreaudiod's StartIO (coreaudiod log, 2026-12-20).
    // Every other stop (DoP off, Lilin off, quit,
    // disconnect, restart) uses .normal, the full
    // fail-silent exit below, rate/format restore
    // included.
    func stop(fromTransition: Bool = false, forQuit: Bool = false,
              teardownFlavor: TeardownFlavor = .normal) {
        let minimalForSleep: Bool = teardownFlavor == .sleep
        // Captured before the DoP exit below clears it:
        // the device the system default must return to
        // once this stop settles (see the restore after
        // the exit sequence).
        let exitedDoPDeviceID: AudioDeviceID =
            dopActive ? dopDeviceID : 0
        let hadPipeline: Bool =
            running || dopActive || inputUnit != nil
            || outputUnit != nil || tapSession != nil
        if hadPipeline {
            lastTeardownFlavor = teardownFlavor
            lastTeardownDeviceID = dopActive
                ? dopDeviceID : (outputDevice?.id ?? 0)
            lastTeardownDeviceUID = dopActive
                ? dopDeviceUID : (outputDevice?.uid ?? "")
            lastTeardownVolumeVerified = nil
            assertOffPendingGuardEnd = false
        }
        // Land any coalesced PCM volume save before the
        // transition/quit sequence reads or rewrites it.
        flushPendingPCMVolumeSave()
        var needsGuard = false
        if running || dopActive {
            if dopActive {
                needsGuard = true
            } else if let output = outputDevice {
                if defaultOutputDeviceID() != output.id {
                    needsGuard = true
                }
            }
        }
        if needsGuard {
            beginTransitionGuard(exceptDeviceID: outputDevice?.id ?? 0)
        } else if !fromTransition {
            endTransitionGuardNow()
        }
        muted = false
        unregisterPCMPropertyListeners()
        pcmSafetyGeneration += 1
        pcmSafetyDesiredVolume = nil
        pcmSafetyTargetGain = 1.0
        if dopActive && running && outputUnit != nil {
            // Send ~150 ms of DSD idle before tearing down, so the
            // DAC leaves DSD lock cleanly instead of clicking on a
            // truncated bitstream. The output callback fills idle
            // frames while dopIdleOnly is set.
            dopIdleOnly = true
            ring?.reset()
            dopRing?.reset()
            Thread.sleep(forTimeInterval: 0.15)
        }
        if inputUnit != nil || outputUnit != nil { cleanup(); lilinLog("passthrough stopped") }
        if let tap = tapSession { tap.destroy(); tapSession = nil }
        dsp = nil
        running = false
        if dopActive {
            // Fail-safe exit sequence (v0.4.12), in order:
            // 1. Zero the device volume (vmvc + elements) and
            //    mute it, while hog mode is still held — before
            //    any rate / format restore. Until v0.4.11 the
            //    rate and physical format (crossing a bit-depth
            //    change) were restored and hog released while
            //    the device still sat at the DoP unity pin, so
            //    the system mix could play at maximum in the
            //    window before the volume write landed.
            // 2. Restore prior rate and physical format.
            // 3. Re-zero if the format change reset the volume.
            // 4. Release hog mode.
            // 5. Restore the PCM volume target and verify by
            //    read-back; unmute only after verification.
            //    Unverified = stays muted + delayed retries.
            // The next PCM start then ramps DSP gain 0 -> 1
            // into the verified volume.
            unregisterDeviceAliveListener()
            if dopDeviceID != 0 {
                // Return discarded: the post-format
                // re-check below re-zeroes if the volume
                // came back, hog is released only while
                // zeroed/muted, and restoreDoPDeviceVolume
                // verifies the target by read-back before
                // unmuting.
                _ = zeroDeviceVolume(
                    dopDeviceID, label: "DoP exit")
                var rateRestoreOK: Bool = false
                var formatRestoreOK: Bool = false
                if minimalForSleep {
                    // v0.4.75 minimal descent: deliberately
                    // NO rate write and NO physical-format
                    // write (see stop's header). The device
                    // stays at the carrier rate / integer
                    // format across sleep; the wake cold
                    // start discharges the baseline ledger
                    // (stage 2) before building PCM, and the
                    // next DoP entry keeps the ledger rate
                    // as its prior rate. The
                    // volume is still zeroed/muted here and
                    // restored + read-back-verified below,
                    // after hog release, exactly as in the
                    // full exit -- fail-silent is not part
                    // of what the .sleep flavor relaxes.
                    lilinLog("sleep teardown (.sleep): leaving device \(dopDeviceID) at carrier rate \(dopCarrierRate)Hz and its physical format untouched (no rate/format writes); hog release and verified volume restore only")
                } else {
                    if dopPriorRate > 0,
                       !isDoPCarrierRate(dopPriorRate) {
                        if abs(dopPriorRate - dopCarrierRate) > 1.0 {
                            rateRestoreOK =
                                setDeviceNominalSampleRate(
                                    dopDeviceID, dopPriorRate).ok
                            if !rateRestoreOK {
                                lilinLog("DoP: WARNING failed to restore device \(dopDeviceID) rate to \(dopPriorRate)Hz")
                            }
                        } else {
                            var readBackRate: Float64 = 0
                            _ = getDeviceProperty(
                                dopDeviceID,
                                kAudioDevicePropertyNominalSampleRate,
                                &readBackRate)
                            rateRestoreOK =
                                abs(readBackRate - dopPriorRate) < 1.0
                        }
                    }
                    if dopStreamID != 0, let priorFmt = dopPriorPhysicalFormat {
                        var restore = priorFmt
                        if dopPriorRate > 0 { restore.mSampleRate = dopPriorRate }
                        let back = setStreamPhysicalFormat(
                            stream: dopStreamID, format: restore)
                        formatRestoreOK =
                            baselineFormatMatches(back, restore)
                        if !formatRestoreOK {
                            lilinLog("DoP: WARNING failed to restore physical format \(describeFormat(restore))")
                        }
                    } else if loadBaseline(dopDeviceUID)?.format == nil {
                        formatRestoreOK = true
                    }
                    // The rate / physical-format restore may itself
                    // reset the volume (bit-depth crossing). The
                    // device must still be silent before hog mode
                    // is released to the system mix.
                    let afterFormat: Float32? = maximumVolume(
                        deviceOutputVolumes(dopDeviceID),
                        deviceVirtualMainVolume(dopDeviceID))
                    if let afterValue = afterFormat {
                        if afterValue > 0.001 {
                            lilinLog("safety guard: DoP exit format restore reset volume to \(afterValue); zeroing again before hog release")
                            _ = zeroDeviceVolume(
                                dopDeviceID,
                                label: "DoP exit post-format")
                        } else {
                            lilinLog("safety guard: DoP exit volume still zero after format restore")
                        }
                    }
                }
                // Release hog mode BEFORE restoring the volume
                // (v0.4.4): until v0.4.3 the volume was written
                // back while hog was still held and the physical
                // format restore was still settling, and the
                // device came back at maximum in PCM. The
                // device is zeroed and muted at this point, so
                // releasing hog cannot blast (v0.4.12).
                if dopHogHeld {
                    // Return discarded: setDeviceHogMode
                    // read-back-verifies and logs the owner;
                    // the device is zeroed/muted here, so a
                    // failed release cannot blast, and the
                    // restore below still verifies volume.
                    _ = setDeviceHogMode(dopDeviceID, owner: -1)
                    dopHogHeld = false
                    lilinLog("safety guard: DoP exit hog released with device volume zero/muted")
                }
                lastTeardownVolumeVerified =
                    restoreDoPDeviceVolume()
                // Ledger verdict (stage 2): .sleep keeps
                // the obligation for the wake PCM build /
                // next DoP entry; .normal clears it only
                // when rate, format and volume all verified.
                if minimalForSleep {
                    if let ledger = loadBaseline(dopDeviceUID) {
                        lilinLog("baseline: obligation retained across sleep for uid=\(dopDeviceUID): rate=\(ledger.rate)Hz format=\(ledger.format.map { describeFormat($0) } ?? "unknown") pcmVolume=\(String(describing: ledger.pcmVolume))")
                    }
                } else if loadBaseline(dopDeviceUID) != nil {
                    if rateRestoreOK && formatRestoreOK
                        && lastTeardownVolumeVerified == true {
                        clearBaseline(
                            dopDeviceUID,
                            reason: "normal teardown restored rate/format/volume with read-back verification")
                    } else {
                        lilinLog("baseline: WARNING obligation kept after normal teardown (rateOK=\(rateRestoreOK) formatOK=\(formatRestoreOK) volumeVerified=\(String(describing: lastTeardownVolumeVerified))) for uid=\(dopDeviceUID)")
                    }
                }
                if minimalForSleep {
                    lilinLog("sleep minimal descent: device \(dopDeviceID) volume restored, hog released; rate/format left as-is for sleep")
                } else {
                    lilinLog("DoP: device \(dopDeviceID) restored (rate \(dopPriorRate)Hz, hog released)")
                }
            }
            dopActive = false
            dopHogHeld = false
            dopCarrierRate = 0
            dopDeviceID = 0
            dopDeviceUID = ""
            dopPriorRate = 0
            dopPriorVolumes = []
            dopPriorVirtualMainVolume = nil
            dopPriorMute = nil
            dopIdleOnly = false
            dopStreamID = 0
            dopPriorPhysicalFormat = nil
            dopPeakIn = 0
            dopFirstCallbackLogged = false
        }
        // Return the system default to the DoP device
        // before the transition guard restores the parked
        // bystanders' volume (v0.4.79). During DoP the
        // default is parked on the built-in speakers
        // (hog mode) and the guard holds them at volume
        // zero; the old staircase restored the default
        // implicitly, because the PCM leg on the way
        // down re-synced it to the selected device
        // (startTapPCM). Stage 4's direct DoP -> Off
        // has no PCM leg, so without this the guard end
        // un-silenced the speakers while they were still
        // the default and the system mix leaked from
        // them after Lilin-off / quit, even though the
        // selected output was the DAC. The device volume
        // is already restored and read-back-verified (or
        // left muted) above, so moving the default onto
        // it cannot blast. Internal restarts
        // (fromTransition) skip this: the following start
        // re-syncs the default itself, and an extra
        // migration would only churn it. The sleep
        // flavor skips it too: minimal descent touches
        // nothing beyond IO stop / tap destroy / volume
        // restore / hog release, and the wake PCM build
        // re-syncs the default before any sound.
        if exitedDoPDeviceID != 0 && !fromTransition
            && !minimalForSleep {
            lilinLog("DoP exit: returning system default output to device \(exitedDoPDeviceID) before transition guard ends")
            _ = setSystemDefaultOutputDevice(exitedDoPDeviceID)
        }
        if needsGuard && !fromTransition {
            if forQuit {
                // Hold the guard (and the process) briefly while
                // the OS default settles back onto the released
                // device, then end it synchronously (v0.4.18).
                lilinLog("transition guard: holding 0.8s on quit for the OS default output to settle")
                Thread.sleep(forTimeInterval: 0.8)
                endTransitionGuardNow()
            } else {
                scheduleEndTransitionGuard()
            }
        }
        if hadPipeline {
            // Stage 1 post-condition check, log-only. If
            // the transition guard is still holding the
            // bystanders (restart, or the 0.5 s settle
            // window after Lilin-off / sleep descent),
            // endTransitionGuardNow re-checks once the
            // bystanders are restored; the core check
            // still runs now so a held hog / live unit is
            // recorded at the teardown itself.
            assertOff(context: "stop teardownFlavor=\(teardownFlavor) fromTransition=\(fromTransition) forQuit=\(forQuit)")
            if guardActive {
                assertOffPendingGuardEnd = true
            }
        }
        onStateChange?(makeStateSnapshot())
    }

    // Called from the input unit's IO thread: pull frames and push to the ring.
    fileprivate func pullInput(_ ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                               _ inTimeStamp: UnsafePointer<AudioTimeStamp>,
                               _ inBusNumber: UInt32, _ inNumberFrames: UInt32,
                               _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let unit = inputUnit, let ring = ring,
              let inputScratch = inputScratch,
              let inputInterleaved = inputInterleaved,
              let inputBufferList = inputBufferList else { return noErr }
        let frames = min(Int(inNumberFrames), scratchFrames)
        var flags = ioActionFlags.pointee
        let numBuffers = inputNonInterleaved ? 2 : 1
        let ablPtr = inputBufferList.bindMemory(to: AudioBufferList.self, capacity: 1)
        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        abl.count = numBuffers
        if inputNonInterleaved {
            abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: inputScratch)
            abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: inputScratch.advanced(by: scratchFrames))
        } else {
            abl[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: inputScratch)
        }
        inputCallbackCount += 1
        let st = AudioUnitRender(unit, &flags, inTimeStamp, inBusNumber, UInt32(frames), ablPtr)
        if st != noErr {
            renderErrorCount += 1
            if renderErrorCount <= 3 || renderErrorCount % 500 == 0 {
                lilinLog("AudioUnitRender error x\(renderErrorCount): OSStatus \(st) (callback #\(inputCallbackCount), frames \(frames))")
            }
            return st
        }
        if inputCallbackCount <= 3 {
            lilinLog("input callback #\(inputCallbackCount): rendered \(frames) frames OK")
        }
        totalInFrames += frames
        if inputNonInterleaved {
            let ch0 = inputScratch
            let ch1 = inputScratch.advanced(by: scratchFrames)
            for i in 0..<frames {
                inputInterleaved[i * 2] = ch0[i]
                inputInterleaved[i * 2 + 1] = ch1[i]
            }
            ring.write(inputInterleaved, frames: frames)
        } else {
            ring.write(inputScratch, frames: frames)
        }
        return noErr
    }

    // Called from the output unit's IO thread: pump the DSP in 128-frame
    // blocks from the input ring into the output ring, then fill from there.
    fileprivate func pushOutput(_ ioData: UnsafeMutablePointer<AudioBufferList>,
                                _ inNumberFrames: UInt32) -> OSStatus {
        if dopActive {
            return pushOutputDoP(ioData, inNumberFrames)
        }
        // Cap at the scratch capacity (the DoP and input paths
        // already cap): a larger request must not read or write
        // past the allocation. Any remainder of the AU buffer
        // beyond the cap is zeroed in the fill below.
        let frames = min(Int(inNumberFrames), scratchFrames)
        guard let ring = ring, let outRing = outRing, let scratch = scratch,
              let dsp = dsp, let dspIn = dspIn, let dspOut = dspOut else {
            silence(ioData); return noErr
        }
        while outRing.available < frames && ring.available >= LilinDSP.blockFrames {
            if ring.read(into: dspIn, frames: LilinDSP.blockFrames) < LilinDSP.blockFrames { break }
            dsp.processBlock(input: dspIn, output: dspOut)
            outRing.write(dspOut, frames: LilinDSP.blockFrames)
        }
        let got = outRing.read(into: scratch, frames: frames)
        totalOutFrames += got
        heartbeatCount += 1
        // Heartbeat thinned 10x (v0.4.64, judgement
        // item 6): steady-state diagnostics only, and
        // each line is file I/O queued from the IO
        // thread. Underrun/render-error logs keep their
        // own (rarer) cadence.
        if heartbeatCount % 5000 == 0 {
            lilinLog("heartbeat: in=\(totalInFrames) out=\(totalOutFrames) ring=\(ring.available) outRing=\(outRing.available) dspBlocks=\(dsp.processedBlocks) inCallbacks=\(inputCallbackCount) renderErrors=\(renderErrorCount)")
        }
        if got < frames {
            // Zero the remainder (underrun)
            for i in (got * 2)..<(frames * 2) { scratch[i] = 0 }
            underrunCount += 1
            if underrunCount <= 3 || underrunCount % 500 == 0 {
                lilinLog("output underrun x\(underrunCount) (got \(got)/\(frames) frames)")
            }
        }
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        if abl.count >= 2 {
            guard let lData = abl[0].mData, let rData = abl[1].mData,
                  abl[0].mDataByteSize >= UInt32(frames * 4),
                  abl[1].mDataByteSize >= UInt32(frames * 4) else {
                silence(ioData); return noErr
            }
            let l = lData.assumingMemoryBound(to: Float.self)
            let r = rData.assumingMemoryBound(to: Float.self)
            for i in 0..<frames { l[i] = scratch[i * 2]; r[i] = scratch[i * 2 + 1] }
            // Zero any part of the requested slice past the cap.
            let capacity = min(Int(inNumberFrames),
                               Int(abl[0].mDataByteSize) / 4,
                               Int(abl[1].mDataByteSize) / 4)
            for i in frames..<capacity { l[i] = 0; r[i] = 0 }
        } else if abl.count == 1 {
            guard let data = abl[0].mData,
                  abl[0].mDataByteSize >= UInt32(frames * 8) else {
                silence(ioData); return noErr
            }
            let d = data.assumingMemoryBound(to: Float.self)
            for i in 0..<(frames * 2) { d[i] = scratch[i] }
            let capacity = min(Int(inNumberFrames) * 2,
                               Int(abl[0].mDataByteSize) / 4)
            for i in (frames * 2)..<capacity { d[i] = 0 }
        }
        return noErr
    }

    // DoP output callback (carrier rate): pump 128-frame input
    // blocks (88.2 kHz) through the modulator into DoP blocks
    // (256 / 512 / 1024 frames for DSD64 / 128 / 256), fill from
    // the DoP ring, and fill any shortfall with
    // DSD idle frames (never zeros — zeros would break the marker
    // pattern and drop DSD lock with a click).
    fileprivate func pushOutputDoP(_ ioData: UnsafeMutablePointer<AudioBufferList>,
                                   _ inNumberFrames: UInt32) -> OSStatus {
        let frames = min(Int(inNumberFrames), dopScratchFrames)
        guard let ring = ring, let dopRing = dopRing, let dsp = dsp,
              let dspIn = dspIn, let dopScratch = dopScratch else {
            silence(ioData); return noErr
        }
        if !dopIdleOnly {
            while dopRing.available < frames && ring.available >= LilinDSP.blockFrames {
                if ring.read(into: dspIn, frames: LilinDSP.blockFrames) < LilinDSP.blockFrames { break }
                for i in 0..<(LilinDSP.blockFrames * 2) {
                    let a = abs(dspIn[i])
                    if a > dopPeakIn { dopPeakIn = a }
                }
                let produced = dsp.processDoPBlock(input: dspIn, output: dopScratch)
                if produced > 0 {
                    dopRing.write(dopScratch, frames: produced)
                }
            }
        }
        var got = dopIdleOnly ? 0 : dopRing.read(into: dopScratch, frames: frames)
        if got < frames {
            // Idle fill, marker phase synced to the last frame that
            // will actually be played in this callback (or the
            // previous one when the ring was empty).
            let lastPlayed = got > 0 ? dopScratch[(got - 1) * 2] : dopLastFrame
            dsp.dopSyncMarkerAfter(lastFrame: lastPlayed)
            dsp.dopIdle(output: dopScratch.advanced(by: got * 2),
                        frames: frames - got)
            if !dopIdleOnly {
                underrunCount += 1
                if underrunCount <= 3 || underrunCount % 500 == 0 {
                    lilinLog("DoP output underrun x\(underrunCount) (got \(got)/\(frames) frames, idle-filled)")
                }
            }
            got = frames
        }
        if frames > 0 {
            dopLastFrame = dopScratch[(frames - 1) * 2]
        }
        totalOutFrames += frames
        heartbeatCount += 1
        // Thinned 10x like the PCM heartbeat (v0.4.64);
        // dopPeakIn therefore now peaks over the longer
        // window between heartbeat lines.
        if heartbeatCount % 10000 == 0 {
            lilinLog("DoP heartbeat: in=\(totalInFrames) out=\(totalOutFrames) ring=\(ring.available) dopRing=\(dopRing.available) dspBlocks=\(dsp.processedBlocks) inCallbacks=\(inputCallbackCount) renderErrors=\(renderErrorCount) underruns=\(underrunCount) peakIn=\(dopPeakIn) agcGain=\(lilin_mac_agc_gain())")
            dopPeakIn = 0
        }
        // Fill the AUHAL buffers in the client format. Normal case
        // (v0.4.1): s32 integer, samples are already frame<<8 and
        // reach the wire untouched. Float fill only on the
        // no-integer-physical-format fallback path.
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        if !dopFirstCallbackLogged {
            dopFirstCallbackLogged = true
            var sizes: [String] = []
            for buffer: AudioBuffer in abl {
                sizes.append("\(buffer.mNumberChannels)ch/\(buffer.mDataByteSize)B")
            }
            let sizesText: String = sizes.joined(separator: ", ")
            let firstFramesText: String = String(
                format: "%08x %08x %08x %08x",
                UInt32(bitPattern: dopScratch[0]),
                UInt32(bitPattern: dopScratch[1]),
                UInt32(bitPattern: dopScratch[2]),
                UInt32(bitPattern: dopScratch[3]))
            lilinLog("DoP first render callback: frames=\(frames) buffers=\(abl.count) [\(sizesText)] float=\(dopFloatFormat) nonInterleaved=\(dopNonInterleaved) firstFrames=\(firstFramesText)")
        }
        if dopNonInterleaved && abl.count >= 2 {
            guard let lData = abl[0].mData, let rData = abl[1].mData,
                  abl[0].mDataByteSize >= UInt32(frames * 4),
                  abl[1].mDataByteSize >= UInt32(frames * 4) else {
                silence(ioData); return noErr
            }
            for ch in 0..<2 {
                let data = ch == 0 ? lData : rData
                if dopFloatFormat {
                    let d = data.assumingMemoryBound(to: Float.self)
                    for i in 0..<frames {
                        d[i] = Float(dopScratch[i * 2 + ch]) / 2147483648.0
                    }
                } else {
                    let d = data.assumingMemoryBound(to: Int32.self)
                    for i in 0..<frames { d[i] = dopScratch[i * 2 + ch] }
                }
            }
        } else if abl.count >= 1 {
            guard let data = abl[0].mData,
                  abl[0].mDataByteSize >= UInt32(frames * 8) else {
                silence(ioData); return noErr
            }
            if dopFloatFormat {
                let d = data.assumingMemoryBound(to: Float.self)
                for i in 0..<(frames * 2) {
                    d[i] = Float(dopScratch[i]) / 2147483648.0
                }
            } else {
                let d = data.assumingMemoryBound(to: Int32.self)
                for i in 0..<(frames * 2) { d[i] = dopScratch[i] }
            }
        }
        // Cap remainder (v0.4.69): frames is capped at the
        // scratch capacity above, so a request beyond the cap
        // (practically unreachable: the maximum frame size is
        // 4096) would leave the rest of the AU buffer holding
        // stale frames from a previous callback. PCM zeroes
        // its remainder (v0.4.62); DoP must not zero, since
        // zeros break the marker pattern and drop DSD lock,
        // so fill with idle frames instead, marker phase
        // synced to the last frame played above and continuing
        // across chunks. Generated in scratch-sized chunks
        // reusing dopScratch, free now that the main fill has
        // been copied out.
        let requested = Int(inNumberFrames)
        if requested > frames && frames > 0 {
            var capacity = frames
            if dopNonInterleaved && abl.count >= 2 {
                capacity = min(requested,
                               Int(abl[0].mDataByteSize) / 4,
                               Int(abl[1].mDataByteSize) / 4)
            } else if abl.count >= 1 {
                capacity = min(requested,
                               Int(abl[0].mDataByteSize) / 8)
            }
            if capacity > frames {
                dopCapFillCount += 1
                if dopCapFillCount <= 3 || dopCapFillCount % 500 == 0 {
                    lilinLog("DoP cap remainder x\(dopCapFillCount): requested \(requested) frames, idle-filled \(frames)..<\(capacity)")
                }
                dsp.dopSyncMarkerAfter(lastFrame: dopLastFrame)
                var done = frames
                while done < capacity {
                    let chunk = min(capacity - done, dopScratchFrames)
                    dsp.dopIdle(output: dopScratch, frames: chunk)
                    if dopNonInterleaved && abl.count >= 2 {
                        if let lData = abl[0].mData,
                           let rData = abl[1].mData {
                            for ch in 0..<2 {
                                let data = ch == 0 ? lData : rData
                                if dopFloatFormat {
                                    let d = data.assumingMemoryBound(to: Float.self)
                                    for i in 0..<chunk {
                                        d[done + i] = Float(dopScratch[i * 2 + ch]) / 2147483648.0
                                    }
                                } else {
                                    let d = data.assumingMemoryBound(to: Int32.self)
                                    for i in 0..<chunk {
                                        d[done + i] = dopScratch[i * 2 + ch]
                                    }
                                }
                            }
                        }
                    } else if abl.count >= 1 {
                        if let data = abl[0].mData {
                            if dopFloatFormat {
                                let d = data.assumingMemoryBound(to: Float.self)
                                for i in 0..<(chunk * 2) {
                                    d[done * 2 + i] = Float(dopScratch[i]) / 2147483648.0
                                }
                            } else {
                                let d = data.assumingMemoryBound(to: Int32.self)
                                for i in 0..<(chunk * 2) {
                                    d[done * 2 + i] = dopScratch[i]
                                }
                            }
                        }
                    }
                    dopLastFrame = dopScratch[(chunk - 1) * 2]
                    done += chunk
                }
                totalOutFrames += capacity - frames
            }
        }
        return noErr
    }

    private func silence(_ ioData: UnsafeMutablePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        for b in abl { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
    }
}

// takeUnretainedValue pairs with the passUnretained
// registrations in startPipeline: safe only under the
// lifetime invariant documented at deinit/cleanup
// (engine released solely after stop() has stopped and
// disposed both units, so no callback outlives it).
private let inputRenderCallback: AURenderCallback = { refCon, flags, ts, bus, frames, _ in
    let engine = Unmanaged<PassthroughEngine>.fromOpaque(refCon).takeUnretainedValue()
    return engine.pullInput(flags, ts, bus, frames, nil)
}

private let outputRenderCallback: AURenderCallback = { refCon, _, _, _, frames, ioData in
    let engine = Unmanaged<PassthroughEngine>.fromOpaque(refCon).takeUnretainedValue()
    guard let ioData = ioData else { return noErr }
    return engine.pushOutput(ioData, frames)
}
