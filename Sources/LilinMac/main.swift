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

// Localization (v0.5.0): UI strings live in
// Resources/<lang>.lproj/Localizable.strings under semantic
// keys; the language follows the OS setting (including the
// per-app language setting) and English is the fallback
// (CFBundleDevelopmentRegion). Logs stay English on purpose:
// they are for diagnosis and support. Device-detection
// strings (e.g. speaker names) are not UI text and are not
// localized.
func L(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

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
// the synchronous transition descent (hog release, rate/format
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

// Output volume scalars (master element 0 plus every output
// channel element) and mute, so DoP mode can pin unity gain
// and restore afterwards. Elements the device does not expose
// are simply absent from the result. The channel count comes
// from the stream configuration (v0.4.82): multichannel
// devices expose one scalar per channel (elements 1...N), and
// capturing only 1/2 left channels 3+ at whatever a transition
// reset them to -- and, on the KA11, a dropped element-2
// restore write left one ear silent because verification
// looked at the virtual main volume alone. At least the
// stereo pair is always probed, in case the stream
// configuration momentarily reports fewer channels during
// re-enumeration.
func deviceVolumeElements(_ device: AudioDeviceID) -> [UInt32] {
    let channels: Int = channelCount(
        device, scope: kAudioObjectPropertyScopeOutput)
    let last: Int = min(max(channels, 2), 128)
    var elements: [UInt32] = [0]
    for element in 1...last {
        elements.append(UInt32(element))
    }
    return elements
}

func deviceOutputVolumes(_ device: AudioDeviceID) -> [(element: UInt32, volume: Float32)] {
    var result: [(UInt32, Float32)] = []
    for element: UInt32 in deviceVolumeElements(device) {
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
    // All movement goes through transition(to:). Since
    // stage 4 (v0.4.78) every change is X -> Off -> Y:
    // teardown to Off (assertOff inside stop()), then
    // build the target directly from Off. Since stage 7
    // (v0.4.85) building DoP is direct too: no PCM leg
    // and no 1 s pause, on wake, at launch and on the
    // toggles alike.
    // The current layer is persisted on
    // every transition (lilin.restoreLayer), so quit/launch
    // and Lilin off/on restore exactly the layer they left.
    // lastOnLayer remembers the upper layer for Lilin-on.
    enum Layer: Int {
        case off = 0
        case pcm = 1
        case dop = 2
    }
    private var layer: Layer = .off
    // Intent / actual / suspended (state-design stage 3,
    // v0.4.77). intent is what the user wants (persisted
    // as lilin.intentLayer); actual mirrors the settled
    // layer; suspended holds sleep / wake-settling /
    // device-missing reasons. Sleep and wake reconcile
    // from these three; since stage 4 (v0.4.78) user
    // operations, launch restore and quit also execute
    // as X -> Off -> Y through transition(to:), and
    // every accepted layer/device
    // operation syncs intent first, so a wake wait can
    // never revive a state the user has since replaced.
    // DSP parameters (AGC, exciter, oversample, volume,
    // mute, bit depth) do not touch intent.
    enum SuspendReason: Hashable {
        case sleep
        case wakeSettling
        case deviceMissing
    }
    // Mapping to the pure model (StateMachine.swift,
    // stage 6): decision logic lives there and is
    // property-tested against a fake HAL.
    private func stateLayer(_ layer: Layer) -> StateLayer {
        switch layer {
        case .off: return .off
        case .pcm: return .pcm
        case .dop: return .dop
        }
    }
    private func layerFromState(_ layer: StateLayer) -> Layer {
        switch layer {
        case .off: return .off
        case .pcm: return .pcm
        case .dop: return .dop
        }
    }
    private func suspendKinds() -> Set<SuspendKind> {
        var kinds: Set<SuspendKind> = []
        if suspendedReasons.contains(.sleep) {
            kinds.insert(.sleep)
        }
        if suspendedReasons.contains(.wakeSettling) {
            kinds.insert(.wakeSettling)
        }
        if suspendedReasons.contains(.deviceMissing) {
            kinds.insert(.deviceMissing)
        }
        return kinds
    }
    private var intentLayer: Layer = .off
    private var actualLayer: Layer = .off
    private var suspendedReasons: Set<SuspendReason> = []
    private var reconcileGeneration = 0
    private var lastOnLayer: Layer = .pcm
    private var preSleepDeviceUID: String?
    // IOKit system-power registration (v0.4.71, third-party
    // review item 2). NSWorkspace.willSleepNotification does
    // not hold sleep until its handler returns, so the
    // synchronous descent to off in that handler had no
    // completion guarantee: the sleep boundary could cut it
    // off with hog mode / tap state half-descended, which is
    // one candidate for the state CoreAudio then refuses to
    // reconnect from this process after wake (OSStatus 35).
    // IORegisterForSystemPower closes that hole: the system
    // waits for IOAllowPowerChange (up to a 30 s timeout)
    // before sleeping, so acknowledging only after the
    // descent finishes guarantees the descent completes.
    // The NSWorkspace observers stay: didWake still drives
    // the wake restore, and the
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
    // Wake restore: before sleep the pipeline is torn
    // down to off with teardown(.sleep) -- IO stop, tap
    // destroy, verified volume restore, hog release only;
    // no PCM start and no nominal-rate or physical-format
    // write during the IOKit sleep hold (touching
    // IO/config there overlapped the driver config change
    // across DarkWake -> FullWake and the wake cold start
    // then hit OSStatus 35 before coreaudiod's StartIO;
    // coreaudiod log 2026-12-20). Nothing device-bound
    // crosses the sleep boundary.
    //
    // On wake the pre-sleep device must first look ready:
    // present by UID, output channels and a readable
    // nominal rate, DoP carrier formats visible (for a DoP
    // restore), with the same device id and rate on three
    // consecutive 1 s polls (at most 30 polls -- that is
    // the readiness wait, not a reconnect delay). Then
    // exactly one cold-start attempt runs in this process:
    // off -> DoP directly (stage 7, v0.4.85). The old
    // 30 s countdown, the three attempts and the quiet
    // relaunch on OSStatus 35 (A-1) were deleted in
    // v0.4.86: with the minimal sleep teardown, wake
    // restore succeeds in-process, so a failed attempt
    // simply settles at Off (warning UI if it was 35)
    // like a manual DoP failure -- no PCM fallback, no
    // retry. Sleeping again during the readiness wait or
    // the attempt keeps intent, so the next wake runs
    // the same single attempt.
    // Post-wake device-readiness wait (v0.4.74), held as
    // the generation that owns it instead of an
    // order-dependent boolean (stage 7 legacy cleanup,
    // v0.4.85): the poll carries the same generation, so
    // a stale poll can neither clear a newer wait nor be
    // mistaken for it. While set, the menu shows 再接続中
    // and the volume-display watcher stays detached
    // (derived below) until the device has been
    // re-resolved by UID, so no listener is recreated
    // against a stale pre-sleep device id.
    private var wakeReadinessGeneration: Int? = nil
    private var wakeReadinessInProgress: Bool {
        wakeReadinessGeneration != nil
    }
    // Derived, not stored: the volume-display watcher
    // must not re-attach against the stale pre-sleep
    // device id while asleep or while the readiness wait
    // is re-resolving the device. Every path that used
    // to clear a stored flag (wake with nothing to
    // restore, readiness ready/timeout, disconnect
    // reconcile, user takeover)
    // clears one of these two conditions instead.
    private var volumeDisplayWatcherSuspendedForSleep: Bool {
        suspendedReasons.contains(.sleep)
            || wakeReadinessInProgress
    }
    // Derived, not stored: a DoP disconnect noticed
    // while suspended for sleep must not replay the PCM
    // fallback afterwards and restart the pipeline the
    // sleep teardown just removed. The wake sequence
    // owns the restore; didWake clears .sleep before
    // any restore runs, exactly where the old stored
    // flag was cleared.
    private var suppressDoPFallbackForSleep: Bool {
        suspendedReasons.contains(.sleep)
    }
    // Set by startTapPassthrough when any start in the last
    // call failed with OSStatus 35 (v0.4.56): the DoP path
    // of this process is still poisoned in that case, even
    // though the failed build itself settled at Off.
    private var lastStartErrorWas35 = false
    // Whether the last start failure may be repeated by
    // the ascent retry (v0.5.1; see StartError.retryable).
    // Reset at every transition and set by
    // startTapPassthrough from the failure itself, so
    // finishTransition never keys the retry on a stale
    // verdict from an earlier start.
    private var lastStartErrorRetryable = true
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
    // path, whose synchronous transition descent restores the
    // device volume before exit. SIGKILL and crashes cannot
    // be caught; those still rely on the next-launch pending
    // volume restore. No LaunchAgent/KeepAlive: the app stays
    // a plain menu app the user starts and quits at will.
    private var terminationSignalSources: [DispatchSourceSignal] = []
    private var terminationSignalReceived = false
    private func detachVolumeDisplayWatcher() {
        if volumeDisplayDeviceID != 0 {
            for entry in volumeDisplayListeners {
                var address: AudioObjectPropertyAddress = entry.0
                AudioObjectRemovePropertyListenerBlock(
                    volumeDisplayDeviceID, &address,
                    DispatchQueue.main, entry.1)
            }
            lilinLog("volume display: watcher detached (device \(volumeDisplayDeviceID))")
        }
        volumeDisplayListeners = []
        volumeDisplayDeviceID = 0
    }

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
    // progress -- including ascent-retry waits -- both
    // toggles are greyed out and ignore
    // clicks, so a second toggle cannot interleave with a
    // half-finished transition. Since v0.4.57 device/rate/
    // bit-depth picks and oversample changes are likewise
    // rejected at their entry points while the lock is held
    // (their menu display is unchanged).
    private var transitionInProgress = false
    // Engine queue (v0.4.57, multithreading phase 1): one
    // serial queue runs layer transitions (teardown/build),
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
    // finishTransition after the transition completes.
    private let engineQueue = DispatchQueue(label: "lilin.engine")
    // True while a transition block executes on the engine
    // queue (main-thread flag; set before dispatch, cleared
    // in finishTransition).
    private var transitionWorkInFlight = false
    // Target of the transition holding the lock, including
    // retry waits. Sleep and quit read this
    // so they remember where the user was heading, not the
    // not-yet-settled layer.
    private var transitionTarget: Layer?
    // Engine-queue copy of the layer, read/written only on
    // the engine queue: a synchronous descent queued behind
    // an in-flight transition starts from wherever that
    // transition landed, even though the main-thread layer
    // has not been settled yet. The DoP-fallback handler
    // re-syncs it through the queue.
    private var engineLayer: Layer = .off
    // DoP-device disconnect noticed mid-transition, replayed
    // by finishTransition once the transition settles.
    private var pendingDoPFallbackMessage: String?
    // Engine state snapshot for the menu (v0.4.59,
    // multithreading phase 3): menu construction and the
    // status icon read only this main-thread copy, never the
    // engine's live fields, so a rebuild during a transition
    // cannot catch a half-finished transition and flicker.
    // Updated at settled points only: finishTransition
    // (snapshot captured on the engine queue at transition
    // end), onStateChange notifications, after synchronous
    // main-thread restarts / mute, and the delayed refresh
    // after a start. Lightweight setters (exciter, AGC, DoP
    // volume, mute gain) keep writing the engine directly.
    private var engineSnapshot = EngineStateSnapshot(
        running: false, dopActive: false, dsdRate: 128,
        muted: false, safetyNotice: nil, outputDevice: nil,
        pipelineSampleRate: 0, sequence: 0)
    // Bumped when a wake readiness wait is scheduled,
    // superseded or cancelled, so a deferred poll or
    // attempt cannot outlive the latest operation.
    private var wakeWaitGeneration = 0

    // User settings (UserDefaults). Defaults match production:
    // oversample ×128, exciter 0.1, AGC standard.
    private let oversampleOptions = [64, 128, 256]
    private var oversampleLabels: [String] {
        [L("option.oversample64"), L("option.oversample128"),
         L("option.oversample256")]
    }
    private let exciteOptions: [Float] = [0.0, 0.10, 0.20]
    // Labels renamed v0.4.11: 0.1 = 標準, 0.2 = 強 (values and
    // the persisted setting are unchanged).
    private var exciteLabels: [String] {
        [L("option.off"), L("option.standard"), L("option.strong")]
    }
    private var agcLabels: [String] { // mode 0/1/2
        [L("option.off"), L("option.standard"), L("option.leveling")]
    }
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

    private func suspendedDescription() -> String {
        var parts: [String] = []
        if suspendedReasons.contains(.sleep) {
            parts.append("sleep")
        }
        if suspendedReasons.contains(.wakeSettling) {
            parts.append("wakeSettling")
        }
        if suspendedReasons.contains(.deviceMissing) {
            parts.append("deviceMissing")
        }
        return parts.isEmpty ? "none" : parts.joined(separator: ",")
    }

    private func setIntent(_ target: Layer, source: String,
                           bumpGeneration: Bool = false) {
        if bumpGeneration {
            reconcileGeneration += 1
        }
        let changed: Bool = intentLayer != target
        intentLayer = target
        let d = UserDefaults.standard
        d.set(target.rawValue, forKey: "lilin.intentLayer")
        if target != .off {
            lastOnLayer = target
            d.set(target.rawValue, forKey: "lilin.lastOnLayer")
        }
        if changed || bumpGeneration {
            lilinLog("reconcile: intent=\(intentLayer) actual=\(actualLayer) suspended=\(suspendedDescription()) generation=\(reconcileGeneration) (source=\(source))")
        }
    }

    // Keep the Lilin-on return layer consistent with the
    // selected device (v0.5.1). lastOnLayer can remember
    // DoP from a DAC session while the selection has since
    // moved to a device without a DoP carrier (DAC
    // unplugged while Lilin was off, launch or default
    // follow landing on the speakers): the menu then
    // shows DSD off / unsupported, yet Lilin-on still
    // tried to build DoP there, failed, and -- with the
    // DSD toggle disabled on that device -- left no menu
    // path back to PCM. Downgrade the remembered layer
    // to PCM and persist it, so display and return layer
    // agree; reconnecting the DAC does not revive DoP by
    // itself (the DSD toggle re-enters it), matching the
    // disconnect policy. A stale or rate-0 ghost
    // selection is left alone: the start path re-resolves
    // it by UID, and a device still re-enumerating must
    // not lose the remembered layer on a transient empty
    // format query. Main thread only. Returns true when
    // the selected device is present and DoP-unsupported
    // (downgrading lastOnLayer if it remembered DoP), so
    // the launch path can also reconcile a remembered
    // DoP intent whose lastOnLayer was already PCM.
    @discardableResult
    private func reconcileLastOnLayerWithSelectedDevice(
        source: String) -> Bool {
        guard selectedOutputID != 0 else { return false }
        var selected: AudioDeviceInfo? = nil
        for device in allAudioDevices() {
            if device.id == selectedOutputID
                && device.outputChannels > 0
                && device.sampleRate > 0 {
                selected = device
            }
        }
        guard let selected = selected else { return false }
        guard deviceSupportedDSDRates(selected.id).isEmpty
        else { return false }
        if lastOnLayer == .dop {
            lastOnLayer = .pcm
            UserDefaults.standard.set(
                Layer.pcm.rawValue, forKey: "lilin.lastOnLayer")
            lilinLog("reconcile: selected device \(selected.name) (id \(selected.id)) does not support DoP; lastOnLayer dop -> pcm (source=\(source))")
        }
        return true
    }

    // Sleep/wake reconcile verdict (stage 3): want is
    // off while suspended, otherwise intent. The actual
    // descent / cold-start machinery is unchanged in
    // this stage; this is the single place that decides
    // and logs what sleep/wake are reconciling toward.
    @discardableResult
    private func reconcileSleepWake(event: String) -> Layer {
        let want: Layer = layerFromState(
            ReconcilePlanner.want(
                intent: stateLayer(intentLayer),
                suspended: suspendKinds()))
        lilinLog("reconcile: event=\(event) intent=\(intentLayer) actual=\(actualLayer) suspended=\(suspendedDescription()) want=\(want) generation=\(reconcileGeneration)")
        return want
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
        // Launch restore reads intent directly (stage 7
        // legacy cleanup, v0.4.85): the old restoreLayer
        // transition ascent (off -> PCM -> pause -> DoP)
        // is gone, and intent is built directly from Off.
        // restoreLayer is still written on settled
        // transitions / quit / sleep as a downgrade
        // mirror, and read here only to migrate settings
        // written before intent existed.
        var migratedIntent: Layer = .pcm
        if d.object(forKey: "lilin.restoreLayer") != nil {
            migratedIntent = Layer(
                rawValue: d.integer(forKey: "lilin.restoreLayer")) ?? .pcm
        } else if d.object(forKey: "lilin.wasRunning") != nil {
            // Migrate from the v0.4.27/28 keys.
            if d.bool(forKey: "lilin.wasRunning") {
                let mode = OutputMode(
                    rawValue: d.integer(forKey: "lilin.restoreOutputMode")) ?? .pcm
                migratedIntent = (mode == .dop) ? .dop : .pcm
            } else {
                migratedIntent = .off
            }
        }
        if d.object(forKey: "lilin.lastOnLayer") != nil {
            let v = Layer(rawValue: d.integer(forKey: "lilin.lastOnLayer")) ?? .pcm
            lastOnLayer = (v == .off) ? .pcm : v
        } else if migratedIntent != .off {
            lastOnLayer = migratedIntent
        }
        if d.object(forKey: "lilin.intentLayer") != nil {
            intentLayer = Layer(
                rawValue: d.integer(forKey: "lilin.intentLayer"))
                ?? migratedIntent
        } else {
            intentLayer = migratedIntent
        }
        actualLayer = .off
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
        // listeners and safety timers share the transition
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
                // Mid-transition notifications (PCM stopped,
                // DoP not yet started, ...) are dropped: the
                // snapshot finishTransition applies at
                // transition end is newer and complete, and
                // showing the intermediate state is exactly
                // the flicker phase 3 removes. The status
                // line shows the transition meanwhile.
                if self.transitionWorkInFlight { return }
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
        passthrough.isTransitionWorkRunning = { [weak self] in
            self?.transitionWorkInFlight ?? false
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
    // transition, so the capture is settled state; if a
    // transition has started by the time it reaches main, it
    // is dropped and finishTransition's snapshot wins.
    // Engine -> main is async only, as everywhere.
    private func refreshEngineSnapshot() {
        let engine = passthrough
        engineQueue.async { [weak self] in
            let snapshot = engine.makeStateSnapshot()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if self.transitionWorkInFlight { return }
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
    // only. Mid-transition this is deferred (finishTransition
    // replays it once the transition settles) so the restart
    // cannot interleave with the engine queue's sequence --
    // the order the old main-thread listener produced by
    // queueing behind the synchronous transition.
    private func handleDoPFallback(_ message: String) {
        if suppressDoPFallbackForSleep {
            // Sleep teardown (v0.4.74): the pipeline was
            // deliberately torn down to off; restarting PCM
            // here would carry a live pipeline across the
            // sleep boundary again. The wake sequence owns
            // the restore.
            pendingDoPFallbackMessage = nil
            lilinLog("DoP fallback suppressed during sleep teardown: \(message)")
            return
        }
        if transitionWorkInFlight {
            pendingDoPFallbackMessage = message
            lilinLog("DoP fallback deferred until transition settles: \(message)")
            return
        }
        lilinLog("DoP fallback: \(message)")
        // Cancel any retry continuation still holding the
        // lock: without the generation bump it would
        // re-ascend toward the disconnected device after
        // this fallback restarted PCM (v0.4.57).
        transitionGeneration += 1
        transitionInProgress = false
        transitionTarget = nil
        transitionRetries = 0
        outputMode = .pcm
        if layer == .dop { layer = .pcm }
        actualLayer = layer
        // Disconnect fallback is the settled policy in
        // this stage (stage 4/5 revisit deviceMissing
        // suspension): intent follows actual so sleep
        // does not revive DoP on a vanished device.
        setIntent(layer, source: "DoP disconnect fallback")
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
        // block is queued ahead of any later transition.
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
        // The remembered device may be gone (DAC unplugged
        // while quit/off) and the selection may have landed
        // on a DoP-unsupported device: reconcile the return
        // layer, and a remembered DoP intent with it, to
        // PCM before building anything (v0.5.1), like the
        // awake/sleep disconnect policy. Building DoP on
        // the speakers could only fail deterministically.
        if reconcileLastOnLayerWithSelectedDevice(
            source: "launch"), intentLayer == .dop {
            setIntent(.pcm,
                      source: "launch selected device does not support DoP")
        }
        if intentLayer != .off && selectedOutputID != 0 && selectedOutputID != defOut {
            // Default was a leftover virtual device; point the OS
            // at the real device Lilin is about to use (v0.4.16).
            _ = setSystemDefaultOutputDevice(selectedOutputID)
        }
        registerDefaultOutputListener()
        registerSleepWakeObservers()
        // Build the remembered intent directly from Off
        // (stage 7): off stays off, DoP is built without
        // a PCM leg.
        outputMode = .pcm
        passthrough.setOutputMode(.pcm)
        layer = .off
        rebuildMenu()
        // Retired wake-reconnect state (v0.4.86): the
        // 30 s countdown / three attempts / quiet relaunch
        // are deleted, so keys left by an older version
        // are cleared and ignored. Intent (already DoP if
        // the old sequence relaunched mid-flight) is built
        // directly below, exactly once.
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "lilin.wakeReconnectPending")
        defaults.removeObject(forKey: "lilin.wakeReconnectAttempts")
        defaults.removeObject(forKey: "lilin.wakeReconnectDeviceUID")
        defaults.removeObject(forKey: "lilin.wakeReconnectImmediate")
        actualLayer = .off
        reconcileSleepWake(event: "launch")
        lilinLog("launch: restoring intent \(intentLayer)")
        // Async since v0.4.57: the transition runs on the
        // engine queue.
        transition(to: intentLayer)
    }

    // Sleep/wake: tear the pipeline down to off before
    // sleep with teardown(.sleep) (no PCM start, no
    // rate/format writes during the hold) and, after wake
    // and the readiness wait, cold-start back in this
    // same process. Since v0.4.71 the descent is
    // registered with IOKit system power
    // (registerSystemPowerNotifications) so sleep is held
    // until the descent completes; the NSWorkspace
    // observer below remains as fallback and for didWake.
    private func registerSleepWakeObservers() {
        registerSystemPowerNotifications()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification,
                           object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            lilinLog("sleep: willSleepNotification received (suspended=\(self.suspendedDescription()))")
            self.prepareForSleep(source: "nsWorkspace")
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification,
                           object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            // Reconcile (stage 3): wake clears the sleep
            // suspension; intent (synced by every user
            // operation, unchanged by sleep) is the
            // restore target.
            self.reconcileGeneration += 1
            self.suspendedReasons.remove(.sleep)
            let target = self.intentLayer
            if target != .off {
                self.suspendedReasons.insert(.wakeSettling)
            } else {
                self.suspendedReasons.remove(.wakeSettling)
                self.suspendedReasons.remove(.deviceMissing)
            }
            self.reconcileSleepWake(event: "didWake")
            lilinLog("wake: cold-starting back to \(target) (same process)")
            if target == .dop && self.layer != .dop {
                self.beginWakeDoPColdStart()
            } else if target == .pcm && self.layer == .off {
                self.beginWakePCMColdStart()
            } else {
                // Off before sleep (or the descent did not
                // settle where expected): nothing to
                // restore. The display watcher may attach
                // again; rebuild re-resolves it against the
                // current selection.
                if let uid = self.preSleepDeviceUID {
                    for device in allAudioDevices() {
                        if device.uid == uid
                            && device.outputChannels > 0 {
                            self.selectedOutputID = device.id
                        }
                    }
                }
                self.suspendedReasons.remove(.wakeSettling)
                self.suppressDefaultFollowUntil =
                    Date().addingTimeInterval(5.0)
                self.reconcileSleepWake(event: "didWake nothing to restore")
                self.rebuildMenu()
            }
        }
    }

    // Wake cold start for a DoP restore. Main thread
    // only, called from didWake when intent is DoP. Wait
    // for the pre-sleep device to look ready, then make
    // the single DoP attempt from off in this process
    // (v0.4.86: no countdown, no retries, no relaunch).
    private func beginWakeDoPColdStart() {
        if wakeReadinessInProgress {
            lilinLog("wake: device readiness wait already under way; ignoring duplicate wake")
            return
        }
        setIntent(.dop, source: "wake DoP cold start")
        suspendedReasons.insert(.wakeSettling)
        // Do not follow system-default changes while the
        // device re-enumerates; the readiness poll
        // re-resolves the pre-sleep device by UID itself.
        // The attempt verdict narrows this back to 5 s.
        suppressDefaultFollowUntil = Date().addingTimeInterval(40)
        wakeWaitGeneration += 1
        let generation = wakeWaitGeneration
        wakeReadinessGeneration = generation
        lilinLog("wake: cold start; waiting for pre-sleep device readiness (single attempt, same process)")
        rebuildMenu()
        waitForWakeDevice(target: .dop,
                          uid: preSleepDeviceUID,
                          generation: generation,
                          pollsLeft: 29,
                          stablePolls: 0,
                          lastDeviceID: 0,
                          lastRate: 0)
    }

    // Wake cold start for a PCM restore (v0.4.74): the
    // pre-sleep layer was PCM and the pipeline was torn
    // down to off, so wait for the same device readiness
    // and cold-start PCM in this process. No attempt
    // counting: a PCM start failure keeps the existing
    // ascent-retry / warning behavior.
    private func beginWakePCMColdStart() {
        if wakeReadinessInProgress {
            lilinLog("wake: device readiness wait already under way; ignoring duplicate wake")
            return
        }
        setIntent(.pcm, source: "wake PCM cold start")
        suspendedReasons.insert(.wakeSettling)
        suppressDefaultFollowUntil = Date().addingTimeInterval(40)
        wakeWaitGeneration += 1
        let generation = wakeWaitGeneration
        wakeReadinessGeneration = generation
        lilinLog("wake: cold start; waiting for pre-sleep device readiness (PCM, same process)")
        rebuildMenu()
        waitForWakeDevice(target: .pcm,
                          uid: preSleepDeviceUID,
                          generation: generation,
                          pollsLeft: 29,
                          stablePolls: 0,
                          lastDeviceID: 0,
                          lastRate: 0)
    }

    // Sleep-time disconnect reconcile (v0.4.80): the
    // pre-sleep device was unplugged during sleep. Once
    // that is confirmed (five consecutive absent polls
    // with the system default already moved to a real
    // other device, or the readiness wait has
    // run out), behave exactly like an awake disconnect:
    // move the selection to the system default
    // output (typically the built-in speakers) and build
    // PCM there. Intent becomes PCM, not DoP: replugging
    // the device later returns PCM via default-output
    // follow, and DoP is re-entered only by the user --
    // the same settled policy as handleDoPFallback. The
    // saved selected-device UID is deliberately NOT
    // overwritten (awake default-follow does not persist
    // either), so the remembered device is still the
    // pre-sleep one. Returns false when no usable
    // candidate exists yet (early confirmation requires
    // the default output itself to have settled on a
    // real other device; the exhausted-wait callers may
    // fall back to any real output). Main thread only.
    private func reconcileWakeDeviceDisconnect(
        target: Layer, missingUID: String?,
        requireDefaultCandidate: Bool,
        source: String) -> Bool {
        let devices = allAudioDevices()
        let defOut = defaultOutputDeviceID()
        var candidate: AudioDeviceInfo? = nil
        for device in devices {
            if device.id == defOut
                && device.outputChannels > 0
                && device.sampleRate > 0
                && !device.isBlackHole
                && !device.isTapAggregate
                && device.uid != missingUID {
                candidate = device
            }
        }
        if candidate == nil && !requireDefaultCandidate {
            for device in devices {
                if device.outputChannels > 0
                    && device.sampleRate > 0
                    && !device.isBlackHole
                    && !device.isTapAggregate
                    && device.uid != missingUID {
                    candidate = device
                    break
                }
            }
        }
        guard let candidate = candidate else {
            lilinLog("wake disconnect: no usable fallback output yet (default=\(defOut), requireDefault=\(requireDefaultCandidate), source=\(source)); not confirmed")
            return false
        }
        lilinLog("wake disconnect: pre-sleep device gone during sleep (target was \(target), source=\(source)); reconciling to PCM on \(candidate.name) (id \(candidate.id)), like an awake disconnect")
        wakeReadinessGeneration = nil
        suspendedReasons.remove(.wakeSettling)
        suspendedReasons.remove(.deviceMissing)
        // Retire any queued readiness poll or deferred
        // attempt.
        wakeWaitGeneration += 1
        // Release the 40 s default-follow suppression the
        // wake wait held: the selection is about to match
        // the default, and later external changes (the
        // device being replugged) must be followed again.
        // The PCM start re-suppresses briefly (2 s) for
        // its own route writes.
        suppressDefaultFollowUntil = Date()
        selectedOutputID = candidate.id
        outputMode = .pcm
        UserDefaults.standard.set(OutputMode.pcm.rawValue,
                                  forKey: "lilin.outputMode")
        passthrough.setOutputMode(.pcm)
        lastError = nil
        transitionRetries = 0
        setIntent(.pcm, source: "wake device disconnect")
        reconcileSleepWake(event: "wake device disconnect")
        if layer == .pcm && engineSnapshot.running,
           let out = engineSnapshot.outputDevice,
           out.id == candidate.id {
            // Already playing PCM on the fallback device
            // already: nothing to rebuild.
            rebuildMenu()
        } else {
            if layer == .pcm {
                // Settled PCM but not running on the
                // candidate (stale/vanished selection):
                // re-enter through Off so the transition
                // machinery (and its ascent retry) builds
                // PCM on the candidate instead of treating
                // PCM -> PCM as already done.
                layer = .off
                actualLayer = .off
                engineQueue.async { [weak self] in
                    self?.engineLayer = .off
                }
            }
            transition(to: .pcm)
        }
        return true
    }

    // Device-readiness poll after wake (v0.4.74). One
    // poll per second, at most 30: the pre-sleep device
    // (by UID; ids change on re-enumeration) must be
    // present with output channels and a readable nominal
    // rate, its available-rate list must be visible, and
    // for a DoP restore its carrier formats must be
    // visible too -- with the same device id and rate on
    // three consecutive polls. The rate-stability part is
    // the point: log evidence showed the DAC rate still
    // snapping back (352.8 -> 88.2 kHz) a second after
    // wake, so a single sighting is not readiness. Every
    // poll is logged, so the log shows what the device
    // looked like before the attempt.
    // A user operation or sleeping again bumps the
    // generation and cancels the wait. Absence is
    // counted separately from instability (v0.4.80): a
    // device that is visible but not yet stable keeps
    // the full 30-poll wait (that wait is the OSStatus
    // 35 countermeasure), while five consecutive absent
    // polls with the system default already settled on
    // a real other device confirm a sleep-time
    // disconnect and reconcile to PCM on that device
    // (reconcileWakeDeviceDisconnect) instead of
    // polling the full 30 s and staying off. If the
    // default has not settled yet, polling continues
    // to the 30-poll limit, where the same reconcile
    // runs with any real output as fallback. Main
    // thread only.
    private func waitForWakeDevice(target: Layer,
                                   uid: String?,
                                   generation: Int,
                                   pollsLeft: Int,
                                   stablePolls: Int,
                                   lastDeviceID: AudioDeviceID,
                                   lastRate: Double,
                                   missingPolls: Int = 0) {
        if generation != wakeWaitGeneration {
            return
        }
        if transitionWorkInFlight {
            // A transition is still settling (e.g. queued
            // from before sleep): wait for it without
            // consuming a readiness poll, as
            // attemptWakeDoPRestore defers its attempt.
            lilinLog("wake readiness: transition work running; deferring poll 1s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self else { return }
                self.waitForWakeDevice(target: target,
                                       uid: uid,
                                       generation: generation,
                                       pollsLeft: pollsLeft,
                                       stablePolls: stablePolls,
                                       lastDeviceID: lastDeviceID,
                                       lastRate: lastRate,
                                       missingPolls: missingPolls)
            }
            return
        }
        var found: AudioDeviceInfo? = nil
        let devices = allAudioDevices()
        if let uid = uid {
            for device in devices {
                if device.uid == uid && device.outputChannels > 0 {
                    found = device
                }
            }
        } else {
            // No remembered UID: fall back to the current
            // selection; the start itself re-resolves by
            // the saved UID.
            for device in devices {
                if device.id == selectedOutputID
                    && device.outputChannels > 0 {
                    found = device
                }
            }
        }
        var ready = false
        var present = false
        var stable = 0
        if let device = found {
            // Keep the selection on the fresh device id
            // during the wait, so the menu/slider never
            // address the stale pre-sleep id.
            selectedOutputID = device.id
            present = device.sampleRate > 0
            let ratesVisible =
                !availableSampleRates(device.id).isEmpty
            var formatsVisible = true
            if target == .dop {
                formatsVisible =
                    !deviceSupportedDSDRates(device.id).isEmpty
            }
            if present && ratesVisible && formatsVisible {
                if device.id == lastDeviceID
                    && abs(device.sampleRate - lastRate) < 1.0 {
                    stable = stablePolls + 1
                } else {
                    stable = 1
                }
                ready = stable >= 3
            }
            lilinLog("wake readiness: device \(device.name) id=\(device.id) rate=\(device.sampleRate) ratesVisible=\(ratesVisible) formatsVisible=\(formatsVisible) stable=\(stable)/3 pollsLeft=\(pollsLeft)")
        } else {
            lilinLog("wake readiness: pre-sleep device not yet visible (pollsLeft=\(pollsLeft), missingPolls=\(missingPolls + 1))")
        }
        // Absent = not found at all, or found only as a
        // rate-0 ghost during re-enumeration (observed
        // 2026-12-20: one blank-name/rate-0 sighting,
        // then invisible). Visible-but-unstable resets
        // the count and keeps the full wait.
        let missingPollsNow: Int = present ? 0 : missingPolls + 1
        if ready, let device = found {
            if wakeReadinessGeneration == generation {
                wakeReadinessGeneration = nil
            }
            selectedOutputID = device.id
            suspendedReasons.remove(.wakeSettling)
            suspendedReasons.remove(.deviceMissing)
            reconcileSleepWake(event: "wake readiness ready")
            lilinLog("wake readiness: device ready (id=\(device.id) rate=\(device.sampleRate)); cold-starting to \(target)")
            if target == .dop {
                attemptWakeDoPRestore()
            } else {
                transition(to: .pcm)
            }
            return
        }
        if missingPollsNow >= 5 && pollsLeft > 0 {
            // Five consecutive absent polls (~5 s grace
            // for re-enumeration): confirm the sleep-time
            // disconnect only if the system default has
            // already settled on a real other device.
            // Otherwise keep polling to the limit below.
            if reconcileWakeDeviceDisconnect(
                target: target, missingUID: uid,
                requireDefaultCandidate: true,
                source: "readiness absent x\(missingPollsNow)") {
                return
            }
        }
        if pollsLeft <= 0 {
            if wakeReadinessGeneration == generation {
                wakeReadinessGeneration = nil
            }
            suppressDefaultFollowUntil =
                Date().addingTimeInterval(5.0)
            suspendedReasons.remove(.wakeSettling)
            if present, let device = found {
                suspendedReasons.remove(.deviceMissing)
                reconcileSleepWake(event: "wake readiness timeout, attempting anyway")
                // Present but never stable for three polls
                // in 30 s: attempt anyway. The single
                // attempt's own verdict is more informative
                // than staying off, and the log shows
                // readiness never settled.
                selectedOutputID = device.id
                lilinLog("wake readiness: WARNING device present but not stable after 30 polls; cold-starting to \(target) anyway")
                if target == .dop {
                    attemptWakeDoPRestore()
                } else {
                    transition(to: .pcm)
                }
            } else if reconcileWakeDeviceDisconnect(
                target: target, missingUID: uid,
                requireDefaultCandidate: false,
                source: "readiness absent after 30 polls") {
                // Device gone (unplugged during sleep)
                // and the early confirmation never saw a
                // settled default: the wait is exhausted,
                // so any real output (usually the
                // speakers) is the fallback now. The
                // remembered selection
                // UID not overwritten (see reconcile).
            } else {
                // No usable output at all: stay off. The
                // remembered selection is not overwritten.
                lilinLog("wake readiness: pre-sleep device not found after 30 polls and no fallback output; staying off")
                suspendedReasons.insert(.deviceMissing)
                lastOnLayer = .pcm
                setIntent(.off, source: "wake device missing")
                reconcileSleepWake(event: "wake device missing")
                rebuildMenu()
            }
            return
        }
        let nextID: AudioDeviceID = found?.id ?? 0
        let nextRate: Double = found?.sampleRate ?? 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self else { return }
            self.waitForWakeDevice(target: target,
                                   uid: uid,
                                   generation: generation,
                                   pollsLeft: pollsLeft - 1,
                                   stablePolls: stable,
                                   lastDeviceID: nextID,
                                   lastRate: nextRate,
                                   missingPolls: missingPollsNow)
        }
    }

    // Pre-sleep descent (v0.4.31 body, extracted v0.4.71,
    // to off since v0.4.74, minimal/direct from DoP since
    // v0.4.75). Idempotent per
    // sleep cycle: the IOKit will-sleep message and
    // NSWorkspace.willSleepNotification both land here,
    // and only the first one runs the descent. The
    // .sleep suspension itself is the idempotence marker
    // (stage 7 legacy cleanup): it is inserted below and
    // removed only on didWake (see the has-powered-on
    // case for why not there), so a second notification
    // in the same cycle sees it and skips. Main thread
    // only.
    private func prepareForSleep(source: String) {
        if suspendedReasons.contains(.sleep) {
            lilinLog("sleep: descent already done for this sleep cycle (source=\(source)); skipping")
            return
        }
        // Reconcile (stage 3): sleep suspends; intent is
        // NOT rewritten by sleeping, including sleeping
        // again during the readiness wait
        // (the v0.4.76 bug class: the restore target is
        // intent, not a flag-order-dependent derivation).
        // The old derivation below is kept only as a
        // guard for internal paths that have not synced
        // intent yet in this stage; a mismatch is logged
        // and intent is corrected to the guard value so
        // wake cannot strand a pending sequence.
        reconcileGeneration += 1
        suspendedReasons.insert(.sleep)
        suspendedReasons.remove(.wakeSettling)
        // Invalidate any wake-attempt verdict or readiness
        // poll still queued on main (v0.4.57): if sleep
        // intervenes, the post-wake sequence owns the
        // state, not the stale continuation.
        wakeWaitGeneration += 1
        let deviceWaitWasInProgress = wakeReadinessInProgress
        wakeReadinessGeneration = nil
        var guardTarget: Layer = intentLayer
        if deviceWaitWasInProgress {
            // Sleeping again during the readiness wait:
            // intent still holds the restore target
            // (stage 3 makes this structural; v0.4.76
            // fixed the flag order that used to lose it).
            lilinLog("sleep: readiness wait in flight; remembering \(intentLayer)")
        } else if intentLayer == .off {
            // Guard only: an in-flight transition heading
            // somewhere intent has not recorded.
            guardTarget = transitionTarget ?? layer
        }
        if guardTarget != intentLayer {
            lilinLog("reconcile: sleep guard target \(guardTarget) != intent \(intentLayer); correcting intent")
            setIntent(guardTarget, source: "sleep guard")
        }
        let layerBeforeSleep: Layer = intentLayer
        reconcileSleepWake(event: "willSleep")
        // Capture the actual selected device's UID while
        // it is still enumerable; the saved UID is only a
        // fallback (a default-output follow may have moved
        // the selection without persisting it).
        var selectedUID: String? = nil
        for device in allAudioDevices() {
            if device.id == selectedOutputID
                && device.outputChannels > 0 {
                selectedUID = device.uid
            }
        }
        preSleepDeviceUID = selectedUID
            ?? UserDefaults.standard.string(
                forKey: "lilin.selectedOutputUID")
        suppressDefaultFollowUntil = Date().addingTimeInterval(3600)
        pendingDoPFallbackMessage = nil
        lilinLog("sleep: descending from \(layerBeforeSleep) to off before sleep (source=\(source), teardown .sleep)")
        // Tear down to off synchronously, queued behind
        // any in-flight transition work on the engine queue
        // and waited for, so nothing is carried across the
        // sleep boundary half-torn-down. Descend-only: a
        // failed ascent that landed at off is not restarted
        // just before sleeping. Running it even when
        // already off cancels any pause/retry continuation
        // that would otherwise fire after wake. The .sleep
        // flavor starts nothing and writes no device
        // configuration, from any layer.
        transitionSynchronously(to: .off, descendOnly: true,
                                teardownFlavor: .sleep)
        // Detach the remaining device-bound listeners on
        // main (v0.4.74): the volume-key watcher (parked
        // speakers, DoP only -- already gone once the
        // snapshot settles off DoP) and the volume-display
        // watcher, which otherwise stays registered
        // against the pre-sleep device id across sleep.
        // The system-default-output listener stays: it is
        // registered on the system object, not a device,
        // and its follow is suppressed until wake.
        detachVolumeDisplayWatcher()
        syncVolumeKeyWatcher()
        // End the bystander transition guard now rather
        // than on its 0.5 s timer, which the sleep
        // boundary could cut: bystander volumes/mutes are
        // restored before sleep, as in a plain Lilin-off.
        engineQueue.sync {
            self.passthrough.endTransitionGuardNow()
        }
        if layerBeforeSleep != .off {
            lastOnLayer = layerBeforeSleep
            UserDefaults.standard.set(
                lastOnLayer.rawValue,
                forKey: "lilin.lastOnLayer")
        }
        UserDefaults.standard.set(layerBeforeSleep.rawValue,
                                  forKey: "lilin.restoreLayer")
        actualLayer = layer
        reconcileSleepWake(event: "sleep teardown complete")
        lilinLog("sleep: teardown (.sleep) complete (layer=\(layer), restore target=\(layerBeforeSleep))")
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
            // strand the app at off with a wake sequence that
            // never fires. The descent runs on will-sleep,
            // which follows if sleep actually proceeds.
            lilinLog("power: kIOMessageCanSystemSleep; allowing (descent waits for will-sleep)")
            allowPowerChange(argument)
        case ioMessageSystemWillSleep:
            // Sleep is now non-abortable and held until we
            // acknowledge. Run the same synchronous descent
            // as the NSWorkspace path, then acknowledge, so
            // hog/tap/volume state is fully settled at off
            // before the sleep boundary (review item 2).
            let started = Date()
            lilinLog("power: kIOMessageSystemWillSleep received (suspended=\(suspendedDescription())); holding sleep for descent")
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
            // Log only. The .sleep suspension is cleared in
            // didWake, not here: a dark wake can deliver
            // has-powered-on without the wake-reconnect
            // sequence starting, and clearing here would let
            // the next will-sleep re-run prepareForSleep and
            // overwrite intent (.dop) with the descended
            // .off, losing the DoP restore on the real wake.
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

    // User took over during the readiness wait (toggle /
    // device pick): the latest operation wins, so retire
    // the queued poll / deferred attempt. There is no
    // countdown to cancel any more (v0.4.86); this only
    // keeps a stale wake continuation from overriding
    // the user's chosen state.
    private func cancelWakeWaitByUser() {
        if wakeReadinessInProgress {
            // Release the readiness wait's default-follow
            // suppression so the user's pick is followed.
            suppressDefaultFollowUntil = Date()
        }
        reconcileGeneration += 1
        suspendedReasons.remove(.wakeSettling)
        suspendedReasons.remove(.deviceMissing)
        wakeWaitGeneration += 1
        wakeReadinessGeneration = nil
    }

    // The single DoP attempt of a wake restore: the
    // same-process cold start from off after the
    // readiness wait. A missing pre-sleep device here is
    // a real disconnect -- readiness already waited for
    // it -- and reconciles like an awake disconnect.
    private func attemptWakeDoPRestore() {
        if transitionWorkInFlight {
            // A transition is still executing on the engine
            // queue. Deferring by 1 s (still the same single
            // attempt) serializes behind it; the generation
            // check keeps a user takeover / re-sleep during
            // the deferral effective.
            let generation = wakeWaitGeneration
            lilinLog("wake restore: transition work running; deferring attempt 1s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self,
                      generation == self.wakeWaitGeneration
                else { return }
                self.attemptWakeDoPRestore()
            }
            return
        }
        if layer == .dop {
            rebuildMenu()
            return
        }
        // Confirm the pre-sleep device is still there (by
        // UID; ids change on re-enumeration). If it is
        // gone, it was unplugged during sleep: reconcile
        // like an awake disconnect (v0.4.80, shared with
        // the readiness wait) -- PCM on the system
        // default, remembered selection UID not
        // overwritten.
        if let uid = preSleepDeviceUID {
            let devices = allAudioDevices()
            var alive: AudioDeviceInfo? = nil
            for device in devices {
                if device.uid == uid && device.outputChannels > 0 {
                    alive = device
                }
            }
            if let device = alive {
                selectedOutputID = device.id
            } else if reconcileWakeDeviceDisconnect(
                target: .dop, missingUID: uid,
                requireDefaultCandidate: false,
                source: "wake DoP attempt") {
                return
            } else {
                lilinLog("wake restore: pre-sleep device not found and no fallback output; staying at \(layer)")
                suspendedReasons.insert(.deviceMissing)
                lastOnLayer = .pcm
                setIntent(layer, source: "wake restore device missing")
                suppressDefaultFollowUntil =
                    Date().addingTimeInterval(5.0)
                rebuildMenu()
                return
            }
        }
        suspendedReasons.remove(.wakeSettling)
        suspendedReasons.remove(.deviceMissing)
        setIntent(.dop, source: "wake DoP attempt")
        reconcileSleepWake(event: "wake DoP attempt")
        lastStartErrorWas35 = false
        lilinLog("wake restore: attempting DoP (single attempt)")
        // The transition runs on the engine queue
        // (v0.4.57); the verdict in finishWakeDoPRestore
        // runs on main when it settles. Off -> DoP direct
        // (stage 7), no PCM fallback behind a failed build
        // (P5), and no ascent retry either (v0.4.86): this
        // is the one attempt; failure settles at Off.
        let generation = wakeWaitGeneration
        transition(to: .dop, allowAscentRetry: false) { [weak self] in
            self?.finishWakeDoPRestore(generation: generation)
        }
    }

    // Verdict after the single wake DoP attempt (main
    // thread, layer settled): restored, or settled at
    // Off with the warning UI if it was OSStatus 35.
    // Intent was already synced to the settled layer by
    // finishTransition, so sleep does not silently
    // retry a failed restore.
    private func finishWakeDoPRestore(generation: Int) {
        if generation != wakeWaitGeneration {
            lilinLog("wake restore: verdict superseded (sleep/user); ignoring")
            return
        }
        suppressDefaultFollowUntil = Date().addingTimeInterval(5.0)
        suspendedReasons.remove(.wakeSettling)
        suspendedReasons.remove(.deviceMissing)
        if layer == .dop {
            lilinLog("wake restore: DoP restored")
            needsRestart = false
        } else if lastStartErrorWas35 {
            // This process may no longer reconnect
            // (OSStatus 35): warning UI with the manual
            // 「アプリを再度開く」, no quiet relaunch and
            // no retry (v0.4.86).
            lilinLog("wake restore: OSStatus 35; settled at off, warning UI")
            needsRestart = true
            lastOnLayer = .pcm
        } else {
            lilinLog("wake restore: DoP attempt failed without OSStatus 35; staying at \(layer)")
            lastOnLayer = .pcm
        }
        rebuildMenu()
    }

    // Reconcile to the target layer as X -> Off -> Y
    // (stage 4, v0.4.78; formerly the v0.4.29 transition),
    // on the engine queue since v0.4.57. The only entry point
    // for Lilin/DoP on/off, launch and quit; nothing else
    // starts or stops the pipeline for layer changes.
    // Main thread only. completion (if any) runs on main
    // after the layer is settled -- the same point where the
    // old synchronous transition returned, including when
    // an ascent retry is still pending.
    private func transition(to target: Layer, forQuit: Bool = false,
                            allowAscentRetry: Bool = true,
                            completion: (() -> Void)? = nil) {
        if transitionWorkInFlight {
            // The transition lock already rejects user input;
            // this guards internal callers racing a transition.
            lilinLog("layer: transition to \(target) ignored; transition work already running")
            return
        }
        lastStartErrorRetryable = true
        transitionGeneration += 1
        // Captured for finishTransition: if a synchronous
        // sleep/quit descent supersedes this transition
        // before its completion runs on main,
        // the generation has moved on and the stale finish
        // must not rewind the settled layer (v0.4.57).
        let generation = transitionGeneration
        if layer == target {
            transitionInProgress = false
            transitionTarget = nil
            finishTransition(to: target,
                             result: (layer: layer,
                                      snapshot: engineSnapshot),
                             generation: generation,
                             completion: completion,
                             allowAscentRetry: allowAscentRetry)
            return
        }
        transitionInProgress = true
        transitionTarget = target
        rebuildMenu()
        transitionWorkInFlight = true
        engineQueue.async { [weak self] in
            guard let self = self else { return }
            let result = self.runTransitionWork(to: target,
                                           forQuit: forQuit,
                                           descendOnly: false)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.finishTransition(to: target, result: result,
                                      generation: generation,
                                      completion: completion,
                                      allowAscentRetry: allowAscentRetry)
            }
        }
    }

    // Synchronous variant for sleep/quit only (main thread):
    // queue the transition behind any in-flight one and wait
    // for it, so the descent is finished before the system
    // sleeps / the process exits. The engine queue never
    // syncs back to main, so this wait cannot deadlock; the
    // brief freeze just before sleep/quit is harmless.
    // Pause/retry continuations are cancelled, never
    // scheduled, on this path.
    private func transitionSynchronously(to target: Layer,
                                         forQuit: Bool = false,
                                         descendOnly: Bool = false,
                                         teardownFlavor: TeardownFlavor = .normal) {
        // The generation bump is what makes any earlier
        // transition's queued finishTransition a no-op: this
        // synchronous path settles the layer, releases the
        // lock and replays a pending DoP fallback itself
        // (in its own finishTransition below), so the stale
        // one must do none of those again (v0.4.57).
        transitionGeneration += 1
        let generation = transitionGeneration
        transitionInProgress = true
        transitionTarget = target
        rebuildMenu()
        transitionWorkInFlight = true
        var result: (layer: Layer,
                     snapshot: EngineStateSnapshot) =
            (layer: layer, snapshot: engineSnapshot)
        let done = DispatchSemaphore(value: 0)
        engineQueue.async { [weak self] in
            if let self = self {
                result = self.runTransitionWork(to: target,
                                           forQuit: forQuit,
                                           descendOnly: descendOnly,
                                           teardownFlavor: teardownFlavor)
            }
            done.signal()
        }
        done.wait()
        finishTransition(to: target, result: result,
                         generation: generation,
                         completion: nil, allowContinuation: false)
    }

    // Engine queue only. Every change is X -> Off -> Y
    // (stage 4) and Y is built directly from Off (stage
    // 7, v0.4.85: Off -> DoP has no PCM leg and no 1 s
    // pause). The straight-line order inside teardown
    // and build is the fail-silent sequence; running it
    // serially here preserves it. A failed build settles
    // at Off (P5): no PCM fallback chain behind it.
    private func runTransitionWork(to target: Layer, forQuit: Bool,
                              descendOnly: Bool,
                              teardownFlavor: TeardownFlavor = .normal)
        -> (layer: Layer, snapshot: EngineStateSnapshot) {
        var current = engineLayer
        let plan: [TransitionStep] = ReconcilePlanner.plan(
            actual: stateLayer(current),
            target: stateLayer(target),
            pipelineLive: passthrough.running
                || passthrough.dopActive,
            descendOnly: descendOnly)
        if plan.contains(.teardown) {
            // A live pipeline under a settled .off (the
            // former sleep-descent guard) still gets its
            // teardown; stop() is idempotent when idle.
            let from: Layer = current == .off
                && passthrough.dopActive ? .dop : current
            if descendOnly || target == .off {
                lilinLog("reconcile: \(from) -> off (stage 4)")
            } else {
                lilinLog("reconcile: \(from) -> off -> \(target) (stage 4/7)")
            }
            current = teardownToOff(
                from: from, forQuit: forQuit,
                teardownFlavor: teardownFlavor)
        }
        if plan.contains(.build(stateLayer(target))) {
            current = buildLayer(target)
        }
        engineLayer = current
        // Capture the settled state here, on the engine
        // queue (v0.4.59); finishTransition applies it on
        // main before rebuilding the menu, so the menu never
        // reads the engine's live fields mid-transition.
        return (layer: current,
                snapshot: passthrough.makeStateSnapshot())
    }

    // Engine queue only. Tear the pipeline down to Off
    // from PCM or DoP without starting anything: mode
    // bookkeeping only (never main's setOutputMode, which
    // would restart the pipeline in PCM), then stop()
    // with its fail-silent volume sequence and assertOff.
    // stop() itself returns the system default from the
    // parked speakers to the DoP device before the
    // transition guard ends (v0.4.79), so a final Off
    // (no PCM build follows) does not strand output on
    // the speakers either.
    private func teardownToOff(from current: Layer,
                               forQuit: Bool,
                               teardownFlavor: TeardownFlavor)
        -> Layer {
        if current == .dop {
            outputMode = .pcm
            UserDefaults.standard.set(
                OutputMode.pcm.rawValue,
                forKey: "lilin.outputMode")
            passthrough.setOutputMode(.pcm)
        }
        passthrough.stop(forQuit: forQuit,
                         teardownFlavor: teardownFlavor)
        suppressDefaultFollowUntil = max(
            suppressDefaultFollowUntil,
            Date().addingTimeInterval(2.0))
        return .off
    }

    // Main thread: settle the layer, persist it, rebuild the
    // menu, and decide the ascent retry. The lock stays
    // held across retry waits.
    private func finishTransition(
        to target: Layer,
        result: (layer: Layer,
                 snapshot: EngineStateSnapshot),
        generation: Int,
        completion: (() -> Void)?,
        allowContinuation: Bool = true,
        allowAscentRetry: Bool = true) {
        // Superseded while queued on main (v0.4.57): a
        // synchronous sleep/quit descent queued behind this
        // transition on the engine queue has already settled
        // the layer, released the lock and replayed any
        // pending DoP fallback. This
        // stale finish must be a complete no-op -- not even
        // clearing transitionWorkInFlight, which a newer transition
        // may own by now, nor consuming its pending fallback
        // or running the completion against settled state.
        if generation != transitionGeneration {
            lilinLog("layer: stale finish to \(target) ignored (generation \(generation) != \(transitionGeneration))")
            return
        }
        transitionWorkInFlight = false
        applyEngineSnapshot(result.snapshot)
        layer = result.layer
        actualLayer = result.layer
        if layer != .off {
            lastOnLayer = layer
        } else if target == .dop && !lastStartErrorRetryable {
            // A deterministic DoP failure (no carrier, an
            // unsupported format) also retires the hidden
            // DoP return layer (v0.5.1): the next Lilin-on
            // goes to PCM instead of repeating it.
            lastOnLayer = .pcm
        }
        // Intent sync on settled transitions (stage 3),
        // except where intent must survive actual=off:
        // sleep/quit synchronous descents
        // (allowContinuation=false), the ascent retry
        // continuation, and the wake readiness wait,
        // whose intent stays at the restore target until
        // the single attempt settles. A settled failure
        // (manual or wake DoP build settling at Off, P5)
        // syncs intent to actual, so sleep does not
        // silently retry it.
        if allowContinuation && !wakeReadinessInProgress {
            let retryWillRun: Bool = allowAscentRetry
                && lastStartErrorRetryable
                && layer == .off
                && target != .off && transitionRetries < 4
            if !retryWillRun {
                setIntent(layer, source: "transition settled")
            }
        }
        let d = UserDefaults.standard
        d.set(layer.rawValue, forKey: "lilin.restoreLayer")
        d.set(lastOnLayer.rawValue, forKey: "lilin.lastOnLayer")
        lilinLog("layer: now \(layer) (target \(target))")
        rebuildMenu()
        // Retry ascent when the start failed transiently
        // (v0.4.32): right after wake the USB device is
        // still re-enumerating and AudioOutputUnitStart
        // blocks then fails (OSStatus 35 observed). Retry
        // a few times instead of giving up; a user toggle
        // bumps the generation and cancels. Deterministic
        // failures (v0.5.1: no DoP carrier, an unsupported
        // DoP format, input == output) are excluded --
        // repeating them unchanged only held the lock for
        // four 5 s waits (2026-12-20: DoP return layer on
        // the speakers).
        if layer == target { transitionRetries = 0 }
        if layer == .off && target != .off
            && allowContinuation && allowAscentRetry
            && !lastStartErrorRetryable {
            lilinLog("layer: not retrying ascent to \(target); deterministic start failure")
        }
        let retryScheduled: Bool = allowContinuation
            && allowAscentRetry
            && lastStartErrorRetryable
            && layer == .off
            && target != .off && transitionRetries < 4
        if retryScheduled {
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
        // A DoP disconnect noticed mid-transition is handled
        // only now -- after the transition and after any
        // completion that starts the next one.
        if !transitionWorkInFlight,
           let message = pendingDoPFallbackMessage {
            pendingDoPFallbackMessage = nil
            handleDoPFallback(message)
        }
    }

    // Engine queue only (called from runTransitionWork).
    // Build the target directly from Off (stage 7): PCM
    // and DoP alike start from the torn-down state, with
    // no intermediate PCM leg for DoP. Mode bookkeeping
    // is set here, at Off, before the start.
    // A failed build returns .off (P5); startTapPassthrough
    // has already stopped the engine and restored the
    // device/default in that case.
    private func buildLayer(_ target: Layer) -> Layer {
        outputMode = target == .dop ? .dop : .pcm
        UserDefaults.standard.set(outputMode.rawValue,
                                  forKey: "lilin.outputMode")
        passthrough.setOutputMode(outputMode)
        lastError = nil
        lilinLog("reconcile: building \(target) directly from off (stage 7)")
        startTapPassthrough()
        if passthrough.running {
            return target
        }
        // Settled at Off: mode bookkeeping follows actual
        // so the toggles/slider read Off, not a stale DoP.
        outputMode = .pcm
        UserDefaults.standard.set(OutputMode.pcm.rawValue,
                                  forKey: "lilin.outputMode")
        passthrough.setOutputMode(.pcm)
        return .off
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
    // transition is still running so the suppress window /
    // transition check can ignore them. On the engine queue
    // the event would only be delivered after the transition,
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
        if transitionWorkInFlight {
            // Following the default here would restart the
            // pipeline on main, interleaving with the engine
            // queue's transition (v0.4.57). The old synchronous
            // transition serialized this listener behind it,
            // and the suppress window then ignored it.
            lilinLog("system default output changed during transition; ignoring")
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
        // Following onto a DoP-unsupported device (DAC
        // unplugged while off/PCM) downgrades the return
        // layer to PCM (v0.5.1).
        reconcileLastOnLayerWithSelectedDevice(
            source: "default output follow")
        lastError = nil
        lastNotice = nil
        if engineSnapshot.running {
            startTapPassthrough()
        } else {
            rebuildMenu()
        }
        scheduleDelayedRebuild()
    }

    // Start (or restart) the pipeline in the current
    // outputMode on the selected device. Runs on main
    // for menu/default-follow restarts and on the engine
    // queue inside a transition build. Failure converges
    // to Off (design P5, stage 7 legacy cleanup
    // v0.4.85): the old DoP-failure PCM fallback and the
    // engine-replacement retry behind it are deleted, so
    // a failed build never chains another start (each
    // such start could block ~7-8 s returning OSStatus
    // 35 in a poisoned process). The ascent retry in
    // finishTransition (not on the wake attempt) is the
    // remaining recovery path, and a disconnect still
    // reconciles to PCM on the
    // system default as settled policy (v0.4.80) -- that
    // is a device-loss policy, not a build-failure chain.
    private func startTapPassthrough() {
        lastStartErrorWas35 = false
        lastStartErrorRetryable = true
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
            // Retryable: the device may still be
            // re-enumerating and reappear.
            lastError = L("error.outputDeviceNotFound")
            convergeToOffAfterFailedStart()
            rebuildMenu(); return
        }
        let error = passthrough.startTap(output: output)
        if let error = error {
            if error.osStatus == 35 {
                lastStartErrorWas35 = true
            }
            lastStartErrorRetryable = error.retryable
            lastError = error.message
            lilinLog("start failed (\(error.message)); settling at off, no fallback chain (stage 7), retryable=\(error.retryable)")
            // The failed start's own exit sequence already
            // restored device volume/hog where it had taken
            // them (startTapDoP's stop() paths). Two things
            // it cannot do: an early hog failure returns
            // after the system default was parked on a
            // bystander, and the transition guard may still
            // be holding that bystander silent. Return the
            // default to the selected device first (its
            // volume was never pinned on this path, or was
            // restored and read-back-verified by stop()),
            // then stop() ends the guard -- in that order,
            // so the bystander is never un-silenced while
            // it is still the default (v0.4.79 lesson).
            if outputMode == .dop {
                _ = setSystemDefaultOutputDevice(output.id)
            }
            passthrough.stop()
            convergeToOffAfterFailedStart()
        } else {
            lastError = nil
            lastNotice = nil
        }
        // The engine may have fallen back to the highest
        // supported DSD rate; keep the local copy in sync for
        // the status line and logs.
        if passthrough.dsdRate != dsdRate {
            dsdRate = passthrough.dsdRate
            UserDefaults.standard.set(dsdRate, forKey: "lilin.dsdRate")
        }
        // OSStatus 35 in this start means this process
        // cannot reconnect; warn (v0.4.54/56).
        if lastStartErrorWas35 {
            needsRestart = true
        } else if lastError == nil {
            needsRestart = false
        }
        suppressDefaultFollowUntil = max(suppressDefaultFollowUntil,
                                         Date().addingTimeInterval(2.0))
        // Main-thread restarts (menu picks, disconnect
        // reconcile, default-output follow) settle
        // synchronously here, so capture the snapshot for
        // the menu now (v0.4.59). On the engine queue this
        // is a transition build; finishTransition applies
        // the transition-end snapshot instead, and
        // intermediate captures would only reintroduce
        // the flicker.
        if Thread.isMainThread {
            applyEngineSnapshot(passthrough.makeStateSnapshot())
        }
        rebuildMenu()
        scheduleDelayedRebuild()
    }

    // Settle bookkeeping at Off after a failed start
    // (P5). Mode follows actual; on main (menu/default
    // restarts, which have no finishTransition behind
    // them) layer/intent settle here too, so the toggles
    // never show a layer the engine is not running. On
    // the engine queue buildLayer/finishTransition own
    // the layer, and the wake verdict owns intent until
    // it decides, so only the mode is settled there.
    private func convergeToOffAfterFailedStart() {
        outputMode = .pcm
        UserDefaults.standard.set(OutputMode.pcm.rawValue,
                                  forKey: "lilin.outputMode")
        passthrough.setOutputMode(.pcm)
        if Thread.isMainThread {
            layer = .off
            actualLayer = .off
            transitionInProgress = false
            transitionTarget = nil
            setIntent(.off, source: "start failed, settled off")
            UserDefaults.standard.set(
                Layer.off.rawValue,
                forKey: "lilin.restoreLayer")
            engineQueue.async { [weak self] in
                self?.engineLayer = .off
            }
        }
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
    // whose synchronous teardown to Off (device volume
    // restored with read-back) is exactly the stop()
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
        // Tear down to Off on quit (v0.4.29; direct since
        // stage 4): remember the current layer as intent,
        // then close. The next launch builds it directly.
        // Remember where an in-flight transition was heading
        // (v0.4.57); the synchronous descent queues behind it
        // on the engine queue and is waited for, so the guard
        // and format restore finish before the process exits.
        // During the readiness wait the settled layer is
        // off but intent is the restore target.
        let layerBeforeQuit = wakeReadinessInProgress
            ? intentLayer : (transitionTarget ?? layer)
        setIntent(layerBeforeQuit, source: "quit")
        transitionSynchronously(to: .off, forQuit: true)
        actualLayer = .off
        reconcileSleepWake(event: "quit descent complete")
        // Quitting during the readiness wait keeps intent
        // as the restore target; the next launch builds
        // it directly, once (v0.4.86).
        UserDefaults.standard.set(layerBeforeQuit.rawValue,
                                  forKey: "lilin.restoreLayer")
        lilinLog("quit: descended from \(layerBeforeQuit); next launch restores it")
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
        // Mid-transition dopActive is in flux (unity pin being
        // applied/released); attaching or detaching the
        // watcher against that transient state -- including
        // writing the parked scalar/mute -- would fight the
        // fail-silent sequence. finishTransition rebuilds
        // the menu once settled, which syncs here (v0.4.57).
        if transitionWorkInFlight { return }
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
        if transitionInProgress || transitionWorkInFlight {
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
        // transition/transition writes (fail-silent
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
    // populateMenu and never attaches mid-transition, where
    // the fail-silent zero/restore writes would otherwise
    // be shown as if they were the user's level.
    // Detach the volume-display watcher outright
    // (v0.4.74): used by the pre-sleep teardown so no
    // listener stays registered against the pre-sleep
    // device id across sleep. Main thread only.
    private func syncVolumeDisplayWatcher() {
        if transitionWorkInFlight { return }
        // Suspended for the sleep teardown / readiness
        // wait (v0.4.74): do not re-attach against the
        // stale pre-sleep device id on a menu rebuild.
        if volumeDisplayWatcherSuspendedForSleep { return }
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
        if volumeDisplayDeviceID != desired {
            detachVolumeDisplayWatcher()
        }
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
        for element: UInt32 in deviceVolumeElements(deviceID) {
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
        if transitionInProgress || transitionWorkInFlight { return }
        if !menuIsOpen { return }
        // Coalesce (v0.4.66): one volume write fires the
        // vmvc / mute / per-channel scalar listeners together, and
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
                || self.transitionWorkInFlight { return }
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
            muted ? L("menu.unmute") : L("menu.mute")
        if let cell = volumeSliderCell,
           cell.mutedDisplay != muted {
            cell.mutedDisplay = muted
            volumeSlider?.needsDisplay = true
        }
        if let item = statusLine2Item,
           let base = statusLine2Base {
            item.title = base + (muted ? L("menu.mutedSuffix") : "")
        }
    }

    private func rebuildMenu() {
        // UI is main-thread only (v0.4.57): transition code on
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
                title: L("menu.connectionFailed"),
                action: nil, keyEquivalent: "")
            warn.isEnabled = false
            menu.addItem(warn)
            let restart = NSMenuItem(
                title: L("menu.reopenApp"),
                action: #selector(restartAction), keyEquivalent: "")
            restart.target = self
            restart.isEnabled = !transitionInProgress
            menu.addItem(restart)
            menu.addItem(.separator())
        }
        // Transition / reconnect status (v0.4.59): while a
        // transition holds the lock (transition work,
        // ascent retry) the snapshot still shows the settled
        // state from before it, so say what is happening
        // instead of showing that stale state. The post-wake
        // device-readiness wait (v0.4.74) is 再接続中, with
        // the toggles still operable; the single attempt
        // itself shows as 切り替え中 below.
        if wakeReadinessInProgress {
            statusLine1 = L("menu.reconnecting")
            statusLine2 = L("menu.waitingForDevice")
        } else if transitionInProgress {
            statusLine1 = L("menu.switching")
            switch transitionTarget {
            case .some(.dop):
                statusLine2 = L("menu.switchingToDoP")
            case .some(.pcm):
                statusLine2 = L("menu.switchingToPCM")
            case .some(.off):
                statusLine2 = L("menu.stopping")
            case .none:
                statusLine2 = L("menu.pleaseWait")
            }
        } else if let error = lastError {
            statusLine1 = L("menu.error")
            statusLine2 = error
        } else if engineSnapshot.running,
                  let out = engineSnapshot.outputDevice {
            // No DSP ON/OFF wording (v0.4.5): the DSP always runs.
            // Mute text follows currentMuted() (v0.4.63: PCM
            // device mute included, not only the DoP
            // modulator mute); the base without it is kept
            // so external mute changes can update the line
            // in place.
            let muteText: String = menuMuted ? L("menu.mutedSuffix") : ""
            if engineSnapshot.dopActive {
                let carrierKHz = dopCarrierRateHz(forDSDRate: engineSnapshot.dsdRate) / 1000.0
                statusLine1 = String(format: L("menu.playingDoP"), out.name)
                statusLine2Base = String(
                    format: L("menu.dopStatusDetail"),
                    engineSnapshot.dsdRate, "\(carrierKHz)")
            } else {
                statusLine1 = String(format: L("menu.playing"), out.name)
                statusLine2Base = String(
                    format: L("menu.pcmStatusDetail"),
                    Int(engineSnapshot.pipelineSampleRate), oversample)
            }
            statusLine2 = (statusLine2Base ?? "") + muteText
        } else {
            let sel = devices.first(where: { $0.id == selectedOutputID })
            let selText = sel.map { "\($0.name) (\(Int($0.sampleRate))Hz)" } ?? L("menu.none")
            statusLine1 = String(format: L("menu.stopped"), selText)
            statusLine2 = "@ \(sel.map { Int($0.sampleRate) } ?? 0)Hz"
        }
        for (index, line) in [statusLine1, statusLine2].enumerated() {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            if index == 1 { statusLine2Item = item }
            menu.addItem(item)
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
        // DSD toggle in every layer (v0.4.81): since stage 4
        // (v0.4.78) DoP is built from Off (directly since
        // stage 7), so the toggle is shown and operable while
        // Lilin is off too. Turning it on there transitions
        // to .dop, which also turns Lilin on: the locked
        // Lilin row above already displays the transition
        // target (on) and the settled running state keeps
        // it on. The unsupported-device note likewise shows
        // while off, with the toggle disabled.
        let dsdRow = NSMenuItem()
        let dsdDisplayOn: Bool
        if transitionInProgress, let target = transitionTarget {
            dsdDisplayOn = target == .dop
        } else {
            // Running check: a stale .dop outputMode must
            // never show DoP on while Lilin is off.
            dsdDisplayOn = engineSnapshot.running
                && outputMode == .dop
        }
        dsdRow.view = makeToggleRow(
            label: L("menu.dsdOutput"),
            isOn: dsdDisplayOn,
            isEnabled: !transitionInProgress
                && (dopSupported || dsdDisplayOn),
            prominent: false) { [weak self] turnOn in
            self?.dsdToggleChanged(turnOn: turnOn)
        }
        menu.addItem(dsdRow)
        if !dopSupported && !dsdDisplayOn {
            // Wording: the check is DoP carrier support, so plain
            // 「DSD非対応」 would be inaccurate for a device that
            // does native DSD but not DoP.
            let note = NSMenuItem(title: L("menu.dopUnsupported"),
                                  action: nil, keyEquivalent: "")
            note.isEnabled = false
            note.indentationLevel = 1
            menu.addItem(note)
        }
        if !engineSnapshot.running {
            let volHead = NSMenuItem(title: L("menu.volume"), action: nil, keyEquivalent: "")
            volHead.isEnabled = false
            menu.addItem(volHead)
            let volItem = NSMenuItem()
            volItem.view = makeVolumeView(muted: menuMuted)
            menu.addItem(volItem)
            let muteItem = NSMenuItem(
                title: menuMuted ? L("menu.unmute") : L("menu.mute"),
                action: #selector(muteAction), keyEquivalent: "")
            muteItem.target = self
            muteMenuItem = muteItem
            menu.addItem(muteItem)
        }
        // While Lilin is off, oversample, exciter and AGC
        // stay hidden (v0.4.28, user design); the DSD toggle
        // above, volume/mute and the output device/rate and
        // bit depth remain available (v0.4.81).
        if engineSnapshot.running {
        // DoP volume slider (v0.4.3; moved in v0.4.9 to directly
        // below the DSD toggle, above mute — it is used often).
        // Shown only in DoP mode (in PCM mode volume stays with
        // the system/device). Under hog mode the device volume is
        // pinned at unity, so this sets the level in the
        // modulator domain instead.
        // Volume slider in every layer (v0.4.43): same place,
        // same look; in DoP it drives the modulator-domain
        // volume, in PCM it drives the selected device volume.
        let volHead = NSMenuItem(title: L("menu.volume"), action: nil, keyEquivalent: "")
        volHead.isEnabled = false
        menu.addItem(volHead)
        let volItem = NSMenuItem()
        volItem.view = makeVolumeView(muted: menuMuted)
        menu.addItem(volItem)

        // Mute in both modes (v0.4.5). In DoP a separate mute
        // gain ramps the modulator input to true zero (v0.4.6;
        // idle pattern continues, LED stays green, fully
        // silent); in PCM the output unit pauses.
        let muteItem = NSMenuItem(title: menuMuted ? L("menu.unmute") : L("menu.mute"),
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
            addSettingSection(to: menu, header: L("menu.oversampling"),
                              labels: oversampleLabels,
                              selectedIndex: osIndex,
                              action: #selector(selectOversample(_:)))
        }
        let exIndex = exciteOptions.firstIndex(of: excite) ?? 1
        addSettingSection(to: menu, header: L("menu.exciter"), labels: exciteLabels,
                          selectedIndex: exIndex,
                          action: #selector(selectExcite(_:)))
        addSettingSection(to: menu, header: L("menu.agc"),
                          labels: agcLabels, selectedIndex: agcMode,
                          action: #selector(selectAGCMode(_:)))
        }
        if !engineSnapshot.running {
            addOutputDeviceSection(to: menu, devices: devices)
        }


        menu.addItem(.separator())
        let openLog = NSMenuItem(title: L("menu.openLog"), action: #selector(openLogAction), keyEquivalent: "")
        openLog.target = self
        menu.addItem(openLog)
        let restart = NSMenuItem(title: L("menu.reopenApp"), action: #selector(restartAction), keyEquivalent: "")
        restart.target = self
        restart.isEnabled = !transitionInProgress
        menu.addItem(restart)
        let quit = NSMenuItem(title: L("menu.quit"), action: #selector(quitAction), keyEquivalent: "q")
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
        let outHead = NSMenuItem(title: L("menu.soundOutput"), action: nil, keyEquivalent: "")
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
                let title = L("menu.bitDepthDoPFixed")
                let item = NSMenuItem(title: title, action: nil,
                                      keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            } else if depths.options.isEmpty {
                let item = NSMenuItem(title: L("menu.bitDepthUnavailable"),
                                      action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            } else {
                let title = L("menu.bitDepth")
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
        if transitionInProgress {
            cancelWakeWaitByUser()
            return
        }
        // Safety net (v0.5.1): never turn on into a hidden
        // DoP return layer on a DoP-unsupported selection,
        // however that state was reached.
        if turnOn {
            reconcileLastOnLayerWithSelectedDevice(
                source: "user Lilin toggle on")
        }
        // Intent sync (stage 3) before cancelling any
        // wake wait: the latest user operation wins.
        setIntent(turnOn ? lastOnLayer : .off,
                  source: "user Lilin toggle",
                  bumpGeneration: true)
        cancelWakeWaitByUser()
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

    // DSD toggle (v0.4.81: also operable while Lilin is
    // off). Turning on from Off transitions to .dop,
    // which builds DoP directly and thereby turns Lilin
    // on as well; transitionTarget drives both locked
    // toggle displays meanwhile. Turning off goes to PCM
    // (only reachable while running, since the toggle
    // displays off whenever Lilin is off).
    private func dsdToggleChanged(turnOn: Bool) {
        if transitionInProgress {
            cancelWakeWaitByUser()
            return
        }
        setIntent(turnOn ? .dop : .pcm,
                  source: "user DSD toggle",
                  bumpGeneration: true)
        cancelWakeWaitByUser()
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
        // it interleave with a transition (v0.4.57).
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
        // must not interleave with a transition.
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
        // Device-volume writes must not fight the transition's
        // zero/restore sequence (v0.4.57). The DoP slider
        // below only sets modulator gain and stays live.
        if transitionInProgress { return }
        let scalar = Float32(sender.doubleValue)
        // Continuous drag writes (v0.4.66): log failures
        // only, not every step. Safety-path writes keep
        // full logging via the default.
        // Preserve the per-channel balance (v0.4.82):
        // capture every channel scalar before writing,
        // then scale each by the same ratio the virtual
        // main volume moves, instead of flattening
        // channels 1/2 to the slider value (and ignoring
        // channels 3+ entirely). From silence there is
        // no balance to preserve, so every channel takes
        // the slider value. The virtual main volume is
        // written first and last, as in the engine's
        // applyDeviceVolume: either control alone may be
        // the one the HAL honors.
        let priorVolumes = deviceOutputVolumes(selectedOutputID)
        let priorMain: Float32? =
            deviceVirtualMainVolume(selectedOutputID)
        var priorRepresentative: Float32? = priorMain
        if priorRepresentative == nil {
            priorRepresentative = priorVolumes.first?.volume
        }
        setDeviceVirtualMainVolume(selectedOutputID, volume: scalar,
                                   logSuccess: false)
        for entry in priorVolumes {
            var scaled: Float32 = scalar
            if let prior = priorRepresentative, prior > 0.001 {
                scaled = entry.volume * scalar / prior
                if scaled > 1.0 { scaled = 1.0 }
                if scaled < 0.0 { scaled = 0.0 }
            }
            setDeviceOutputVolume(selectedOutputID,
                                  element: entry.element,
                                  volume: scaled, logSuccess: false)
        }
        setDeviceVirtualMainVolume(selectedOutputID, volume: scalar,
                                   logSuccess: false)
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
        // transition owns mute state then (mode switches
        // clear it), and the settled rebuild shows the
        // result. The snapshot captured here is newer than
        // the one setMuted queues, so that notification is
        // dropped without a menu rebuild (see
        // wireEngineCallbacks) and the drag survives.
        if engineSnapshot.muted && !transitionInProgress
            && !transitionWorkInFlight {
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
        guard let pair = sender.representedObject as? [NSNumber], pair.count == 2 else { return }
        setIntent(layer, source: "user DoP device/rate pick",
                  bumpGeneration: true)
        cancelWakeWaitByUser()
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
        if engineSnapshot.dopActive { rebuildMenu(); return }
        guard let pair = sender.representedObject as? [NSNumber], pair.count == 2 else { return }
        setIntent(layer, source: "user output device/rate pick",
                  bumpGeneration: true)
        cancelWakeWaitByUser()
        let deviceID = AudioDeviceID(pair[0].uint32Value)
        let rate = pair[1].doubleValue
        lastNotice = nil
        if outputMode == .dop {
            selectedOutputID = deviceID
            persistSelectedDevice()
            // A DoP-unsupported pick downgrades the return
            // layer to PCM (v0.5.1), so Lilin-on cannot
            // strand on a hidden DoP return layer.
            reconcileLastOnLayerWithSelectedDevice(
                source: "user output device pick")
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
            reconcileLastOnLayerWithSelectedDevice(
                source: "user output device pick")
            _ = setSystemDefaultOutputDevice(deviceID)
            lastError = nil
            // Explicit user rate choice supersedes the
            // baseline ledger (stage 2), including picking
            // the carrier rate itself as the PCM rate.
            for device in allAudioDevices() {
                if device.id == deviceID {
                    passthrough.clearBaselineForUserConfiguration(
                        uid: device.uid,
                        reason: "explicit menu rate selection")
                }
            }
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
            if let target = targetDevice {
                passthrough.clearBaselineForUserConfiguration(
                    uid: target.uid,
                    reason: "explicit menu rate change")
            }
            selectedOutputID = deviceID
            persistSelectedDevice()
            reconcileLastOnLayerWithSelectedDevice(
                source: "user output device pick")
            _ = setSystemDefaultOutputDevice(deviceID)
            lastError = nil
            lilinLog("output rate set from menu: device \(deviceID) -> \(Int(rate))Hz, selected as output")
            if wasRunning { startTapPassthrough() } else { rebuildMenu() }
        } else {
            lilinLog("WARNING: failed to set device \(deviceID) nominal rate to \(Int(rate))Hz; keeping previous output selection")
            reconcileLastOnLayerWithSelectedDevice(
                source: "user output device pick failed")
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
            if let target = targetDevice {
                passthrough.clearBaselineForUserConfiguration(
                    uid: target.uid,
                    reason: "explicit menu bit-depth change")
            }
            lastError = nil
            lilinLog("bit depth set from menu: device \(selectedOutputID) -> \(bits)bit")
        } else {
            lilinLog("WARNING: failed to set device \(selectedOutputID) bit depth to \(bits)bit; keeping previous format")
            lastNotice = String(
                format: L("error.bitDepthChangeFailed"), bits)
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
        // the lock (v0.4.57) -- relaunching mid-transition
        // would race the engine queue's fail-silent sequence
        // against the quit descent.
        if transitionInProgress {
            lilinLog("restart: ignored during transition")
            return
        }
        setIntent(transitionTarget ?? layer,
                  source: "user restart", bumpGeneration: true)
        performRestart()
    }

    private func performRestart() {
        // Relaunch self (v0.4.50): tear down to Off first
        // via the normal quit path, then open a fresh instance.
        // Wait for this process to actually exit, plus 1 s,
        // before launching (v0.4.65). The old helper slept 1 s
        // from before the quit teardown started; the teardown
        // itself takes about that long,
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
            needsRestart = true
            lastError = L("error.reopenFailed")
            rebuildMenu()
            return
        }
        quitAction()
    }

    @objc private func quitAction() {
        // Do not stop here (v0.4.29): applicationWillTerminate
        // descends the layer transition. Stopping directly left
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
