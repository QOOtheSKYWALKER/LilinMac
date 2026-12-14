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
// Returns true when the read-back rate matches the request.
func setDeviceNominalSampleRate(_ device: AudioDeviceID, _ rate: Double) -> Bool {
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
    return st == noErr && abs(readBack - rate) < 1.0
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

func setDeviceHogMode(_ device: AudioDeviceID, owner: pid_t) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyHogMode, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var value = owner
    let st = AudioObjectSetPropertyData(device, &address, 0, nil,
                                        UInt32(MemoryLayout<pid_t>.size), &value)
    let readBack = deviceHogOwner(device)
    lilinLog("hog mode device \(device) owner=\(owner): OSStatus \(st), read-back owner=\(readBack)")
    return st == noErr && readBack == owner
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
func setDeviceOutputVolume(_ device: AudioDeviceID, element: UInt32, volume: Float32) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
    var value = volume
    let st = AudioObjectSetPropertyData(device, &address, 0, nil,
                                        UInt32(MemoryLayout<Float32>.size), &value)
    lilinLog("set device \(device) output volume element \(element) to \(volume): OSStatus \(st)")
    return st == noErr
}

// Virtual main volume ('vmvc', what the system volume slider
// controls). Some devices expose volume only through this
// property, not per-element scalars (v0.4.4: captured/restored
// alongside the per-element values so DoP exit cannot leave the
// device at maximum just because the element list was empty).
// Literal selector keeps this SDK-version-proof.
private let virtualMainVolumeSelector = AudioObjectPropertySelector(0x766D7663) // 'vmvc'

func deviceVirtualMainVolume(_ device: AudioDeviceID) -> Float32? {
    var address = AudioObjectPropertyAddress(mSelector: virtualMainVolumeSelector, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var size = UInt32(MemoryLayout<Float32>.size)
    var volume: Float32 = 0
    let st = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume)
    return st == noErr ? volume : nil
}

@discardableResult
func setDeviceVirtualMainVolume(_ device: AudioDeviceID, volume: Float32) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: virtualMainVolumeSelector, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var value = volume
    let st = AudioObjectSetPropertyData(device, &address, 0, nil,
                                        UInt32(MemoryLayout<Float32>.size), &value)
    lilinLog("set device \(device) virtual main volume to \(volume): OSStatus \(st)")
    return st == noErr
}

func deviceOutputMute(_ device: AudioDeviceID) -> Bool? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var size = UInt32(MemoryLayout<UInt32>.size)
    var muted: UInt32 = 0
    let st = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &muted)
    return st == noErr ? muted != 0 : nil
}

