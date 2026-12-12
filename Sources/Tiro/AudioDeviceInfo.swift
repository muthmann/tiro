import Foundation
import CoreAudio

/// Lesbare Beschreibung der Audio-Geräte fürs Log (Name, UID, Rate, Kanäle, Transport,
/// Default-Markierungen). Hilft beim Nachvollziehen von Gerätewechseln (AirPods rein/raus,
/// Headset-Modus mit 16/24 kHz, virtuelle Geräte von Teams/Zoom …).
enum AudioDeviceInfo {
    static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var a = addr(selector)
        let s = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        return (s == noErr && id != 0) ? id : nil
    }

    static var defaultInput: AudioDeviceID? { defaultDevice(kAudioHardwarePropertyDefaultInputDevice) }
    static var defaultOutput: AudioDeviceID? { defaultDevice(kAudioHardwarePropertyDefaultOutputDevice) }
    static var defaultSystemOutput: AudioDeviceID? { defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice) }

    /// Kurz: `"AirPods von Mika" (24000 Hz, BT)`.
    static func short(_ id: AudioDeviceID?) -> String {
        guard let id else { return "–" }
        let rate = nominalRate(id).map { "\(Int($0)) Hz" } ?? "? Hz"
        return "\"\(name(id) ?? "#\(id)")\" (\(rate), \(transport(id)))"
    }

    /// Alle Geräte, eine Zeile pro Gerät.
    static func summary() -> String {
        let ins = defaultInput, outs = defaultOutput, sys = defaultSystemOutput
        var lines: [String] = []
        for id in allDevices() {
            var marks: [String] = []
            if id == ins { marks.append("Default-In") }
            if id == outs { marks.append("Default-Out") }
            if id == sys { marks.append("System-Out") }
            let inCh = channels(id, scope: kAudioObjectPropertyScopeInput)
            let outCh = channels(id, scope: kAudioObjectPropertyScopeOutput)
            let rate = nominalRate(id).map { "\(Int($0)) Hz" } ?? "? Hz"
            lines.append("  • \(name(id) ?? "#\(id)") [\(uid(id) ?? "?")] \(rate), in \(inCh)/out \(outCh) ch, \(transport(id))"
                         + (marks.isEmpty ? "" : " ← " + marks.joined(separator: ", ")))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Property-Reader

    static func allDevices() -> [AudioDeviceID] {
        var a = addr(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func name(_ id: AudioDeviceID) -> String? { string(id, kAudioObjectPropertyName) }
    static func uid(_ id: AudioDeviceID) -> String? { string(id, kAudioDevicePropertyDeviceUID) }

    static func nominalRate(_ id: AudioDeviceID) -> Double? {
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        var a = addr(kAudioDevicePropertyNominalSampleRate)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &rate) == noErr ? rate : nil
    }

    static func channels(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                           mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func transport(_ id: AudioDeviceID) -> String {
        var t: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var a = addr(kAudioDevicePropertyTransportType)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &t) == noErr else { return "?" }
        switch t {
        case kAudioDeviceTransportTypeBuiltIn: return "intern"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "BT"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeVirtual: return "virtuell"
        case kAudioDeviceTransportTypeAggregate: return "Aggregat"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "Display"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless: return "Continuity"
        default: return "Typ \(Log.status(OSStatus(bitPattern: t)))"
        }
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = addr(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var cf: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &cf) == noErr else { return nil }
        return cf?.takeRetainedValue() as String?
    }

    private static func addr(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
