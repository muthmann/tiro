import Foundation

/// NeMo-Speech.cpp serve-Client (OpenAI-kompatible Endpunkte, s. docs/research.md §6.2).
///
/// - `POST /v1/audio/transcriptions` (multipart): `file`, `response_format=verbose_json`,
///   `timestamp_granularities[]=word`, `diarization=true`. `model` wird NICHT gesendet
///   (Doku: weggelassen/leer → geladenes ASR-Modell; fremde IDs → 404).
/// - `GET /health` → `{"status":"ok",...}`
/// - `GET /v1/models` → geladene Fähigkeiten; mit `speaker-embedding` (TitaNet, Fork mit
///   `--spk-model`) sendet Tiro `speaker_embeddings=true` und bekommt pro Sprecher ein
///   Embedding (`speakers`) für die Stimmprofile.
/// - `Authorization: Bearer <key>`.
/// - Retry: 3 Versuche mit Backoff; 429/5xx/Netzwerkfehler werden wiederholt,
///   andere 4xx failen sofort.
struct TranscriptionWord {
    let word: String
    let start: Double
    let end: Double
    let speaker: Int      // normalisiert, 1-basiert
    let confidence: Double?
}

struct TranscriptionResult {
    let text: String
    let language: String?
    let words: [TranscriptionWord]
    /// Pro Sprecher (gleiche Nummern wie `words`), nur mit `speaker_embeddings=true`.
    var speakerEmbeddings: [Int: SpeakerEmbedding] = [:]
    /// Name des Sprechermodells (aus `/v1/models`).
    var embeddingModel: String?
    /// Lange Aufnahme in Teilen transkribiert: Zeitbereiche der Teile (Sekunden in meeting.wav).
    var chunks: [AudioChunk]?
}

final class TranscriptionClient {
    enum ClientError: LocalizedError {
        case badURL
        case httpStatus(Int, String)
        case network(String)
        case invalidResponse
        /// Aufnahme länger als der Anbieter annimmt (Grenze, falls gemeldet).
        case audioTooLong(maxSeconds: Double?, audioSeconds: Double?)
        /// HTTP 401/403: API-Key fehlt, ist ungültig oder hat keine Berechtigung.
        case unauthorized(provider: String, status: Int)
        case missingKey(provider: String)
        var errorDescription: String? {
            switch self {
            case .badURL: return String(localized: "Invalid server URL.")
            case let .httpStatus(code, body): return "HTTP \(code): \(body.prefix(200))"
            case let .network(msg): return msg
            case .invalidResponse: return String(localized: "Invalid server response.")
            case let .audioTooLong(max?, _):
                return String(localized: "Recording too long for the provider (max. \(Self.minutes(max))).")
            case .audioTooLong(nil, _):
                return String(localized: "Recording too long for the provider.")
            case let .unauthorized(provider, status):
                return String(localized: "API key invalid or without permission (\(provider), HTTP \(status)).")
            case let .missingKey(provider): return String(localized: "No API key entered for \(provider).")
            }
        }

        /// 3600 → "60 min", 90 → "1,5 min" (de) bzw. "1.5 min" (en), 45 → "45 s".
        static func minutes(_ seconds: Double, locale: Locale = .current) -> String {
            if seconds < 60 { return "\(Int(seconds)) s" }
            let m = seconds / 60
            return m == m.rounded() ? "\(Int(m)) min"
                : m.formatted(.number.precision(.fractionLength(1)).locale(locale)) + " min"
        }

        /// Kein erneuter Versuch sinnvoll (Key falsch, Aufnahme zu lang).
        var isPermanent: Bool {
            switch self {
            case .unauthorized, .missingKey, .audioTooLong, .badURL: return true
            default: return false
            }
        }
    }

    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        // Der Server antwortet erst nach der kompletten Transkription – bei langen
        // Meetings (final) kann das dauern. Idle-Timeout daher großzügig.
        cfg.timeoutIntervalForRequest = 3600
        cfg.timeoutIntervalForResource = 4 * 3600
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - Health

    /// `GET /health`: erreichbar? Neuere Server melden zusätzlich
    /// `"limits": {"max_audio_seconds": N}`.
    struct Health {
        var ok: Bool
        var limits: ServerLimits?
        var unauthorized = false
    }