func setDeviceOutputMute(_ device: AudioDeviceID, muted: Bool) {
    if deviceOutputMute(device) == muted { return }
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput, mElement: 0)
    var value: UInt32 = muted ? 1 : 0
    let st = AudioObjectSetPropertyData(device, &address, 0, nil,
                                        UInt32(MemoryLayout<UInt32>.size), &value)
    if st == noErr { lilinLog("set device \(device) output mute=\(muted): OSStatus \(st)") }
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
// lilinLogQueue. The file size is checked on the first log call after
// launch (so an already-huge log shrinks on first launch of this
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
    NSLog("LilinMac: %@", s)
    lilinLogQueue.sync {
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
                NSColor(red: 0.541, green: 0.486,
                        blue: 0.961, alpha: 1.0).setFill()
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
            trackColor = trackColor.withAlphaComponent(0.35)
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
// (extension-v7/public/icon.svg, original geometry: thick stems,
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
    private var wakePollAttempts = 0
    private var preSleepDeviceUID: String?
    private var wakeStableCount = 0
    private var wakeStableSignature = ""
    private var wakeDialog: NSPanel?
    private var wakeCountdownTimer: Timer?
    private var wakeCountdown = 30
    private var volumeKeyDeviceID: AudioDeviceID = 0
    private var volumeKeyListener: AudioObjectPropertyListenerBlock?
    private var volumeKeyOwnWrite = false
    private var volumeKeyLastScalar: Float32 = 0
    private var muteKeyListener: AudioObjectPropertyListenerBlock?
    private var muteKeyLastState = true
    private var volumeKeyLastChange = Date.distantPast
    private var transitionGeneration = 0
    private var transitionRetries = 0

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
    // DSD rate: no selection since v0.4.21 — the highest rate the
    // device supports is used automatically (carriers 176.4 /
    // 352.8 / 705.6 kHz). dsdRate mirrors the engine's choice for
    // the status line.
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

    func applicationDidFinishLaunching(_ notification: Notification) {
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
        passthrough.onStateChange = { [weak self] in self?.rebuildMenu() }
        passthrough.onDoPFallback = { [weak self] message in
            guard let self = self else { return }
            lilinLog("DoP fallback: \(message)")
            self.outputMode = .pcm
            if self.layer == .dop { self.layer = .pcm }
            UserDefaults.standard.set(OutputMode.pcm.rawValue, forKey: "lilin.outputMode")
            self.passthrough.setOutputMode(.pcm)
            // No menu notice (v0.4.30): the DSD toggle state and
            // the DoP-unsupported note below say enough; the
            // reason stays in the log.
            // The selected device may be gone; fall back to the
            // system default output if needed.
            let devices = allAudioDevices()
            if !devices.contains(where: { $0.id == self.selectedOutputID && $0.outputChannels > 0 }) {
                let defOut = defaultOutputDeviceID()
                if let d = devices.first(where: { $0.id == defOut && !$0.isBlackHole }) {
                    self.selectedOutputID = d.id
                } else if let d = devices.first(where: { $0.outputChannels > 0 && !$0.isBlackHole && !$0.isTapAggregate }) {
                    self.selectedOutputID = d.id
                }
            }
            self.lastError = nil
            self.startTapPassthrough()
        }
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
        lilinLog("launch: restoring layer \(launchTargetLayer)")
        transition(to: launchTargetLayer)
    }

    // Sleep/wake (v0.4.31): descend to off before sleep so no
    // hog mode, tap or aggregate device is held across the
    // sleep boundary — unplugging the DoP device while asleep
    // otherwise left the app unresponsive on wake (observed
    // 2026-12-12, force-quit also failed). On wake, ascend
    // back to the pre-sleep layer; if the device is gone the
    // normal fallback path applies.
    private func registerSleepWakeObservers() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification,
                           object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.layerBeforeSleep = self.layer
            self.preSleepDeviceUID = UserDefaults.standard.string(
                forKey: "lilin.selectedOutputUID")
            self.suppressDefaultFollowUntil = Date().addingTimeInterval(3600)
            lilinLog("sleep: descending from \(self.layer) before sleep")
            // Descend only to PCM (v0.4.35), matching the manual
            // flow that works: DoP off before sleep, PCM layer
            // stays running across sleep, DoP back on after
            // wake. Descending to off forced a cold pipeline
            // start during device re-enumeration, which blocks
            // and fails (OSStatus 35).
            if self.layer == .dop {
                self.transition(to: .pcm)
            }
            UserDefaults.standard.set(self.layerBeforeSleep.rawValue,
                                      forKey: "lilin.restoreLayer")
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification,
                           object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            let target = self.layerBeforeSleep
            self.wakePollAttempts = 0
            self.wakeStableCount = 0
            self.wakeStableSignature = ""
            lilinLog("wake: ascending back to \(target)")
            // Give CoreAudio time to re-enumerate devices after
            // wake before restarting (v0.4.34): starting too
            // early blocks ~7 s in AudioOutputUnitStart and
            // fails with OSStatus 35, repeatedly.
            if target == .dop && self.layer == .pcm {
                // Immediate attempt, retry every 2 s (v0.4.42).
                self.wakeRestoreDoP()
            } else if self.layer.rawValue < target.rawValue {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                    guard let self = self else { return }
                    self.wakeRestoreDoP()
                }
            }
        }
    }

    // Wake dialog (v0.4.39): after sleep in DoP mode, stay at
    // PCM and ask; auto-retry DoP after 30 s like the macOS
    // shutdown dialog. Waiting lets the device finish
    // re-enumerating instead of poisoning it with an early
    // DoP attempt (OSStatus 35).
    private func showWakeRetryDialog() {
        dismissWakeDialog()
        wakeCountdown = 30
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 170),
            styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Lilin"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        let label = NSTextField(wrappingLabelWithString:
            "スタンバイから復帰しました。\n" +
            "いまはPCM（ΔΣ）で再生しています。\n" +
            "DSD出力（DoP）に戻しますか？")
        label.frame = NSRect(x: 20, y: 80, width: 380, height: 70)
        panel.contentView?.addSubview(label)
        let retry = NSButton(title: "再試行（30）",
                             target: self,
                             action: #selector(wakeRetryNow))
        retry.frame = NSRect(x: 230, y: 20, width: 170, height: 32)
        retry.keyEquivalent = "\r"
        panel.contentView?.addSubview(retry)
        let cancel = NSButton(title: "PCMのまま聴く",
                              target: self,
                              action: #selector(wakeStayPCM))
        cancel.frame = NSRect(x: 20, y: 20, width: 170, height: 32)
        panel.contentView?.addSubview(cancel)
        panel.center()
        panel.orderFrontRegardless()
        wakeDialog = panel
        wakeCountdownTimer = Timer.scheduledTimer(
            withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.wakeCountdown -= 1
            retry.title = "再試行（\(self.wakeCountdown)）"
            if self.wakeCountdown <= 0 {
                self.wakeRetryNow()
            }
        }
        lilinLog("wake: dialog shown; auto-retry in 30s")
    }

    @objc private func wakeRetryNow() {
        dismissWakeDialog()
        lilinLog("wake: retrying DoP from dialog")
        wakeRestoreDoP()
    }

    @objc private func wakeStayPCM() {
        dismissWakeDialog()
        lastOnLayer = .pcm
        lilinLog("wake: staying PCM by user choice")
        rebuildMenu()
    }

    private func dismissWakeDialog() {
        wakeCountdownTimer?.invalidate()
        wakeCountdownTimer = nil
        wakeDialog?.close()
        wakeDialog = nil
    }

    private func wakeRestoreDoP() {
                let target = layerBeforeSleep
                if target == .dop && self.layer == .pcm {
                    // Confirm the pre-sleep device is still there
                    // (by UID; ids change on re-enumeration)
                    // before turning DoP back on (v0.4.36). If it
                    // is gone, behave like a disconnect: fall
                    // back to the system default at the PCM layer.
                    let devices = allAudioDevices()
                    let savedUID = self.preSleepDeviceUID
                        ?? UserDefaults.standard.string(
                            forKey: "lilin.selectedOutputUID")
                    var alive: AudioDeviceInfo? = nil
                    if let uid = savedUID {
                        alive = devices.first(where: {
                            $0.uid == uid && $0.outputChannels > 0
                        })
                    }
                    if let device = alive {
                        // Stability gate (v0.4.53): do not attempt
                        // DoP until id + nominal rate + supported
                        // DSD rates are unchanged for 3 polls.
                        // A failed attempt poisons the device, so
                        // prevention beats retry.
                        let signature = "\(device.id)/\(device.sampleRate)/\(deviceSupportedDSDRates(device.id))"
                        if signature == self.wakeStableSignature {
                            self.wakeStableCount += 1
                        } else {
                            self.wakeStableSignature = signature
                            self.wakeStableCount = 1
                        }
                        if self.wakeStableCount < 3
                            && self.wakePollAttempts < 30 {
                            self.wakePollAttempts += 1
                            lilinLog("wake: device stabilizing (\(self.wakeStableCount)/3) \(signature)")
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                                guard let self = self else { return }
                                if self.layer == .pcm {
                                    self.wakeRestoreDoP()
                                }
                            }
                            return
                        }
                        self.selectedOutputID = device.id
                        lilinLog("wake: pre-sleep device \(device.name) stable; DoP on (single attempt)")
                        self.transition(to: .dop)
                        if self.layer != .dop {
                            lilinLog("wake: DoP attempt failed; staying PCM, no retry")
                            self.lastOnLayer = .pcm
                            self.rebuildMenu()
                        }
                    } else if self.wakePollAttempts < 30 {
                        // KA11 can take >15 s to reappear after
                        // wake (observed 2026-12-13). Poll without
                        // blocking instead of falling back early.
                        self.wakePollAttempts += 1
                        lilinLog("wake: pre-sleep device not yet present; polling (\(self.wakePollAttempts)/30)")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                            guard let self = self else { return }
                            self.wakeRestoreDoP()
                        }
                        return
                    } else {
                        lilinLog("wake: pre-sleep device not found; disconnect fallback")
                        let defOut = defaultOutputDeviceID()
                        if let d = devices.first(where: {
                            $0.id == defOut && !$0.isBlackHole
                        }) {
                            // Do not persist: the pre-sleep device
                            // remains the remembered selection.
                            self.selectedOutputID = d.id
                        }
                        self.lastOnLayer = .pcm
                        if self.passthrough.running {
                            self.startTapPassthrough()
                        }
                        self.rebuildMenu()
                    }
                } else if self.layer.rawValue < target.rawValue {
                    self.transition(to: target)
                }
                self.suppressDefaultFollowUntil =
                    Date().addingTimeInterval(5.0)
    }

    // Walk the layer staircase one step at a time (v0.4.29).
    // The only entry point for Lilin/DoP on/off, launch and
    // quit; nothing else starts or stops the pipeline for
    // layer changes.
    private func transition(to target: Layer, forQuit: Bool = false) {
        let startedFromOff = (layer == .off)
        var pauseScheduled = false
        while layer.rawValue < target.rawValue {
            if startedFromOff && layer == .pcm && target == .dop {
                // One breath (1 s) at the PCM layer before
                // attempting DoP, so the device and route settle.
                pauseScheduled = true
                transitionGeneration += 1
                let generation = transitionGeneration
                lilinLog("layer: pausing 1s at PCM before DoP attempt")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self = self else { return }
                    if generation != self.transitionGeneration { return }
                    if self.layer == .pcm {
                        self.transition(to: .dop)
                    }
                }
                break
            }
            let before = layer
            stepUp()
            if layer == before { break }
        }
        while layer.rawValue > target.rawValue {
            let before = layer
            stepDown(forQuit: forQuit)
            if layer == before { break }
        }
        if layer != .off { lastOnLayer = layer }
        let d = UserDefaults.standard
        d.set(layer.rawValue, forKey: "lilin.restoreLayer")
        d.set(lastOnLayer.rawValue, forKey: "lilin.lastOnLayer")
        lilinLog("layer: now \(layer) (target \(target))")
        rebuildMenu()
        // Retry ascent when the start failed (v0.4.32): right
        // after wake the USB device is still re-enumerating and
        // AudioOutputUnitStart blocks then fails (OSStatus 35
        // observed). Retry a few times instead of giving up;
        // a user toggle bumps the generation and cancels.
        if layer == target { transitionRetries = 0 }
        if !pauseScheduled && layer == .off && target != .off && transitionRetries < 4 {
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
        }
    }

    private func stepUp() {
        switch layer {
        case .off:
            outputMode = .pcm
            passthrough.setOutputMode(.pcm)
            lastError = nil
            startTapPassthrough()
            layer = passthrough.running ? .pcm : .off
        case .pcm:
            setOutputMode(.dop)
            layer = (passthrough.running && outputMode == .dop) ? .dop : .pcm
        case .dop:
            break
        }
    }

    private func stepDown(forQuit: Bool) {
        switch layer {
        case .dop:
            // PCM restart re-syncs the system default to the
            // selected device, so output never strands on the
            // parked speakers.
            setOutputMode(.pcm)
            layer = .pcm
        case .pcm:
            passthrough.stop(forQuit: forQuit)
            suppressDefaultFollowUntil = max(suppressDefaultFollowUntil,
                                             Date().addingTimeInterval(2.0))
            layer = .off
        case .off:
            break
        }
    }

    // Watch the system default output (v0.4.16) so changes made
    // outside Lilin — Audio MIDI Setup, System Settings, plugging
    // or unplugging a DAC — are reflected in Lilin's selection
    // instead of silently diverging from it. Lilin's own writes
    // (menu selection) also fire this; those already match
    // selectedOutputID and only refresh the menu.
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
        if outputMode == .dop && passthrough.running {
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
        if passthrough.running {
            startTapPassthrough()
        } else {
            rebuildMenu()
        }
        scheduleDelayedRebuild()
    }

    private func startTapPassthrough() {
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
        if let error = error, outputMode == .dop {
            // DoP start failed: fall back to PCM so sound keeps
            // playing. Reason goes to the log only (v0.4.30);
            // this is a normal state when the DoP device was
            // unplugged between quit and relaunch.
            lilinLog("DoP start failed (\(error)); falling back to PCM")
            outputMode = .pcm
            UserDefaults.standard.set(OutputMode.pcm.rawValue, forKey: "lilin.outputMode")
            passthrough.setOutputMode(.pcm)
            lastError = passthrough.startTap(output: output)
            if lastError != nil {
                // OSStatus 35 can poison the whole pipeline so
                // even PCM/speaker starts fail afterwards
                // (v0.4.40). Replace the engine wholesale --
                // the in-app equivalent of restarting -- and
                // retry PCM once on the system default.
                lilinLog("start: PCM fallback also failed; replacing engine")
                passthrough.stop()
                passthrough = PassthroughEngine()
                applySettingsToEngine()
                let defOut = defaultOutputDeviceID()
                if let d = devices.first(where: {
                    $0.id == defOut && !$0.isBlackHole
                }) {
                    selectedOutputID = d.id
                    lastError = passthrough.startTap(output: d)
                }
            }
        } else {
            lastError = error
            if error == nil { lastNotice = nil }
        }
        // The engine picks the highest supported DSD rate
        // (v0.4.21); keep the local copy in sync for the status
        // line and logs.
        if passthrough.dsdRate != dsdRate {
            dsdRate = passthrough.dsdRate
            UserDefaults.standard.set(dsdRate, forKey: "lilin.dsdRate")
        }
        if let error = lastError, error.contains("35") {
            needsRestart = true
        } else if lastError == nil {
            needsRestart = false
        }
        suppressDefaultFollowUntil = max(suppressDefaultFollowUntil,
                                         Date().addingTimeInterval(2.0))
        rebuildMenu()
        scheduleDelayedRebuild()
    }

    // Rate changes settle asynchronously; refresh the menu shortly
    // after a start/rate change so the status shows the settled
    // rate even if the first rebuild raced it (v0.4.0).
    private func scheduleDelayedRebuild() {
        for delay in [0.35, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.rebuildMenu()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Descend the staircase on quit (v0.4.29): remember the
        // current layer, walk dop->pcm->off, then close. The
        // next launch ascends back to the remembered layer.
        let layerBeforeQuit = layer
        transition(to: .off, forQuit: true)
        UserDefaults.standard.set(layerBeforeQuit.rawValue,
                                  forKey: "lilin.restoreLayer")
        lilinLog("quit: descended from \(layerBeforeQuit); next launch restores it")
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
        if passthrough.dopActive && volumeKeyListener == nil {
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
                    guard let self = self, self.passthrough.dopActive,
                          self.volumeKeyDeviceID != 0,
                          self.deviceOutputMuteIsOff()
                    else { return }
                    setDeviceOutputMute(self.volumeKeyDeviceID, muted: true)
                }
            }
            muteKeyListener = muteBlock
            AudioObjectAddPropertyListenerBlock(
                parked, &muteAddress, DispatchQueue.main, muteBlock)
            lilinLog("volume keys: watching parked device \(parked)")
        } else if !passthrough.dopActive && volumeKeyListener != nil {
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
        guard passthrough.dopActive, volumeKeyDeviceID != 0,
              let scalar = deviceVirtualMainVolume(volumeKeyDeviceID)
        else { return }
        let delta = Double(scalar - volumeKeyLastScalar)
        if abs(delta) < 0.001 { return }
        volumeKeyLastChange = Date()
        volumeKeyLastScalar = scalar
        dopVolumeDb = max(-60, min(0, dopVolumeDb + delta * 60))
        passthrough.setDoPVolumeDb(dopVolumeDb)
        UserDefaults.standard.set(dopVolumeDb, forKey: "lilin.dopVolumeDb")
        // Volume keys unmute the parked speakers (OS behavior);
        // re-mute immediately so a following DoP-off transition
        // cannot leak (v0.4.51).
        setDeviceOutputMute(volumeKeyDeviceID, muted: true)
        lilinLog("volume keys: DoP volume \(dopVolumeDb) dB")
    }

    private func deviceOutputMuteIsOff() -> Bool {
        return deviceOutputMute(volumeKeyDeviceID) == false
    }

    private func rebuildMenu() {
        syncVolumeKeyWatcher()
        if menuIsOpen {
            populateMenu(menu)
        } else {
            statusItem.button?.image = needsRestart ? makeMenuBarWarningIcon() : (passthrough.running ? menuBarIconOn : menuBarIconOff)
            statusItem.button?.title = ""
        }
    }

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let devices = allAudioDevices()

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
            menu.addItem(restart)
            menu.addItem(.separator())
        }
        if let error = lastError {
            statusLine1 = "エラー"
            statusLine2 = error
        } else if passthrough.running, let out = passthrough.outputDevice {
            // No DSP ON/OFF wording (v0.4.5): the DSP always runs.
            let muteText: String = passthrough.muted ? " / ミュート中" : ""
            if passthrough.dopActive {
                let carrierKHz = dopCarrierRateHz(forDSDRate: passthrough.dsdRate) / 1000.0
                statusLine1 = "再生中（DoP） → \(out.name)"
                statusLine2 = "DSD\(passthrough.dsdRate) (\(carrierKHz)kHz) / 5次ΔΣ\(muteText)"
            } else {
                statusLine1 = "再生中 → \(out.name)"
                statusLine2 = "@ \(Int(passthrough.pipelineSampleRate))Hz / 5次ΔΣ ×\(oversample)\(muteText)"
            }
        } else {
            let sel = devices.first(where: { $0.id == selectedOutputID })
            let selText = sel.map { "\($0.name) (\(Int($0.sampleRate))Hz)" } ?? "(なし)"
            statusLine1 = "停止中 → \(selText)"
            statusLine2 = "@ \(sel.map { Int($0.sampleRate) } ?? 0)Hz"
        }
        for line in [statusLine1, statusLine2] {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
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
        if let safety = passthrough.safetyNotice {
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
        var selRates: [Double] = []
        if let sel = selDevice {
            selRates = availableSampleRates(sel.id)
        }
        // Same screening as the DoP device list (v0.4.33):
        // carrier rate plus integer >=24-bit format. BlackHole
        // (float formats) is therefore DoP-unsupported here too.
        var dopSupported = false
        if let sel = selDevice {
            dopSupported = !deviceSupportedDSDRates(sel.id).isEmpty
        }
        _ = selRates
        let lilinRow = NSMenuItem()
        lilinRow.view = makeToggleRow(label: "Lilin",
                                      isOn: passthrough.running,
                                      isEnabled: true,
                                      prominent: true) { [weak self] turnOn in
            self?.lilinToggleChanged(turnOn: turnOn)
        }
        menu.addItem(lilinRow)
        if !passthrough.running {
            let volHead = NSMenuItem(title: "音量", action: nil, keyEquivalent: "")
            volHead.isEnabled = false
            menu.addItem(volHead)
            let volItem = NSMenuItem()
            volItem.view = makeVolumeView()
            menu.addItem(volItem)
            let muteItem = NSMenuItem(
                title: currentMuted() ? "ミュートを解除" : "ミュート",
                action: #selector(muteAction), keyEquivalent: "")
            muteItem.target = self
            menu.addItem(muteItem)
        }
        // While Lilin is off (v0.4.28, user design), the upper
        // layer does not exist: DSD toggle, DoP volume, mute,
        // oversample, exciter and AGC are hidden. Only the
        // output device/rate and bit depth remain selectable,
        // like Audio MIDI Setup.
        if passthrough.running {
        let dsdRow = NSMenuItem()
        dsdRow.view = makeToggleRow(label: "DSD出力（DoP）",
                                    isOn: outputMode == .dop,
                                    isEnabled: dopSupported || outputMode == .dop,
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
        volItem.view = makeVolumeView()
        menu.addItem(volItem)

        // Mute in both modes (v0.4.5). In DoP a separate mute
        // gain ramps the modulator input to true zero (v0.4.6;
        // idle pattern continues, LED stays green, fully
        // silent); in PCM the output unit pauses.
        let muteItem = NSMenuItem(title: currentMuted() ? "ミュートを解除" : "ミュート",
                                  action: #selector(muteAction), keyEquivalent: "")
        muteItem.target = self
        menu.addItem(muteItem)
        menu.addItem(.separator())
        addOutputDeviceSection(to: menu, devices: devices)
        menu.addItem(.separator())

        // Settings (persisted; exciter/AGC apply live, oversample
        // re-initializes the engine via a pipeline restart).
        // In DoP mode there is no rate selection (v0.4.21): the
        // highest DSD rate the device supports is used
        // automatically, shown in the status line while running.
        if outputMode == .dop {
            // No DSD rate display (v0.4.22, user request): the
            // highest supported rate is used automatically and
            // the status line shows it while running.
        } else {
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
        if !passthrough.running {
            addOutputDeviceSection(to: menu, devices: devices)
        }


        menu.addItem(.separator())
        let openLog = NSMenuItem(title: "ログを開く (LilinMac.log)", action: #selector(openLogAction), keyEquivalent: "")
        openLog.target = self
        menu.addItem(openLog)
        let restart = NSMenuItem(title: "アプリを再度開く", action: #selector(restartAction), keyEquivalent: "")
        restart.target = self
        menu.addItem(restart)
        let quit = NSMenuItem(title: "終了", action: #selector(quitAction), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.button?.image = needsRestart ? makeMenuBarWarningIcon() : (passthrough.running ? menuBarIconOn : menuBarIconOff)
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
        if passthrough.dopActive {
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
                        && dsd == passthrough.dsdRate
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
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.transition(to: turnOn ? .dop : .pcm)
        }
    }
    // Mute mirrors the volume slider (v0.4.46): DoP layer
    // mutes the modulator; PCM/off toggle the OS device mute.
    private func currentMuted() -> Bool {
        if outputMode == .dop && passthrough.running {
            return passthrough.muted
        }
        return deviceOutputMute(selectedOutputID) ?? false
    }

    @objc private func muteAction() {
        if outputMode == .dop && passthrough.running {
            passthrough.setMuted(!passthrough.muted)
        } else {
            let now = deviceOutputMute(selectedOutputID) ?? false
            setDeviceOutputMute(selectedOutputID, muted: !now)
        }
        rebuildMenu()
    }
    @objc private func selectOversample(_ sender: NSMenuItem) {
        guard let n = sender.representedObject as? NSNumber else { return }
        let idx = n.intValue
        guard oversampleOptions.indices.contains(idx) else { return }
        let value = oversampleOptions[idx]
        if value == oversample { return }
        oversample = value
        UserDefaults.standard.set(value, forKey: "lilin.oversample")
        passthrough.setOversample(value)
        lilinLog("setting oversample=×\(value)\(passthrough.running ? " (restarting pipeline)" : "")")
        if passthrough.running {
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
        lilinLog("output mode selected: \(mode == .dop ? "DoP (highest supported DSD rate)" : "PCM")")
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

    private func makeVolumeView() -> NSView {
        // Slider widened ~1.5x in v0.4.4 (170 -> 255 pt); the menu
        // is already wide from the status/settings lines.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 350, height: 30))
        let slider = NSSlider(frame: NSRect(x: 18, y: 5, width: 255, height: 20))
        slider.minValue = -60
        slider.maxValue = 0
        slider.isContinuous = true
        slider.cell = PurpleSliderCell()
        slider.minValue = -60
        slider.maxValue = 0
        slider.target = self
        if outputMode == .dop && passthrough.running {
            slider.doubleValue = dopVolumeDb
            slider.action = #selector(dopVolumeChanged(_:))
        } else {
            // Slider position = OS scalar (matches Audio MIDI
            // position); readout = OS dB value.
            slider.minValue = 0
            slider.maxValue = 1
            slider.doubleValue = Double(
                deviceVirtualMainVolume(selectedOutputID) ?? 0)
            slider.action = #selector(pcmVolumeChanged(_:))
        }
        container.addSubview(slider)
        let initialDb = (outputMode == .dop && passthrough.running)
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
        let scalar = Float32(sender.doubleValue)
        setDeviceVirtualMainVolume(selectedOutputID, volume: scalar)
        setDeviceOutputVolume(selectedOutputID, element: 1, volume: scalar)
        setDeviceOutputVolume(selectedOutputID, element: 2, volume: scalar)
        let db = pcmVolumeDb()
        dopVolumeLabel?.stringValue = "\(Int(db.rounded())) dB"
    }

    @objc private func dopVolumeChanged(_ sender: NSSlider) {
        dopVolumeDb = sender.doubleValue
        dopVolumeLabel?.stringValue = dopVolumeText()
        passthrough.setDoPVolumeDb(dopVolumeDb)
        UserDefaults.standard.set(dopVolumeDb, forKey: "lilin.dopVolumeDb")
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
        guard let pair = sender.representedObject as? [NSNumber], pair.count == 2 else { return }
        let deviceID = AudioDeviceID(pair[0].uint32Value)
        let dsd = pair[1].intValue
        if deviceID == selectedOutputID && dsd == passthrough.dsdRate
            && passthrough.dopActive {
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
        if passthrough.running { startTapPassthrough() } else { rebuildMenu() }
        scheduleDelayedRebuild()
    }

    @objc private func selectOutputRate(_ sender: NSMenuItem) {
        if passthrough.dopActive { rebuildMenu(); return }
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
            // The picked rate is not written in DoP mode; the
            // device is simply selected and plays at its highest
            // supported DSD rate (v0.4.21).
            _ = rate
            lastError = nil
            lilinLog("DoP output device selected from menu: device \(deviceID) (highest supported DSD rate)")
            if passthrough.running { startTapPassthrough() } else { rebuildMenu() }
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
            if passthrough.running { startTapPassthrough() } else { rebuildMenu() }
            scheduleDelayedRebuild()
            return
        }
        let wasRunning = passthrough.running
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
                setDeviceNominalSampleRate(deviceID, rate)
            }
        } else {
            rateSet = setDeviceNominalSampleRate(deviceID, rate)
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
        let wasRunning = passthrough.running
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
        // Relaunch self (v0.4.50): descend the staircase first
        // via the normal quit path, then open a fresh instance.
        let bundlePath = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open -n \"$1\"",
                          "sh", bundlePath]
        try? task.run()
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
