import Foundation

// Cloud-Adapter: ElevenLabs Scribe und Deepgram Nova-3. Beide liefern dasselbe
// `TranscriptionResult` wie der eigene Server (Wörter mit Start/Ende, Sprecher 1-basiert).
// Stimm-Embeddings gibt es bei beiden nicht – die Stimmerkennung ist damit aus.

/// Gemeinsames für Cloud-Uploads: URLSession, Wiederholungen, Fehlerzuordnung.
enum CloudHTTP {
    static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        // Antwort kommt erst nach der Transkription (Deepgram: bis 10 min, s. DeepgramAPI).
        cfg.timeoutIntervalForRequest = 3600
        cfg.timeoutIntervalForResource = 6 * 3600
        return URLSession(configuration: cfg)
    }()

    /// 3 Versuche (Backoff 2 s / 8 s) bei Netzwerkfehlern, 429 und 5xx; 401/403 → `.unauthorized`,
    /// 413 → `.audioTooLong`, andere 4xx sofort.
    static func withRetries(provider: TranscriptionProvider, label: String,
                            _ once: () async throws -> TranscriptionResult) async throws -> TranscriptionResult {
        let delays: [UInt64] = [2, 8]
        var last: Error = TranscriptionError.invalidResponse
        for attempt in 0...delays.count {
            Log.info(.upload, "\(provider.displayName): Versuch \(attempt + 1)/\(delays.count + 1): \(label)")
            do {
                return try await once()
            } catch let TranscriptionError.httpStatus(code, body) where code == 401 || code == 403 {
                Log.error(.upload, "\(provider.displayName): HTTP \(code) – API-Key abgelehnt: \(body.prefix(300))")
                throw TranscriptionError.unauthorized(provider: provider.displayName, status: code)
            } catch let TranscriptionError.httpStatus(code, body) where code == 413 {
                Log.warning(.upload, "\(provider.displayName): HTTP 413 – Datei zu groß: \(body.prefix(300))")
                throw TranscriptionError.audioTooLong(maxSeconds: nil, audioSeconds: nil)
            } catch let TranscriptionError.httpStatus(code, body) where !(code == 429 || (500..<600).contains(code)) {
                Log.error(.upload, "\(provider.displayName): HTTP \(code) – kein erneuter Versuch: \(body.prefix(500))")
                throw TranscriptionError.httpStatus(code, body)
            } catch let e as TranscriptionError where e.isPermanent {
                throw e
            } catch let e as TranscriptionError {
                Log.warning(.upload, "\(provider.displayName): Versuch \(attempt + 1) fehlgeschlagen: \(e.localizedDescription)")
                last = e
            } catch {
                Log.warning(.upload, "\(provider.displayName): Versuch \(attempt + 1) fehlgeschlagen (Netzwerk): \(Log.describe(error))")
                last = TranscriptionError.network(error.localizedDescription)
            }
            if attempt < delays.count {
                try? await Task.sleep(nanoseconds: delays[attempt] * 1_000_000_000)
            }
        }
        throw last
    }

    /// Antwort prüfen: 200 → Daten, sonst `.httpStatus`.
    static func check(_ data: Data, _ resp: URLResponse, provider: TranscriptionProvider) throws -> Data {
        guard let http = resp as? HTTPURLResponse else { throw TranscriptionError.invalidResponse }
        Log.info(.upload, "\(provider.displayName): HTTP \(http.statusCode), \(data.count) Bytes")
        guard http.statusCode == 200 else {
            throw TranscriptionError.httpStatus(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    /// Key prüfen: GET auf einen billigen Endpunkt. nil = gültig, sonst Fehler.
    static func validate(_ request: URLRequest, provider: TranscriptionProvider) async -> TranscriptionError? {
        do {
            let (data, resp) = try await session.data(for: request)
            guard let http = resp as? HTTPURLResponse else { return .invalidResponse }
            switch http.statusCode {
            case 200: return nil
            case 401, 403:
                Log.warning(.health, "\(provider.displayName): Key abgelehnt (HTTP \(http.statusCode)): \(String(data: data.prefix(300), encoding: .utf8) ?? "")")
                return .unauthorized(provider: provider.displayName, status: http.statusCode)
            default:
                return .httpStatus(http.statusCode, String(data: data.prefix(300), encoding: .utf8) ?? "")
            }
        } catch {
            return .network(error.localizedDescription)
        }
    }
}

// MARK: - ElevenLabs Scribe

/// ElevenLabs Speech-to-Text (Stand der Doku: Dezember 2026).
/// - API: https://elevenlabs.io/docs/api-reference/speech-to-text/convert
///   `POST https://api.elevenlabs.io/v1/speech-to-text`, multipart, Header `xi-api-key`.
///   Felder: `model_id` (Pflicht), `file`, `diarize=true`, `timestamps_granularity=word`,
///   `tag_audio_events=false`, `language_code` (leer = automatisch erkannt).
///   Antwort: `text`, `language_code`, `words[]` mit `text`, `type` (`word`/`spacing`/
///   `audio_event`), `start`, `end`, `speaker_id` (`speaker_0`, 0-basiert).
/// - Modelle: https://elevenlabs.io/docs/overview/models – `scribe_v3` (neuestes Batch-Modell),
///   `scribe_v2`; `scribe_v1` ist abgekündigt.
/// - Grenzen: https://elevenlabs.io/docs/capabilities/speech-to-text – Dateien bis 5 GB,
///   bis 15 Stunden (ohne Mehrkanal).
/// - Key-Prüfung: `GET /v1/models` (https://elevenlabs.io/docs/api-reference/models/list).
enum ElevenLabsAPI {
    static let baseURL = URL(string: "https://api.elevenlabs.io")!
    static let defaultModel = "scribe_v3"
    static let maxAudioSeconds: Double = 15 * 3600
    static let maxBytes: Int64 = 5_000_000_000

    /// Antwort → `TranscriptionResult`. Nur `type == "word"` wird übernommen
    /// (Leerzeichen und Geräusche wie „(Lachen)“ nicht).
    static func parse(data: Data) throws -> TranscriptionResult {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranscriptionError.invalidResponse
        }
        var words: [TranscriptionWord] = []
        var lastEnd = 0.0
        for w in obj["words"] as? [[String: Any]] ?? [] {
            let type = w["type"] as? String ?? "word"
            guard type == "word", let text = w["text"] as? String,
                  !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let start = (w["start"] as? NSNumber)?.doubleValue ?? lastEnd
            let end = (w["end"] as? NSNumber)?.doubleValue ?? start
            lastEnd = end
            words.append(TranscriptionWord(word: text.trimmingCharacters(in: .whitespaces),
                                           start: start, end: end,
                                           speaker: speakerNumber(w["speaker_id"]),
                                           confidence: (w["logprob"] as? NSNumber).map { exp($0.doubleValue) }))
        }
        return TranscriptionResult(text: obj["text"] as? String ?? "",
                                   language: obj["language_code"] as? String, words: words)
    }

    /// `speaker_0` → 1 (0-basiert → 1-basiert); fehlt → 1.
    static func speakerNumber(_ raw: Any?) -> Int {
        guard let s = raw as? String else { return 1 }
        let digits = s.split(separator: "_").last.flatMap { Int($0) }
        return (digits ?? 0) + 1
    }
}

struct ElevenLabsBackend: TranscriptionBackend {
    let apiKey: String
    let model: String
    let language: String

    var provider: TranscriptionProvider { .elevenLabs }

    func transcribe(fileURL: URL) async throws -> TranscriptionResult {
        guard !apiKey.isEmpty else { throw TranscriptionError.missingKey(provider: provider.displayName) }
        return try await CloudHTTP.withRetries(provider: provider, label: fileURL.lastPathComponent) {
            try await once(fileURL)
        }
    }

    private func once(_ fileURL: URL) async throws -> TranscriptionResult {
        let boundary = "tiro-\(UUID().uuidString)"
        let bodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tiro-upload-\(UUID().uuidString).multipart")
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        var fields = [("model_id", model), ("diarize", "true"),
                      ("timestamps_granularity", "word"), ("tag_audio_events", "false")]
        if !language.isEmpty { fields.append(("language_code", language)) }
        try TranscriptionClient.writeMultipart(to: bodyURL, boundary: boundary, fields: fields, fileURL: fileURL)
        var req = URLRequest(url: ElevenLabsAPI.baseURL.appendingPathComponent("v1/speech-to-text"))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        let (data, resp) = try await CloudHTTP.session.upload(for: req, fromFile: bodyURL)
        return try ElevenLabsAPI.parse(data: CloudHTTP.check(data, resp, provider: provider))
    }

    static func validate(apiKey: String) async -> TranscriptionError? {
        var req = URLRequest(url: ElevenLabsAPI.baseURL.appendingPathComponent("v1/models"), timeoutInterval: 15)
        req.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        return await CloudHTTP.validate(req, provider: .elevenLabs)
    }
}

// MARK: - Deepgram

/// Deepgram Pre-recorded (Stand der Doku: Dezember 2026).
/// - API: https://developers.deepgram.com/reference/speech-to-text/listen-pre-recorded und
///   https://developers.deepgram.com/docs/pre-recorded-audio – `POST https://api.deepgram.com/v1/listen`,
///   Header `Authorization: Token <key>`, Datei als Body (`Content-Type: audio/wav`).
/// - Parameter: `model=nova-3`, `smart_format=true` (schließt Interpunktion ein),
///   `diarize_model=latest` (https://developers.deepgram.com/docs/diarization – `diarize` ist
///   abgekündigt), `detect_language=true` bzw. `language=<code>`
///   (https://developers.deepgram.com/docs/language-detection).
/// - Antwort: `results.channels[0].detected_language`, `.alternatives[0].transcript`,
///   `.alternatives[0].words[]` mit `word`, `start`, `end`, `confidence`, `speaker` (0-basiert);
///   `punctuated_word` wird genommen, wenn vorhanden.
/// - Grenzen: Dateien bis 2 GB; eine Höchstdauer ist nicht dokumentiert, Anfragen über
///   10 min Verarbeitungszeit enden mit 504.
/// - Key-Prüfung: `GET /v1/projects` (https://developers.deepgram.com/reference/manage/projects/list).
enum DeepgramAPI {
    static let baseURL = URL(string: "https://api.deepgram.com")!
    static let defaultModel = "nova-3"
    static let maxBytes: Int64 = 2_000_000_000

    static func parse(data: Data) throws -> TranscriptionResult {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [String: Any],
              let channel = (results["channels"] as? [[String: Any]])?.first else {
            throw TranscriptionError.invalidResponse
        }
        let alt = (channel["alternatives"] as? [[String: Any]])?.first ?? [:]
        let words = (alt["words"] as? [[String: Any]] ?? []).map { w in
            TranscriptionWord(word: (w["punctuated_word"] as? String) ?? (w["word"] as? String) ?? "",
                              start: (w["start"] as? NSNumber)?.doubleValue ?? 0,
                              end: (w["end"] as? NSNumber)?.doubleValue ?? 0,
                              speaker: ((w["speaker"] as? NSNumber)?.intValue ?? 0) + 1,
                              confidence: (w["confidence"] as? NSNumber)?.doubleValue)
        }
        return TranscriptionResult(text: alt["transcript"] as? String ?? "",
                                   language: channel["detected_language"] as? String, words: words)
    }

    static func listenURL(model: String, language: String) -> URL {
        var c = URLComponents(url: baseURL.appendingPathComponent("v1/listen"), resolvingAgainstBaseURL: false)!
        var items = [URLQueryItem(name: "model", value: model),
                     URLQueryItem(name: "smart_format", value: "true"),
                     URLQueryItem(name: "diarize_model", value: "latest")]
        items.append(language.isEmpty ? URLQueryItem(name: "detect_language", value: "true")
                                      : URLQueryItem(name: "language", value: language))
        c.queryItems = items
        return c.url!
    }
}

struct DeepgramBackend: TranscriptionBackend {
    let apiKey: String
    let model: String
    let language: String

    var provider: TranscriptionProvider { .deepgram }

    func transcribe(fileURL: URL) async throws -> TranscriptionResult {
        guard !apiKey.isEmpty else { throw TranscriptionError.missingKey(provider: provider.displayName) }
        return try await CloudHTTP.withRetries(provider: provider, label: fileURL.lastPathComponent) {
            var req = URLRequest(url: DeepgramAPI.listenURL(model: model, language: language))
            req.httpMethod = "POST"
            req.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
            req.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await CloudHTTP.session.upload(for: req, fromFile: fileURL)
            var result = try DeepgramAPI.parse(data: CloudHTTP.check(data, resp, provider: provider))
            if result.language == nil, !language.isEmpty {
                result = TranscriptionResult(text: result.text, language: language, words: result.words)
            }
            return result
        }
    }

    static func validate(apiKey: String) async -> TranscriptionError? {
        var req = URLRequest(url: DeepgramAPI.baseURL.appendingPathComponent("v1/projects"), timeoutInterval: 15)
        req.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        return await CloudHTTP.validate(req, provider: .deepgram)
    }
}
