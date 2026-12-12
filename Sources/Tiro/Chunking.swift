import Foundation

// Lange Aufnahmen in Teilen transkribieren: Teile planen (Schnitt an der leisesten Stelle),
// Teil-WAVs streamen, nacheinander transkribieren, Wörter mit Zeitversatz zusammenführen und
// Sprecher über die Teile hinweg verknüpfen.

/// Zeitbereich eines Teils in Sekunden (bezogen auf meeting.wav).
struct AudioChunk: Equatable {
    var start: Double
    var end: Double
    var duration: Double { end - start }
}

// MARK: - WAV lesen/schneiden (streamend)

enum WAVFile {
    struct Info: Equatable {
        var dataOffset: UInt64
        var dataBytes: UInt64
        var sampleRate: Int
        var channels: Int
        var bitsPerSample: Int
        var bytesPerFrame: Int { channels * bitsPerSample / 8 }
        var duration: Double { Double(dataBytes) / Double(max(1, sampleRate * bytesPerFrame)) }
    }

    enum WAVError: LocalizedError {
        case unsupported(String)
        var errorDescription: String? { if case let .unsupported(m) = self { return m }; return nil }
    }

    /// Header lesen (RIFF-Chunks ablaufen). Die Datengröße kommt aus der Dateilänge, falls der
    /// Header noch den Placeholder enthält (Absturz).
    static func info(_ url: URL) throws -> Info {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let fileSize = try fh.seekToEnd()
        try fh.seek(toOffset: 0)
        guard let head = try fh.read(upToCount: 4096), head.count >= 12,
              head[0..<4] == Data("RIFF".utf8), head[8..<12] == Data("WAVE".utf8) else {
            throw WAVError.unsupported(String(localized: "Not a WAV file: \(url.lastPathComponent)"))
        }
        func u16(_ o: Int) -> Int { Int(head[o]) | Int(head[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        var pos = 12
        var fmt: (channels: Int, rate: Int, bits: Int)?
        while pos + 8 <= head.count {
            let id = String(decoding: head[pos..<pos + 4], as: UTF8.self)
            let size = u32(pos + 4)
            if id == "fmt ", pos + 24 <= head.count {
                fmt = (u16(pos + 10), u32(pos + 12), u16(pos + 22))
            } else if id == "data" {
                guard let f = fmt, f.bits == 16, f.channels >= 1, f.rate > 0 else {
                    throw WAVError.unsupported(String(localized: "WAV format not supported (16-bit PCM only)"))
                }
                let offset = UInt64(pos + 8)
                let available = fileSize > offset ? fileSize - offset : 0
                let frame = UInt64(f.channels * 2)
                let stored = UInt64(size)
                let bytes = (stored == 0 || stored > available ? available : stored) / frame * frame
                return Info(dataOffset: offset, dataBytes: bytes, sampleRate: f.rate,
                            channels: f.channels, bitsPerSample: f.bits)
            }
            pos += 8 + size + (size & 1)
        }
        throw WAVError.unsupported(String(localized: "WAV without data chunk: \(url.lastPathComponent)"))
    }

    /// Ausschnitt `start…end` (Sekunden) als eigene WAV schreiben – blockweise, ohne die
    /// ganze Aufnahme zu laden.
    static func writeSlice(of source: URL, info: Info, start: Double, end: Double, to dest: URL) throws {
        let frame = UInt64(info.bytesPerFrame)
        let rate = Double(info.sampleRate)
        let a = min(info.dataBytes, UInt64(max(0, start * rate).rounded()) * frame)
        let b = min(info.dataBytes, UInt64(max(0, end * rate).rounded()) * frame)
        let count = b > a ? b - a : 0
        guard FileManager.default.createFile(atPath: dest.path, contents: nil) else {
            throw WAVError.unsupported(String(localized: "Couldn't create the part WAV: \(dest.path)"))
        }
        let out = try FileHandle(forWritingTo: dest)
        defer { try? out.close() }
        try out.write(contentsOf: header(dataBytes: count, info: info))
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try input.seek(toOffset: info.dataOffset + a)
        var remaining = count
        while remaining > 0 {
            let n = Int(min(remaining, 4 << 20))
            guard let block = try input.read(upToCount: n), !block.isEmpty else { break }
            try out.write(contentsOf: block)
            remaining -= UInt64(block.count)
        }
    }

    static func header(dataBytes: UInt64, info: Info) -> Data {
        var d = Data()
        func le32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let size = UInt32(min(dataBytes, UInt64(UInt32.max - 36)))
        d.append(Data("RIFF".utf8)); le32(36 + size); d.append(Data("WAVE".utf8))
        d.append(Data("fmt ".utf8)); le32(16); le16(1); le16(UInt16(info.channels))
        le32(UInt32(info.sampleRate)); le32(UInt32(info.sampleRate * info.bytesPerFrame))
        le16(UInt16(info.bytesPerFrame)); le16(16)
        d.append(Data("data".utf8)); le32(size)
        return d
    }

    /// RMS pro `window` Sekunden (wie `levels.f32`), streamend berechnet.
    static func energy(of url: URL, info: Info, window: Double = LevelLog.windowSeconds) throws -> [Float] {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: info.dataOffset)
        let samplesPerWindow = max(1, Int(Double(info.sampleRate) * window)) * info.channels
        var out: [Float] = []
        out.reserveCapacity(Int(info.duration / window) + 1)
        var sum = 0.0, n = 0
        var remaining = info.dataBytes
        while remaining > 0 {
            guard let block = try fh.read(upToCount: Int(min(remaining, 1 << 20))), !block.isEmpty else { break }
            remaining -= UInt64(block.count)
            block.withUnsafeBytes { raw in
                for i in 0..<(raw.count / 2) {
                    let v = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
                    sum += v * v
                    n += 1
                    if n == samplesPerWindow {
                        out.append(Float((sum / Double(n)).squareRoot()))
                        sum = 0; n = 0
                    }
                }
            }
        }
        if n > 0 { out.append(Float((sum / Double(n)).squareRoot())) }
        return out
    }
}

// MARK: - Teile planen

enum ChunkPlanner {
    /// Sicherheitsabstand zur Grenze (5 %, 1–30 s).
    static func margin(for limit: Double) -> Double { min(30, max(1, limit * 0.05)) }
    /// Suchbereich für die leiseste Stelle vor jeder Schnittmarke (≤ 60 s, ≤ ¼ Teil).
    static func searchWindow(maxLength: Double) -> Double { min(60, maxLength * 0.25) }

    /// Teile ≤ `limit − margin`, gleichmäßig verteilt (kein Mini-Rest am Ende). Jeder Schnitt
    /// liegt an der leisesten Stelle (Energie über 0,5 s gemittelt) im Suchbereich vor der
    /// Schnittmarke. `energy`: RMS pro `window` Sekunden ab 0; leer = Schnitt an der Marke.
    static func plan(from start: Double = 0, to end: Double, limit: Double,
                     energy: [Float], window: Double = LevelLog.windowSeconds) -> [AudioChunk] {
        let maxLength = max(1, limit - margin(for: limit))
        let search = searchWindow(maxLength: maxLength)
        var chunks: [AudioChunk] = []
        var cursor = start
        while end - cursor > maxLength {
            let remainingParts = (end - cursor) / maxLength
            let parts = remainingParts.rounded(.up)
            let mark = cursor + (end - cursor) / parts
            let cut = quietest(in: max(cursor + 1, mark - search)...mark, energy: energy, window: window) ?? mark
            chunks.append(AudioChunk(start: cursor, end: cut))
            cursor = cut
        }
        chunks.append(AudioChunk(start: cursor, end: end))
        return chunks
    }

    /// Leiseste Stelle im Bereich (bei Gleichstand die spätere, also näher an der Marke).
    static func quietest(in range: ClosedRange<Double>, energy: [Float], window: Double) -> Double? {
        guard !energy.isEmpty else { return nil }
        let a = max(0, Int((range.lowerBound / window).rounded(.up)))
        let b = min(energy.count - 1, Int(range.upperBound / window))
        guard a <= b else { return nil }
        let half = max(1, Int((0.25 / window).rounded()))
        // Präfixsummen für das gleitende Mittel.
        let lo = max(0, a - half), hi = min(energy.count - 1, b + half)
        var prefix = [Double](repeating: 0, count: hi - lo + 2)
        for i in lo...hi { prefix[i - lo + 1] = prefix[i - lo] + Double(energy[i]) }
        var best: (index: Int, value: Double)?
        for i in a...b {
            let l = max(lo, i - half), r = min(hi, i + half)
            let mean = (prefix[r - lo + 1] - prefix[l - lo]) / Double(r - l + 1)
            if best == nil || mean <= best!.value { best = (i, mean) }
        }
        return best.map { Double($0.index) * window }
    }
}

// MARK: - Sprecher über Teile verknüpfen

/// Ordnet die Sprecher jedes Teils globalen Sprechernummern zu. Mit Embeddings: gierig nach
/// Kosinus-Ähnlichkeit (Schwellen wie `VoiceProfileStore`), jeder globale Sprecher höchstens
/// einmal pro Teil – zwei Sprecher desselben Teils werden nie zusammengelegt. Embeddings
/// zusammengeführter Sprecher werden nach Sprechzeit gewichtet gemittelt.
/// Ohne Embedding bekommt ein Sprecher eine neue Nummer.
struct SpeakerLinker {
    struct Global {
        let id: Int
        var embedding: [Float]?
        var seconds: Double
    }

    private(set) var globals: [Global] = []
    /// Sprecher, die mit einem aus einem früheren Teil verknüpft wurden.
    private(set) var linkedCount = 0

    /// `speakers`: Sprecher des Teils in Reihenfolge des ersten Auftretens,
    /// `seconds`: Sprechzeit (Fallback-Gewicht), `embeddings`: Embedding pro Sprecher.
    mutating func link(speakers: [Int], seconds: [Int: Double],
                       embeddings: [Int: SpeakerEmbedding]) -> [Int: Int] {
        var pairs: [(local: Int, global: Int, score: Float)] = []
        for local in speakers {
            guard let e = embeddings[local], !e.embedding.isEmpty else { continue }
            for (gi, g) in globals.enumerated() {
                guard let ge = g.embedding else { continue }
                let score = SpeakerEmbedding.cosine(e.embedding, ge)
                // Kurze Embeddings sind unsicher → strengere Schwelle.
                let threshold = e.seconds >= VoiceProfileStore.minSeconds
                    ? VoiceProfileStore.matchThreshold : VoiceProfileStore.splitThreshold
                if score >= threshold { pairs.append((local, gi, score)) }
            }
        }
        pairs.sort { $0.score > $1.score }
        var map: [Int: Int] = [:]
        var usedGlobals = Set<Int>()
        for p in pairs where map[p.local] == nil && !usedGlobals.contains(p.global) {
            map[p.local] = globals[p.global].id
            usedGlobals.insert(p.global)
            merge(into: p.global, embeddings[p.local]!, fallbackSeconds: seconds[p.local] ?? 0)
            linkedCount += 1
        }
        for local in speakers where map[local] == nil {
            let id = (globals.map(\.id).max() ?? 0) + 1
            let e = embeddings[local]
            globals.append(Global(id: id, embedding: e?.embedding,
                                  seconds: weight(e, fallback: seconds[local] ?? 0)))
            map[local] = id
        }
        return map
    }

    private func weight(_ e: SpeakerEmbedding?, fallback: Double) -> Double {
        let s = e?.seconds ?? 0
        return s > 0 ? s : max(fallback, 0.1)
    }

    private mutating func merge(into index: Int, _ e: SpeakerEmbedding, fallbackSeconds: Double) {
        var g = globals[index]
        let w1 = g.seconds, w2 = weight(e, fallback: fallbackSeconds)
        if let old = g.embedding, old.count == e.embedding.count {
            var mixed = zip(old, e.embedding).map { Float(w1) * $0 + Float(w2) * $1 }
            let norm = mixed.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
            if norm > 0 { mixed = mixed.map { $0 / norm } }
            g.embedding = mixed
        }
        g.seconds = w1 + w2
        globals[index] = g
    }

    /// Zusammengeführte Embeddings pro globalem Sprecher.
    var embeddings: [Int: SpeakerEmbedding] {
        var out: [Int: SpeakerEmbedding] = [:]
        for g in globals { if let e = g.embedding { out[g.id] = SpeakerEmbedding(embedding: e, seconds: g.seconds) } }
        return out
    }
}

// MARK: - Teile zusammenführen

enum ChunkMerger {
    struct Part {
        let chunk: AudioChunk
        let result: TranscriptionResult
    }

    struct Merged {
        var result: TranscriptionResult
        /// Sprecher vor dem Verknüpfen (Summe über alle Teile) und danach.
        var speakersBefore: Int
        var speakersAfter: Int
        var linked: Int
        var usedEmbeddings: Bool
    }

    /// Wörter mit Zeitversatz des Teils, Sprecher global nummeriert, Text aneinandergehängt.
    static func merge(_ parts: [Part]) -> Merged {
        var linker = SpeakerLinker()
        var words: [TranscriptionWord] = []
        var texts: [String] = []
        var languages: [String: Int] = [:]
        var before = 0
        let usedEmbeddings = parts.contains { !$0.result.speakerEmbeddings.isEmpty }
        for part in parts {
            let r = part.result
            var order: [Int] = []
            var seconds: [Int: Double] = [:]
            for w in r.words {
                if !order.contains(w.speaker) { order.append(w.speaker) }
                seconds[w.speaker, default: 0] += max(0, w.end - w.start)
            }
            before += order.count
            let map = linker.link(speakers: order, seconds: seconds, embeddings: r.speakerEmbeddings)
            for w in r.words {
                words.append(TranscriptionWord(word: w.word, start: w.start + part.chunk.start,
                                               end: w.end + part.chunk.start,
                                               speaker: map[w.speaker] ?? w.speaker, confidence: w.confidence))
            }
            let t = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { texts.append(t) }
            if let l = r.language { languages[l, default: 0] += 1 }
        }
        var result = TranscriptionResult(
            text: texts.joined(separator: " "),
            language: languages.max { $0.value < $1.value }?.key,
            words: words,
            speakerEmbeddings: usedEmbeddings ? linker.embeddings : [:],
            embeddingModel: parts.lazy.compactMap(\.result.embeddingModel).first)
        result.chunks = parts.map(\.chunk)
        return Merged(result: result, speakersBefore: before, speakersAfter: Set(words.map(\.speaker)).count,
                      linked: linker.linkedCount, usedEmbeddings: usedEmbeddings)
    }
}

// MARK: - Ablauf

/// Transkribiert eine Aufnahme mit einem Backend – am Stück oder, wenn sie länger ist als
/// der Anbieter annimmt, in Teilen.
///
/// - Grenze bekannt (Anbieter-Doku, Server meldet `limits`, früher gelernt) und überschritten →
///   sofort in Teilen.
/// - Sonst am Stück; antwortet der Anbieter „zu lang“, wird ohne Warteschleife geteilt: mit der
///   gemeldeten Grenze, sonst 3600 s (höchstens die halbe Aufnahme). Ist ein Teil immer noch
///   zu lang, wird die Grenze für den Rest halbiert (bzw. die neu gemeldete genommen).
struct LongAudioTranscriber {
    let backend: TranscriptionBackend
    /// Bekannte Grenze in Sekunden (nil = unbekannt).
    let knownLimit: Double?
    /// `levels.f32` der Session (Pegel für die Schnittstellen), sonst Energie aus der WAV.
    let levelsURL: URL?
    /// Neue Grenze gelernt (zum Merken für die nächste Aufnahme).
    var onLimitLearned: ((Double) -> Void)?
    /// Fortschritt: Teil n von m beginnt.
    var onProgress: ((Int, Int) -> Void)?

    static let fallbackLimit: Double = 3600
    static let minimumLimit: Double = 10

    func transcribe(wav: URL) async throws -> TranscriptionResult {
        let info = try WAVFile.info(wav)
        let duration = info.duration
        if let limit = knownLimit, duration > limit {
            Log.info(.upload, "Aufnahme \(Int(duration)) s > Grenze \(Int(limit)) s – wird in Teilen transkribiert")
            return try await chunked(wav: wav, info: info, limit: limit, learned: false)
        }
        do {
            return try await backend.transcribe(fileURL: wav)
        } catch let TranscriptionError.audioTooLong(maxSeconds, _) {
            var limit = maxSeconds ?? Self.fallbackLimit
            if limit >= duration { limit = duration / 2 }
            Log.notice(.upload, "\(backend.provider.displayName) lehnt \(Int(duration)) s ab – teile mit Grenze \(Int(limit)) s"
                       + (maxSeconds == nil ? " (nicht gemeldet, geschätzt)" : ""))
            if let maxSeconds { onLimitLearned?(maxSeconds) }
            return try await chunked(wav: wav, info: info, limit: limit, learned: maxSeconds != nil)
        }
    }

    private func chunked(wav: URL, info: WAVFile.Info, limit initial: Double, learned: Bool) async throws -> TranscriptionResult {
        let energy = loadEnergy(wav: wav, info: info)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-chunks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var limit = initial
        var limitConfirmed = learned
        var parts: [ChunkMerger.Part] = []
        var cursor = 0.0
        let duration = info.duration
        while duration - cursor > 0.05 {
            let plan = ChunkPlanner.plan(from: cursor, to: duration, limit: limit, energy: energy)
            let chunk = plan[0]
            onProgress?(parts.count + 1, parts.count + plan.count)
            let file = dir.appendingPathComponent(String(format: "chunk-%03d.wav", parts.count + 1))
            try WAVFile.writeSlice(of: wav, info: info, start: chunk.start, end: chunk.end, to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            Log.info(.upload, "Teil \(parts.count + 1)/\(parts.count + plan.count): \(String(format: "%.1f", chunk.start))–\(String(format: "%.1f", chunk.end)) s")
            do {
                let result = try await backend.transcribe(fileURL: file)
                parts.append(ChunkMerger.Part(chunk: chunk, result: result))
                cursor = chunk.end
            } catch let TranscriptionError.audioTooLong(maxSeconds, _) {
                let next = maxSeconds.map { min($0, chunk.duration * 0.9) } ?? chunk.duration / 2
                guard next >= Self.minimumLimit else { throw TranscriptionError.audioTooLong(maxSeconds: maxSeconds, audioSeconds: chunk.duration) }
                Log.warning(.upload, "Teil mit \(Int(chunk.duration)) s immer noch zu lang – Grenze \(Int(next)) s")
                limit = next
                limitConfirmed = maxSeconds != nil
                if let maxSeconds { onLimitLearned?(maxSeconds) }
            }
        }
        // Ausprobierte (nicht gemeldete) Grenze merken, wenn sie geklappt hat.
        if !limitConfirmed && limit < initial { onLimitLearned?(limit) }
        let merged = ChunkMerger.merge(parts)
        if merged.usedEmbeddings {
            Log.info(.upload, "\(parts.count) Teile zusammengeführt: \(merged.speakersBefore) Teil-Sprecher → \(merged.speakersAfter) Sprecher (\(merged.linked) per Stimme verknüpft)")
        } else if parts.count > 1 {
            Log.warning(.upload, "\(parts.count) Teile ohne Stimm-Embeddings: Sprecher lassen sich nicht über Teile verknüpfen – \(merged.speakersAfter) getrennte Sprechernummern (Namen von Hand zuordnen)")
        }
        return merged.result
    }

    /// Pegel aus `levels.f32` (System + Mic, deckt die Aufnahme ab), sonst aus der WAV.
    private func loadEnergy(wav: URL, info: WAVFile.Info) -> [Float] {
        if let url = levelsURL, let levels = LevelLog.read(url),
           Double(levels.count) * LevelLog.windowSeconds >= info.duration - 5 {
            return levels.map { $0.system + $0.mic }
        }
        do { return try WAVFile.energy(of: wav, info: info) } catch {
            Log.warning(.upload, "Energie für Schnittstellen nicht berechenbar (\(Log.describe(error))) – feste Schnitte")
            return []
        }
    }
}
