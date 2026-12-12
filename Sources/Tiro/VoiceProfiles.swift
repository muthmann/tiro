import Foundation
import Combine

// MARK: - Embedding eines Sprechers

/// TitaNet-Embedding eines Sprechers (192 Werte, L2-normiert) plus die Audiodauer, aus der
/// es berechnet wurde. Kommt vom Server (`speaker_embeddings=true` bzw.
/// `POST /v1/audio/speaker_embeddings`).
struct SpeakerEmbedding: Codable, Equatable {
    var embedding: [Float]
    var seconds: Double

    /// Kosinus-Ähnlichkeit (robust auch für nicht normierte Vektoren).
    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let n = (na * nb).squareRoot()
        return n > 0 ? dot / n : 0
    }
}

/// Embeddings pro Sprecher einer Session: `speaker-embeddings.json` im Session-Ordner
/// (neben `meeting.wav`, bewusst nicht im Transkript – das kann in einem geteilten Ordner liegen).
enum SpeakerEmbeddingsFile {
    static let fileName = "speaker-embeddings.json"

    private struct Content: Codable {
        var model: String?
        var speakers: [String: SpeakerEmbedding]
    }

    static func url(in sessionDir: URL) -> URL { sessionDir.appendingPathComponent(fileName) }

    static func load(from sessionDir: URL) -> [Int: SpeakerEmbedding] { loadWithModel(from: sessionDir).embeddings }

    /// Embeddings samt Modellname (nil = ältere Datei ohne Angabe → TitaNet vom Server).
    static func loadWithModel(from sessionDir: URL) -> (embeddings: [Int: SpeakerEmbedding], model: String?) {
        guard let data = try? Data(contentsOf: url(in: sessionDir)),
              let content = try? JSONDecoder().decode(Content.self, from: data) else { return ([:], nil) }
        var out: [Int: SpeakerEmbedding] = [:]
        for (k, v) in content.speakers { if let i = Int(k) { out[i] = v } }
        return (out, content.model)
    }

