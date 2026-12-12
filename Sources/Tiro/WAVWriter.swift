import Foundation

/// Schreibender 16-kHz-mono-s16 WAV-Writer (streaming, Header wird am Ende nachgezogen).
/// Thread-safety: Aufrufer garantiert serialen Zugriff (eigene Queue).
final class WAVWriter {
    private let fileHandle: FileHandle
    private let sampleRate: Int
    private let channels: Int
    private var dataBytes: UInt64 = 0
    private var closed = false

    init(url: URL, sampleRate: Int = Int(AppConstants.outputSampleRate), channels: Int = AppConstants.outputChannels) throws {
        self.sampleRate = sampleRate
        self.channels = channels
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // Datei (neu) anlegen und Header-Placeholder schreiben.
        FileManager.default.createFile(atPath: url.path, contents: nil)
        self.fileHandle = try FileHandle(forWritingTo: url)
        try self.writeHeaderPlaceholder()
    }

    private func uint32LE(_ v: UInt32) -> Data {
        var le = v.littleEndian
        return withUnsafeBytes(of: &le) { Data($0) }
    }

    private func uint16LE(_ v: UInt16) -> Data {
        var le = v.littleEndian
        return withUnsafeBytes(of: &le) { Data($0) }
    }

    private func writeHeaderPlaceholder() throws {
        let byteRate = UInt32(sampleRate) * UInt32(channels) * 2
        var d = Data()
        d.append(Data("RIFF".utf8))
        d.append(uint32LE(36))                       // placeholder, wird in close() aktualisiert
        d.append(Data("WAVE".utf8))
        d.append(Data("fmt ".utf8))
        d.append(uint32LE(16))                       // PCM-Chunk-Größe
        d.append(uint16LE(1))                        // audioFormat = PCM
        d.append(uint16LE(UInt16(channels)))
        d.append(uint32LE(UInt32(sampleRate)))
        d.append(uint32LE(byteRate))
        d.append(uint16LE(UInt16(channels * 2)))     // blockAlign
        d.append(uint16LE(16))                       // bitsPerSample
        d.append(Data("data".utf8))
        d.append(uint32LE(0))                        // placeholder, wird in close() aktualisiert
        try fileHandle.write(contentsOf: d)
    }

    /// Schreibt s16-Mono-Samples (kleinendianig auf disk, wie erwartet).
    func write(_ samples: [Int16]) throws {
        guard !closed else { return }
        guard !samples.isEmpty else { return }
        let bytes = samples.withUnsafeBufferPointer { ptr in
            Data(bytes: ptr.baseAddress!, count: ptr.count * MemoryLayout<Int16>.size)
        }
        try fileHandle.write(contentsOf: bytes)
        dataBytes += UInt64(samples.count * MemoryLayout<Int16>.size)
    }

    func write(_ slice: ArraySlice<Int16>) throws {
        try write(Array(slice))
    }

    enum RepairError: LocalizedError {
        case notOwnFormat
        var errorDescription: String? { String(localized: "Unknown WAV format (no Tiro header).") }
    }

    /// Repariert den Header einer nicht sauber geschlossenen Datei (Absturz/Stromausfall
    /// während der Aufnahme: Größenfelder stehen noch auf dem Placeholder). Die Größen werden
    /// aus der Dateilänge berechnet (nur ganze Frames). Liefert die Anzahl Audio-Bytes;
    /// ein korrekter Header bleibt unverändert.
    @discardableResult
    static func repairHeader(at url: URL) throws -> UInt64 {
        let fh = try FileHandle(forUpdating: url)
        defer { try? fh.close() }
        let size = try fh.seekToEnd()
        guard size >= 44 else { return 0 }
        try fh.seek(toOffset: 0)
        guard let header = try fh.read(upToCount: 44), header.count == 44,
              header[0..<4] == Data("RIFF".utf8), header[8..<12] == Data("WAVE".utf8),
              header[36..<40] == Data("data".utf8) else {
            throw RepairError.notOwnFormat
        }
        let blockAlign = UInt64(max(1, UInt16(header[32]) | UInt16(header[33]) << 8))
        let dataBytes = min((size - 44) / blockAlign * blockAlign, UInt64(UInt32.max - 36))
        let stored = UInt32(header[40]) | UInt32(header[41]) << 8 | UInt32(header[42]) << 16 | UInt32(header[43]) << 24
        if UInt64(stored) != dataBytes {
            func le(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
            try fh.seek(toOffset: 4)
            try fh.write(contentsOf: le(36 + UInt32(dataBytes)))
            try fh.seek(toOffset: 40)
            try fh.write(contentsOf: le(UInt32(dataBytes)))
            Log.notice(.wav, "Header repariert: \(url.path) (\(stored) → \(dataBytes) Bytes)")
        }
        return dataBytes
    }

    /// Schließt die Datei und schreibt die finalen RIFF/data-Größen in den Header.
    func close() throws {
        guard !closed else { return }
        closed = true
        let riffSize: UInt32 = 36 + UInt32(truncatingIfNeeded: dataBytes)
        let dataSize = UInt32(truncatingIfNeeded: dataBytes)
        try fileHandle.seek(toOffset: 4)
        try fileHandle.write(contentsOf: uint32LE(riffSize))
        try fileHandle.seek(toOffset: 40)
        try fileHandle.write(contentsOf: uint32LE(dataSize))
        try fileHandle.close()
        let seconds = Double(dataBytes) / Double(sampleRate * channels * 2)
        Log.info(.wav, "Geschlossen: \(dataBytes) Bytes Audio = \(String(format: "%.1f", seconds)) s")
    }
}