    func health(serverURL: String, apiKey: String) async -> Health {
        guard let url = Self.endpoint(serverURL: serverURL, path: "/health") else { return Health(ok: false) }
        var req = URLRequest(url: url, timeoutInterval: 10)
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                Log.debug(.health, "GET \(url.absoluteString): keine HTTP-Antwort")
                return Health(ok: false)
            }
            if http.statusCode != 200 {
                Log.debug(.health, "GET \(url.absoluteString): HTTP \(http.statusCode) \(String(data: data.prefix(200), encoding: .utf8) ?? "")")
            }
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            return Health(ok: http.statusCode == 200, limits: obj.flatMap(ServerLimits.init(json:)),
                          unauthorized: http.statusCode == 401 || http.statusCode == 403)
        } catch {
            Log.debug(.health, "GET \(url.absoluteString): \(Log.describe(error))")
            return Health(ok: false)
        }
    }


    // MARK: - Fähigkeiten

    /// Geladene Modelle des Servers (`GET /v1/models`): Fähigkeit → Modell-ID, dazu die
    /// Längengrenze (`limits.max_audio_seconds`, neuere Server).
    struct Models: Equatable {
        var capabilities: [String: String]
        var limits: ServerLimits?
    }

    /// nil = nicht abfragbar (alter Server, Netz, fehlender Key).
    func models(serverURL: String, apiKey: String) async -> Models? {
        guard let url = Self.endpoint(serverURL: serverURL, path: "/v1/models") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = obj["data"] as? [[String: Any]] else { return nil }
            var out: [String: String] = [:]
            for m in models {
                if let cap = m["capability"] as? String { out[cap] = m["id"] as? String ?? cap }
            }
            return Models(capabilities: out, limits: ServerLimits(json: obj))
        } catch {
            Log.debug(.health, "GET \(url.absoluteString): \(Log.describe(error))")
            return nil
        }
    }

    static let speakerEmbeddingCapability = "speaker-embedding"

    // MARK: - Einzelnes Sprecher-Embedding

    /// Embedding für ausgeschnittenes Audio eines Sprechers (`POST /v1/audio/speaker_embeddings`).
    func speakerEmbedding(clip: URL, serverURL: String, apiKey: String) async throws -> SpeakerEmbedding {
        guard let url = Self.endpoint(serverURL: serverURL, path: "/v1/audio/speaker_embeddings") else {
            throw ClientError.badURL
        }
        let boundary = "tiro-\(UUID().uuidString)"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"clip.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(try Data(contentsOf: clip))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await session.upload(for: req, from: body)
        guard let http = resp as? HTTPURLResponse else { throw ClientError.invalidResponse }
        guard http.statusCode == 200 else {
            throw ClientError.httpStatus(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let values = obj["embedding"] as? [NSNumber], !values.isEmpty else {
            throw ClientError.invalidResponse
        }
        return SpeakerEmbedding(embedding: values.map(\.floatValue),
                                seconds: (obj["duration"] as? NSNumber)?.doubleValue ?? 0)
    }

    // MARK: - Transkription (mit Retry)

    /// 3 Versuche, Backoff 2 s / 8 s. Retriert bei Netzwerkfehlern, 429 und 5xx;
    /// andere 4xx brechen sofort ab.
    /// `speakerEmbeddings`: zusätzlich ein Embedding pro Sprecher anfordern (nur, wenn der
    /// Server `speaker-embedding` meldet). Lehnt er es trotzdem ab (HTTP 400), geht es ohne weiter.
    func transcribe(fileURL: URL, serverURL: String, apiKey: String,
                    speakerEmbeddings: Bool = false) async throws -> TranscriptionResult {
        var speakerEmbeddings = speakerEmbeddings
        let delays: [UInt64] = [2, 8]
        var last: Error = ClientError.invalidResponse
        for attempt in 0...delays.count {
            Log.info(.upload, "Versuch \(attempt + 1)/\(delays.count + 1): \(fileURL.lastPathComponent)")
            do {
                return try await transcribeOnce(fileURL: fileURL, serverURL: serverURL, apiKey: apiKey,
                                                speakerEmbeddings: speakerEmbeddings)
            } catch let ClientError.httpStatus(code, body) where ClientError.tooLong(status: code, body: body) != nil {
                let info = ClientError.tooLong(status: code, body: body)!
                Log.warning(.upload, "Aufnahme zu lang für den Server (HTTP \(code), Grenze \(info.maxSeconds.map { "\(Int($0)) s" } ?? "nicht gemeldet")): \(body.prefix(300))")
                throw ClientError.audioTooLong(maxSeconds: info.maxSeconds, audioSeconds: info.audioSeconds)
            } catch let ClientError.httpStatus(code, body) where code == 401 || code == 403 {
                Log.error(.upload, "HTTP \(code) – API-Key abgelehnt: \(body.prefix(300))")
                throw ClientError.unauthorized(provider: "Server", status: code)
            } catch let ClientError.httpStatus(400, body) where speakerEmbeddings && body.contains("speaker") {
                Log.warning(.upload, "Server lehnt speaker_embeddings ab – ohne Stimmprofile: \(body.prefix(200))")
                speakerEmbeddings = false
                return try await transcribe(fileURL: fileURL, serverURL: serverURL, apiKey: apiKey)
            } catch let ClientError.httpStatus(code, body) where !(code == 429 || (500..<600).contains(code)) {
                Log.error(.upload, "HTTP \(code) – kein erneuter Versuch: \(body.prefix(500))")
                throw ClientError.httpStatus(code, body)   // 4xx (außer 429): nicht wiederholen
            } catch ClientError.badURL {
                Log.error(.upload, "Server-URL ungültig: „\(serverURL)“")
                throw ClientError.badURL
            } catch let e as ClientError {
                Log.warning(.upload, "Versuch \(attempt + 1) fehlgeschlagen: \(e.localizedDescription)")
                last = e
            } catch {
                Log.warning(.upload, "Versuch \(attempt + 1) fehlgeschlagen (Netzwerk): \(Log.describe(error))")
                last = ClientError.network(error.localizedDescription)
            }
            if attempt < delays.count {
                Log.info(.upload, "Nächster Versuch in \(delays[attempt]) s")
                try? await Task.sleep(nanoseconds: delays[attempt] * 1_000_000_000)
            }
        }
        throw last
    }

    private func transcribeOnce(fileURL: URL, serverURL: String, apiKey: String,
                                speakerEmbeddings: Bool) async throws -> TranscriptionResult {
        guard let url = Self.endpoint(serverURL: serverURL, path: "/v1/audio/transcriptions") else {
            throw ClientError.badURL
        }
        let boundary = "tiro-\(UUID().uuidString)"
        // Multipart-Body als Temp-Datei (Upload von Disk statt alles im RAM – meeting.wav
        // hat ~115 MB/h).
        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tiro-upload-\(UUID().uuidString).multipart")
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        try Self.writeMultipartBody(to: bodyURL, boundary: boundary, fileURL: fileURL,
                                    speakerEmbeddings: speakerEmbeddings)
        let bodySize = (try? FileManager.default.attributesOfItem(atPath: bodyURL.path)[.size] as? NSNumber)?.int64Value ?? -1
        Log.debug(.upload, "POST \(url.absoluteString), Body \(bodySize) Bytes, Auth \(apiKey.isEmpty ? "ohne" : "Bearer"), Embeddings \(speakerEmbeddings)")
        let t0 = Date()

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }

        let (data, resp) = try await session.upload(for: req, fromFile: bodyURL)
        guard let http = resp as? HTTPURLResponse else {
            Log.error(.upload, "Keine HTTP-Antwort")
            throw ClientError.invalidResponse
        }
        Log.info(.upload, "HTTP \(http.statusCode) nach \(String(format: "%.1f", Date().timeIntervalSince(t0))) s, \(data.count) Bytes")
        guard http.statusCode == 200 else {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw ClientError.httpStatus(http.statusCode, text)
        }
        return try Self.parse(data: data)
    }

    private static func writeMultipartBody(to bodyURL: URL, boundary: String, fileURL: URL,
                                           speakerEmbeddings: Bool) throws {
        var fields = [("response_format", "verbose_json"),
                      // OpenAI-Multipart-Konvention: Array-Feld als `name[]`, je Wert ein Feld. Ein
                      // JSON-String (`["word"]`) wird vom Server mit HTTP 400 abgelehnt.
                      ("timestamp_granularities[]", "word"),
                      ("diarization", "true")]
        if speakerEmbeddings { fields.append(("speaker_embeddings", "true")) }
        // `model` bewusst weggelassen → Server nutzt geladenes ASR-Modell.
        try writeMultipart(to: bodyURL, boundary: boundary, fields: fields, fileURL: fileURL)
    }

    /// Multipart-Body als Datei: Textfelder, dann `file` (von Disk gestreamt, Dateiname bleibt).
    static func writeMultipart(to bodyURL: URL, boundary: String, fields: [(String, String)],
                               fileURL: URL) throws {
        guard FileManager.default.createFile(atPath: bodyURL.path, contents: nil) else {
            throw ClientError.network(String(localized: "Couldn't create a temporary file for the upload."))
        }
        let out = try FileHandle(forWritingTo: bodyURL)
        defer { try? out.close() }
        for (name, value) in fields {
            try out.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\nContent-Type: audio/wav\r\n\r\n"
        try out.write(contentsOf: Data(header.utf8))
        let input = try FileHandle(forReadingFrom: fileURL)
        defer { try? input.close() }
        while let block = try input.read(upToCount: 4 << 20), !block.isEmpty {
            try out.write(contentsOf: block)
        }
        try out.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

    // MARK: - Parsing

    /// `speaker` defensiv: int (live v0.3.0: 1-basiert) ODER `spk:N`-String
    /// (Main-Doku: 0-basiert) → normalisiert, 1-basiert.
    private static func normalizeSpeaker(_ raw: Any) -> Int {
        if let i = raw as? Int { return i >= 1 ? i : 1 }
        if let s = raw as? String {
            if s.hasPrefix("spk:"), let n = Int(s.dropFirst(4)) { return n + 1 }
            if let n = Int(s) { return n >= 1 ? n : 1 }
        }
        return 1
    }

    static func parse(data: Data) throws -> TranscriptionResult {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Log.error(.upload, "Antwort ist kein JSON-Objekt: \(String(data: data.prefix(500), encoding: .utf8) ?? "<binär, \(data.count) Bytes>")")
            throw ClientError.invalidResponse
        }
        if obj["words"] == nil {
            Log.warning(.upload, "Antwort ohne „words“ – Schlüssel: \(obj.keys.sorted().joined(separator: ", "))")
        }
        var words: [TranscriptionWord] = []
        if let rawWords = obj["words"] as? [[String: Any]] {
            for w in rawWords {
                words.append(TranscriptionWord(
                    word: (w["word"] as? String) ?? "",
                    start: (w["start"] as? NSNumber)?.doubleValue ?? 0,
                    end: (w["end"] as? NSNumber)?.doubleValue ?? 0,
                    speaker: normalizeSpeaker(w["speaker"] ?? 0),
                    confidence: (w["confidence"] as? NSNumber)?.doubleValue
                ))
            }
        }
        var embeddings: [Int: SpeakerEmbedding] = [:]
        for s in obj["speakers"] as? [[String: Any]] ?? [] {
            guard let values = s["embedding"] as? [NSNumber], !values.isEmpty else { continue }
            embeddings[normalizeSpeaker(s["speaker"] ?? 0)] = SpeakerEmbedding(
                embedding: values.map(\.floatValue),
                seconds: (s["embedding_seconds"] as? NSNumber)?.doubleValue ?? 0)
        }
        if obj["speakers"] != nil {
            Log.info(.upload, "Sprecher-Embeddings: \(embeddings.count) (\(embeddings.keys.sorted().map { "S\($0) \(Int(embeddings[$0]!.seconds)) s" }.joined(separator: ", ")))")
        }
        return TranscriptionResult(
            text: (obj["text"] as? String) ?? "",
            language: obj["language"] as? String,
            words: words,
            speakerEmbeddings: embeddings
        )
    }

    static func endpoint(serverURL: String, path: String) -> URL? {
        var s = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), url.scheme != nil, url.host != nil else { return nil }
        return url.appendingPathComponent(path)
    }
}
