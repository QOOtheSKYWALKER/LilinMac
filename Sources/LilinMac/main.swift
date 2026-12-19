// LilinMac — Lilin DSP for all system audio on macOS.
// Core Audio Process Tap captures the system output mix (this app's own
// audio excluded, original mix muted while tapped) -> Lilin DSP core
// (5-stage ΔΣ, current engine) -> physical output, either as PCM or
// as DoP (DSD64/128/256 over PCM, hog-mode bit-perfect; v0.4.0,
// DSD rate selection v0.4.9).
// (The legacy BlackHole route was removed in v0.3.0.)
import AppKit
import CoreAudio
import AudioToolbox
import IOKit
import IOKit.pwr_mgt

// IOKit system-power message types (v0.4.71, third-party
// review item 2). The kIOMessage... names in IOMessage.h are
// C macros (iokit_common_msg(...)), which Swift does not
// import, so the values are spelled out here. They are the
// stable wire values from IOMessage.h:
//   kIOMessageCanSystemSleep    0xe0000270
//   kIOMessageSystemWillSleep   0xe0000280
//   kIOMessageSystemWillNotSleep 0xe0000290
//   kIOMessageSystemHasPoweredOn 0xe0000300
//   kIOMessageSystemWillPowerOn 0xe0000320
private let ioMessageCanSystemSleep: UInt32 = 0xe0000270
private let ioMessageSystemWillSleep: UInt32 = 0xe0000280
private let ioMessageSystemWillNotSleep: UInt32 = 0xe0000290
private let ioMessageSystemHasPoweredOn: UInt32 = 0xe0000300
private let ioMessageSystemWillPowerOn: UInt32 = 0xe0000320

// MARK: - CoreAudio device helpers

struct AudioDeviceInfo {
    let id: AudioDeviceID
    let name: String
    let uid: String
    let inputChannels: Int
    let outputChannels: Int
    let sampleRate: Double
    // Only used to avoid picking a leftover virtual device as the
    // default physical output; there is no BlackHole route anymore.
    var isBlackHole: Bool { uid.contains("BlackHole") || name.contains("BlackHole") }
    // Our own private tap aggregate is visible to this process only; it is
    // not a real output and must not be offered in the output menu.
    var isTapAggregate: Bool { uid.hasPrefix("com.qoo.lilinmac.tapagg") || name == "LilinTapAggregate" }
}

func getDeviceProperty<T>(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector, _ out: inout T) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0 /* main element (was kAudioObjectPropertyElementMain; literal 0 is SDK-version-proof) */)
    var size = UInt32(MemoryLayout<T>.size)
    return withUnsafeMutablePointer(to: &out) { AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0) == noErr }
}

func deviceString(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0 /* main element (was kAudioObjectPropertyElementMain; literal 0 is SDK-version-proof) */)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return "" }
    var cf: CFString = "" as CFString
    let ok = withUnsafeMutablePointer(to: &cf) { AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0) == noErr }
    return ok ? (cf as String) : ""
}

func channelCount(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: 0 /* main element (was kAudioObjectPropertyElementMain; literal 0 is SDK-version-proof) */)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let buf = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
    defer { buf.deallocate() }
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, buf) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(buf.assumingMemoryBound(to: AudioBufferList.self))
    var total = 0
    for b in list { total += Int(b.mNumberChannels) }
    return total
}

func allAudioDevices() -> [AudioDeviceInfo] {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0 /* main element (was kAudioObjectPropertyElementMain; literal 0 is SDK-version-proof) */)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var ids = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.map { id in
        var rate: Float64 = 0
        _ = getDeviceProperty(id, kAudioDevicePropertyNominalSampleRate, &rate)
        return AudioDeviceInfo(
            id: id,
            name: deviceString(id, kAudioObjectPropertyName),
            uid: deviceString(id, kAudioDevicePropertyDeviceUID),
            inputChannels: channelCount(id, scope: kAudioObjectPropertyScopeInput),
            outputChannels: channelCount(id, scope: kAudioObjectPropertyScopeOutput),
            sampleRate: rate)
    }
}

func defaultOutputDeviceID() -> AudioDeviceID {
    var id = AudioDeviceID(0)
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0 /* main element (was kAudioObjectPropertyElementMain; literal 0 is SDK-version-proof) */)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
    return id
}

// Make the given device the system default output (v0.4.16).
// Until v0.4.15 picking an output in Lilin's menu only changed
// Lilin's own selection; the macOS default output (the speaker
// mark in Audio MIDI Setup, the target of the volume keys) stayed
// wherever it was. The PCM output unit is a DefaultOutput unit,
// which follows the system default, so a mismatch between the
// two could leave the processed audio going to a device the user
// was not listening to (or whose volume the keys could not
// reach) while the menu showed the selected device — heard as
// "switched device in Lilin, sometimes no sound". Selecting a
// device in Lilin now also sets the system default to it, so
// Lilin, Audio MIDI Setup, and the volume keys all agree.
// Returns true when the read-back default matches the request.
// Callers discard the result (`_ = ...`, v0.4.64 judgement
// item 4): the verification is the read-back poll inside this
// function (logged with the OSStatus), and every caller either
// re-reads the default / selected device right after (start,
// menu rebuild, default-output listener) or proceeds with an
// explicitly selected device, so a failed write surfaces as a
// wrong-route log/menu state, never as an unverified volume.
func setSystemDefaultOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
    if defaultOutputDeviceID() == deviceID {
        lilinLog("system default output already device \(deviceID); no write")
        return true
    }
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var value = deviceID
    let st = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                        UInt32(MemoryLayout<AudioDeviceID>.size), &value)
    var readBack = defaultOutputDeviceID()
    for _ in 0..<50 {
        if readBack == deviceID { break }
        Thread.sleep(forTimeInterval: 0.01) // up to ~0.5 s total
        readBack = defaultOutputDeviceID()
    }
    lilinLog("set system default output to device \(deviceID): OSStatus \(st), read-back \(readBack)")
    return st == noErr && readBack == deviceID
}

// Detach HAL notifications from the main run loop (v0.4.72,
// third-party review item 3). By default the HAL attaches its
// system notification handlers to the process's main run loop.
// That is a poor fit here: before sleep and on quit the main
// thread blocks in done.wait() while the engine queue performs
// the synchronous staircase descent (hog release, rate/format
// restore, volume restore), so any HAL work that needs the
// main run loop to turn would stall behind that wait -- the
// main thread waiting for the engine queue, the engine queue
// waiting for a notification only main can deliver. No such
// stall has been observed (sleep descent and quit complete
// every time), so this closes a structural hazard, not a
// known bug. Setting kAudioHardwarePropertyRunLoop to NULL
// makes the HAL create and manage its own notification
// thread, as it did before macOS 10.6.
//
// Listener delivery does not change: every property listener
// in this app is a block listener registered with an explicit
// dispatch queue -- system-default-output, volume-key/mute
// and volume-display watchers on main (AppDelegate), PCM
// volume/rate and DoP device-alive listeners on the engine
// queue (PassthroughEngine) -- and those queues, not the HAL
// run loop, decide where each block runs. This only moves
// the HAL's own internal notification handling off main.
//
// Called first in applicationDidFinishLaunching, before any
// device enumeration, listener registration or pipeline
// start. Failure is not fatal: log it and continue with the
// previous main-run-loop behavior.
func configureHALNotificationThread() {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyRunLoop,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    // The property value is a CFRunLoopRef; NULL asks the HAL
    // to use its own notification thread. Pass a nil raw
    // pointer (same pointer-sized NULL bytes) rather than a
    // CFRunLoop? variable, whose address Swift warns about
    // because the optional may contain an object reference.
    var nullRunLoop: UnsafeMutableRawPointer? = nil
    let st = AudioObjectSetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
        UInt32(MemoryLayout<UnsafeMutableRawPointer?>.size),
        &nullRunLoop)
    if st == noErr {
        lilinLog("hal: kAudioHardwarePropertyRunLoop set to NULL (HAL notifications on its own thread): OSStatus \(st)")
    } else {
        lilinLog("hal: WARNING failed to set kAudioHardwarePropertyRunLoop to NULL: OSStatus \(st); HAL notifications stay on the main run loop")
    }
}

// Selectable nominal sample rates of a device, ascending, de-duplicated.
// The property returns AudioValueRanges; discrete rates have
// mMinimum == mMaximum. A continuous range contributes its endpoints.
func availableSampleRates(_ device: AudioDeviceID) -> [Double] {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyAvailableNominalSampleRates, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    let count = Int(size) / MemoryLayout<AudioValueRange>.size
    var ranges = [AudioValueRange](repeating: AudioValueRange(mMinimum: 0, mMaximum: 0), count: count)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &ranges) == noErr else { return [] }
    var rates: [Double] = []
    for r in ranges {
        if r.mMinimum > 0 { rates.append(r.mMinimum) }
        if r.mMaximum > 0 && r.mMaximum != r.mMinimum { rates.append(r.mMaximum) }
    }
    return Array(Set(rates)).sorted()
}

// Write a physical device's nominal sample rate. Called ONLY on an
// explicit user action: picking a rate in the menu's per-device
// submenu (v0.3.3), or entering/leaving DoP mode (v0.4.0, which sets
// carrier rate and later restores the prior rate). Never on device
// selection alone (that was the v0.3.0 bug). Device rate changes are
// asynchronous, so poll the read-back briefly (v0.4.0: this also
// fixes the status sometimes showing the stale rate after a change).
// ok is true when the read-back rate matches the request;
// osStatus is the write's status, propagated numerically so
// start failures can key on OSStatus 35 (see StartError).
func setDeviceNominalSampleRate(_ device: AudioDeviceID, _ rate: Double)
    -> (ok: Bool, osStatus: OSStatus) {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var value = Float64(rate)
    let st = AudioObjectSetPropertyData(device, &address, 0, nil,
                                        UInt32(MemoryLayout<Float64>.size), &value)
    var readBack: Float64 = 0
    for _ in 0..<50 {
        _ = getDeviceProperty(device, kAudioDevicePropertyNominalSampleRate, &readBack)
        if abs(readBack - rate) < 1.0 { break }
        Thread.sleep(forTimeInterval: 0.01) // up to ~0.5 s total
    }
    lilinLog("set device \(device) nominal rate to \(Int(rate))Hz: OSStatus \(st), read-back \(readBack)Hz")
    return (ok: st == noErr && abs(readBack - rate) < 1.0, osStatus: st)
}

// MARK: - DoP device helpers (hog mode / volume / stream format)

// Hog mode: exclusive access to the output device, required for
// bit-perfect DoP delivery (no other client may mix into the stream).
// Returns the pid currently holding hog mode, or -1 when free.
func deviceHogOwner(_ device: AudioDeviceID) -> pid_t {
    var owner: pid_t = -1
    _ = getDeviceProperty(device, kAudioDevicePropertyHogMode, &owner)
    return owner
}

func setDeviceHogMode(_ device: AudioDeviceID, owner: pid_t)
    -> (ok: Bool, osStatus: OSStatus) {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyHogMode, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var value = owner
    let st = AudioObjectSetPropertyData(device, &address, 0, nil,
                                        UInt32(MemoryLayout<pid_t>.size), &value)
    let readBack = deviceHogOwner(device)
    lilinLog("hog mode device \(device) owner=\(owner): OSStatus \(st), read-back owner=\(readBack)")
    return (ok: st == noErr && readBack == owner, osStatus: st)
}

// Output volume scalars (master element 0, channels 1/2) and mute,
// so DoP mode can pin unity gain and restore afterwards. Elements
// the device does not expose are simply absent from the result.
func deviceOutputVolumes(_ device: AudioDeviceID) -> [(element: UInt32, volume: Float32)] {
    var result: [(UInt32, Float32)] = []
    for element: UInt32 in [0, 1, 2] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
        var size = UInt32(MemoryLayout<Float32>.size)
        var volume: Float32 = 0
        if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume) == noErr {
            result.append((element, volume))
        }
    }
    return result
}

@discardableResult
func setDeviceOutputVolume(_ device: AudioDeviceID, element: UInt32, volume: Float32,
                           logSuccess: Bool = true) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
    var value = volume
    let st = AudioObjectSetPropertyData(device, &address, 0, nil,
                                        UInt32(MemoryLayout<Float32>.size), &value)
    // Slider drags write continuously (v0.4.66): successes
    // are not logged there, failures always are. Safety
    // paths keep the default full logging.
    if logSuccess || st != noErr {
        lilinLog("set device \(device) output volume element \(element) to \(volume): OSStatus \(st)")
    }
    return st == noErr
}

// Virtual main volume ('vmvc', what the system volume slider
// controls). Some devices expose volume only through this
// property, not per-element scalars (v0.4.4: captured/restored
// alongside the per-element values so DoP exit cannot leave the
// device at maximum just because the element list was empty).
// Literal selector keeps this SDK-version-proof.
let virtualMainVolumeSelector = AudioObjectPropertySelector(0x766D7663) // 'vmvc'

func deviceVirtualMainVolume(_ device: AudioDeviceID) -> Float32? {
    var address = AudioObjectPropertyAddress(mSelector: virtualMainVolumeSelector, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var size = UInt32(MemoryLayout<Float32>.size)
    var volume: Float32 = 0
    let st = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume)
    return st == noErr ? volume : nil
}

@discardableResult
func setDeviceVirtualMainVolume(_ device: AudioDeviceID, volume: Float32,
                                logSuccess: Bool = true) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: virtualMainVolumeSelector, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var value = volume
    let st = AudioObjectSetPropertyData(device, &address, 0, nil,
                                        UInt32(MemoryLayout<Float32>.size), &value)
    if logSuccess || st != noErr {
        lilinLog("set device \(device) virtual main volume to \(volume): OSStatus \(st)")
    }
    return st == noErr
}

func deviceOutputMute(_ device: AudioDeviceID) -> Bool? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var size = UInt32(MemoryLayout<UInt32>.size)
    var muted: UInt32 = 0
    let st = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &muted)
    return st == noErr ? muted != 0 : nil
}

@discardableResult
func setDeviceOutputMute(_ device: AudioDeviceID, muted: Bool) -> Bool {
    if deviceOutputMute(device) == muted { return true }
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var value: UInt32 = muted ? 1 : 0
    let st = AudioObjectSetPropertyData(device, &address, 0, nil,
                                        UInt32(MemoryLayout<UInt32>.size), &value)
    if st == noErr {
        lilinLog("set device \(device) output mute=\(muted): OSStatus \(st)")
    } else {
        lilinLog("set device \(device) output mute=\(muted) FAILED: OSStatus \(st)")
    }
    return st == noErr
}

// The device's current output VIRTUAL stream format. Note this is
// NOT the physical format: for USB DACs the virtual format is
// usually float32 even when the wire format is integer, and the HAL
// converts float -> physical integer behind the scenes. That
// conversion is not guaranteed bit-perfect (scaling/dither), which
// is why DoP mode additionally sets an integer PHYSICAL format
// (below) so the virtual format becomes integer too and no
// conversion intervenes at all. (v0.4.0 matched only this virtual
// f32 format; the DAC locked onto DoP but the sound was wrong.)
func deviceOutputStreamFormat(_ device: AudioDeviceID) -> AudioStreamBasicDescription? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamFormat, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var asbd = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    let st = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &asbd)
    lilinLog("device \(device) output stream format: rate=\(asbd.mSampleRate) ch=\(asbd.mChannelsPerFrame) flags=\(asbd.mFormatFlags) bits=\(asbd.mBitsPerChannel) bytesPerFrame=\(asbd.mBytesPerFrame): OSStatus \(st)")
    return st == noErr ? asbd : nil
}

// MARK: - DoP integer physical format (v0.4.1)
//
// Bit-perfect DoP on macOS needs BOTH the physical and the virtual
// stream format to be integer ("integer mode", as in Audirvana /
// HQPlayer). With a float virtual format the HAL converts float ->
// physical integer itself; that conversion is not guaranteed to
// reproduce the DoP frame bit-for-bit (the marker byte survives,
// so the DAC still shows DSD lock, but the DSD bits below it can
// be mangled). Setting an integer physical format makes the
// virtual format integer as well, and the AUHAL client format is
// then matched to it, so samples reach the wire untouched.

func describeFormat(_ f: AudioStreamBasicDescription) -> String {
    var kind: String = "?"
    if (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0 {
        kind = "f"
    } else if (f.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 {
        kind = "s"
    }
    var inter: String = "interleaved"
    if (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 {
        inter = "non-interleaved"
    }
    return "\(Int(f.mSampleRate))Hz \(kind)\(f.mBitsPerChannel) ch=\(f.mChannelsPerFrame) \(inter) flags=\(f.mFormatFlags) bytesPerFrame=\(f.mBytesPerFrame)"
}

// First output stream of a device (the one DoP plays through).
// quiet suppresses the success log line for menu-rebuild queries
// (v0.4.11 bit-depth item), which run on every menu open.
func deviceFirstOutputStream(_ device: AudioDeviceID,
                             quiet: Bool = false) -> AudioObjectID? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                             mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var size: UInt32 = 0
    var st = AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size)
    guard st == noErr, size >= UInt32(MemoryLayout<AudioObjectID>.size) else {
        lilinLog("DoP: device \(device) output streams query failed: OSStatus \(st) size=\(size)")
        return nil
    }
    var streams = [AudioObjectID](repeating: 0,
                                   count: Int(size) / MemoryLayout<AudioObjectID>.size)
    st = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &streams)
    guard st == noErr, let first = streams.first else {
        lilinLog("DoP: device \(device) output streams read failed: OSStatus \(st)")
        return nil
    }
    if !quiet { lilinLog("DoP: device \(device) output streams=\(streams)") }
    return first
}

func streamPhysicalFormat(_ stream: AudioObjectID, quiet: Bool = false) -> AudioStreamBasicDescription? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyPhysicalFormat,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var asbd = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    let st = AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &asbd)
    if !quiet { lilinLog("DoP: stream \(stream) physical format: \(describeFormat(asbd)): OSStatus \(st)") }
    return st == noErr ? asbd : nil
}

