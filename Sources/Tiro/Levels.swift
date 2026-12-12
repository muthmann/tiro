import Foundation
import Combine

/// Live-Pegel (RMS, 0…1) von Systemaudio (Teilnehmer) und eigenem Mic (inkl. Mic-Gain),
/// so wie sie im Mix landen. Nur während der Aufnahme aktiv; Updates mit 10 Hz.
final class LevelMonitor: ObservableObject {
    @Published private(set) var system: Float = 0
    @Published private(set) var mic: Float = 0
    @Published private(set) var active = false

    /// Von der Mix-Queue aufrufbar.
    func post(system: Float, mic: Float) {
        DispatchQueue.main.async { [self] in
            // Schnell hoch, langsam runter – ruhigere Anzeige.
            self.system = max(system, self.system * 0.6)
            self.mic = max(mic, self.mic * 0.6)
            active = true
        }
    }

    func reset() {
        DispatchQueue.main.async { [self] in
            system = 0
            mic = 0
            active = false
        }
    }

    /// RMS → 0…1 für Balken (−60 dBFS … 0 dBFS).
    static func meterValue(_ rms: Float) -> Double {
        guard rms > 0 else { return 0 }
        let db = 20 * log10(Double(rms))
        return min(1, max(0, (db + 60) / 60))
    }
}

/// `levels.f32` im Session-Ordner: pro 100 ms ein Paar Float32 (System-RMS, Mic-RMS),
/// little-endian, zeitgleich mit `meeting.wav` ab Sekunde 0. Grundlage für die Erkennung
/// der eigenen Stimme. Schreiben nur von der Mix-Queue.
final class LevelLog {
    static let fileName = "levels.f32"
    static let windowSeconds = 0.1

    private let handle: FileHandle?
    private var pending = Data()

    init(url: URL) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
    }

    func append(system: Float, mic: Float) {
        withUnsafeBytes(of: system.bitPattern.littleEndian) { pending.append(contentsOf: $0) }
        withUnsafeBytes(of: mic.bitPattern.littleEndian) { pending.append(contentsOf: $0) }
        if pending.count >= 800 { flush() }   // ~10 s
    }

    func close() {
        flush()
        try? handle?.close()
    }

    private func flush() {
        guard !pending.isEmpty else { return }
        try? handle?.write(contentsOf: pending)
        pending.removeAll(keepingCapacity: true)
    }

    struct Sample { let system: Float; let mic: Float }

    static func read(_ url: URL) -> [Sample]? {
        guard let data = try? Data(contentsOf: url), data.count >= 8 else { return nil }
        var out: [Sample] = []
        out.reserveCapacity(data.count / 8)
        data.withUnsafeBytes { raw in
            for i in 0..<(raw.count / 8) {
                let s = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 8, as: UInt32.self))
                let m = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 8 + 4, as: UInt32.self))
                out.append(Sample(system: Float(bitPattern: s), mic: Float(bitPattern: m)))
            }
        }
        return out
    }
}

/// „Welcher Sprecher bin ich?“ – Mic und Systemaudio sind getrennte Quellen: Spricht ein
/// Sprecher überwiegend, während das Mic deutlich lauter ist als das Systemaudio, ist das
/// die eigene Stimme. (Mit Kopfhörern zuverlässig; über Lautsprecher hört das Mic die
/// anderen mit, ist aber trotzdem leiser als deren direkter Systemton.)
enum SelfSpeakerDetector {
    /// Mic ≥ −46 dBFS und ≥ 6 dB über dem Systemaudio.
    static let micFloor: Float = 0.005
    static let dominance: Float = 2

    static func detect(words: [TranscriptionWord], levels: [LevelLog.Sample]) -> Int? {
        guard !levels.isEmpty else { return nil }
        var total: [Int: Int] = [:]
        var micDominant: [Int: Int] = [:]
        let w = LevelLog.windowSeconds
        for word in words {
            let a = max(0, Int(word.start / w))
            let b = min(levels.count, Int((word.end / w).rounded(.up)))
            guard a < b else { continue }
            for i in a..<b {
                total[word.speaker, default: 0] += 1
                let l = levels[i]
                if l.mic > micFloor && l.mic > l.system * dominance {
                    micDominant[word.speaker, default: 0] += 1
                }
            }
        }
        // Mindestens 3 s Sprechzeit, mehr als die Hälfte davon „Mic dominiert“ – und das bei
        // genau einem Sprecher. Dominiert das Mic bei mehreren (Gespräch vor Ort: alle sprechen
        // ins Mic, Systemaudio ist still), ist „ich“ nicht bestimmbar.
        let ratios = total.compactMap { speaker, n -> (Int, Double)? in
            n >= 30 ? (speaker, Double(micDominant[speaker] ?? 0) / Double(n)) : nil
        }
        let dominant = ratios.filter { $0.1 >= 0.5 }
        guard dominant.count == 1 else {
            if dominant.count > 1 {
                Log.info(.transcript, "Eigene Stimme nicht eindeutig: Mic dominiert bei \(dominant.count) Sprechern (Gespräch vor Ort?)")
            }
            return nil
        }
        return dominant[0].0
    }
}
