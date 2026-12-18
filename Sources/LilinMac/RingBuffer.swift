// RingBuffer.swift — lock-protected ring buffers between the
// input and output IO threads:
//   AUHAL (input, Process Tap aggregate) -> ring buffer -> DSP
//     -> DefaultOutput AU (real device)
// (AVAudioEngine's device management fought us — input format
// stayed empty, output device property was rejected — so the
// engine talks to the HAL directly. The AudioUnit helper
// functions at the bottom of this file live here for historical
// reasons; they are used by PassthroughEngine.)
import Foundation
import CoreAudio
import AudioToolbox

final class RingBuffer {
    private var storage: [Float] // interleaved stereo
    private let capacityFrames: Int
    private var writePos = 0 // total frames written (monotonic)
    private var readPos = 0  // total frames read (monotonic)
    private let lock = NSLock()

    init(capacityFrames: Int) {
        self.capacityFrames = capacityFrames
        self.storage = [Float](repeating: 0, count: capacityFrames * 2)
    }
    var available: Int { writePos - readPos }
    func write(_ data: UnsafePointer<Float>, frames: Int) {
        lock.lock(); defer { lock.unlock() }
        for i in 0..<frames {
            let idx = ((writePos + i) % capacityFrames) * 2
            storage[idx] = data[i * 2]
            storage[idx + 1] = data[i * 2 + 1]
        }
        writePos += frames
        // Overrun (e.g. after an output stall): drop the oldest frames and
        // keep only a small backlog, so latency heals back to ~0.17 s
        if available > capacityFrames * 3 / 4 {
            readPos = writePos - min(capacityFrames / 2, 8192)
        }
    }
    func read(into data: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = min(frames, available)
        for i in 0..<n {
            let idx = ((readPos + i) % capacityFrames) * 2
            data[i * 2] = storage[idx]
            data[i * 2 + 1] = storage[idx + 1]
        }
        readPos += n
        return n
    }
    func reset() { lock.lock(); writePos = 0; readPos = 0; lock.unlock() }
}

// Int32 variant for DoP frames (interleaved stereo, top 24 bits are
// the DoP frame). Same overrun policy as RingBuffer.
final class RingBufferInt32 {
    private var storage: [Int32]
    private let capacityFrames: Int
    private var writePos = 0
    private var readPos = 0
    private let lock = NSLock()

    init(capacityFrames: Int) {
        self.capacityFrames = capacityFrames
        self.storage = [Int32](repeating: 0, count: capacityFrames * 2)
    }
    var available: Int { writePos - readPos }
    func write(_ data: UnsafePointer<Int32>, frames: Int) {
        lock.lock(); defer { lock.unlock() }
        for i in 0..<frames {
            let idx = ((writePos + i) % capacityFrames) * 2
            storage[idx] = data[i * 2]
            storage[idx + 1] = data[i * 2 + 1]
        }
        writePos += frames
        if available > capacityFrames * 3 / 4 {
            readPos = writePos - min(capacityFrames / 2, 16384)
        }
    }
    func read(into data: UnsafeMutablePointer<Int32>, frames: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = min(frames, available)
        for i in 0..<n {
            let idx = ((readPos + i) % capacityFrames) * 2
            data[i * 2] = storage[idx]
            data[i * 2 + 1] = storage[idx + 1]
        }
        readPos += n
        return n
    }
    func reset() { lock.lock(); writePos = 0; readPos = 0; lock.unlock() }
}

// Returns the unit and the OSStatus of its creation (nil status
// when no matching component exists), so start failures can
// propagate the status numerically (see StartError).
func makeUnit(subType: OSType) -> (unit: AudioUnit?, osStatus: OSStatus?) {
    var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                         componentSubType: subType,
                                         componentManufacturer: kAudioUnitManufacturer_Apple,
                                         componentFlags: 0, componentFlagsMask: 0)
    guard let comp = AudioComponentFindNext(nil, &desc) else { return (nil, nil) }
    var unit: AudioUnit?
    let st = AudioComponentInstanceNew(comp, &unit)
    if st != noErr { lilinLog("AudioComponentInstanceNew(subType \(subType)) -> OSStatus \(st)") }
    return (unit, st == noErr ? nil : st)
}

func setCurrentDevice(_ unit: AudioUnit, _ deviceID: AudioDeviceID, label: String) -> OSStatus {
    var id = deviceID
    let st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                  kAudioUnitScope_Global, 0, &id,
                                  UInt32(MemoryLayout<AudioDeviceID>.size))
    lilinLog("setCurrentDevice(\(label)) -> \(deviceID): OSStatus \(st)")
    return st
}

func logSystemDefaultOutput() {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var devID: AudioDeviceID = 0
    var sz = UInt32(MemoryLayout<AudioDeviceID>.size)
    let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &sz, &devID)
    guard st == noErr else { lilinLog("system default output: query failed OSStatus \(st)"); return }
    let info = allAudioDevices().first(where: { $0.id == devID })
    lilinLog("system default output device: \(info?.name ?? "unknown") (id \(devID)) nominal rate=\(info?.sampleRate ?? 0)")
}