    static func save(_ embeddings: [Int: SpeakerEmbedding], model: String?, to sessionDir: URL) throws {
        let content = Content(model: model, speakers: Dictionary(uniqueKeysWithValues:
            embeddings.map { (String($0.key), $0.value) }))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let file = url(in: sessionDir)
        try encoder.encode(content).write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

// MARK: - Stimmprofile

/// Stimmprofil einer Person: mehrere Embeddings aus verschiedenen Meetings (Webex, Teams,
/// andere Mikrofone klingen unterschiedlich). Jede Probe gehört zu genau einem Sprecher einer
/// Session – so lässt sich eine Zuordnung später korrigieren, ohne Reste zu hinterlassen.
struct VoiceProfile: Codable, Identifiable, Equatable {
    struct Sample: Codable, Equatable {
        var session: String
        var speaker: Int
        var embedding: [Float]
        var seconds: Double
        var added: Date
        /// Modell, aus dem das Embedding stammt (nil = ältere Probe → TitaNet vom Server).
        /// Proben werden nur mit Embeddings derselben Modellfamilie verglichen.
        var model: String?
    }

    var id: UUID
    var name: String
    var samples: [Sample]

    var lastUpdated: Date? { samples.map(\.added).max() }
}

/// Erkennungsvorschlag für einen Sprecher.
struct VoiceMatch: Equatable {
    let name: String
    let score: Float
}

/// Lokale Stimmprofile (`~/Library/Application Support/Tiro/voice-profiles.json`, nur für
/// den Nutzer lesbar). Profile entstehen von selbst: Jeder bestätigte Sprechername (getippt,
/// gewählt, „✓“ bei einem Vorschlag, eigener Sprecher über das Mic) legt das Embedding des
/// Sprechers im Profil dieser Person ab. Nichts davon verlässt den Mac.
///
/// Thread-sicher (Lock); `profiles` (für die UI) wird auf dem Haupt-Thread aktualisiert.
final class VoiceProfileStore: ObservableObject, @unchecked Sendable {
    static let shared = VoiceProfileStore()

    /// Unter so viel Audio ist ein Embedding zu unzuverlässig – weder lernen noch erkennen.
    static let minSeconds = 3.0
    /// Ab dieser Ähnlichkeit wird ein Name vorgeschlagen (eigene Messung: gleiche Person
    /// über Meetings 0,77–0,88, andere Personen ≤ 0,32).
    static let matchThreshold: Float = 0.6
    /// Ein schon vergebenes Profil darf einen weiteren Sprecher bekommen (Diarisierung hat
    /// eine Person in zwei Sprecher geteilt) – nur bei sehr hoher Ähnlichkeit.
    static let splitThreshold: Float = 0.72
    /// Eigener Sprecher (per Mic erkannt) wird nur automatisch gelernt, wenn er dem
    /// vorhandenen eigenen Profil nicht klar widerspricht.
    static let selfContradiction: Float = 0.4
    /// Neueste Proben pro Person.
    static let maxSamplesPerProfile = 30

    @Published private(set) var profiles: [VoiceProfile] = []

    private let lock = NSLock()
    private var storage: [VoiceProfile] = []
    private let fileURL: URL

    init(fileURL: URL = VoiceProfileStore.defaultURL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            storage = (try? decoder.decode([VoiceProfile].self, from: data)) ?? []
        }
        profiles = storage
    }

    /// `TIRO_VOICE_PROFILES` (Pfad) überschreibt den Ort – für Tests mit eigenen Daten.
    static var defaultURL: URL {
        if let path = ProcessInfo.processInfo.environment["TIRO_VOICE_PROFILES"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return AppConstants.defaultRecordingsRoot.deletingLastPathComponent()
            .appendingPathComponent("voice-profiles.json")
    }

    static func key(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    // MARK: Abgleich

    /// Ähnlichkeit eines Embeddings zu einem Profil: Mittel der drei ähnlichsten Proben
    /// (robuster als das Maximum, berücksichtigt trotzdem verschiedene Mikrofone).
    /// Nur Proben desselben Modells zählen.
    private static func score(_ e: [Float], _ profile: VoiceProfile, model: String?) -> Float {
        let sims = profile.samples.filter { SpeakerEmbeddingModel.compatible($0.model, model) }
            .map { SpeakerEmbedding.cosine(e, $0.embedding) }.sorted(by: >)
        guard !sims.isEmpty else { return 0 }
        let top = sims.prefix(3)
        return top.reduce(0, +) / Float(top.count)
    }

    /// Ähnlichkeit zum Profil `name` (nil = kein Profil bzw. keine Probe dieses Modells).
    func score(_ embedding: SpeakerEmbedding, name: String, model: String?) -> Float? {
        let k = Self.key(name)
        lock.lock(); defer { lock.unlock() }
        guard let p = storage.first(where: { Self.key($0.name) == k }),
              p.samples.contains(where: { SpeakerEmbeddingModel.compatible($0.model, model) }) else { return nil }
        return Self.score(embedding.embedding, p, model: model)
    }

    /// Namensvorschläge für Sprecher. Jedes Profil höchstens einmal (beste Paare zuerst),
    /// außer bei sehr hoher Ähnlichkeit (Person in zwei Sprecher geteilt).
    /// `excluding`: Namen, die schon vergeben sind (z. B. eigener Sprecher über das Mic).
    /// `skipSession`: Proben dieser Session ignorieren (sonst erkennt sie sich selbst).
    /// `model`: Modell der Embeddings – nur Proben derselben Modellfamilie werden verglichen.
    func match(_ embeddings: [Int: SpeakerEmbedding], model: String?, excluding: Set<String> = [],
               skipSession: String? = nil) -> [Int: VoiceMatch] {
        lock.lock()
        let candidates = storage.map { p -> VoiceProfile in
            var p = p
            if let skipSession { p.samples.removeAll { $0.session == skipSession } }
            p.samples.removeAll { !SpeakerEmbeddingModel.compatible($0.model, model) }
            return p
        }.filter { !$0.samples.isEmpty && !excluding.map(Self.key).contains(Self.key($0.name)) }
        lock.unlock()

        var pairs: [(speaker: Int, profile: Int, score: Float)] = []
        for (speaker, e) in embeddings where e.seconds >= Self.minSeconds {
            for (i, p) in candidates.enumerated() {
                pairs.append((speaker, i, Self.score(e.embedding, p, model: model)))
            }
        }
        pairs.sort { $0.score > $1.score }
        var result: [Int: VoiceMatch] = [:]
        var usedProfiles = Set<Int>()
        for pair in pairs where pair.score >= Self.matchThreshold {
            guard result[pair.speaker] == nil, !usedProfiles.contains(pair.profile) else { continue }
            result[pair.speaker] = VoiceMatch(name: candidates[pair.profile].name, score: pair.score)
            usedProfiles.insert(pair.profile)
        }
        for pair in pairs where pair.score >= Self.splitThreshold && result[pair.speaker] == nil {
            result[pair.speaker] = VoiceMatch(name: candidates[pair.profile].name, score: pair.score)
        }
        return result
    }

    // MARK: Lernen

    /// Proben einer Session auf den aktuellen Stand bringen: alte Proben dieser Session
    /// entfernen, für jeden bestätigten Namen das Embedding seines Sprechers ablegen.
    /// Idempotent – auch Umbenennen und „Name entfernen“ landen so richtig.
    func sync(session: String, confirmed: [Int: String], embeddings: [Int: SpeakerEmbedding], model: String?) {
        lock.lock()
        let before = storage
        for i in storage.indices { storage[i].samples.removeAll { $0.session == session } }
        let now = Date()
        for (speaker, rawName) in confirmed {
            let name = rawName.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !name.isEmpty, let e = embeddings[speaker], e.seconds >= Self.minSeconds else { continue }
            let sample = VoiceProfile.Sample(session: session, speaker: speaker, embedding: e.embedding,
                                             seconds: e.seconds, added: now, model: model)
            if let i = storage.firstIndex(where: { Self.key($0.name) == Self.key(name) }) {
                storage[i].samples.append(sample)
                if storage[i].samples.count > Self.maxSamplesPerProfile {
                    storage[i].samples.sort { $0.added > $1.added }
                    storage[i].samples = Array(storage[i].samples.prefix(Self.maxSamplesPerProfile))
                }
            } else {
                storage.append(VoiceProfile(id: UUID(), name: name, samples: [sample]))
            }
        }
        storage.removeAll { $0.samples.isEmpty }
        let changed = storage != before
        let snapshot = storage
        lock.unlock()
        guard changed else { return }
        persist(snapshot)
        let learned = confirmed.filter { embeddings[$0.key].map { $0.seconds >= Self.minSeconds } ?? false }
        Log.info(.voice, "Stimmprofile aktualisiert (\(session)): \(learned.count) Sprecher gelernt, \(snapshot.count) Profile")
    }

    func delete(_ id: UUID) {
        lock.lock()
        storage.removeAll { $0.id == id }
        let snapshot = storage
        lock.unlock()
        persist(snapshot)
        Log.info(.voice, "Stimmprofil gelöscht")
    }

    func deleteAll() {
        lock.lock()
        storage = []
        lock.unlock()
        persist([])
        Log.notice(.voice, "Alle Stimmprofile gelöscht")
    }

    private func persist(_ snapshot: [VoiceProfile]) {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(snapshot).write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            Log.error(.voice, "Stimmprofile nicht speicherbar (\(fileURL.path))", error: error)
        }
        DispatchQueue.main.async { self.profiles = snapshot }
    }
}

// MARK: - Hörprobe als WAV ausschneiden (Nachberechnung für ältere Transkripte)

enum WAVClip {
    enum ClipError: LocalizedError {
        case unsupported(String)
        var errorDescription: String? {
            switch self { case let .unsupported(m): return m }
        }
    }

    /// Schneidet die längsten Abschnitte (≥ 1 s, Ränder je 0,1 s gekürzt) bis `maxSeconds`
    /// aus einer Tiro-`meeting.wav` (16 kHz mono s16) in eine temporäre WAV.
    static func extract(from wav: URL, ranges: [(start: Double, end: Double)],
                        maxSeconds: Double = 60) throws -> (url: URL, seconds: Double) {
        let fh = try FileHandle(forReadingFrom: wav)
        defer { try? fh.close() }
        guard let header = try fh.read(upToCount: 44), header.count == 44,
              header[0..<4] == Data("RIFF".utf8), header[36..<40] == Data("data".utf8) else {
            throw ClipError.unsupported(String(localized: "meeting.wav doesn't have the expected WAV format"))
        }
        func u16(_ o: Int) -> Int { Int(header[o]) | Int(header[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        let channels = u16(22), rate = u32(24), bits = u16(34)
        guard channels == 1, bits == 16, rate > 0 else {
            throw ClipError.unsupported(String(localized: "meeting.wav: \(channels) channels/\(bits) bit not supported"))
        }
        let fileSize = Int((try? FileManager.default.attributesOfItem(atPath: wav.path)[.size] as? NSNumber)?.int64Value ?? 0)
        let dataBytes = max(0, fileSize - 44)

        var pcm = Data()
        var total = 0.0
        let sorted = ranges.filter { $0.end - $0.start >= 1 }.sorted { $0.end - $0.start > $1.end - $1.start }
        for r in sorted where total < maxSeconds {
            let start = r.start + 0.1
            let end = min(r.end - 0.1, start + (maxSeconds - total))
            guard end > start else { continue }
            let a = min(dataBytes, Int(start * Double(rate)) * 2)
            let b = min(dataBytes, Int(end * Double(rate)) * 2)
            guard b > a else { continue }
            try fh.seek(toOffset: UInt64(44 + a))
            guard let chunk = try fh.read(upToCount: b - a) else { continue }
            pcm.append(chunk)
            total += Double(chunk.count / 2) / Double(rate)
        }

        var out = Data()
        func le32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { out.append(contentsOf: $0) } }
        func le16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { out.append(contentsOf: $0) } }
        out.append(Data("RIFF".utf8)); le32(36 + pcm.count); out.append(Data("WAVE".utf8))
        out.append(Data("fmt ".utf8)); le32(16); le16(1); le16(1); le32(rate); le32(rate * 2); le16(2); le16(16)
        out.append(Data("data".utf8)); le32(pcm.count)
        out.append(pcm)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-voice-\(UUID().uuidString).wav")
        try out.write(to: url)
        return (url, total)
    }
}