// Choose and set an integer physical format at the carrier rate.
// Prefers s32 interleaved stereo; accepts s24-in-32 / s24 packed.
// Returns the format actually set (read back), or nil if the
// device offers no integer physical format at this rate (caller
// then falls back to the float path with a warning in the log).
func setIntegerPhysicalFormat(stream: AudioObjectID,
                              carrierRate: Double) -> AudioStreamBasicDescription? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyAvailablePhysicalFormats,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var size: UInt32 = 0
    var st = AudioObjectGetPropertyDataSize(stream, &address, 0, nil, &size)
    guard st == noErr, size > 0 else {
        lilinLog("DoP: stream \(stream) available physical formats query failed: OSStatus \(st) size=\(size)")
        return nil
    }
    let count = Int(size) / MemoryLayout<AudioStreamRangedDescription>.size
    var ranged = [AudioStreamRangedDescription](
        repeating: AudioStreamRangedDescription(), count: count)
    st = AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &ranged)
    guard st == noErr else {
        lilinLog("DoP: stream \(stream) available physical formats read failed: OSStatus \(st)")
        return nil
    }
    for r in ranged {
        lilinLog("DoP: available physical format: \(describeFormat(r.mFormat)) rateRange=\(Int(r.mSampleRateRange.mMinimum))-\(Int(r.mSampleRateRange.mMaximum))")
    }
    // Written with explicit types and plain loops (v0.4.2): the
    // chained map/filter/first(where:) version made swiftc give up
    // type-checking ("unable to type-check this expression in
    // reasonable time") on the user's Mac.
    var candidates: [AudioStreamBasicDescription] = []
    for r: AudioStreamRangedDescription in ranged {
        let f: AudioStreamBasicDescription = r.mFormat
        let isLinearPCM: Bool = f.mFormatID == kAudioFormatLinearPCM
        let isSignedInteger: Bool =
            (f.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isFloat: Bool =
            (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isStereo: Bool = f.mChannelsPerFrame == 2
        let bitsOK: Bool =
            f.mBitsPerChannel == 32 || f.mBitsPerChannel == 24
        if isLinearPCM && isSignedInteger && !isFloat && isStereo && bitsOK {
            candidates.append(f)
        }
    }
    // Prefer 32-bit interleaved, then 32-bit, then anything integer.
    var chosen: AudioStreamBasicDescription? = nil
    for f: AudioStreamBasicDescription in candidates {
        let isInterleaved: Bool =
            (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        if chosen == nil && f.mBitsPerChannel == 32 && isInterleaved {
            chosen = f
        }
    }
    if chosen == nil {
        for f: AudioStreamBasicDescription in candidates {
            if chosen == nil && f.mBitsPerChannel == 32 {
                chosen = f
            }
        }
    }
    if chosen == nil && !candidates.isEmpty {
        chosen = candidates[0]
    }
    guard var fmt: AudioStreamBasicDescription = chosen else {
        lilinLog("DoP: WARNING no integer physical format offered by stream \(stream); float path is not bit-perfect")
        return nil
    }
    fmt.mSampleRate = carrierRate
    lilinLog("DoP: setting physical format: \(describeFormat(fmt))")
    return setStreamPhysicalFormat(stream: stream, format: fmt)
}

func setStreamPhysicalFormat(stream: AudioObjectID,
                             format: AudioStreamBasicDescription)
    -> AudioStreamBasicDescription? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyPhysicalFormat,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var fmt = format
    let st = AudioObjectSetPropertyData(stream, &address, 0, nil,
                                        UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
                                        &fmt)
    lilinLog("DoP: set stream \(stream) physical format (\(describeFormat(format))): OSStatus \(st)")
    guard st == noErr else { return nil }
    // Physical format changes are asynchronous; poll the read-back.
    for _ in 0..<50 {
        let back: AudioStreamBasicDescription? =
            streamPhysicalFormat(stream, quiet: true)
        if let backFmt: AudioStreamBasicDescription = back {
            let rateOK: Bool =
                abs(backFmt.mSampleRate - format.mSampleRate) < 1.0
            let bitsOK: Bool =
                backFmt.mBitsPerChannel == format.mBitsPerChannel
            let backFloat: AudioFormatFlags =
                backFmt.mFormatFlags & kAudioFormatFlagIsFloat
            let wantFloat: AudioFormatFlags =
                format.mFormatFlags & kAudioFormatFlagIsFloat
            if rateOK && bitsOK && backFloat == wantFloat {
                return backFmt
            }
        }
        Thread.sleep(forTimeInterval: 0.01)
    }
    lilinLog("DoP: WARNING physical format read-back did not settle to \(describeFormat(format))")
    return streamPhysicalFormat(stream)
}

// MARK: - Bit depth （量子化ビット） selection (v0.4.11)
//
// The menu shows the selected output device's current physical
// bit depth with a submenu of the depths the device offers, so
// bit depth can be checked/changed next to the sample rate
// without opening Audio MIDI Setup. "Bit depth" here is the
// physical format's mBitsPerChannel (what Audio MIDI Setup
// shows, e.g. "2ch 32bit 整数"); the virtual format follows the
// physical one. In DoP mode the format is managed by DoP
// (integer mode) and selection is disabled; the pre-DoP physical
// format — including a user-selected bit depth — is captured on
// DoP entry and restored on exit (dopPriorPhysicalFormat).

// Available physical formats of a stream, as ranged descriptions.
func streamAvailablePhysicalFormats(_ stream: AudioObjectID)
    -> [AudioStreamRangedDescription] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioStreamPropertyAvailablePhysicalFormats,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var size: UInt32 = 0
    var st = AudioObjectGetPropertyDataSize(stream, &address, 0, nil, &size)
    guard st == noErr, size > 0 else {
        lilinLog("bit depth: stream \(stream) available physical formats query failed: OSStatus \(st) size=\(size)")
        return []
    }
    let count = Int(size) / MemoryLayout<AudioStreamRangedDescription>.size
    var ranged = [AudioStreamRangedDescription](
        repeating: AudioStreamRangedDescription(), count: count)
    st = AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &ranged)
    guard st == noErr else {
        lilinLog("bit depth: stream \(stream) available physical formats read failed: OSStatus \(st)")
        return []
    }
    return ranged
}

// Current physical bit depth of a device's first output stream
// (0 when unknown) and the bit depths selectable at the device's
// current nominal rate, ascending, de-duplicated.
func deviceOutputBitDepths(_ device: AudioDeviceID)
    -> (current: Int, options: [Int]) {
    guard let stream = deviceFirstOutputStream(device, quiet: true) else {
        return (0, [])
    }
    var current = 0
    if let fmt = streamPhysicalFormat(stream, quiet: true) {
        current = Int(fmt.mBitsPerChannel)
    }
    var rate: Float64 = 0
    _ = getDeviceProperty(device, kAudioDevicePropertyNominalSampleRate, &rate)
    var options: [Int] = []
    let ranged = streamAvailablePhysicalFormats(stream)
    for r: AudioStreamRangedDescription in ranged {
        let f: AudioStreamBasicDescription = r.mFormat
        let isLinearPCM: Bool = f.mFormatID == kAudioFormatLinearPCM
        let isStereo: Bool = f.mChannelsPerFrame == 2
        let bits: Int = Int(f.mBitsPerChannel)
        let rateOK: Bool = rate <= 0
            || (rate >= r.mSampleRateRange.mMinimum - 1.0
                && rate <= r.mSampleRateRange.mMaximum + 1.0)
        if isLinearPCM && isStereo && bits > 0 && rateOK
            && !options.contains(bits) {
            options.append(bits)
        }
    }
    options.sort()
    return (current, options)
}

// DSD rates a device can receive over DoP (v0.4.25): carrier
// rate present AND an integer physical format of at least
// 24 bits at that carrier (DoP packs 16 DSD bits + marker into
// a 24-bit frame). When the format query returns nothing, fall
// back to carrier-rate presence alone rather than hiding a
// device that may work.
func deviceSupportedDSDRates(_ device: AudioDeviceID) -> [Int] {
    let rates = availableSampleRates(device)
    var ranged: [AudioStreamRangedDescription] = []
    if let stream = deviceFirstOutputStream(device, quiet: true) {
        ranged = streamAvailablePhysicalFormats(stream)
    }
    var supported: [Int] = []
    for dsd in [64, 128, 256] {
        let carrier = dopCarrierRateHz(forDSDRate: dsd)
        var rateOK = false
        for r in rates {
            if abs(r - carrier) < 1.0 { rateOK = true }
        }
        if !rateOK { continue }
        if ranged.isEmpty {
            supported.append(dsd)
            continue
        }
        var formatOK = false
        for entry: AudioStreamRangedDescription in ranged {
            let f: AudioStreamBasicDescription = entry.mFormat
            let isLinearPCM: Bool = f.mFormatID == kAudioFormatLinearPCM
            let isStereo: Bool = f.mChannelsPerFrame == 2
            let isInteger: Bool =
                (f.mFormatFlags & kAudioFormatFlagIsFloat) == 0
            let bitsOK: Bool = Int(f.mBitsPerChannel) >= 24
            let rangeOK: Bool =
                carrier >= entry.mSampleRateRange.mMinimum - 1.0
                && carrier <= entry.mSampleRateRange.mMaximum + 1.0
            if isLinearPCM && isStereo && isInteger && bitsOK && rangeOK {
                formatOK = true
            }
        }
        if formatOK { supported.append(dsd) }
    }
    return supported
}

// Set a device's output physical bit depth at its current
// nominal rate. Called ONLY on explicit menu selection. Prefers
// a format of the same kind (float/integer) as the current
// physical format, then interleaved. The virtual format follows
// the physical one. Returns true when the read-back matches.
func setDeviceOutputBitDepth(_ device: AudioDeviceID, bits: Int) -> Bool {
    guard let stream = deviceFirstOutputStream(device) else {
        lilinLog("bit depth: WARNING no output stream on device \(device)")
        return false
    }
    var rate: Float64 = 0
    _ = getDeviceProperty(device, kAudioDevicePropertyNominalSampleRate, &rate)
    var currentIsFloat = false
    if let fmt = streamPhysicalFormat(stream, quiet: true) {
        currentIsFloat =
            (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0
    }
    var candidates: [AudioStreamBasicDescription] = []
    let ranged = streamAvailablePhysicalFormats(stream)
    for r: AudioStreamRangedDescription in ranged {
        let f: AudioStreamBasicDescription = r.mFormat
        let isLinearPCM: Bool = f.mFormatID == kAudioFormatLinearPCM
        let isStereo: Bool = f.mChannelsPerFrame == 2
        let bitsOK: Bool = Int(f.mBitsPerChannel) == bits
        let rateOK: Bool = rate <= 0
            || (rate >= r.mSampleRateRange.mMinimum - 1.0
                && rate <= r.mSampleRateRange.mMaximum + 1.0)
        if isLinearPCM && isStereo && bitsOK && rateOK {
            candidates.append(f)
        }
    }
    // Prefer same kind as current, then interleaved, then first.
    var chosen: AudioStreamBasicDescription? = nil
    for f: AudioStreamBasicDescription in candidates {
        let isFloat: Bool =
            (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isInterleaved: Bool =
            (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        if chosen == nil && isFloat == currentIsFloat && isInterleaved {
            chosen = f
        }
    }
    if chosen == nil {
        for f: AudioStreamBasicDescription in candidates {
            let isFloat: Bool =
                (f.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            if chosen == nil && isFloat == currentIsFloat {
                chosen = f
            }
        }
    }
    if chosen == nil && !candidates.isEmpty {
        chosen = candidates[0]
    }
    guard var fmt: AudioStreamBasicDescription = chosen else {
        lilinLog("bit depth: WARNING device \(device) offers no \(bits)bit physical format at \(Int(rate))Hz")
        return false
    }
    if rate > 0 { fmt.mSampleRate = rate }
    lilinLog("bit depth: setting device \(device) physical format: \(describeFormat(fmt))")
    guard let back = setStreamPhysicalFormat(stream: stream, format: fmt)
    else {
        lilinLog("bit depth: WARNING set failed for device \(device) \(bits)bit")
        return false
    }
    let ok: Bool = Int(back.mBitsPerChannel) == bits
    lilinLog("bit depth: device \(device) read-back \(describeFormat(back)) ok=\(ok)")
    return ok
}

// MARK: - Logging (~/Library/Logs/LilinMac.log)
//
// Log rotation (v0.4.15): the log used to grow without bound, which
// made copying/sending it wasteful. All file access is serialized on
// lilinLogQueue and runs asynchronously: lilinLog is also called
// from the audio IO threads (heartbeat, underrun, DSP sleep/wake),
// and those must never wait on file I/O. File log only
// (v0.4.64, judgement item 6): the former NSLog duplicate put
// device names/UIDs and volume values into the unified log as
// well; the file below is the single log destination. Line order is
// preserved by the serial queue; lilinLogFlush() drains it before
// quit so the final descent lines are not lost. The file size is
// checked on the first log call after launch (so an already-huge
// log shrinks on first launch of this
// version) and then every 500 lines. When the file exceeds
// lilinLogMaxBytes, it is rewritten keeping only the last
// lilinLogKeepLines lines, via a temp file + atomic replace, and a
// one-line rotation note is appended.

private let lilinLogQueue = DispatchQueue(label: "lilin.log")
private let lilinLogMaxBytes = 1000000
private let lilinLogKeepLines = 4000
private let lilinLogCheckEveryLines = 500
// Only touched on lilinLogQueue.
private var lilinLogLinesSinceCheck = 0
private var lilinLogCheckedAtStartup = false

func lilinLog(_ s: String) {
    let line = "[\(Date())] \(s)\n"
    lilinLogQueue.async {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("LilinMac.log")
        if let h = try? FileHandle(forWritingTo: url) {
            _ = try? h.seekToEnd()
            if let d = line.data(using: .utf8) { try? h.write(contentsOf: d) }
            try? h.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
        lilinLogLinesSinceCheck += 1
        if !lilinLogCheckedAtStartup || lilinLogLinesSinceCheck >= lilinLogCheckEveryLines {
            lilinLogCheckedAtStartup = true
            lilinLogLinesSinceCheck = 0
            lilinLogRotateIfNeeded(url: url)
        }
    }
}

// Wait until every queued log line has been written. Call only
// off the audio IO threads (quit path); never from lilinLogQueue
// itself.
func lilinLogFlush() {
    lilinLogQueue.sync {}
}

// Must be called on lilinLogQueue.
private func lilinLogRotateIfNeeded(url: URL) {
    let fm = FileManager.default
    guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return }
    guard let sizeNumber = attrs[.size] as? NSNumber else { return }
    let size = sizeNumber.intValue
    if size <= lilinLogMaxBytes { return }
    guard let data = try? Data(contentsOf: url) else { return }
    let text = String(decoding: data, as: UTF8.self)
    var lines = text.components(separatedBy: "\n")
    if let last = lines.last, last.isEmpty { lines.removeLast() }
    var kept: [String] = lines
    if lines.count > lilinLogKeepLines {
        kept = Array(lines.suffix(lilinLogKeepLines))
    }
    var body = kept.joined(separator: "\n")
    if !body.isEmpty { body += "\n" }
    // Fallback for pathologically long lines: if keeping the last
    // lilinLogKeepLines lines still exceeds the cap, keep only the
    // tail bytes, aligned to a line boundary.
    if body.utf8.count > lilinLogMaxBytes {
        let tailBytes = Array(body.utf8.suffix(lilinLogMaxBytes * 4 / 5))
        var tail = String(decoding: tailBytes, as: UTF8.self)
        if let nl = tail.firstIndex(of: "\n") {
            tail = String(tail[tail.index(after: nl)...])
        }
        body = tail
        kept = body.components(separatedBy: "\n")
        if let last = kept.last, last.isEmpty { kept.removeLast() }
    }
    let note = "[\(Date())] log rotated: kept last \(kept.count) lines (was \(size) bytes)\n"
    let newText = body + note
    let tmpURL = url.appendingPathExtension("tmp")
    do {
        try newText.write(to: tmpURL, atomically: false, encoding: .utf8)
        _ = try fm.replaceItemAt(url, withItemAt: tmpURL)
    } catch {
        try? fm.removeItem(at: tmpURL)
    }
}

// MARK: - Toggle switch (custom-drawn, v0.4.5)
//
// NSSwitch inside a menu custom view draws its ON state gray:
// the menu window is never the key/active window, so the control
// renders inactive, and contentTintColor does not reliably fix
// that. This minimal switch draws the OS accent color when ON
// (blue by default), a neutral gray when OFF, and a white knob.
// Click toggles immediately (redraw) and reports via onToggle;
// like the volume slider, clicking it does not close the menu.
// Slider cell with Lilin purple fill left of the knob
// (v0.4.32). NSSlider.trackFillColor did not take effect in
// the menu, so draw the bar directly.
final class PurpleSliderCell: NSSliderCell {
    // Muted display (v0.4.63): the fill turns gray while
    // muted, but the slider stays operable -- moving it
    // unmutes (see pcmVolumeChanged / dopVolumeChanged).
    var mutedDisplay = false
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let radius: CGFloat = rect.height / 2
        let trackPath = NSBezierPath(roundedRect: rect,
                                     xRadius: radius, yRadius: radius)
        NSColor.systemGray.withAlphaComponent(0.35).setFill()
        trackPath.fill()
        let range = maxValue - minValue
        if range > 0 {
            let fraction = CGFloat((doubleValue - minValue) / range)
            var fillRect = rect
            fillRect.size.width = rect.width * fraction
            if fillRect.size.width > 0 {
                NSGraphicsContext.saveGraphicsState()
                trackPath.addClip()
                if mutedDisplay {
                    NSColor.systemGray.withAlphaComponent(0.75)
                        .setFill()
                } else {
                    NSColor(red: 0.541, green: 0.486,
                            blue: 0.961, alpha: 1.0).setFill()
                }
                fillRect.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }
}

final class ToggleSwitchView: NSView {
    private var isOn: Bool
    private let isEnabled: Bool
    private let onToggle: (Bool) -> Void

    init(frame: NSRect, isOn: Bool, isEnabled: Bool,
         onToggle: @escaping (Bool) -> Void) {
        self.isOn = isOn
        self.isEnabled = isEnabled
        self.onToggle = onToggle
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        self.isOn = false
        self.isEnabled = false
        self.onToggle = { _ in }
        super.init(coder: coder)
    }

    override func draw(_ dirtyRect: NSRect) {
        let track: NSRect = NSRect(x: 0, y: 0,
                                   width: bounds.width,
                                   height: bounds.height)
        let radius: CGFloat = bounds.height / 2
        let trackPath = NSBezierPath(roundedRect: track,
                                     xRadius: radius, yRadius: radius)
        var trackColor: NSColor
        if isOn {
            // Lilin theme purple (v0.4.31), matching the
            // extension/app icon (#8a7cf5).
            trackColor = NSColor(red: 0.541, green: 0.486,
                                 blue: 0.961, alpha: 1.0)
        } else {
            trackColor = NSColor.systemGray.withAlphaComponent(0.35)
        }
        if !isEnabled {
            // v0.4.60: keep ON/OFF distinguishable while
            // locked: ON stays visibly purple, OFF pale gray.
            trackColor = trackColor.withAlphaComponent(isOn ? 0.55 : 0.25)
        }
        trackColor.setFill()
        trackPath.fill()
        // Knob: white circle, inset 2 pt, left when OFF, right
        // when ON.
        let knobSize: CGFloat = bounds.height - 4
        var knobX: CGFloat = 2
        if isOn {
            knobX = bounds.width - knobSize - 2
        }
        let knob: NSRect = NSRect(x: knobX, y: 2,
                                  width: knobSize, height: knobSize)
        var knobColor: NSColor = NSColor.white
        if !isEnabled {
            knobColor = NSColor.white.withAlphaComponent(0.6)
        }
        knobColor.setFill()
        NSBezierPath(ovalIn: knob).fill()
    }

    override func mouseDown(with event: NSEvent) {
        if !isEnabled { return }
        isOn = !isOn
        needsDisplay = true
        onToggle(isOn)
    }
}

// MARK: - Menu-bar icon (v0.4.9)
//
// Same beamed-sixteenth-notes glyph as the Chrome extension icon
// (extension-v7/public/icon.svg in the Lilin repository, not in
// this one; original geometry: thick stems,
// note heads touching the right edge of their stem), drawn as a
// template image: black glyph + alpha, isTemplate = true, so
// macOS tints it black in light mode and white in dark mode
// automatically (the user's fixed foreground spec). Stopped state
// uses the same glyph at reduced alpha.
func makeMenuBarWarningIcon() -> NSImage {
    let base = makeMenuBarIcon(dimmed: true)
    let size = NSSize(width: 22, height: 22)
    let image = NSImage(size: size, flipped: true) { _ in
        base.draw(in: NSRect(x: 0, y: 0, width: 22, height: 22))
        NSColor.black.setFill()
        // Exclamation badge bottom-right.
        NSBezierPath(rect: NSRect(x: 16.5, y: 12, width: 2.4, height: 6)).fill()
        NSBezierPath(ovalIn: NSRect(x: 16.5, y: 19, width: 2.4, height: 2.4)).fill()
        return true
    }
    image.isTemplate = true
    return image
}

func makeMenuBarIcon(dimmed: Bool) -> NSImage {
    let size = NSSize(width: 22, height: 22)
    let image = NSImage(size: size, flipped: true) { _ in
        let scale: CGFloat = 22.0 / 16.0
        let alpha: CGFloat = dimmed ? 0.35 : 1.0
        NSColor.black.withAlphaComponent(alpha).setFill()
        // Stems (16-unit grid, y-down in flipped drawing).
        let stems: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (5.98, 3.55, 1.12, 8.5),
            (12.48, 2.55, 1.12, 8.5),
        ]
        for stem in stems {
            let rect = NSRect(x: stem.0 * scale, y: stem.1 * scale,
                              width: stem.2 * scale, height: stem.3 * scale)
            NSBezierPath(rect: rect).fill()
        }
        // Beams.
        let beams: [[(CGFloat, CGFloat)]] = [
            [(5.98, 3.55), (13.60, 2.55), (13.60, 4.05), (5.98, 5.05)],
            [(5.98, 6.10), (13.60, 5.10), (13.60, 6.60), (5.98, 7.60)],
        ]
        for beam in beams {
            let path = NSBezierPath()
            path.move(to: NSPoint(x: beam[0].0 * scale, y: beam[0].1 * scale))
            for point in beam.dropFirst() {
                path.line(to: NSPoint(x: point.0 * scale, y: point.1 * scale))
            }
            path.close()
            path.fill()
        }
        // Note heads: rotated ellipses (parametric polygon, -16
        // degrees in y-down coordinates, as in icon.svg).
        let heads: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (5.185, 12.05, 1.95, 1.42),
            (11.685, 11.05, 1.95, 1.42),
        ]
        let theta: Double = -16.0 * Double.pi / 180.0
        let cosT: Double = cos(theta)
        let sinT: Double = sin(theta)
        for head in heads {
            let path = NSBezierPath()
            for i in 0..<48 {
                let t: Double = 2.0 * Double.pi * Double(i) / 48.0
                let ex: Double = Double(head.2) * cos(t)
                let ey: Double = Double(head.3) * sin(t)
                let px: Double = Double(head.0) + ex * cosT - ey * sinT
                let py: Double = Double(head.1) + ex * sinT + ey * cosT
                let point = NSPoint(x: CGFloat(px) * scale,
                                    y: CGFloat(py) * scale)
                if i == 0 { path.move(to: point) } else { path.line(to: point) }
            }
            path.close()
            path.fill()
        }
        return true
    }
    image.isTemplate = true
    return image
}

// MARK: - App (menu bar)

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var passthrough = PassthroughEngine()
    private var selectedOutputID: AudioDeviceID = 0
    private var lastError: String?
    private var needsRestart = false
    private var lastNotice: String?
    private var outputMode: OutputMode = .pcm
    // System-default-output listener (v0.4.16): kept alive for the
    // app's lifetime; the generation counter debounces bursts of
    // notifications (device plug/unplug fires several).
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var defaultOutputChangeGeneration = 0
    // Ignore default-output changes caused by our own transitions
    // (hog acquire/release, PCM re-sync) for a short window after
    // each start/stop (v0.4.24): reacting to them only caused
    // menu rebuild storms and, in the worst case, a follow-restart
    // onto the wrong device.
    private var suppressDefaultFollowUntil = Date.distantPast
    private var menuIsOpen = false
    // Three-layer state machine (v0.4.29, user design).
    //
    //   Layer.off : app running, Lilin off. Only device/rate/
    //               bit-depth selection (Audio MIDI-like).
    //   Layer.pcm : Lilin on, PCM output.
    //   Layer.dop : Lilin on, DoP output.
    //
    // All movement goes through transition(to:), which walks
    // one step at a time and never skips: off->pcm->dop up,
    // dop->pcm->off down. The current layer is persisted on
    // every transition (lilin.restoreLayer), so quit/launch
    // and Lilin off/on restore exactly the layer they left.
    // lastOnLayer remembers the upper layer for Lilin-on.
    enum Layer: Int {
        case off = 0
        case pcm = 1
        case dop = 2
    }
    private var layer: Layer = .off
    private var lastOnLayer: Layer = .pcm
    private var launchTargetLayer: Layer = .pcm
    private var layerBeforeSleep: Layer = .off
    private var preSleepDeviceUID: String?
    // IOKit system-power registration (v0.4.71, third-party
    // review item 2). NSWorkspace.willSleepNotification does
    // not hold sleep until its handler returns, so the
    // synchronous DoP -> PCM descent in that handler had no
    // completion guarantee: the sleep boundary could cut it
    // off with hog mode / tap state half-descended, which is
    // one candidate for the state CoreAudio then refuses to
    // reconnect from this process after wake (OSStatus 35).
    // IORegisterForSystemPower closes that hole: the system
    // waits for IOAllowPowerChange (up to a 30 s timeout)
    // before sleeping, so acknowledging only after the
    // descent finishes guarantees the descent completes.
    // The NSWorkspace observers stay: didWake still drives
    // the wake-reconnect sequence (unchanged), and the
    // willSleep observer is a fallback if IOKit registration
    // ever fails. prepareForSleep is idempotent per sleep
    // cycle, so whichever notification arrives first does
    // the descent and the other one just logs and, on the
    // IOKit side, acknowledges. Even if NSWorkspace fires
    // first and blocks the main run loop in the descent,
    // the IOKit acknowledgement cannot be sent until the
    // main run loop turns again, so sleep is still held
    // until the descent is done.
    private var powerRootPort: io_connect_t = 0
    private var powerNotificationPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    private var sleepDescentDone = false
    // Wake reconnect sequence (v0.4.56, user design): after
    // waking in the DoP layer, stay at PCM for 30 s (toggles
    // remain operable; operating one cancels the sequence),
    // then try DoP once. OSStatus 35 means this process can
    // no longer reconnect, so quietly relaunch the app and
    // wait another 30 s before the next attempt. At most 3
    // attempts in total; after that, the v0.4.54 warning UI.
    // Attempts and the pending flag persist across the
    // relaunch in UserDefaults.
    private var wakeReconnectTimer: Timer?
    private var wakeReconnectSecondsLeft = 0
    private var wakeReconnectAttempts = 0
    private var wakeReconnectDeviceUID: String?
    private var wakeReconnectMenuItem: NSMenuItem?
    private var autoRestartingForReconnect = false
    // Set by startTapPassthrough when any start in the last
    // call failed with OSStatus 35, even if the PCM fallback
    // then succeeded (v0.4.56): the DoP path of this process
    // is still poisoned in that case.
    private var lastStartErrorWas35 = false
    private var volumeKeyDeviceID: AudioDeviceID = 0
    private var volumeKeyListener: AudioObjectPropertyListenerBlock?
    private var volumeKeyOwnWrite = false
    private var volumeKeyLastScalar: Float32 = 0
    private var muteKeyListener: AudioObjectPropertyListenerBlock?
    // Termination signals (v0.4.70, third-party review item 1):
    // SIGTERM/SIGHUP/SIGINT used to kill the process without
    // applicationWillTerminate, so a DoP session ended that way
    // (kill from a terminal, logout force-quit, OS shutdown
    // request) left the DAC pinned at unity volume; the next
    // Lilin-less use of that DAC would blast at maximum. The
    // sources below route those signals into the normal quit
    // path, whose synchronous staircase descent restores the
    // device volume before exit. SIGKILL and crashes cannot
    // be caught; those still rely on the next-launch pending
    // volume restore. No LaunchAgent/KeepAlive: the app stays
    // a plain menu app the user starts and quits at will.
    private var terminationSignalSources: [DispatchSourceSignal] = []
    private var terminationSignalReceived = false
    // Volume/mute display watcher (v0.4.63): while not in
    // DoP, the selected device's volume/mute properties are
    // watched so external changes (volume keys, Audio MIDI
    // Setup) move the open menu's slider, readout, mute
    // item and slider color in place. In DoP the selected
    // device is pinned at unity under hog mode and the
    // parked-speaker watcher above covers the volume keys,
    // so this watcher is detached then. Updates are
    // in-place only: a full menu rebuild would destroy the
    // slider mid-drag.
    private var volumeDisplayDeviceID: AudioDeviceID = 0
    private var volumeDisplayListeners:
        [(AudioObjectPropertyAddress,
          AudioObjectPropertyListenerBlock)] = []
    // Coalesces bursts of display-watcher events (one
    // slider write fires up to five properties, v0.4.66)
    // into a single in-place refresh per run-loop turn.
    private var volumeDisplayRefreshPending = false
    // Live menu controls for in-place volume/mute display
    // updates (v0.4.63). Replaced on every populateMenu;
    // updating a stale (closed-menu) control is harmless.
    private var volumeSlider: NSSlider?
    private var volumeSliderCell: PurpleSliderCell?
    // Slider-drag guard (v0.4.67): a menu rebuild
    // (populateMenu) destroys and recreates the slider,
    // so any rebuild landing mid-drag -- the delayed
    // refresh after a start/rate change, a state-change
    // notification, a default-output change -- breaks
    // the drag. The continuous slider actions stamp
    // activity here; rebuildMenu defers while activity
    // is fresh and replays once it goes quiet. In-place
    // updates (volume/mute display) are unaffected.
    private var volumeSliderDragging = false
    private var volumeSliderDragGeneration = 0
    private var menuRebuildPendingAfterDrag = false
    private var muteMenuItem: NSMenuItem?
    private var statusLine2Item: NSMenuItem?
    private var statusLine2Base: String?
    private var transitionGeneration = 0
    private var transitionRetries = 0
    // Transition lock (v0.4.55): while a layer transition is in
    // progress -- including the 1 s PCM pause before DoP and
    // ascent retries -- both toggles are greyed out and ignore
    // clicks, so a second toggle cannot interleave with a
    // half-finished transition. Since v0.4.57 device/rate/
    // bit-depth picks and oversample changes are likewise
    // rejected at their entry points while the lock is held
    // (their menu display is unchanged).
    private var transitionInProgress = false
    // Engine queue (v0.4.57, multithreading phase 1): one
    // serial queue runs the layer staircase (stepUp/stepDown),
    // whose CoreAudio start/stop calls and deliberate sleeps
    // used to freeze the main thread -- menu unopenable, beach
    // ball -- for the whole transition. The sequence of
    // operations is unchanged, now serial on this queue
    // instead of on main, so the fail-silent ordering (zero,
    // read back, restore format, release hog, unmute only
    // after verification) is preserved as queue order.
    // Rules: engine -> main is async only, never sync (that
    // would deadlock against the sleep/quit waits); main ->
    // engine sync only before sleep and on quit, where the
    // descent must be finished before returning. UI state
    // (layer, lock, menu) is settled on main in
    // finishTransition after the staircase completes.
    private let engineQueue = DispatchQueue(label: "lilin.engine")
    // True while a staircase block executes on the engine
    // queue (main-thread flag; set before dispatch, cleared
    // in finishTransition).
    private var staircaseInFlight = false
    // Target of the transition holding the lock, including
    // the PCM pause / retry waits. Sleep and quit read this
    // so they remember where the user was heading, not the
    // not-yet-settled layer.
    private var transitionTarget: Layer?
    // Engine-queue copy of the layer, read/written only on
    // the engine queue: a synchronous descent queued behind
    // an in-flight staircase starts from wherever that
    // staircase landed, even though the main-thread layer
    // has not been settled yet. The DoP-fallback handler
    // re-syncs it through the queue.
    private var engineLayer: Layer = .off
    // DoP-device disconnect noticed mid-staircase, replayed
    // by finishTransition once the staircase settles.
    private var pendingDoPFallbackMessage: String?
    // Engine state snapshot for the menu (v0.4.59,
    // multithreading phase 3): menu construction and the
    // status icon read only this main-thread copy, never the
    // engine's live fields, so a rebuild during a staircase
    // cannot catch a half-finished transition and flicker.
    // Updated at settled points only: finishTransition
    // (snapshot captured on the engine queue at staircase
    // end), onStateChange notifications, after synchronous
    // main-thread restarts / mute, and the delayed refresh
    // after a start. Lightweight setters (exciter, AGC, DoP
    // volume, mute gain) keep writing the engine directly.
    private var engineSnapshot = EngineStateSnapshot(
        running: false, dopActive: false, dsdRate: 128,
        muted: false, safetyNotice: nil, outputDevice: nil,
        pipelineSampleRate: 0, sequence: 0)
    // Bumped when the wake-reconnect sequence is scheduled
    // or cleared, so a deferred attempt (below) cannot
    // outlive a user cancellation.
    private var wakeReconnectGeneration = 0

    // User settings (UserDefaults). Defaults match production:
    // oversample ×128, exciter 0.1, AGC standard.
    private let oversampleOptions = [64, 128, 256]
    private let oversampleLabels = ["×64（2.82 MHz）", "×128（5.64 MHz）", "×256（11.29 MHz）"]
    private let exciteOptions: [Float] = [0.0, 0.10, 0.20]
    // Labels renamed v0.4.11: 0.1 = 標準, 0.2 = 強 (values and
    // the persisted setting are unchanged).
    private let exciteLabels = ["オフ", "標準", "強"]
    private let agcLabels = ["オフ", "標準", "レベリング"] // mode 0/1/2
    private var oversample = 128
    private var excite: Float = 0.10
    private var agcMode = 1
    // DoP volume (v0.4.3), dB in -60..0. First-time default -20 dB
    // (DoP pins the device at unity volume under hog mode, which
    // is very loud); persisted and restored on DoP entry.
    private var dopVolumeDb: Double = -20
    private var dopVolumeLabel: NSTextField?
    // DSD rate: selected in the output device's submenu
    // (v0.4.25; selection was removed in v0.4.21 and restored
    // once the default-output churn behind it was fixed).
    // Carriers 176.4 / 352.8 / 705.6 kHz. The engine uses the
    // requested rate when the device supports its carrier,
    // otherwise the highest supported rate; dsdRate mirrors
    // the engine's effective choice for the status line.
    private let dsdRateOptions = [64, 128, 256]
    private var dsdRate = 128
    private var menuBarIconOn: NSImage?
    private var menuBarIconOff: NSImage?

    // Persist the selected output device by UID (v0.4.28) so
    // device choice survives quit/relaunch like the other
    // settings. Rates/bit depth live on the device itself.
    private func persistSelectedDevice() {
        for device in allAudioDevices() {
            if device.id == selectedOutputID {
                UserDefaults.standard.set(device.uid,
                                          forKey: "lilin.selectedOutputUID")
                return
            }
        }
    }

    private func loadSettings() {
        let d = UserDefaults.standard
        if d.object(forKey: "lilin.oversample") != nil {
            let v = d.integer(forKey: "lilin.oversample")
            if oversampleOptions.contains(v) { oversample = v }
        }
        if d.object(forKey: "lilin.excite") != nil {
            let v = Float(d.double(forKey: "lilin.excite"))
            // Snap to the nearest offered value.
            excite = exciteOptions.min(by: { abs($0 - v) < abs($1 - v) }) ?? 0.10
        }
        if d.object(forKey: "lilin.agcMode") != nil {
            let v = d.integer(forKey: "lilin.agcMode")
            if (0...2).contains(v) { agcMode = v }
        }
        if d.object(forKey: "lilin.outputMode") != nil {
            outputMode = OutputMode(rawValue: d.integer(forKey: "lilin.outputMode")) ?? .pcm
        }
        if d.object(forKey: "lilin.dsdRate") != nil {
            let v = d.integer(forKey: "lilin.dsdRate")
            if dsdRateOptions.contains(v) { dsdRate = v }
        }
        if d.object(forKey: "lilin.dopVolumeDb") != nil {
            var v = d.double(forKey: "lilin.dopVolumeDb")
            if v > 0 { v = 0 }
            if v < -60 { v = -60 }
            dopVolumeDb = v
        }
        if d.object(forKey: "lilin.restoreLayer") != nil {
            launchTargetLayer = Layer(
                rawValue: d.integer(forKey: "lilin.restoreLayer")) ?? .pcm
        } else if d.object(forKey: "lilin.wasRunning") != nil {
            // Migrate from the v0.4.27/28 keys.
            if d.bool(forKey: "lilin.wasRunning") {
                let mode = OutputMode(
                    rawValue: d.integer(forKey: "lilin.restoreOutputMode")) ?? .pcm
                launchTargetLayer = (mode == .dop) ? .dop : .pcm
            } else {
                launchTargetLayer = .off
            }
        }
        if d.object(forKey: "lilin.lastOnLayer") != nil {
            let v = Layer(rawValue: d.integer(forKey: "lilin.lastOnLayer")) ?? .pcm
            lastOnLayer = (v == .off) ? .pcm : v
        } else if launchTargetLayer != .off {
            lastOnLayer = launchTargetLayer
        }
        wakeReconnectAttempts = d.integer(
            forKey: "lilin.wakeReconnectAttempts")
        applySettingsToEngine()
        lilinLog("settings: oversample=×\(oversample) excite=\(excite) agcMode=\(agcMode) outputMode=\(outputMode) dsdRate=DSD\(dsdRate) dopVolumeDb=\(dopVolumeDb)")
    }

    private func applySettingsToEngine() {
        passthrough.setOversample(oversample)
        passthrough.setExcite(excite)
        passthrough.setAGCMode(agcMode)
        passthrough.setOutputMode(outputMode)
        passthrough.setDSDRate(dsdRate)
        passthrough.setDoPVolumeDb(dopVolumeDb)
    }

    // Engine callbacks (v0.4.57): onStateChange/onDoPFallback
    // can fire on the engine queue now, so hop to main
    // asynchronously before touching UI or main-thread state.
    // Never sync engine -> main (deadlock against the
    // sleep/quit waits). Also called after the engine is
    // replaced wholesale in startTapPassthrough, which
    // previously lost these callbacks.
    private func wireEngineCallbacks() {
        // Phase 2 (v0.4.58): the engine's property
        // listeners and safety timers share the staircase
        // queue. Set here so a wholesale-replaced engine
        // gets it before its first start, like the
        // callbacks below.
        passthrough.engineQueue = engineQueue
        // Identity guard (v0.4.59): after a wholesale engine
        // replacement, a late notification from the old
        // engine (e.g. its safety timer) must not apply its
        // snapshot over the new engine's state.
        let wiredEngine = passthrough
        passthrough.onStateChange = { [weak self, weak wiredEngine] snapshot in
            DispatchQueue.main.async {
                guard let self = self, let wiredEngine = wiredEngine,
                      wiredEngine === self.passthrough else { return }
                // Mid-staircase notifications (PCM stopped,
                // DoP not yet started, ...) are dropped: the
                // snapshot finishTransition applies at
                // staircase end is newer and complete, and
                // showing the intermediate state is exactly
                // the flicker phase 3 removes. The status
                // line shows the transition meanwhile.
                if self.staircaseInFlight { return }
                // A stale snapshot (e.g. queued by setMuted
                // before the slider handler captured a newer
                // one, v0.4.63) must not rebuild the menu:
                // that would destroy the volume slider
                // mid-drag for no state change.
                if self.applyEngineSnapshot(snapshot) {
                    self.rebuildMenu()
                }
            }
        }
        passthrough.onDoPFallback = { [weak self] message in
            DispatchQueue.main.async {
                self?.handleDoPFallback(message)
            }
        }
        passthrough.isStaircaseRunning = { [weak self] in
            self?.staircaseInFlight ?? false
        }
    }

    // Apply a captured snapshot if it is newer than the one
    // shown (v0.4.59). The sequence check drops snapshots
    // that were queued on main before a synchronous
    // sleep/quit descent settled newer state, and any left
    // over from a wholesale-replaced engine. Main only.
    @discardableResult
    private func applyEngineSnapshot(_ snapshot: EngineStateSnapshot)
        -> Bool {
        if snapshot.sequence <= engineSnapshot.sequence {
            return false
        }
        engineSnapshot = snapshot
        return true
    }

    // Capture a fresh snapshot on the engine queue and apply
    // it on main (v0.4.59), for the delayed refresh after a
    // start (rates settle asynchronously). Queued behind any
    // staircase, so the capture is settled state; if a
    // staircase has started by the time it reaches main, it
    // is dropped and finishTransition's snapshot wins.
    // Engine -> main is async only, as everywhere.
    private func refreshEngineSnapshot() {
        let engine = passthrough
        engineQueue.async { [weak self] in
            let snapshot = engine.makeStateSnapshot()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if self.staircaseInFlight { return }
                // Engine replaced since the refresh was
                // requested: its snapshot is stale even
                // though its sequence is newer (v0.4.59).
                if engine !== self.passthrough { return }
                self.applyEngineSnapshot(snapshot)
                self.rebuildMenu()
            }
        }
    }

    // DoP device disconnected: fall back to PCM. Main thread
    // only. Mid-staircase this is deferred (finishTransition
    // replays it once the staircase settles) so the restart
    // cannot interleave with the engine queue's sequence --
    // the order the old main-thread listener produced by
    // queueing behind the synchronous transition.
    private func handleDoPFallback(_ message: String) {
        if staircaseInFlight {
            pendingDoPFallbackMessage = message
            lilinLog("DoP fallback deferred until staircase settles: \(message)")
            return
        }
        lilinLog("DoP fallback: \(message)")
        // Cancel any pause/retry continuation still holding
        // the lock (staircase already settled, e.g. the 1 s
        // PCM pause before DoP): without the generation bump
        // it would re-ascend toward the disconnected device
        // after this fallback restarted PCM (v0.4.57).
        transitionGeneration += 1
        transitionInProgress = false
        transitionTarget = nil
        transitionRetries = 0
        outputMode = .pcm
        if layer == .dop { layer = .pcm }
        UserDefaults.standard.set(OutputMode.pcm.rawValue, forKey: "lilin.outputMode")
        passthrough.setOutputMode(.pcm)
        // No menu notice (v0.4.30): the DSD toggle state and
        // the DoP-unsupported note below say enough; the
        // reason stays in the log.
        // The selected device may be gone; fall back to the
        // system default output if needed.
        let devices = allAudioDevices()
        if !devices.contains(where: { $0.id == selectedOutputID && $0.outputChannels > 0 }) {
            let defOut = defaultOutputDeviceID()
            if let d = devices.first(where: { $0.id == defOut && !$0.isBlackHole }) {
                selectedOutputID = d.id
            } else if let d = devices.first(where: { $0.outputChannels > 0 && !$0.isBlackHole && !$0.isTapAggregate }) {
                selectedOutputID = d.id
            }
        }
        lastError = nil
        // Keep the engine queue's layer copy in step; this
        // block is queued ahead of any later staircase.
        let settledLayer = layer
        engineQueue.async { [weak self] in
            self?.engineLayer = settledLayer
        }
        startTapPassthrough()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before any HAL query, listener or pipeline start
        // (v0.4.72, review item 3).
        configureHALNotificationThread()
        registerTerminationSignalHandlers()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Note icon (template image: black in light mode, white in
        // dark mode, dimmed while stopped) instead of text (v0.4.9).
        menuBarIconOn = makeMenuBarIcon(dimmed: false)
        menuBarIconOff = makeMenuBarIcon(dimmed: true)
        statusItem.button?.image = menuBarIconOff
        statusItem.button?.title = ""
        statusItem.button?.toolTip = "Lilin"
        // One persistent menu, repopulated on every open
        // (menuNeedsUpdate) so device list / rates / checkmarks
        // reflect changes made outside the app (Audio MIDI Setup).
        // autoenablesItems off (v0.4.3): every item's isEnabled is
        // set explicitly below, and the DoP volume slider (custom
        // view, no action) must stay interactive.
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        wireEngineCallbacks()
        loadSettings()
        // Default output = system default output (skipping a leftover
        // virtual device, which would swallow the processed audio).
        let devices = allAudioDevices()
        lilinLog("launch: \(devices.count) audio devices")
        for d in devices {
            lilinLog("  device: \(d.name) uid=\(d.uid) id=\(d.id) in=\(d.inputChannels) out=\(d.outputChannels) rate=\(d.sampleRate)")
        }
        let defOut = defaultOutputDeviceID()
        let savedUID = UserDefaults.standard.string(
            forKey: "lilin.selectedOutputUID")
        if let uid = savedUID,
           let d = devices.first(where: { $0.uid == uid && $0.outputChannels > 0 }) {
            selectedOutputID = d.id
            lilinLog("launch: restored selected output \(d.name) (uid=\(uid))")
        } else if let d = devices.first(where: { $0.id == defOut && !$0.isBlackHole }) {
            selectedOutputID = d.id
        } else if let d = devices.first(where: { $0.outputChannels > 0 && !$0.isBlackHole && !$0.isTapAggregate }) {
            selectedOutputID = d.id
        }
        if launchTargetLayer != .off && selectedOutputID != 0 && selectedOutputID != defOut {
            // Default was a leftover virtual device; point the OS
            // at the real device Lilin is about to use (v0.4.16).
            _ = setSystemDefaultOutputDevice(selectedOutputID)
        }
        registerDefaultOutputListener()
        registerSleepWakeObservers()
        // Ascend to the layer remembered at quit (v0.4.29):
        // off stays off, dop walks off->pcm->dop.
        outputMode = .pcm
        passthrough.setOutputMode(.pcm)
        layer = .off
        rebuildMenu()
        // Auto-relaunch mid wake-reconnect sequence (v0.4.56):
        // come up at PCM and wait 30 s before the next DoP
        // attempt instead of ascending straight to DoP.
        let reconnectPending = UserDefaults.standard.bool(
            forKey: "lilin.wakeReconnectPending")
        if reconnectPending && wakeReconnectAttempts >= 3 {
            clearWakeReconnectState()
            needsRestart = true
            launchTargetLayer = .pcm
            lilinLog("launch: wake reconnect attempts exhausted; warning UI")
        } else if reconnectPending {
            wakeReconnectDeviceUID = UserDefaults.standard.string(
                forKey: "lilin.wakeReconnectDeviceUID")
            launchTargetLayer = .pcm
            lilinLog("launch: wake reconnect pending (attempt \(wakeReconnectAttempts + 1)/3 after 30s)")
        }
        lilinLog("launch: restoring layer \(launchTargetLayer)")
        // Async since v0.4.57: the staircase runs on the
        // engine queue. The reconnect countdown below is
        // scheduled regardless of the not-yet-settled layer
        // (launchTargetLayer is .pcm in that case, and the
        // attempt itself handles a failed PCM ascent).
        transition(to: launchTargetLayer)
        if reconnectPending && wakeReconnectAttempts < 3
            && layer != .dop {
            scheduleWakeReconnect()
        }
    }

    // Sleep/wake (v0.4.31): descend to PCM before sleep so no
    // hog mode is held across the sleep boundary, PCM keeps
    // running, and DoP is restored after wake. Since v0.4.56
    // the restore waits 30 s at PCM first (see the wake
    // reconnect sequence below) instead of attempting DoP
    // during device re-enumeration. Since v0.4.71 the descent
    // is additionally registered with IOKit system power
    // (registerSystemPowerNotifications) so sleep is held
    // until the descent completes; the NSWorkspace observer
    // below remains as fallback and for didWake.
    private func registerSleepWakeObservers() {
        registerSystemPowerNotifications()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification,
                           object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            lilinLog("sleep: willSleepNotification received (descentDone=\(self.sleepDescentDone))")
            self.prepareForSleep(source: "nsWorkspace")
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification,
                           object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.sleepDescentDone = false
            let target = self.layerBeforeSleep
            lilinLog("wake: ascending back to \(target)")
            if target == .dop && self.layer != .dop {
                // Fresh sequence unless one was paused by
                // sleeping during the countdown.
                let pending = UserDefaults.standard.bool(
                    forKey: "lilin.wakeReconnectPending")
                if !pending {
                    self.wakeReconnectAttempts = 0
                }
                self.wakeReconnectDeviceUID = self.preSleepDeviceUID
                self.scheduleWakeReconnect()
            } else if self.layer.rawValue < target.rawValue {
                // Token: sleeping again or a user operation
                // (cancelWakeReconnectByUser) bumps the
                // generation and cancels this ascent.
                self.wakeReconnectGeneration += 1
                let generation = self.wakeReconnectGeneration
                self.scheduleWakeAscent(to: target, delay: 5.0,
                                        retriesLeft: 30,
                                        generation: generation)
                self.suppressDefaultFollowUntil =
                    Date().addingTimeInterval(5.0)
            } else {
                self.suppressDefaultFollowUntil =
                    Date().addingTimeInterval(5.0)
            }
        }
    }

    // Pre-sleep descent (v0.4.31 body, extracted v0.4.71).
    // Idempotent per sleep cycle: the IOKit will-sleep
    // message and NSWorkspace.willSleepNotification both
    // land here, and only the first one runs the descent.
    // sleepDescentDone is reset on wake (didWake only; see
    // the has-powered-on case for why not there). Main
    // thread only.
    private func prepareForSleep(source: String) {
        if sleepDescentDone {
            lilinLog("sleep: descent already done for this sleep cycle (source=\(source)); skipping")
            return
        }
        sleepDescentDone = true
        // Invalidate any wake-attempt verdict still queued
        // on main (v0.4.57): if sleep intervenes between
        // the attempt staircase settling and its verdict,
        // the post-wake sequence owns the state, not the
        // stale verdict.
        wakeReconnectGeneration += 1
        if wakeReconnectTimer != nil {
            // Sleeping again during the countdown: keep
            // the sequence (pending flag + attempts) and
            // restart the 30 s wait after the next wake.
            layerBeforeSleep = .dop
            wakeReconnectTimer?.invalidate()
            wakeReconnectTimer = nil
            wakeReconnectSecondsLeft = 0
            lilinLog("sleep: wake reconnect countdown paused")
        } else if UserDefaults.standard.bool(
            forKey: "lilin.wakeReconnectPending") {
            // A wake-reconnect attempt is in flight (the
            // countdown timer already fired): either the
            // PCM leg before the DoP attempt, a deferred
            // attempt, or a verdict still queued. The
            // sequence's intent is DoP, so remember DoP
            // (v0.4.57); remembering the PCM leg's target
            // would strand the pending flag and attempt
            // count with no timer to resume them after
            // wake. The generation bump above drops the
            // in-flight verdict, and the synchronous
            // descent below settles at PCM; after wake
            // the pending sequence resumes with its
            // attempt count preserved.
            layerBeforeSleep = .dop
            lilinLog("sleep: wake reconnect attempt in flight; remembering DoP")
        } else {
            // Remember where an in-flight transition was
            // heading (v0.4.57), not the unsettled layer.
            layerBeforeSleep = transitionTarget ?? layer
        }
        preSleepDeviceUID = wakeReconnectDeviceUID
            ?? UserDefaults.standard.string(
                forKey: "lilin.selectedOutputUID")
        suppressDefaultFollowUntil = Date().addingTimeInterval(3600)
        lilinLog("sleep: descending from \(layerBeforeSleep) before sleep (source=\(source))")
        // Descend only to PCM (v0.4.35), matching the manual
        // flow that works: DoP off before sleep, PCM layer
        // stays running across sleep, DoP back on after
        // wake. Descending to off forced a cold pipeline
        // start during device re-enumeration, which blocks
        // and fails (OSStatus 35).
        // Synchronous (v0.4.57): queued behind any
        // in-flight staircase on the engine queue and
        // waited for, so hog/tap are never carried across
        // the sleep boundary half-descended. Descend-only:
        // a failed ascent that landed at off must not be
        // restarted into PCM just before sleeping; the
        // wake reconnect sequence handles it after wake.
        if layerBeforeSleep == .dop {
            transitionSynchronously(to: .pcm,
                                    descendOnly: true)
        } else if staircaseInFlight {
            // Heading for PCM/off: let that staircase
            // finish before sleeping; its completion
            // (layer settling, any ascent retry) runs on
            // main after wake.
            waitForStaircase()
        }
        UserDefaults.standard.set(layerBeforeSleep.rawValue,
                                  forKey: "lilin.restoreLayer")
    }

    // IOKit system-power registration (v0.4.71, third-party
    // review item 2). The callback is delivered on the main
    // run loop, same thread as the NSWorkspace observers.
    // The delegate is retained for the app's lifetime by the
    // top-level `let delegate`, so passUnretained is safe;
    // it is deregistered in applicationWillTerminate.
    private func registerSystemPowerNotifications() {
        var port: IONotificationPortRef? = nil
        var notifier: io_object_t = 0
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let rootPort = IORegisterForSystemPower(
            refcon, &port,
            { refcon, _, messageType, messageArgument in
                guard let refcon = refcon else { return }
                let delegate = Unmanaged<AppDelegate>
                    .fromOpaque(refcon).takeUnretainedValue()
                delegate.handleSystemPowerMessage(
                    messageType, argument: messageArgument)
            },
            &notifier)
        guard rootPort != 0, let port = port else {
            lilinLog("power: WARNING IORegisterForSystemPower failed (rootPort=\(rootPort)); pre-sleep descent has no completion guarantee, NSWorkspace fallback only")
            if rootPort != 0 {
                _ = IODeregisterForSystemPower(&notifier)
                _ = IOServiceClose(rootPort)
            }
            return
        }
        powerRootPort = rootPort
        powerNotificationPort = port
        powerNotifier = notifier
        let source = IONotificationPortGetRunLoopSource(port)
            .takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source,
                           .commonModes)
        lilinLog("power: IORegisterForSystemPower registered; sleep will be held until the pre-sleep descent is acknowledged")
    }

    // System-power messages (v0.4.71). CanSystemSleep and
    // SystemWillSleep must be acknowledged with
    // IOAllowPowerChange; the system waits up to 30 s for
    // the acknowledgement before sleeping anyway.
    private func handleSystemPowerMessage(
        _ messageType: UInt32,
        argument: UnsafeMutableRawPointer?) {
        switch messageType {
        case ioMessageCanSystemSleep:
            // Idle sleep is being considered and may still be
            // vetoed by another client, so do not descend
            // here: descending and then not sleeping would
            // strand the app at PCM with a wake sequence that
            // never fires. The descent runs on will-sleep,
            // which follows if sleep actually proceeds.
            lilinLog("power: kIOMessageCanSystemSleep; allowing (descent waits for will-sleep)")
            allowPowerChange(argument)
        case ioMessageSystemWillSleep:
            // Sleep is now non-abortable and held until we
            // acknowledge. Run the same synchronous descent
            // as the NSWorkspace path, then acknowledge, so
            // hog/tap/volume state is fully settled at PCM
            // before the sleep boundary (review item 2).
            let started = Date()
            lilinLog("power: kIOMessageSystemWillSleep received (descentDone=\(sleepDescentDone)); holding sleep for descent")
            prepareForSleep(source: "ioKit")
            let elapsed = Date().timeIntervalSince(started)
            lilinLog("power: pre-sleep descent finished in \(String(format: "%.2f", elapsed))s; acknowledging sleep")
            allowPowerChange(argument)
        case ioMessageSystemWillNotSleep:
            // An idle-sleep attempt was vetoed. Nothing was
            // descended (see can-sleep above), nothing to undo.
            lilinLog("power: kIOMessageSystemWillNotSleep; idle sleep vetoed, no descent was made")
        case ioMessageSystemWillPowerOn:
            lilinLog("power: kIOMessageSystemWillPowerOn")
        case ioMessageSystemHasPoweredOn:
            // Log only. sleepDescentDone is reset in didWake,
            // not here: a dark wake can deliver has-powered-on
            // without the wake-reconnect sequence starting,
            // and resetting here would let the next will-sleep
            // re-run prepareForSleep and overwrite
            // layerBeforeSleep (.dop) with the descended .pcm,
            // losing the DoP restore on the real wake.
            lilinLog("power: kIOMessageSystemHasPoweredOn")
        default:
            lilinLog("power: unhandled system-power message 0x\(String(messageType, radix: 16))")
        }
    }

    private func allowPowerChange(
        _ argument: UnsafeMutableRawPointer?) {
        let result = IOAllowPowerChange(
            powerRootPort, Int(bitPattern: argument))
        if result != 0 {
            lilinLog("power: WARNING IOAllowPowerChange returned \(result)")
        }
    }

    // Deregistration order per IORegisterForSystemPower
    // documentation: deregister, destroy the notification
    // port, then close the root power domain connection.
    private func deregisterSystemPowerNotifications() {
        if powerRootPort == 0 { return }
        _ = IODeregisterForSystemPower(&powerNotifier)
        if let port = powerNotificationPort {
            IONotificationPortDestroy(port)
            powerNotificationPort = nil
        }
        _ = IOServiceClose(powerRootPort)
        powerRootPort = 0
        powerNotifier = 0
    }

    // Post-wake ascent to a non-DoP layer, 5 s after wake.
    // If a staircase is still running then (e.g. the pre-sleep
    // one settling), transition() would silently drop the
    // request, so defer and re-check every second instead
    // (v0.4.57), bounded so a stuck staircase cannot keep
    // this alive forever. Main thread only.
    private func scheduleWakeAscent(to target: Layer,
                                    delay: Double,
                                    retriesLeft: Int,
                                    generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self,
                  generation == self.wakeReconnectGeneration
            else { return }
            if self.layer.rawValue >= target.rawValue { return }
            if let heading = self.transitionTarget,
               heading != target { return }
            if self.staircaseInFlight {
                if retriesLeft > 0 {
                    lilinLog("wake: staircase running; deferring ascent to \(target) 1s")
                    self.scheduleWakeAscent(
                        to: target, delay: 1.0,
                        retriesLeft: retriesLeft - 1,
                        generation: generation)
                } else {
                    lilinLog("wake: ascent to \(target) abandoned; staircase still running")
                }
                return
            }
            self.transition(to: target)
        }
    }

    // Wake reconnect sequence (v0.4.56). The 30 s wait lets
    // the device finish re-enumerating; the countdown shows
    // in the menu status, and the toggles stay operable --
    // operating one (or picking another output device)
    // cancels the sequence, because the user has taken over.
    private func scheduleWakeReconnect() {
        wakeReconnectGeneration += 1
        wakeReconnectTimer?.invalidate()
        wakeReconnectSecondsLeft = 30
        persistWakeReconnectState(pending: true)
        // Do not follow system-default changes during the
        // wait: re-enumeration churn must not move the
        // selection away from the pre-sleep device.
        suppressDefaultFollowUntil = Date().addingTimeInterval(35)
        lilinLog("wake reconnect: DoP attempt in 30s (attempt \(wakeReconnectAttempts + 1)/3)")
        // .common modes: a default-mode timer would pause
        // while the menu is open (event tracking), freezing
        // the countdown exactly when the user looks at it.
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.wakeReconnectSecondsLeft -= 1
            if self.wakeReconnectSecondsLeft <= 0 {
                self.wakeReconnectTimer?.invalidate()
                self.wakeReconnectTimer = nil
                self.attemptWakeReconnect()
            } else if self.menuIsOpen {
                // Update the countdown line in place; a full
                // menu rebuild every second would destroy
                // custom-view controls mid-use.
                self.wakeReconnectMenuItem?.title =
                    "\(self.wakeReconnectSecondsLeft)秒後に再接続します"
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        wakeReconnectTimer = timer
        rebuildMenu()
    }

    private func persistWakeReconnectState(pending: Bool) {
        let d = UserDefaults.standard
        d.set(pending, forKey: "lilin.wakeReconnectPending")
        d.set(wakeReconnectAttempts,
              forKey: "lilin.wakeReconnectAttempts")
        if let uid = wakeReconnectDeviceUID {
            d.set(uid, forKey: "lilin.wakeReconnectDeviceUID")
        }
    }

    private func clearWakeReconnectState() {
        wakeReconnectGeneration += 1
        wakeReconnectTimer?.invalidate()
        wakeReconnectTimer = nil
        wakeReconnectSecondsLeft = 0
        wakeReconnectAttempts = 0
        wakeReconnectDeviceUID = nil
        let d = UserDefaults.standard
        d.set(false, forKey: "lilin.wakeReconnectPending")
        d.set(0, forKey: "lilin.wakeReconnectAttempts")
        d.removeObject(forKey: "lilin.wakeReconnectDeviceUID")
    }

    // User took over during the countdown (toggle / device
    // pick): cancel the automatic sequence entirely.
    private func cancelWakeReconnectByUser() {
        // Also cancels a deferred post-wake ascent
        // (scheduleWakeAscent shares this generation), even
        // when no reconnect sequence is pending (v0.4.57).
        wakeReconnectGeneration += 1
        // Also cancel a deferred attempt (timer already
        // fired, staircase was running): the pending flag
        // covers the whole sequence.
        if wakeReconnectTimer == nil
            && !UserDefaults.standard.bool(
                forKey: "lilin.wakeReconnectPending") { return }
        lilinLog("wake reconnect: cancelled by user operation")
        clearWakeReconnectState()
        suppressDefaultFollowUntil = Date()
    }

    private func attemptWakeReconnect() {
        wakeReconnectSecondsLeft = 0
        if staircaseInFlight {
            // A staircase (e.g. an ascent retry from the PCM
            // launch) is still executing on the engine queue.
            // The old synchronous transition serialized this
            // attempt behind it on main; deferring by 1 s
            // (without counting an attempt) does the same.
            // The generation check keeps a user cancellation
            // during the deferral effective.
            let generation = wakeReconnectGeneration
            lilinLog("wake reconnect: staircase running; deferring attempt 1s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self,
                      generation == self.wakeReconnectGeneration
                else { return }
                self.attemptWakeReconnect()
            }
            return
        }
        if layer == .dop {
            clearWakeReconnectState()
            rebuildMenu()
            return
        }
        // Confirm the pre-sleep device is still there (by
        // UID; ids change on re-enumeration). If it is gone,
        // behave like a disconnect: stay at PCM, no attempt
        // counted, sequence over. The remembered selection
        // is not overwritten.
        if let uid = wakeReconnectDeviceUID {
            let devices = allAudioDevices()
            var alive: AudioDeviceInfo? = nil
            for device in devices {
                if device.uid == uid && device.outputChannels > 0 {
                    alive = device
                }
            }
            if let device = alive {
                selectedOutputID = device.id
            } else {
                lilinLog("wake reconnect: pre-sleep device not found; staying PCM")
                clearWakeReconnectState()
                lastOnLayer = .pcm
                suppressDefaultFollowUntil =
                    Date().addingTimeInterval(5.0)
                rebuildMenu()
                return
            }
        }
        wakeReconnectAttempts += 1
        persistWakeReconnectState(pending: true)
        lastStartErrorWas35 = false
        lilinLog("wake reconnect: attempting DoP (attempt \(wakeReconnectAttempts)/3)")
        // The staircase runs on the engine queue (v0.4.57);
        // the verdict in finishWakeReconnectAttempt runs on
        // main when it settles -- the same point where the
        // synchronous version evaluated it. The attempt count
        // is already persisted above, so a relaunch decided
        // there keeps the count across the restart.
        let generation = wakeReconnectGeneration
        if layer == .off {
            transition(to: .pcm) { [weak self] in
                guard let self = self,
                      generation == self.wakeReconnectGeneration
                else { return }
                if self.layer == .pcm {
                    self.transition(to: .dop) { [weak self] in
                        self?.finishWakeReconnectAttempt(
                            generation: generation)
                    }
                } else {
                    self.finishWakeReconnectAttempt(
                        generation: generation)
                }
            }
        } else {
            transition(to: .dop) { [weak self] in
                self?.finishWakeReconnectAttempt(
                    generation: generation)
            }
        }
    }

    // Verdict after a wake-reconnect DoP attempt (main
    // thread, layer settled): success, quiet relaunch on
    // OSStatus 35, warning UI after the final attempt, or
    // stay at PCM.
    private func finishWakeReconnectAttempt(generation: Int) {
        if generation != wakeReconnectGeneration {
            lilinLog("wake reconnect: verdict superseded (sleep/cancel); ignoring")
            return
        }
        suppressDefaultFollowUntil = Date().addingTimeInterval(5.0)
        if layer == .dop {
            lilinLog("wake reconnect: DoP restored")
            clearWakeReconnectState()
            needsRestart = false
            rebuildMenu()
            return
        }
        if lastStartErrorWas35 && wakeReconnectAttempts < 3 {
            // This process can no longer reconnect
            // (OSStatus 35); a fresh process can. Relaunch
            // quietly -- no dialog -- and the new instance
            // waits another 30 s before the next attempt.
            // PCM keeps playing until the descent on quit;
            // the output device does not change.
            lilinLog("wake reconnect: OSStatus 35; quietly relaunching for attempt \(wakeReconnectAttempts + 1)/3")
            autoRestartingForReconnect = true
            persistWakeReconnectState(pending: true)
            UserDefaults.standard.synchronize()
            // Not restartAction(): that ignores clicks during
            // a transition, and this verdict can run while an
            // ascent retry still holds the lock. The quit
            // path's synchronous descent cancels the retry.
            performRestart()
            return
        }
        if lastStartErrorWas35 {
            // Attempts exhausted: v0.4.54 warning UI. Reset
            // the persisted counter so the next sleep/wake
            // sequence starts fresh; needsRestart stays set
            // in this process until a start succeeds.
            lilinLog("wake reconnect: OSStatus 35 on final attempt; warning UI")
            clearWakeReconnectState()
            needsRestart = true
            lastOnLayer = .pcm
            rebuildMenu()
            return
        }
        lilinLog("wake reconnect: DoP attempt failed without OSStatus 35; staying PCM")
        clearWakeReconnectState()
        lastOnLayer = .pcm
        rebuildMenu()
    }

    // Walk the layer staircase one step at a time (v0.4.29),
    // on the engine queue since v0.4.57. The only entry point
    // for Lilin/DoP on/off, launch and quit; nothing else
    // starts or stops the pipeline for layer changes.
    // Main thread only. completion (if any) runs on main
    // after the layer is settled -- the same point where the
    // old synchronous transition returned, including when a
    // 1 s PCM pause or an ascent retry is still pending.
    private func transition(to target: Layer, forQuit: Bool = false,
                            completion: (() -> Void)? = nil) {
        if staircaseInFlight {
            // The transition lock already rejects user input;
            // this guards internal callers racing a staircase.
            lilinLog("layer: transition to \(target) ignored; staircase already running")
            return
        }
        transitionGeneration += 1
        // Captured for finishTransition: if a synchronous
        // sleep/quit descent supersedes this staircase
        // before its completion runs on main,
        // the generation has moved on and the stale finish
        // must not rewind the settled layer (v0.4.57).
        let generation = transitionGeneration
        if layer == target {
            transitionInProgress = false
            transitionTarget = nil
            finishTransition(to: target,
                             result: (layer: layer,
                                      pauseScheduled: false,
                                      snapshot: engineSnapshot),
                             generation: generation,
                             completion: completion)
            return
        }
        transitionInProgress = true
        transitionTarget = target
        rebuildMenu()
        staircaseInFlight = true
        engineQueue.async { [weak self] in
            guard let self = self else { return }
            let result = self.runStaircase(to: target,
                                           forQuit: forQuit,
                                           descendOnly: false)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.finishTransition(to: target, result: result,
                                      generation: generation,
                                      completion: completion)
            }
        }
    }

    // Synchronous variant for sleep/quit only (main thread):
    // queue the staircase behind any in-flight one and wait
    // for it, so the descent is finished before the system
    // sleeps / the process exits. The engine queue never
    // syncs back to main, so this wait cannot deadlock; the
    // brief freeze just before sleep/quit is harmless.
    // Pause/retry continuations are cancelled, never
    // scheduled, on this path.
    private func transitionSynchronously(to target: Layer,
                                         forQuit: Bool = false,
                                         descendOnly: Bool = false) {
        // The generation bump is what makes any earlier
        // staircase's queued finishTransition a no-op: this
        // synchronous path settles the layer, releases the
        // lock and replays a pending DoP fallback itself
        // (in its own finishTransition below), so the stale
        // one must do none of those again (v0.4.57).
        transitionGeneration += 1
        let generation = transitionGeneration
        transitionInProgress = true
        transitionTarget = target
        rebuildMenu()
        staircaseInFlight = true
        var result: (layer: Layer, pauseScheduled: Bool,
                     snapshot: EngineStateSnapshot) =
            (layer: layer, pauseScheduled: false,
             snapshot: engineSnapshot)
        let done = DispatchSemaphore(value: 0)
        engineQueue.async { [weak self] in
            if let self = self {
                result = self.runStaircase(to: target,
                                           forQuit: forQuit,
                                           descendOnly: descendOnly)
            }
            done.signal()
        }
        done.wait()
        finishTransition(to: target, result: result,
                         generation: generation,
                         completion: nil, allowContinuation: false)
    }

    // Wait for an in-flight staircase without starting a new
    // one (sleep while heading for PCM/off). Its completion
    // still runs on main afterwards -- after wake, in that
    // case -- settling the layer and scheduling any retry.
    private func waitForStaircase() {
        if !staircaseInFlight { return }
        let done = DispatchSemaphore(value: 0)
        engineQueue.async { done.signal() }
        done.wait()
    }

    // Engine queue only. Walks one step at a time and never
    // skips: off->pcm->dop up, dop->pcm->off down. The
    // straight-line order inside each step is the fail-silent
    // sequence; running it serially here preserves it.
    private func runStaircase(to target: Layer, forQuit: Bool,
                              descendOnly: Bool)
        -> (layer: Layer, pauseScheduled: Bool,
            snapshot: EngineStateSnapshot) {
        var current = engineLayer
        let startedFromOff = (current == .off)
        var pauseScheduled = false
        while !descendOnly && current.rawValue < target.rawValue {
            if startedFromOff && current == .pcm && target == .dop {
                // One breath (1 s) at the PCM layer before
                // attempting DoP, so the device and route
                // settle. finishTransition schedules the
                // continuation on main.
                pauseScheduled = true
                lilinLog("layer: pausing 1s at PCM before DoP attempt")
                break
            }
            let before = current
            current = stepUp(from: current)
            if current == before { break }
        }
        while current.rawValue > target.rawValue {
            let before = current
            current = stepDown(from: current, forQuit: forQuit)
            if current == before { break }
        }
        engineLayer = current
        // Capture the settled state here, on the engine
        // queue (v0.4.59); finishTransition applies it on
        // main before rebuilding the menu, so the menu never
        // reads the engine's live fields mid-transition.
        return (layer: current, pauseScheduled: pauseScheduled,
                snapshot: passthrough.makeStateSnapshot())
    }

    // Main thread: settle the layer, persist it, rebuild the
    // menu, and decide the PCM pause / ascent retry -- what
    // the old synchronous transition did after the staircase.
    // The lock stays held across the pause/retry waits.
    private func finishTransition(
        to target: Layer,
        result: (layer: Layer, pauseScheduled: Bool,
                 snapshot: EngineStateSnapshot),
        generation: Int,
        completion: (() -> Void)?,
        allowContinuation: Bool = true) {
        // Superseded while queued on main (v0.4.57): a
        // synchronous sleep/quit descent queued behind this
        // staircase on the engine queue has already settled
        // the layer, released the lock and replayed any
        // pending DoP fallback. This
        // stale finish must be a complete no-op -- not even
        // clearing staircaseInFlight, which a newer staircase
        // may own by now, nor consuming its pending fallback
        // or running the completion against settled state.
        if generation != transitionGeneration {
            lilinLog("layer: stale finish to \(target) ignored (generation \(generation) != \(transitionGeneration))")
            return
        }
        staircaseInFlight = false
        applyEngineSnapshot(result.snapshot)
        layer = result.layer
        if layer != .off { lastOnLayer = layer }
        let d = UserDefaults.standard
        d.set(layer.rawValue, forKey: "lilin.restoreLayer")
        d.set(lastOnLayer.rawValue, forKey: "lilin.lastOnLayer")
        lilinLog("layer: now \(layer) (target \(target))")
        rebuildMenu()
        // Retry ascent when the start failed (v0.4.32): right
        // after wake the USB device is still re-enumerating
        // and AudioOutputUnitStart blocks then fails
        // (OSStatus 35 observed). Retry a few times instead
        // of giving up; a user toggle bumps the generation
        // and cancels.
        if layer == target { transitionRetries = 0 }
        let retryScheduled: Bool = allowContinuation
            && !result.pauseScheduled && layer == .off
            && target != .off && transitionRetries < 4
        if allowContinuation && result.pauseScheduled {
            transitionGeneration += 1
            let generation = transitionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self else { return }
                if generation != self.transitionGeneration { return }
                if self.layer == .pcm {
                    self.transition(to: .dop)
                }
            }
        } else if retryScheduled {
            transitionRetries += 1
            transitionGeneration += 1
            let generation = transitionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                guard let self = self else { return }
                if generation != self.transitionGeneration { return }
                if self.layer.rawValue < target.rawValue {
                    lilinLog("layer: retrying ascent to \(target)")
                    self.transition(to: target)
                }
            }
        } else {
            transitionInProgress = false
            transitionTarget = nil
            rebuildMenu()
        }
        completion?()
        // A DoP disconnect noticed mid-staircase is handled
        // only now -- after the staircase and after any
        // completion that starts the next one.
        if !staircaseInFlight,
           let message = pendingDoPFallbackMessage {
            pendingDoPFallbackMessage = nil
            handleDoPFallback(message)
        }
    }

    // Engine queue only (called from runStaircase).
    private func stepUp(from current: Layer) -> Layer {
        switch current {
        case .off:
            outputMode = .pcm
            passthrough.setOutputMode(.pcm)
            lastError = nil
            startTapPassthrough()
            return passthrough.running ? .pcm : .off
        case .pcm:
            setOutputMode(.dop)
            if passthrough.running && outputMode == .dop {
                return .dop
            }
            return .pcm
        case .dop:
            return .dop
        }
    }

    // Engine queue only (called from runStaircase).
    private func stepDown(from current: Layer,
                          forQuit: Bool) -> Layer {
        switch current {
        case .dop:
            // PCM restart re-syncs the system default to the
            // selected device, so output never strands on the
            // parked speakers.
            setOutputMode(.pcm)
            return .pcm
        case .pcm:
            passthrough.stop(forQuit: forQuit)
            suppressDefaultFollowUntil = max(suppressDefaultFollowUntil,
                                             Date().addingTimeInterval(2.0))
            return .off
        case .off:
            return .off
        }
    }

    // Watch the system default output (v0.4.16) so changes made
    // outside Lilin — Audio MIDI Setup, System Settings, plugging
    // or unplugging a DAC — are reflected in Lilin's selection
    // instead of silently diverging from it. Lilin's own writes
    // (menu selection) also fire this; those already match
    // selectedOutputID and only refresh the menu.
    // Deliberately still on main in phase 2 (v0.4.58), unlike
    // the engine's listeners: the handler is selection/UI
    // state, and it must see own-transition changes while the
    // staircase is still running so the suppress window /
    // staircase check can ignore them. On the engine queue
    // the event would only be delivered after the staircase,
    // possibly past the suppress window, and Lilin could
    // follow its own parked default (e.g. the speakers after
    // turning off) as if the user had chosen it.
    private func registerDefaultOutputListener() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self else { return }
            self.defaultOutputChangeGeneration += 1
            let generation = self.defaultOutputChangeGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self = self else { return }
                if generation != self.defaultOutputChangeGeneration { return }
                self.systemDefaultOutputChanged()
            }
        }
        defaultOutputListener = block
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        let st = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address,
            DispatchQueue.main, block)
        lilinLog("system default output listener: OSStatus \(st)")
    }

    private func systemDefaultOutputChanged() {
        if Date() < suppressDefaultFollowUntil {
            lilinLog("system default output changed during own transition; ignoring")
            rebuildMenu()
            return
        }
        if staircaseInFlight {
            // Following the default here would restart the
            // pipeline on main, interleaving with the engine
            // queue's staircase (v0.4.57). The old synchronous
            // transition serialized this listener behind it,
            // and the suppress window then ignored it.
            lilinLog("system default output changed during staircase; ignoring")
            rebuildMenu()
            return
        }
        let newDefault = defaultOutputDeviceID()
        if newDefault == selectedOutputID {
            rebuildMenu()
            return
        }
        let devices = allAudioDevices()
        var target: AudioDeviceInfo? = nil
        for device in devices {
            if device.id == newDefault { target = device }
        }
        guard let target = target, target.outputChannels > 0,
              !target.isTapAggregate, !target.isBlackHole else {
            lilinLog("system default output changed to device \(newDefault) (not a usable output); keeping Lilin selection \(selectedOutputID)")
            rebuildMenu()
            return
        }
        if outputMode == .dop && engineSnapshot.running {
            // DoP holds its device exclusively (hog mode); yanking
            // the pipeline onto a device the OS just picked could
            // land on one without a DoP carrier. Keep playing and
            // let the user switch in Lilin if they want the new
            // device. No menu notice (v0.4.17): hog mode itself
            // moves the OS default to another device (typically
            // the built-in speakers) on every DoP entry, so this
            // is the expected state during DoP; the default is
            // synced back on DoP exit / PCM start.
            lilinLog("system default output changed to \(target.name) (id \(target.id)) during DoP; keeping Lilin output device \(selectedOutputID)")
            rebuildMenu()
            return
        }
        lilinLog("system default output changed outside Lilin: following to \(target.name) (id \(target.id))")
        selectedOutputID = target.id
        lastError = nil
        lastNotice = nil
        if engineSnapshot.running {
            startTapPassthrough()
        } else {
            rebuildMenu()
        }
        scheduleDelayedRebuild()
    }

    private func startTapPassthrough() {
        lastStartErrorWas35 = false
        // The tap needs its own TCC permission, which the system
        // prompts for on first use.
        let devices = allAudioDevices()
        if !devices.contains(where: { $0.id == selectedOutputID }) {
            // Device id changed (re-enumeration after wake or
            // replug): re-resolve by saved UID (v0.4.32).
            if let uid = UserDefaults.standard.string(
                forKey: "lilin.selectedOutputUID"),
               let d = devices.first(where: { $0.uid == uid && $0.outputChannels > 0 }) {
                lilinLog("start: selected device re-resolved by UID to \(d.name) (id \(d.id))")
                selectedOutputID = d.id
            }
        }
        guard let output = devices.first(where: { $0.id == selectedOutputID }) else {
            lastError = "出力デバイスが見つかりません"
            rebuildMenu(); return
        }
        let error = passthrough.startTap(output: output)
        if let error = error, error.osStatus == 35 {
            lastStartErrorWas35 = true
        }
        if let error = error, outputMode == .dop {
            // DoP start failed: fall back to PCM so sound keeps
            // playing. Reason goes to the log only (v0.4.30);
            // this is a normal state when the DoP device was
            // unplugged between quit and relaunch.
            lilinLog("DoP start failed (\(error.message)); falling back to PCM")
            outputMode = .pcm
            UserDefaults.standard.set(OutputMode.pcm.rawValue, forKey: "lilin.outputMode")
            passthrough.setOutputMode(.pcm)
            let fallbackError = passthrough.startTap(output: output)
            lastError = fallbackError?.message
            if let e = fallbackError, e.osStatus == 35 {
                lastStartErrorWas35 = true
            }
            if lastError != nil {
                // OSStatus 35 can poison the whole pipeline so
                // even PCM/speaker starts fail afterwards
                // (v0.4.40). Replace the engine wholesale --
                // the in-app equivalent of restarting -- and
                // retry PCM once on the system default.
                lilinLog("start: PCM fallback also failed; replacing engine")
                // stop() first, always (v0.4.64 judgement
                // item 3): the AU render callbacks hold the
                // engine via passUnretained, so the old
                // engine may only be released after stop()
                // has stopped/uninitialized/disposed both
                // units -- after that no callback can fire
                // into it. See cleanup() in
                // PassthroughEngine.swift.
                passthrough.stop()
                passthrough = PassthroughEngine()
                wireEngineCallbacks()
                applySettingsToEngine()
                let defOut = defaultOutputDeviceID()
                if let d = devices.first(where: {
                    $0.id == defOut && !$0.isBlackHole
                }) {
                    selectedOutputID = d.id
                    let retryError = passthrough.startTap(output: d)
                    lastError = retryError?.message
                    if let e = retryError, e.osStatus == 35 {
                        lastStartErrorWas35 = true
                    }
                }
            }
        } else {
            lastError = error?.message
            if error == nil { lastNotice = nil }
        }
        // The engine may have fallen back to the highest
        // supported DSD rate; keep the local copy in sync for
        // the status line and logs.
        if passthrough.dsdRate != dsdRate {
            dsdRate = passthrough.dsdRate
            UserDefaults.standard.set(dsdRate, forKey: "lilin.dsdRate")
        }
        // OSStatus 35 anywhere in this start (including a
        // DoP attempt whose PCM fallback succeeded) means
        // this process cannot reconnect; warn (v0.4.54/56).
        if lastStartErrorWas35 {
            needsRestart = true
        } else if lastError == nil {
            needsRestart = false
        }
        suppressDefaultFollowUntil = max(suppressDefaultFollowUntil,
                                         Date().addingTimeInterval(2.0))
        // Main-thread restarts (menu picks, DoP fallback,
        // default-output follow) settle synchronously here,
        // so capture the snapshot for the menu now
        // (v0.4.59). On the engine queue this is a staircase
        // step; finishTransition applies the staircase-end
        // snapshot instead, and intermediate captures would
        // only reintroduce the flicker.
        if Thread.isMainThread {
            applyEngineSnapshot(passthrough.makeStateSnapshot())
        }
        rebuildMenu()
        scheduleDelayedRebuild()
    }

    // Rate changes settle asynchronously; refresh the menu shortly
    // after a start/rate change so the status shows the settled
    // rate even if the first rebuild raced it (v0.4.0).
    private func scheduleDelayedRebuild() {
        for delay in [0.35, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                // Refresh the snapshot, not just the menu
                // (v0.4.59): the menu reads the snapshot, so
                // a plain rebuild would re-show the rate
                // captured at start.
                self?.refreshEngineSnapshot()
            }
        }
    }

    // Route SIGTERM/SIGHUP/SIGINT into the normal quit path
    // (v0.4.70). DispatchSource delivery requires the default
    // disposition to be ignored first, otherwise the process
    // dies before the source fires. Events arrive on the main
    // queue; NSApp.terminate then runs applicationWillTerminate,
    // whose synchronous descent (DoP -> PCM -> off, device
    // volume restored with read-back) is exactly the stop()
    // sequence a menu quit performs -- no second safety
    // procedure is invented here. A second signal during the
    // descent is ignored (the descent is already restoring
    // volume; SIGKILL remains the escape hatch if it hangs).
    private func registerTerminationSignalHandlers() {
        for sig in [SIGTERM, SIGHUP, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(
                signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self = self,
                      !self.terminationSignalReceived else { return }
                self.terminationSignalReceived = true
                lilinLog("signal: received \(sig); descending and quitting")
                NSApp.terminate(nil)
            }
            source.resume()
            terminationSignalSources.append(source)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Descend the staircase on quit (v0.4.29): remember the
        // current layer, walk dop->pcm->off, then close. The
        // next launch ascends back to the remembered layer.
        // Remember where an in-flight transition was heading
        // (v0.4.57); the synchronous descent queues behind it
        // on the engine queue and is waited for, so the guard
        // and format restore finish before the process exits.
        let layerBeforeQuit = transitionTarget ?? layer
        transitionSynchronously(to: .off, forQuit: true)
        if autoRestartingForReconnect {
            // Quiet relaunch mid wake-reconnect sequence
            // (v0.4.56): the pending flag makes the new
            // instance come up at PCM and wait 30 s; the
            // remembered layer stays DoP.
            UserDefaults.standard.set(Layer.dop.rawValue,
                                      forKey: "lilin.restoreLayer")
            lilinLog("quit: auto-relaunch for wake reconnect")
        } else {
            if wakeReconnectTimer != nil {
                clearWakeReconnectState()
            }
            UserDefaults.standard.set(layerBeforeQuit.rawValue,
                                      forKey: "lilin.restoreLayer")
            lilinLog("quit: descended from \(layerBeforeQuit); next launch restores it")
        }
        deregisterSystemPowerNotifications()
        // Log writes are asynchronous; drain the queue so the
        // descent lines above reach the file before exit.
        lilinLogFlush()
    }

    // Inline setting section (v0.3.3): a disabled header followed by
    // the options listed directly in the main menu, indented, with a
    // checkmark on the current selection — at-a-glance instead of
    // submenus, per the user's preference.
    private func addSettingSection(to menu: NSMenu, header: String, labels: [String],
                                   selectedIndex: Int, action: Selector,
                                   disabledIndices: Set<Int> = []) {
        let head = NSMenuItem(title: header, action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        for (i, label) in labels.enumerated() {
            let item = NSMenuItem(title: label, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: i)
            item.state = (i == selectedIndex) ? .on : .off
            item.indentationLevel = 1
            item.isEnabled = !disabledIndices.contains(i)
            menu.addItem(item)
        }
    }

    // Refresh on every menu open so externally changed device rates
    // and checkmarks are current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        populateMenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        // A drag cannot outlive the menu (v0.4.67); the
        // next open repopulates via menuNeedsUpdate, so
        // a deferred rebuild is simply dropped.
        volumeSliderDragging = false
        volumeSliderDragGeneration += 1
        menuRebuildPendingAfterDrag = false
    }

    // Stamp slider activity (v0.4.67); the drag is over
    // once no action has arrived for a short quiet
    // interval, at which point a deferred rebuild (if
    // any) replays against the still-open menu.
    private func noteVolumeSliderDrag() {
        volumeSliderDragging = true
        volumeSliderDragGeneration += 1
        let generation = volumeSliderDragGeneration
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.4) { [weak self] in
            guard let self = self,
                  generation == self.volumeSliderDragGeneration
            else { return }
            self.volumeSliderDragging = false
            if self.menuRebuildPendingAfterDrag {
                self.menuRebuildPendingAfterDrag = false
                if self.menuIsOpen {
                    self.rebuildMenu()
                }
            }
        }
    }

    // Rebuild thinning (v0.4.24): while the menu is closed, a
    // full populate (device enumeration + per-device rate/format
    // queries on the main thread) is wasted work — menuNeedsUpdate
    // populates on open. Only the status icon is refreshed here.
    // DoP volume keys (v0.4.46): during DoP the system default
    // is parked on the speakers (muted), so the keyboard volume
    // keys change the speaker scalar. Watch it, map the delta
    // to the modulator volume, and keep the speakers muted.
    private func syncVolumeKeyWatcher() {
        // Mid-staircase dopActive is in flux (unity pin being
        // applied/released); attaching or detaching the
        // watcher against that transient state -- including
        // writing the parked scalar/mute -- would fight the
        // fail-silent sequence. finishTransition rebuilds
        // the menu once settled, which syncs here (v0.4.57).
        if staircaseInFlight { return }
        // v0.4.61: after a DoP rate change the parked scalar
        // was zeroed by the bystander guard while the watcher
        // stayed attached; re-align it with the DoP volume.
        if engineSnapshot.dopActive && volumeKeyListener != nil
            && !transitionInProgress && volumeKeyDeviceID != 0,
           let scalar = deviceVirtualMainVolume(volumeKeyDeviceID),
           abs(Double(scalar) - (dopVolumeDb + 60) / 60) > 0.13 {
            let aligned = Float32((dopVolumeDb + 60) / 60)
            volumeKeyOwnWrite = true
            setDeviceVirtualMainVolume(volumeKeyDeviceID, volume: aligned)
            setDeviceOutputMute(volumeKeyDeviceID, muted: true)
            volumeKeyLastScalar = aligned
            volumeKeyOwnWrite = false
        }
        if engineSnapshot.dopActive && volumeKeyListener == nil {
            let parked = defaultOutputDeviceID()
            guard parked != 0 && parked != selectedOutputID else { return }
            volumeKeyDeviceID = parked
            // Align parked scalar with current DoP volume so the
            // HUD position matches the listening level.
            let scalar = Float32((dopVolumeDb + 60) / 60)
            volumeKeyOwnWrite = true
            setDeviceVirtualMainVolume(parked, volume: scalar)
            setDeviceOutputMute(parked, muted: true)
            volumeKeyLastScalar = scalar
            volumeKeyOwnWrite = false
            var address = AudioObjectPropertyAddress(
                mSelector: virtualMainVolumeSelector,
                mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                DispatchQueue.main.async { self?.volumeKeyChanged() }
            }
            volumeKeyListener = block
            AudioObjectAddPropertyListenerBlock(
                parked, &address, DispatchQueue.main, block)
            // Re-mute watcher (v0.4.52): any unmute of the
            // parked speakers during DoP is immediately
            // re-muted. No DoP mute toggling.
            var muteAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
            let muteBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                DispatchQueue.main.async {
                    guard let self = self, self.engineSnapshot.dopActive,
                          self.volumeKeyDeviceID != 0,
                          deviceOutputMute(self.volumeKeyDeviceID) == false
                    else { return }
                    setDeviceOutputMute(self.volumeKeyDeviceID, muted: true)
                }
            }
            muteKeyListener = muteBlock
            AudioObjectAddPropertyListenerBlock(
                parked, &muteAddress, DispatchQueue.main, muteBlock)
            lilinLog("volume keys: watching parked device \(parked)")
        } else if !engineSnapshot.dopActive && volumeKeyListener != nil {
            var address = AudioObjectPropertyAddress(
                mSelector: virtualMainVolumeSelector,
                mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
            if let block = volumeKeyListener {
                AudioObjectRemovePropertyListenerBlock(
                    volumeKeyDeviceID, &address, DispatchQueue.main, block)
            }
            volumeKeyListener = nil
            if let muteBlock = muteKeyListener {
                var muteAddress = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyMute,
                    mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
                AudioObjectRemovePropertyListenerBlock(
                    volumeKeyDeviceID, &muteAddress,
                    DispatchQueue.main, muteBlock)
            }
            muteKeyListener = nil
            volumeKeyDeviceID = 0
            lilinLog("volume keys: watcher removed")
        }
    }

    private func volumeKeyChanged() {
        if volumeKeyOwnWrite { return }
        // v0.4.60: during a transition the bystander guard
        // zeroes the parked speakers; that write must not be
        // read as a volume-key delta (it drove DoP volume
        // to -60 dB). Track the scalar and ignore.
        if transitionInProgress || staircaseInFlight {
            if volumeKeyDeviceID != 0,
               let scalar = deviceVirtualMainVolume(volumeKeyDeviceID) {
                volumeKeyLastScalar = scalar
            }
            return
        }
        guard engineSnapshot.dopActive, volumeKeyDeviceID != 0,
              let scalar = deviceVirtualMainVolume(volumeKeyDeviceID)
        else { return }
        let delta = Double(scalar - volumeKeyLastScalar)
        if abs(delta) < 0.001 { return }
        // v0.4.61: a volume key moves the scalar by one
        // step (1/16). A larger jump is a programmatic
        // write (bystander-guard zeroing during a DoP rate
        // change) whose listener event was delivered after
        // the transition flags cleared; it drove DoP volume
        // -45 -> -60 dB. Ignore it and re-align the parked
        // scalar with the current DoP volume.
        if abs(delta) > 0.13 {
            let aligned = Float32((dopVolumeDb + 60) / 60)
            volumeKeyOwnWrite = true
            setDeviceVirtualMainVolume(volumeKeyDeviceID, volume: aligned)
            setDeviceOutputMute(volumeKeyDeviceID, muted: true)
            volumeKeyLastScalar = aligned
            volumeKeyOwnWrite = false
            lilinLog("volume keys: ignored programmatic scalar jump \(delta); re-aligned parked scalar")
            return
        }
        volumeKeyLastScalar = scalar
        dopVolumeDb = max(-60, min(0, dopVolumeDb + delta * 60))
        passthrough.setDoPVolumeDb(dopVolumeDb)
        UserDefaults.standard.set(dopVolumeDb, forKey: "lilin.dopVolumeDb")
        // A genuine volume-key / external change while
        // DoP-muted unmutes at the new level (v0.4.64),
        // like moving the menu slider (v0.4.63): volume
        // first, then unmute, so the first audible moment
        // is already at the new level. Only this
        // accepted-delta path unmutes -- own writes,
        // transition/staircase writes (fail-silent
        // zeroing) and large programmatic jumps
        // (parked-scalar re-alignment, v0.4.61) all
        // returned above, so none of them can unmute.
        // The snapshot captured here is newer than the
        // one setMuted queues, so that notification is
        // dropped without a menu rebuild; the in-place
        // display update below (slider gray -> purple,
        // mute item, status line) shows the result.
        // The parked speakers stay muted (re-muted
        // below, and by the re-mute watcher): the mute
        // key is not revived (2026-12-13 decision).
        if engineSnapshot.muted {
            passthrough.setMuted(false)
            applyEngineSnapshot(passthrough.makeStateSnapshot())
            lilinLog("volume keys: unmuted DoP modulator at \(dopVolumeDb) dB")
        }
        // Volume keys unmute the parked speakers (OS behavior);
        // re-mute immediately so a following DoP-off transition
        // cannot leak (v0.4.51).
        setDeviceOutputMute(volumeKeyDeviceID, muted: true)
        lilinLog("volume keys: DoP volume \(dopVolumeDb) dB")
        // Follow on the open menu's slider/readout in place
        // (v0.4.63); a rebuild would be wasteful and, if the
        // user is dragging the slider, destructive.
        if menuIsOpen {
            updateVolumeSliderPositionInPlace()
            refreshVolumeMuteDisplayInPlace()
        }
    }

    // Volume/mute display watcher (v0.4.63): follow external
    // volume/mute changes (volume keys, Audio MIDI Setup) on
    // the selected device while not in DoP, updating the
    // open menu in place. Main thread only, like the
    // volume-key watcher; registration follows the settled
    // snapshot, so it is synced from rebuildMenu /
    // populateMenu and never attaches mid-staircase, where
    // the fail-silent zero/restore writes would otherwise
    // be shown as if they were the user's level.
    private func syncVolumeDisplayWatcher() {
        if staircaseInFlight { return }
        let desired: AudioDeviceID =
            engineSnapshot.dopActive ? 0 : selectedOutputID
        // Retry after a total registration failure
        // (v0.4.67): registering while the device was
        // disconnected fails on every property, and the
        // old early return then treated that device id
        // as watched forever -- after reconnecting with
        // the same id, display following stayed dead.
        // An empty listener list for a nonzero desired
        // device therefore falls through and registers
        // again; this runs on every menu rebuild/open,
        // so the retry lands as soon as the device is
        // back. A partial registration keeps the old
        // behavior (re-registering would duplicate the
        // properties that did attach).
        if desired == volumeDisplayDeviceID
            && (desired == 0
                || !volumeDisplayListeners.isEmpty) {
            return
        }
        if volumeDisplayDeviceID != 0
            && volumeDisplayDeviceID != desired {
            for entry in volumeDisplayListeners {
                var address: AudioObjectPropertyAddress = entry.0
                AudioObjectRemovePropertyListenerBlock(
                    volumeDisplayDeviceID, &address,
                    DispatchQueue.main, entry.1)
            }
        }
        volumeDisplayListeners = []
        volumeDisplayDeviceID = desired
        if desired == 0 { return }
        let deviceID: AudioDeviceID = desired
        let block: AudioObjectPropertyListenerBlock = {
            [weak self] _, _ in
            DispatchQueue.main.async {
                self?.volumeDisplayChanged(deviceID: deviceID)
            }
        }
        var addresses: [AudioObjectPropertyAddress] = []
        addresses.append(AudioObjectPropertyAddress(
            mSelector: virtualMainVolumeSelector,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: 0))
        addresses.append(AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: 0))
        for element: UInt32 in [0, 1, 2] {
            addresses.append(AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element))
        }
        for var address in addresses {
            let st = AudioObjectAddPropertyListenerBlock(
                deviceID, &address, DispatchQueue.main, block)
            if st == noErr {
                volumeDisplayListeners.append((address, block))
            }
        }
        if volumeDisplayListeners.isEmpty {
            lilinLog("volume display: listener registration failed for device \(deviceID); will retry on next menu rebuild")
        } else {
            lilinLog("volume display: watching device \(deviceID) (\(volumeDisplayListeners.count) properties)")
        }
    }

    private func volumeDisplayChanged(deviceID: AudioDeviceID) {
        // Stale event from a device/mode we have moved away
        // from, or a programmatic write inside a transition
        // (zero/restore): the settled rebuild after the
        // transition shows the final state, so drop it.
        if deviceID != volumeDisplayDeviceID { return }
        if deviceID != selectedOutputID { return }
        if engineSnapshot.dopActive { return }
        if transitionInProgress || staircaseInFlight { return }
        if !menuIsOpen { return }
        // Coalesce (v0.4.66): one volume write fires the
        // vmvc / mute / scalar 0-2 listeners together, and
        // a slider drag repeats that per step. One refresh
        // per run-loop turn, re-reading fresh values, shows
        // the same result; the guards are re-checked then
        // in case a transition started meanwhile.
        if volumeDisplayRefreshPending { return }
        volumeDisplayRefreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.volumeDisplayRefreshPending = false
            if deviceID != self.volumeDisplayDeviceID { return }
            if deviceID != self.selectedOutputID { return }
            if self.engineSnapshot.dopActive { return }
            if self.transitionInProgress
                || self.staircaseInFlight { return }
            if !self.menuIsOpen { return }
            self.updateVolumeSliderPositionInPlace()
            self.refreshVolumeMuteDisplayInPlace()
        }
    }

    // Slider position + dB readout from the current source
    // of truth (DoP volume, or the selected device's OS
    // volume), without rebuilding the menu. The epsilon
    // checks keep our own slider writes (which also fire
    // the display watcher) from fighting the drag with a
    // quantized read-back.
    private func updateVolumeSliderPositionInPlace() {
        guard let slider = volumeSlider else { return }
        if outputMode == .dop && engineSnapshot.running {
            if abs(slider.doubleValue - dopVolumeDb) > 0.01 {
                slider.doubleValue = dopVolumeDb
            }
            dopVolumeLabel?.stringValue = dopVolumeText()
        } else {
            if let scalar = currentPcmScalar(),
               abs(slider.doubleValue - Double(scalar)) > 0.0005 {
                slider.doubleValue = Double(scalar)
            }
            let db = pcmVolumeDb()
            dopVolumeLabel?.stringValue =
                "\(Int(db.rounded())) dB"
        }
    }

    private func currentPcmScalar() -> Float32? {
        if let scalar = deviceVirtualMainVolume(selectedOutputID) {
            return scalar
        }
        let volumes = deviceOutputVolumes(selectedOutputID)
        if let master = volumes.first(where: { $0.element == 0 }) {
            return master.volume
        }
        return volumes.first?.volume
    }

    // Mute item title, slider fill color and status-line
    // mute text from the current mute state, in place
    // (v0.4.63). The slider stays operable while gray.
    private func refreshVolumeMuteDisplayInPlace(
        knownMuted: Bool? = nil) {
        let muted = knownMuted ?? currentMuted()
        muteMenuItem?.title =
            muted ? "ミュートを解除" : "ミュート"
        if let cell = volumeSliderCell,
           cell.mutedDisplay != muted {
            cell.mutedDisplay = muted
            volumeSlider?.needsDisplay = true
        }
        if let item = statusLine2Item,
           let base = statusLine2Base {
            item.title = base + (muted ? " / ミュート中" : "")
        }
    }

    private func rebuildMenu() {
        // UI is main-thread only (v0.4.57): staircase code on
        // the engine queue reaches here through
        // startTapPassthrough/setOutputMode, so hop async.
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.rebuildMenu()
            }
            return
        }
        // Never rebuild under a slider drag (v0.4.67):
        // populateMenu would destroy the slider being
        // dragged (delayed refresh, state-change and
        // default-output rebuilds all land here). Defer
        // and replay when the drag goes quiet; the
        // snapshot itself is already applied by the
        // caller, so only the display waits.
        if menuIsOpen && volumeSliderDragging {
            menuRebuildPendingAfterDrag = true
            return
        }
        syncVolumeKeyWatcher()
        syncVolumeDisplayWatcher()
        if menuIsOpen {
            populateMenu(menu)
        } else {
            statusItem.button?.image = needsRestart ? makeMenuBarWarningIcon() : (engineSnapshot.running ? menuBarIconOn : menuBarIconOff)
            statusItem.button?.title = ""
        }
    }

    private func populateMenu(_ menu: NSMenu) {
        syncVolumeDisplayWatcher()
        statusLine2Base = nil
        statusLine2Item = nil
        menu.removeAllItems()
        let devices = allAudioDevices()
        // Read once per menu build (v0.4.66): status line,
        // slider colour and mute item all show this state.
        let menuMuted = currentMuted()

        // Two-line status as two separate disabled items (v0.4.0):
        // a multiline NSMenuItem title rendered as one line on the
        // user's Mac, stretching the menu. No "Process Tap" wording.
        let statusLine1: String
        let statusLine2: String
        if needsRestart {
            let warn = NSMenuItem(
                title: "接続に失敗しました。再度開く必要があります",
                action: nil, keyEquivalent: "")
            warn.isEnabled = false
            menu.addItem(warn)
            let restart = NSMenuItem(
                title: "アプリを再度開く",
                action: #selector(restartAction), keyEquivalent: "")
            restart.target = self
            restart.isEnabled = !transitionInProgress
            menu.addItem(restart)
            menu.addItem(.separator())
        }
        // Transition / reconnect status (v0.4.59): while a
        // transition holds the lock (staircase, PCM pause,
        // ascent retry) the snapshot still shows the settled
        // state from before it, so say what is happening
        // instead of showing that stale state. A wake
        // reconnect attempt is the pending sequence with its
        // countdown timer already fired; the countdown phase
        // keeps the PCM status plus the existing
        // 「○秒後に再接続します」line below.
        let reconnectAttempting =
            UserDefaults.standard.bool(
                forKey: "lilin.wakeReconnectPending")
            && wakeReconnectTimer == nil
            && wakeReconnectSecondsLeft == 0
            && transitionInProgress
        if reconnectAttempting {
            statusLine1 = "再接続中"
            statusLine2 = "DoPへの接続を試行しています"
        } else if transitionInProgress {
            statusLine1 = "切り替え中"
            switch transitionTarget {
            case .some(.dop):
                statusLine2 = "DSD出力（DoP）へ切り替えています"
            case .some(.pcm):
                statusLine2 = "PCM出力へ切り替えています"
            case .some(.off):
                statusLine2 = "停止しています"
            case .none:
                statusLine2 = "しばらくお待ちください"
            }
        } else if let error = lastError {
            statusLine1 = "エラー"
            statusLine2 = error
        } else if engineSnapshot.running,
                  let out = engineSnapshot.outputDevice {
            // No DSP ON/OFF wording (v0.4.5): the DSP always runs.
            // Mute text follows currentMuted() (v0.4.63: PCM
            // device mute included, not only the DoP
            // modulator mute); the base without it is kept
            // so external mute changes can update the line
            // in place.
            let muteText: String = menuMuted ? " / ミュート中" : ""
            if engineSnapshot.dopActive {
                let carrierKHz = dopCarrierRateHz(forDSDRate: engineSnapshot.dsdRate) / 1000.0
                statusLine1 = "再生中（DoP） → \(out.name)"
                statusLine2Base = "DSD\(engineSnapshot.dsdRate) (\(carrierKHz)kHz) / 5次ΔΣ"
            } else {
                statusLine1 = "再生中 → \(out.name)"
                statusLine2Base = "@ \(Int(engineSnapshot.pipelineSampleRate))Hz / 5次ΔΣ ×\(oversample)"
            }
            statusLine2 = (statusLine2Base ?? "") + muteText
        } else {
            let sel = devices.first(where: { $0.id == selectedOutputID })
            let selText = sel.map { "\($0.name) (\(Int($0.sampleRate))Hz)" } ?? "(なし)"
            statusLine1 = "停止中 → \(selText)"
            statusLine2 = "@ \(sel.map { Int($0.sampleRate) } ?? 0)Hz"
        }
        for (index, line) in [statusLine1, statusLine2].enumerated() {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            if index == 1 { statusLine2Item = item }
            menu.addItem(item)
        }
        if wakeReconnectSecondsLeft > 0 {
            let item = NSMenuItem(
                title: "\(wakeReconnectSecondsLeft)秒後に再接続します",
                action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            wakeReconnectMenuItem = item
        } else {
            wakeReconnectMenuItem = nil
        }
        if let notice = lastNotice {
            let item = NSMenuItem(title: notice, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            // Show once (v0.4.30): clear so it does not linger
            // across state changes.
            lastNotice = nil
        }
        // Fail-safe volume hold (v0.4.12): output is being kept
        // silent because the device volume state could not be
        // verified. Shown until the user recovers it.
        if let safety = engineSnapshot.safetyNotice {
            let item = NSMenuItem(title: safety, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())

        // Main ON/OFF and DSD output as prominent toggle rows
        // (v0.4.4, user's orders): 「Lilin」 is the pipeline
        // start/stop, 「DSD出力（DoP）」 below it switches PCM/DoP
        // (replacing the old 出力モード selection section). DoP
        // needs a selected device supporting at least one carrier
        // rate (176.4 / 352.8 / 705.6 kHz); otherwise the DSD
        // toggle is disabled with the reason shown.
        let selDevice = devices.first(where: { $0.id == selectedOutputID })
        // Same screening as the DoP device list (v0.4.33):
        // carrier rate plus integer >=24-bit format. BlackHole
        // (float formats) is therefore DoP-unsupported here too.
        var dopSupported = false
        if let sel = selDevice {
            dopSupported = !deviceSupportedDSDRates(sel.id).isEmpty
        }
        let lilinRow = NSMenuItem()
        // v0.4.61: while locked, show the target state
        // (turning on = purple lock, turning off = pale
        // grey lock) as feedback that the tap was accepted.
        let lilinDisplayOn: Bool
        if transitionInProgress, let target = transitionTarget {
            lilinDisplayOn = target != .off
        } else {
            lilinDisplayOn = engineSnapshot.running
        }
        lilinRow.view = makeToggleRow(label: "Lilin",
                                      isOn: lilinDisplayOn,
                                      isEnabled: !transitionInProgress,
                                      prominent: true) { [weak self] turnOn in
            self?.lilinToggleChanged(turnOn: turnOn)
        }
        menu.addItem(lilinRow)
        if !engineSnapshot.running {
            let volHead = NSMenuItem(title: "音量", action: nil, keyEquivalent: "")
            volHead.isEnabled = false
            menu.addItem(volHead)
            let volItem = NSMenuItem()
            volItem.view = makeVolumeView(muted: menuMuted)
            menu.addItem(volItem)
            let muteItem = NSMenuItem(
                title: menuMuted ? "ミュートを解除" : "ミュート",
                action: #selector(muteAction), keyEquivalent: "")
            muteItem.target = self
            muteMenuItem = muteItem
            menu.addItem(muteItem)
        }
        // While Lilin is off (v0.4.28, user design), the upper
        // layer does not exist: DSD toggle, DoP volume, mute,
        // oversample, exciter and AGC are hidden. Only the
        // output device/rate and bit depth remain selectable,
        // like Audio MIDI Setup.
        if engineSnapshot.running {
        let dsdRow = NSMenuItem()
        let dsdDisplayOn: Bool
        if transitionInProgress, let target = transitionTarget {
            dsdDisplayOn = target == .dop
        } else {
            dsdDisplayOn = outputMode == .dop
        }
        dsdRow.view = makeToggleRow(label: "DSD出力（DoP）",
                                    isOn: dsdDisplayOn,
                                    isEnabled: !transitionInProgress && (dopSupported || outputMode == .dop),
                                    prominent: false) { [weak self] turnOn in
            self?.dsdToggleChanged(turnOn: turnOn)
        }
        menu.addItem(dsdRow)
        if !dopSupported && outputMode != .dop {
            // Wording: the check is DoP carrier support, so plain
            // 「DSD非対応」 would be inaccurate for a device that
            // does native DSD but not DoP.
            let note = NSMenuItem(title: "選択中の出力デバイスはDoP非対応です",
                                  action: nil, keyEquivalent: "")
            note.isEnabled = false
            note.indentationLevel = 1
            menu.addItem(note)
        }

        // DoP volume slider (v0.4.3; moved in v0.4.9 to directly
        // below the DSD toggle, above mute — it is used often).
        // Shown only in DoP mode (in PCM mode volume stays with
        // the system/device). Under hog mode the device volume is
        // pinned at unity, so this sets the level in the
        // modulator domain instead.
        // Volume slider in every layer (v0.4.43): same place,
        // same look; in DoP it drives the modulator-domain
        // volume, in PCM it drives the selected device volume.
        let volHead = NSMenuItem(title: "音量", action: nil, keyEquivalent: "")
        volHead.isEnabled = false
        menu.addItem(volHead)
        let volItem = NSMenuItem()
        volItem.view = makeVolumeView(muted: menuMuted)
        menu.addItem(volItem)

        // Mute in both modes (v0.4.5). In DoP a separate mute
        // gain ramps the modulator input to true zero (v0.4.6;
        // idle pattern continues, LED stays green, fully
        // silent); in PCM the output unit pauses.
        let muteItem = NSMenuItem(title: menuMuted ? "ミュートを解除" : "ミュート",
                                  action: #selector(muteAction), keyEquivalent: "")
        muteItem.target = self
        muteMenuItem = muteItem
        menu.addItem(muteItem)
        menu.addItem(.separator())
        addOutputDeviceSection(to: menu, devices: devices)
        menu.addItem(.separator())

        // Settings (persisted; exciter/AGC apply live, oversample
        // re-initializes the engine via a pipeline restart).
        // In DoP mode there is no oversample section: the DSD
        // rate is chosen in the output device's submenu
        // (v0.4.25) and shown in the status line while running.
        if outputMode != .dop {
            let osIndex = oversampleOptions.firstIndex(of: oversample) ?? 1
            addSettingSection(to: menu, header: "サンプルレート",
                              labels: oversampleLabels,
                              selectedIndex: osIndex,
                              action: #selector(selectOversample(_:)))
        }
        let exIndex = exciteOptions.firstIndex(of: excite) ?? 1
        addSettingSection(to: menu, header: "エキサイター", labels: exciteLabels,
                          selectedIndex: exIndex,
                          action: #selector(selectExcite(_:)))
        addSettingSection(to: menu, header: "AGC（オートゲインコントロール）",
                          labels: agcLabels, selectedIndex: agcMode,
                          action: #selector(selectAGCMode(_:)))
        }
        if !engineSnapshot.running {
            addOutputDeviceSection(to: menu, devices: devices)
        }


        menu.addItem(.separator())
        let openLog = NSMenuItem(title: "ログを開く (LilinMac.log)", action: #selector(openLogAction), keyEquivalent: "")
        openLog.target = self
        menu.addItem(openLog)
        let restart = NSMenuItem(title: "アプリを再度開く", action: #selector(restartAction), keyEquivalent: "")
        restart.target = self
        restart.isEnabled = !transitionInProgress
        menu.addItem(restart)
        let quit = NSMenuItem(title: "終了", action: #selector(quitAction), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.button?.image = needsRestart ? makeMenuBarWarningIcon() : (engineSnapshot.running ? menuBarIconOn : menuBarIconOff)
        statusItem.button?.title = ""
    }

    private func addOutputDeviceSection(to menu: NSMenu,
                                        devices: [AudioDeviceInfo]) {
        let selDevice = devices.first(where: { $0.id == selectedOutputID })
        // Output devices inline, checkmark on the current one. Each
        // device item carries a submenu with just its selectable
        // sample rates (v0.4.0: no header items — picking the
        // already-checked rate selects the device without writing
        // its rate; picking another rate sets it and selects the
        // device). In DoP mode only carrier rates are enabled
        // (picking one selects the device and that DSD rate);
        // switch back to PCM to change rates freely.
        let outHead = NSMenuItem(title: "サウンド出力", action: nil, keyEquivalent: "")
        outHead.isEnabled = false
        menu.addItem(outHead)
        if engineSnapshot.dopActive {
            // During DoP output (v0.4.25, user design): list
            // only devices that can receive at least DSD64
            // (carrier rate + integer >=24-bit format); each
            // submenu offers the DSD rates that device can
            // receive. Picking one switches device and/or rate
            // via a DoP restart. Bit depth stays hidden.
            for d in devices where d.outputChannels > 0 && !d.isTapAggregate {
                let supported = deviceSupportedDSDRates(d.id)
                if supported.isEmpty { continue }
                let item = NSMenuItem(title: d.name,
                                      action: nil, keyEquivalent: "")
                item.state = (d.id == selectedOutputID) ? .on : .off
                item.indentationLevel = 1
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                for dsd in supported {
                    let rateItem = NSMenuItem(
                        title: "DSD\(dsd)",
                        action: #selector(selectDoPDeviceRate(_:)),
                        keyEquivalent: "")
                    rateItem.target = self
                    rateItem.representedObject = [NSNumber(value: d.id),
                                                  NSNumber(value: dsd)]
                    let isCurrent: Bool = d.id == selectedOutputID
                        && dsd == engineSnapshot.dsdRate
                    rateItem.state = isCurrent ? .on : .off
                    submenu.addItem(rateItem)
                }
                item.submenu = submenu
                menu.addItem(item)
            }
        } else {
        // No ［システム既定］ mark (v0.4.22, user request):
        // during DoP hog mode the OS default necessarily sits
        // on another device, kept at volume zero by the
        // transition guard, so marking it only adds noise.
        for d in devices where d.outputChannels > 0 && !d.isTapAggregate {
            let item = NSMenuItem(title: d.name,
                                  action: nil, keyEquivalent: "")
            item.state = (d.id == selectedOutputID) ? .on : .off
            item.indentationLevel = 1
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for rate in availableSampleRates(d.id) {
                let rateItem = NSMenuItem(title: "\(Int(rate)) Hz",
                                          action: #selector(selectOutputRate(_:)),
                                          keyEquivalent: "")
                rateItem.target = self
                rateItem.representedObject = [NSNumber(value: d.id),
                                              NSNumber(value: rate)]
                rateItem.state = abs(rate - d.sampleRate) < 1.0 ? .on : .off
                // In DoP mode picking any rate just selects the
                // device (v0.4.21); nothing is written.
                submenu.addItem(rateItem)
            }
            item.submenu = submenu
            menu.addItem(item)
        }

        // Bit depth （量子化ビット） of the selected output device
        // (v0.4.11), directly below サウンド出力 so it can be
        // checked/changed alongside the sample rate. Submenu
        // lists the depths the device offers at its current rate,
        // checkmark on the current one. In DoP mode the format is
        // managed by DoP (integer mode), so the item shows the
        // current value disabled, without a submenu; the pre-DoP
        // format incl. bit depth is restored on DoP exit.
        if let sel = selDevice {
            let depths = deviceOutputBitDepths(sel.id)
            if outputMode == .dop {
                let title = "量子化ビット（DoP固定）"
                let item = NSMenuItem(title: title, action: nil,
                                      keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            } else if depths.options.isEmpty {
                let item = NSMenuItem(title: "量子化ビット（取得不可）",
                                      action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            } else {
                let title = "量子化ビット"
                let item = NSMenuItem(title: title, action: nil,
                                      keyEquivalent: "")
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                for bits in depths.options {
                    let bitsItem = NSMenuItem(
                        title: "\(bits)bit",
                        action: #selector(selectBitDepth(_:)),
                        keyEquivalent: "")
                    bitsItem.target = self
                    bitsItem.representedObject = NSNumber(value: bits)
                    bitsItem.state = bits == depths.current ? .on : .off
                    submenu.addItem(bitsItem)
                }
                item.submenu = submenu
                menu.addItem(item)
            }
        }
        } // end: not dopActive (output list + bit depth)
    }

    // Toggle row as a fixed-size custom view (v0.4.4): label on
    // the left, switch on the right, same 350 pt width as the
    // DoP volume slider row so right edges align. Like the
    // slider, flipping the switch does not close the menu; the
    // handlers dispatch the actual start/stop/mode change to the
    // next runloop turn so the switch's own click handling
    // finishes before the menu is rebuilt.
    // The switch itself is custom-drawn (ToggleSwitchView,
    // v0.4.5): an NSSwitch inside a menu custom view renders its
    // ON state gray (the menu's window is never key/active, so
    // the control draws inactive), and contentTintColor does not
    // reliably override that. Drawing it ourselves guarantees
    // the accent color when ON.
    private func makeToggleRow(label: String, isOn: Bool, isEnabled: Bool,
                               prominent: Bool,
                               onToggle: @escaping (Bool) -> Void) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 350, height: 32))
        let text = NSTextField(labelWithString: label)
        text.frame = NSRect(x: 18, y: 6, width: 260, height: 20)
        if prominent {
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
            let attr = NSMutableAttributedString(
                string: label,
                attributes: [.font: NSFont.boldSystemFont(ofSize: 14),
                             .foregroundColor: NSColor.labelColor])
            attr.append(NSAttributedString(
                string: "  v\(version)",
                attributes: [.font: NSFont.systemFont(ofSize: 11),
                             .foregroundColor: NSColor.tertiaryLabelColor]))
            text.attributedStringValue = attr
            text.font = NSFont.boldSystemFont(ofSize: 14)
        } else {
            text.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        }
        if isEnabled {
            text.textColor = NSColor.labelColor
        } else {
            text.textColor = NSColor.disabledControlTextColor
        }
        container.addSubview(text)
        let toggle = ToggleSwitchView(frame: NSRect(x: 294, y: 5, width: 38, height: 22),
                                      isOn: isOn, isEnabled: isEnabled,
                                      onToggle: onToggle)
        container.addSubview(toggle)
        return container
    }

    private func lilinToggleChanged(turnOn: Bool) {
        cancelWakeReconnectByUser()
        if transitionInProgress { return }
        transitionInProgress = true
        transitionTarget = turnOn ? lastOnLayer : .off
        rebuildMenu()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.transitionGeneration += 1
            self.transitionRetries = 0
            if turnOn {
                self.transition(to: self.lastOnLayer)
            } else {
                if self.layer != .off { self.lastOnLayer = self.layer }
                self.transition(to: .off)
            }
        }
    }

    private func dsdToggleChanged(turnOn: Bool) {
        cancelWakeReconnectByUser()
        if transitionInProgress { return }
        transitionInProgress = true
        transitionTarget = turnOn ? .dop : .pcm
        rebuildMenu()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.transition(to: turnOn ? .dop : .pcm)
        }
    }
    // Mute mirrors the volume slider (v0.4.46): DoP layer
    // mutes the modulator; PCM/off toggle the OS device mute.
    private func currentMuted() -> Bool {
        if outputMode == .dop && engineSnapshot.running {
            return engineSnapshot.muted
        }
        return deviceOutputMute(selectedOutputID) ?? false
    }

    @objc private func muteAction() {
        // PCM mute stops/starts the output unit; do not let
        // it interleave with a staircase (v0.4.57).
        if transitionInProgress { return }
        if outputMode == .dop && engineSnapshot.running {
            passthrough.setMuted(!engineSnapshot.muted)
            // Capture now (v0.4.59) so the rebuild below
            // shows the new mute state; the onStateChange
            // snapshot queued by setMuted is older and the
            // sequence check drops it.
            applyEngineSnapshot(passthrough.makeStateSnapshot())
        } else if engineSnapshot.running
            && engineSnapshot.safetyNotice != nil
            && deviceOutputMute(selectedOutputID) == true {
            // Safety hold, user pressing unmute (v0.4.67):
            // route through the engine so the hold is
            // re-verified and released (DSP gain back to
            // unity), as the notice promises. Toggling
            // the device mute directly -- the old path --
            // left DSP gain at 0 and the hold in place,
            // so it never resumed. Capture now, like the
            // DoP branch, so the rebuild shows the
            // released notice; if the volume is still at
            // maximum the engine re-zeroes and the hold
            // (and notice) correctly remain.
            passthrough.setMuted(false)
            applyEngineSnapshot(passthrough.makeStateSnapshot())
        } else {
            let now = deviceOutputMute(selectedOutputID) ?? false
            setDeviceOutputMute(selectedOutputID, muted: !now)
        }
        rebuildMenu()
    }
    @objc private func selectOversample(_ sender: NSMenuItem) {
        // Transition lock (v0.4.57): the oversample restart
        // must not interleave with a staircase.
        if transitionInProgress { return }
        guard let n = sender.representedObject as? NSNumber else { return }
        let idx = n.intValue
        guard oversampleOptions.indices.contains(idx) else { return }
        let value = oversampleOptions[idx]
        if value == oversample { return }
        oversample = value
        UserDefaults.standard.set(value, forKey: "lilin.oversample")
        passthrough.setOversample(value)
        lilinLog("setting oversample=×\(value)\(engineSnapshot.running ? " (restarting pipeline)" : "")")
        if engineSnapshot.running {
            // Engine re-init: restart the Tap pipeline (brief gap).
            // Note this changes only the DSP oversampling multiplier,
            // not any device sample rate.
            lastError = nil
            startTapPassthrough()
        } else {
            rebuildMenu()
        }
    }
    @objc private func selectExcite(_ sender: NSMenuItem) {
        guard let n = sender.representedObject as? NSNumber else { return }
        let idx = n.intValue
        guard exciteOptions.indices.contains(idx) else { return }
        excite = exciteOptions[idx]
        UserDefaults.standard.set(Double(excite), forKey: "lilin.excite")
        passthrough.setExcite(excite)
        rebuildMenu()
    }
    @objc private func selectAGCMode(_ sender: NSMenuItem) {
        guard let n = sender.representedObject as? NSNumber else { return }
        let idx = n.intValue
        guard (0...2).contains(idx) else { return }
        agcMode = idx
        UserDefaults.standard.set(idx, forKey: "lilin.agcMode")
        passthrough.setAGCMode(idx)
        rebuildMenu()
    }
    // PCM/DoP switch behind the 「DSD出力（DoP）」 toggle (v0.4.4;
    // same semantics as the old 出力モード selection): while
    // running, restart the pipeline in the new mode; while
    // stopped, just record the mode for the next start.
    private func setOutputMode(_ mode: OutputMode) {
        if mode == outputMode { rebuildMenu(); return }
        outputMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "lilin.outputMode")
        passthrough.setOutputMode(mode)
        lastNotice = nil
        lastError = nil
        lilinLog("output mode selected: \(mode == .dop ? "DoP (DSD\(dsdRate))" : "PCM")")
        if passthrough.running {
            // Restart in the new mode. Leaving DoP restores the
            // device rate/hog inside stop(); entering DoP prepares
            // the device (hog + carrier rate) in startTapDoP.
            startTapPassthrough()
        } else {
            rebuildMenu()
        }
    }
    // DoP volume slider as a fixed-size custom view (no
    // autolayout): slider -60..0 dB plus a dB readout that updates
    // live while dragging. Dragging must not rebuild the menu
    // (that would destroy the slider mid-drag); the action only
    // updates the engine, the label and the persisted value.
    private func dopVolumeText() -> String {
        return "\(Int(dopVolumeDb.rounded())) dB"
    }

    // PCM/off: slider reflects the selected device's OS volume.
    // The volume scalar is already linear in the device's dB
    // range (Audio MIDI shows -63..0 dB for KA11), so map
    // linearly, not logarithmically (v0.4.44).
    private func deviceVolumeDbRange() -> (min: Double, max: Double) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeRangeDecibels,
            mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
        var range = AudioValueRange()
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        let st = AudioObjectGetPropertyData(
            selectedOutputID, &address, 0, nil, &size, &range)
        if st == noErr && range.mMaximum > range.mMinimum {
            return (range.mMinimum, range.mMaximum)
        }
        return (-63, 0)
    }

    private func pcmVolumeDb() -> Double {
        // Read the OS dB value directly so the readout matches
        // Audio MIDI Setup (v0.4.45); the scalar-to-dB taper
        // is device-specific and not linear.
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeDecibels,
            mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
        var db: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let st = AudioObjectGetPropertyData(
            selectedOutputID, &address, 0, nil, &size, &db)
        if st == noErr { return Double(db) }
        let range = deviceVolumeDbRange()
        guard let scalar = deviceVirtualMainVolume(selectedOutputID)
        else { return range.min }
        let linear = range.min + (range.max - range.min) * Double(scalar)
        return max(range.min, min(range.max, linear))
    }

    private func makeVolumeView(muted: Bool) -> NSView {
        // Slider widened ~1.5x in v0.4.4 (170 -> 255 pt); the menu
        // is already wide from the status/settings lines.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 350, height: 30))
        let slider = NSSlider(frame: NSRect(x: 18, y: 5, width: 255, height: 20))
        let cell = PurpleSliderCell()
        // Gray fill while muted, still operable (v0.4.63).
        cell.mutedDisplay = muted
        slider.cell = cell
        // Range and continuity live on the CELL (v0.4.68):
        // they must be set after replacing it. Setting them
        // before the replacement (and dropping the second
        // assignment as a "duplicate" in v0.4.66) left the
        // custom cell at its 0...1 defaults, so the DoP
        // slider clamped dopVolumeDb to 0 dB and dragging
        // could only produce 0...1 -- maximum volume,
        // unadjustable. The PCM branch below re-sets its
        // own 0...1 range explicitly for the same reason.
        slider.minValue = -60
        slider.maxValue = 0
        slider.isContinuous = true
        volumeSlider = slider
        volumeSliderCell = cell
        slider.target = self
        if outputMode == .dop && engineSnapshot.running {
            slider.doubleValue = dopVolumeDb
            slider.action = #selector(dopVolumeChanged(_:))
        } else {
            // Slider position = OS scalar (matches Audio MIDI
            // position); readout = OS dB value.
            slider.minValue = 0
            slider.maxValue = 1
            slider.doubleValue = Double(currentPcmScalar() ?? 0)
            slider.action = #selector(pcmVolumeChanged(_:))
        }
        container.addSubview(slider)
        let initialDb = (outputMode == .dop && engineSnapshot.running)
            ? dopVolumeDb : pcmVolumeDb()
        let label = NSTextField(
            labelWithString: "\(Int(initialDb.rounded())) dB")
        label.frame = NSRect(x: 281, y: 6, width: 56, height: 18)
        label.alignment = .right
        container.addSubview(label)
        dopVolumeLabel = label
        return container
    }

    @objc private func pcmVolumeChanged(_ sender: NSSlider) {
        noteVolumeSliderDrag()
        // Device-volume writes must not fight the staircase's
        // zero/restore sequence (v0.4.57). The DoP slider
        // below only sets modulator gain and stays live.
        if transitionInProgress { return }
        let scalar = Float32(sender.doubleValue)
        // Continuous drag writes (v0.4.66): log failures
        // only, not every step. Safety-path writes keep
        // full logging via the default.
        setDeviceVirtualMainVolume(selectedOutputID, volume: scalar,
                                   logSuccess: false)
        setDeviceOutputVolume(selectedOutputID, element: 1,
                              volume: scalar, logSuccess: false)
        setDeviceOutputVolume(selectedOutputID, element: 2,
                              volume: scalar, logSuccess: false)
        // Moving the slider while muted unmutes (v0.4.63,
        // user design): volume first, then unmute, so the
        // first audible moment is already at the new level.
        // Display (gray -> purple, mute item, status line)
        // updates in place; rebuilding would destroy the
        // slider mid-drag.
        var mutedAfter = false
        if deviceOutputMute(selectedOutputID) == true {
            let unmuted = setDeviceOutputMute(
                selectedOutputID, muted: false)
            mutedAfter = !unmuted
            if unmuted {
                lilinLog("volume slider: unmuted device \(selectedOutputID)")
            }
        }
        let db = pcmVolumeDb()
        dopVolumeLabel?.stringValue = "\(Int(db.rounded())) dB"
        // Mute state is known here (just unmuted above if
        // it was on, unless that write failed); pass it
        // instead of re-reading.
        refreshVolumeMuteDisplayInPlace(knownMuted: mutedAfter)
    }

    @objc private func dopVolumeChanged(_ sender: NSSlider) {
        noteVolumeSliderDrag()
        // Clamp defensively (v0.4.68): a slider whose range
        // was lost (see makeVolumeView) must never be able
        // to push the modulator above 0 dB or below -60.
        dopVolumeDb = max(-60, min(0, sender.doubleValue))
        dopVolumeLabel?.stringValue = dopVolumeText()
        passthrough.setDoPVolumeDb(dopVolumeDb)
        UserDefaults.standard.set(dopVolumeDb, forKey: "lilin.dopVolumeDb")
        // Moving the slider while muted unmutes (v0.4.63),
        // like the PCM slider. Not during a transition: the
        // staircase owns mute state then (mode switches
        // clear it), and the settled rebuild shows the
        // result. The snapshot captured here is newer than
        // the one setMuted queues, so that notification is
        // dropped without a menu rebuild (see
        // wireEngineCallbacks) and the drag survives.
        if engineSnapshot.muted && !transitionInProgress
            && !staircaseInFlight {
            passthrough.setMuted(false)
            applyEngineSnapshot(passthrough.makeStateSnapshot())
            lilinLog("volume slider: unmuted DoP modulator")
        }
        refreshVolumeMuteDisplayInPlace()
    }

    // Rate pick from a device's submenu. Picking the device's
    // current (checked) rate selects the device WITHOUT writing its
    // rate; picking a different rate sets that rate and selects the
    // device. Physical rate writes happen only on this explicit
    // action (and on entering/leaving DoP). The pipeline is stopped
    // first (a mid-run device-rate change breaks input) and
    // restarted after, so the tap aggregate follows the new rate.
    // On failure the previous selection/state is kept (and the
    // pipeline restored). In DoP mode only carrier rates are
    // enabled: picking one selects that device and DSD rate.
    // DoP device/rate pick during DoP output (v0.4.25): switch
    // device and/or DSD rate via a DoP restart. No system-default
    // write: hog mode keeps the default on another device for
    // the whole DoP session, and writing it only churns the
    // route (v0.4.24). The transition guard silences the old
    // device as a bystander and restores the new one if needed.
    @objc private func selectDoPDeviceRate(_ sender: NSMenuItem) {
        if transitionInProgress { return }
        cancelWakeReconnectByUser()
        guard let pair = sender.representedObject as? [NSNumber], pair.count == 2 else { return }
        let deviceID = AudioDeviceID(pair[0].uint32Value)
        let dsd = pair[1].intValue
        if deviceID == selectedOutputID && dsd == engineSnapshot.dsdRate
            && engineSnapshot.dopActive {
            rebuildMenu()
            return
        }
        selectedOutputID = deviceID
        persistSelectedDevice()
        dsdRate = dsd
        UserDefaults.standard.set(dsd, forKey: "lilin.dsdRate")
        passthrough.setDSDRate(dsd)
        lastNotice = nil
        lastError = nil
        lilinLog("DoP device/rate selected from menu: device \(deviceID) DSD\(dsd)")
        if engineSnapshot.running {
            startTapPassthrough()
        } else {
            // Picked rate lives in the engine only until the
            // next start; capture it so the snapshot (and
            // any checkmark reading it) stays in step.
            applyEngineSnapshot(passthrough.makeStateSnapshot())
            rebuildMenu()
        }
        scheduleDelayedRebuild()
    }

    @objc private func selectOutputRate(_ sender: NSMenuItem) {
        if transitionInProgress { return }
        cancelWakeReconnectByUser()
        if engineSnapshot.dopActive { rebuildMenu(); return }
        guard let pair = sender.representedObject as? [NSNumber], pair.count == 2 else { return }
        let deviceID = AudioDeviceID(pair[0].uint32Value)
        let rate = pair[1].doubleValue
        lastNotice = nil
        if outputMode == .dop {
            selectedOutputID = deviceID
            persistSelectedDevice()
            // Keep the OS default in sync with Lilin's selection
            // (v0.4.16), before the hog-mode DoP start.
            _ = setSystemDefaultOutputDevice(deviceID)
            // The picked PCM rate is not written in DoP mode;
            // the device is simply selected and plays at the
            // DSD rate chosen in its submenu (v0.4.25), or the
            // highest supported rate if that carrier is absent.
            lastError = nil
            lilinLog("DoP output device selected from menu: device \(deviceID) (DSD\(dsdRate) requested)")
            if engineSnapshot.running { startTapPassthrough() } else { rebuildMenu() }
            scheduleDelayedRebuild()
            return
        }
        var currentRate: Float64 = 0
        _ = getDeviceProperty(deviceID, kAudioDevicePropertyNominalSampleRate, &currentRate)
        if abs(rate - currentRate) < 1.0 {
            // Already at this rate: select only, never write the
            // rate. The system default output is still synced to
            // the selection (v0.4.16) before the restart, so the
            // DefaultOutput unit, Audio MIDI Setup, and the volume
            // keys all point at the device Lilin shows.
            selectedOutputID = deviceID
            persistSelectedDevice()
            _ = setSystemDefaultOutputDevice(deviceID)
            lastError = nil
            lilinLog("output selected at current rate: device \(deviceID) \(Int(rate))Hz (no rate write)")
            if engineSnapshot.running { startTapPassthrough() } else { rebuildMenu() }
            scheduleDelayedRebuild()
            return
        }
        let wasRunning = engineSnapshot.running
        if wasRunning {
            // Mute bystander devices first (v0.4.19): keep the
            // original mix from leaking across the stop /
            // change / restart.
            passthrough.beginTransitionGuard(exceptDeviceID: deviceID)
            passthrough.stop(fromTransition: true)
        }
        // Guarded change (v0.4.12): zero + mute the device
        // volume before the rate write, restore + verify after,
        // so a format-driven volume reset cannot blast.
        let devices = allAudioDevices()
        var targetDevice: AudioDeviceInfo? = nil
        for device in devices {
            if device.id == deviceID { targetDevice = device }
        }
        var rateSet = false
        if let target = targetDevice {
            rateSet = passthrough.performGuardedDeviceChange(
                output: target,
                label: "menu rate change to \(Int(rate))Hz") {
                setDeviceNominalSampleRate(deviceID, rate).ok
            }
        } else {
            rateSet = setDeviceNominalSampleRate(deviceID, rate).ok
        }
        if rateSet {
            selectedOutputID = deviceID
            persistSelectedDevice()
            _ = setSystemDefaultOutputDevice(deviceID)
            lastError = nil
            lilinLog("output rate set from menu: device \(deviceID) -> \(Int(rate))Hz, selected as output")
            if wasRunning { startTapPassthrough() } else { rebuildMenu() }
        } else {
            lilinLog("WARNING: failed to set device \(deviceID) nominal rate to \(Int(rate))Hz; keeping previous output selection")
            if wasRunning { startTapPassthrough() } else { rebuildMenu() }
        }
        scheduleDelayedRebuild()
    }
    // Bit-depth pick from the 量子化ビット submenu (v0.4.11, PCM
    // mode only; the item is disabled in DoP mode). Same pattern
    // as a rate change: stop the pipeline first (a mid-run format
    // change breaks the output unit), set the physical format at
    // the current rate, restart — the PCM safety fade-in applies
    // on restart. On failure the previous format is kept and the
    // pipeline restored.
    @objc private func selectBitDepth(_ sender: NSMenuItem) {
        if transitionInProgress { return }
        guard let n = sender.representedObject as? NSNumber else { return }
        let bits = n.intValue
        if outputMode == .dop { rebuildMenu(); return }
        let depths = deviceOutputBitDepths(selectedOutputID)
        if bits == depths.current {
            lilinLog("bit depth: \(bits)bit already current on device \(selectedOutputID) (no format write)")
            rebuildMenu()
            return
        }
        lastNotice = nil
        let wasRunning = engineSnapshot.running
        if wasRunning {
            // Mute bystander devices first (v0.4.19): keep the
            // original mix from leaking across the stop /
            // change / restart.
            passthrough.beginTransitionGuard(exceptDeviceID: selectedOutputID)
            passthrough.stop(fromTransition: true)
        }
        // Guarded change (v0.4.12): zero + mute before the
        // physical-format write, restore + verify after. This
        // is the bit-depth crossing from the 2026-12-12 report.
        let devices = allAudioDevices()
        var targetDevice: AudioDeviceInfo? = nil
        for device in devices {
            if device.id == selectedOutputID { targetDevice = device }
        }
        var depthSet = false
        if let target = targetDevice {
            depthSet = passthrough.performGuardedDeviceChange(
                output: target,
                label: "menu bit-depth change to \(bits)bit") {
                setDeviceOutputBitDepth(selectedOutputID, bits: bits)
            }
        } else {
            depthSet = setDeviceOutputBitDepth(selectedOutputID, bits: bits)
        }
        if depthSet {
            lastError = nil
            lilinLog("bit depth set from menu: device \(selectedOutputID) -> \(bits)bit")
        } else {
            lilinLog("WARNING: failed to set device \(selectedOutputID) bit depth to \(bits)bit; keeping previous format")
            lastNotice = "量子化ビットを\(bits)bitに変更できませんでした（ログ参照）"
        }
        if wasRunning { startTapPassthrough() } else { rebuildMenu() }
        scheduleDelayedRebuild()
    }
    @objc private func openLogAction() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/LilinMac.log")
        NSWorkspace.shared.open(url)
    }
    @objc private func restartAction() {
        // Menu restart only: ignored while a transition holds
        // the lock (v0.4.57) -- relaunching mid-staircase
        // would race the engine queue's fail-silent sequence
        // against the quit descent. The wake-reconnect auto
        // relaunch calls performRestart() directly, since its
        // verdict may run while a retry still holds the lock.
        if transitionInProgress {
            lilinLog("restart: ignored during transition")
            return
        }
        performRestart()
    }

    private func performRestart() {
        // Relaunch self (v0.4.50): descend the staircase first
        // via the normal quit path, then open a fresh instance.
        // Wait for this process to actually exit, plus 1 s,
        // before launching (v0.4.65). The old helper slept 1 s
        // from before the quit descent started; the descent
        // itself takes about that long (DoP -> PCM pause etc.),
        // so the new instance launched in the same second the
        // old one was still terminating, and the two overlapped
        // on Process Tap / device state (2026-12-17 log: quit
        // and launch in the same second). If termination hangs,
        // the helper simply keeps waiting; force-quitting the
        // old instance lets it proceed.
        let bundlePath = Bundle.main.bundlePath
        let pid = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c",
                          "while /bin/kill -0 \"$2\" 2>/dev/null; do sleep 0.1; done; sleep 1; exec /usr/bin/open -n \"$1\"",
                          "sh", bundlePath, String(pid)]
        lilinLog("restart: relaunch helper waiting for pid \(pid) to exit, then 1s")
        do {
            try task.run()
        } catch {
            // Do not quit into nothing: stay alive, log it, and
            // show the warning UI so the user can retry from
            // the menu (or quit manually).
            lilinLog("restart: FAILED to launch relaunch helper for \(bundlePath): \(error)")
            autoRestartingForReconnect = false
            needsRestart = true
            lastError = "アプリの再起動に失敗しました（ログ参照）"
            rebuildMenu()
            return
        }
        quitAction()
    }

    @objc private func quitAction() {
        // Do not stop here (v0.4.29): applicationWillTerminate
        // descends the layer staircase. Stopping directly left
        // the default parked on the speakers with volume
        // restored.
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
