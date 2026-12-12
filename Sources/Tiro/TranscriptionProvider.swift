import Foundation

// MARK: - Anbieter

/// Transkriptions-Backend. `.server` = eigener NeMo-Speech.cpp-/OpenAI-kompatibler Server
/// (Standard, Audio bleibt in der eigenen Infrastruktur); `.local` = dieselbe Pipeline, von
/// Tiro auf diesem Mac installiert und bei Bedarf gestartet (`LocalPipeline`); die anderen
/// sind Cloud-Dienste.
enum TranscriptionProvider: String, CaseIterable, Identifiable {
    case server
    case local
    case elevenLabs
    case deepgram

    var id: String { rawValue }

    /// Name in Picker und Hinweisen.
    var displayName: String {
        switch self {
        case .server: return String(localized: "Own server")
        case .local: return String(localized: "On this Mac")
        case .elevenLabs: return "ElevenLabs"
        case .deepgram: return "Deepgram"
        }
    }

    /// Kurzname im Fuß des Menüs.
    var shortName: String {
        switch self {
        case .server: return "Server"
        case .local: return String(localized: "This Mac")
        case .elevenLabs, .deepgram: return displayName
        }
    }

    var sendsAudioToCloud: Bool { self != .server && self != .local }

    /// Spricht mit einem NeMo-Speech.cpp-Server (eigener oder lokal gestarteter).
    var usesNeMoServer: Bool { self == .server || self == .local }

    /// Eintrag im Schlüsselbund (`Keychain.service`, Account pro Anbieter).
    var keychainAccount: String {
        switch self {
        case .server: return "server-api-key"
        case .local: return "local-api-key"   // ungenutzt: lokale Engine ohne Key
        case .elevenLabs: return "elevenlabs-api-key"
        case .deepgram: return "deepgram-api-key"
        }
    }

    /// Modell, wenn in den Einstellungen keins eingetragen ist (Server: geladenes Modell).
    var defaultModel: String? {
        switch self {
        case .server, .local: return nil
        case .elevenLabs: return ElevenLabsAPI.defaultModel
        case .deepgram: return DeepgramAPI.defaultModel
        }
    }
}

// MARK: - Fähigkeiten

/// Was ein Anbieter kann und wie lang eine Aufnahme sein darf. Cloud: dokumentierte Werte
/// (Quellen in `ElevenLabsAPI`/`DeepgramAPI`); eigener Server: aus `GET /health`/`/v1/models`.
struct ProviderCapabilities: Equatable {
    var wordTimestamps: Bool
    var diarization: Bool
    var speakerEmbeddings: Bool
    /// Längste Aufnahme pro Anfrage, nil = unbekannt bzw. nicht dokumentiert.
    var maxAudioSeconds: Double?
    /// Größte Datei pro Anfrage, nil = unbekannt.
    var maxBytes: Int64?
    var sendsAudioToCloud: Bool

    /// Bytes pro Sekunde einer Tiro-`meeting.wav` (16 kHz mono s16).
    static let wavBytesPerSecond = 32_000.0

    /// Sekunden einer Tiro-WAV, die in `bytes` passen (Reserve für Header/Multipart).
    static func seconds(forBytes bytes: Int64) -> Double {
        max(1, Double(bytes - 4096) / wavBytesPerSecond)
    }

    /// Grenze in Sekunden für eine Tiro-WAV: Dauer- und Größengrenze zusammen.
    var effectiveMaxSeconds: Double? {
        let bySize = maxBytes.map(Self.seconds(forBytes:))
        switch (maxAudioSeconds, bySize) {
        case let (a?, b?): return min(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        default: return nil
        }
    }

    static let elevenLabs = ProviderCapabilities(
        wordTimestamps: true, diarization: true, speakerEmbeddings: false,
        maxAudioSeconds: ElevenLabsAPI.maxAudioSeconds, maxBytes: ElevenLabsAPI.maxBytes,
        sendsAudioToCloud: true)

    static let deepgram = ProviderCapabilities(
        wordTimestamps: true, diarization: true, speakerEmbeddings: false,
        maxAudioSeconds: nil, maxBytes: DeepgramAPI.maxBytes, sendsAudioToCloud: true)

    /// Eigener Server: `models` = Fähigkeit → Modell aus `/v1/models` (nil = unbekannt),
    /// `limits` = `limits.max_audio_seconds`/`max_request_bytes` (ältere Server melden nichts).
    static func server(models: [String: String]?, limits: ServerLimits?) -> ProviderCapabilities {
        ProviderCapabilities(
            wordTimestamps: true,
            // Ohne Modell-Liste (alter Server) gilt die Sprechertrennung als vorhanden.
            diarization: models.map { $0["diarization"] != nil } ?? true,
            speakerEmbeddings: models?[TranscriptionClient.speakerEmbeddingCapability] != nil,
            maxAudioSeconds: limits?.maxAudioSeconds, maxBytes: limits?.maxRequestBytes, sendsAudioToCloud: false)
    }
}

extension ProviderCapabilities {
    /// Lokale Engine, solange sie nicht läuft: Fähigkeiten aus der Konfiguration, Grenze
    /// zuletzt gemeldet bzw. Standard von `nemo-speech serve`.
    static func local(speakerModel: Bool, limits: ServerLimits?) -> ProviderCapabilities {
        ProviderCapabilities(
            wordTimestamps: true, diarization: true, speakerEmbeddings: speakerModel,
            maxAudioSeconds: limits?.maxAudioSeconds ?? LocalPipeline.defaultMaxAudioSeconds,
            maxBytes: limits?.maxRequestBytes, sendsAudioToCloud: false)
    }
}

/// `"limits": {"max_audio_seconds": N, "max_request_bytes": B}` aus `GET /health` bzw.
/// `GET /v1/models` neuerer NeMo-Speech.cpp-Server.
struct ServerLimits: Equatable {
    var maxAudioSeconds: Double?
    var maxRequestBytes: Int64?

    init(maxAudioSeconds: Double? = nil, maxRequestBytes: Int64? = nil) {
        self.maxAudioSeconds = maxAudioSeconds
        self.maxRequestBytes = maxRequestBytes
    }

    /// nil = kein `limits`-Objekt (älterer Server).
    init?(json obj: [String: Any]) {
        guard let l = obj["limits"] as? [String: Any] else { return nil }
        let s = (l["max_audio_seconds"] as? NSNumber)?.doubleValue
        let b = (l["max_request_bytes"] as? NSNumber)?.int64Value
        self.init(maxAudioSeconds: s.flatMap { $0 > 0 ? $0 : nil }, maxRequestBytes: b.flatMap { $0 > 0 ? $0 : nil })
        if maxAudioSeconds == nil && maxRequestBytes == nil { return nil }
    }
}

// MARK: - Fehler

/// Gemeinsame Fehler aller Backends.
typealias TranscriptionError = TranscriptionClient.ClientError

extension TranscriptionClient.ClientError {
    /// „Aufnahme zu lang“ aus einer Fehlerantwort erkennen:
    /// - neuer Server: HTTP 413 + `{"error":{"type":"audio_too_long","max_audio_seconds":N,"audio_seconds":X}}`
    ///   bzw. `{"error":{"type":"request_too_large","max_request_bytes":B}}` (→ Sekunden einer Tiro-WAV)
    /// - alter NeMo-Speech.cpp-Server (`AudioLimitError`, http_errors.h): HTTP 400 mit
    ///   `"<datei>: audio exceeds configured limit"` (16-kHz-WAV, ohne Zahl) oder
    ///   `"audio is X s, the limit is N s"` (andere Formate)
    /// - jede andere 413 (Upload zu groß, z. B. `set_payload_max_length` oder Cloud): ohne Grenze.
    static func tooLong(status: Int, body: String) -> (maxSeconds: Double?, audioSeconds: Double?)? {
        let error = (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])?["error"]
            as? [String: Any]
        let message = (error?["message"] as? String) ?? body
        if status == 413 {
            if error?["type"] as? String == "audio_too_long" {
                return ((error?["max_audio_seconds"] as? NSNumber)?.doubleValue,
                        (error?["audio_seconds"] as? NSNumber)?.doubleValue)
            }
            if let bytes = (error?["max_request_bytes"] as? NSNumber)?.int64Value, bytes > 0 {
                return (ProviderCapabilities.seconds(forBytes: bytes), nil)
            }
            return (nil, nil)
        }
        guard status == 400 else { return nil }
        if let m = message.firstMatch(of: #/audio is ([0-9.]+) s, the limit is ([0-9.]+) s/#) {
            return (Double(m.output.2), Double(m.output.1))
        }
        if message.contains("exceeds configured limit") { return (nil, nil) }
        return nil
    }
}

// MARK: - Backend

/// Ein Transkriptions-Backend: eine Datei (ganz) transkribieren, inkl. eigener Wiederholungen
/// bei Netz-/Serverfehlern. Wirft `.audioTooLong` (→ Tiro teilt die Aufnahme) und
/// `.unauthorized` (→ kein erneuter Versuch).
protocol TranscriptionBackend {
    var provider: TranscriptionProvider { get }
    func transcribe(fileURL: URL) async throws -> TranscriptionResult
}

/// Eigener Server (NeMo-Speech.cpp, OpenAI-kompatibel).
struct ServerBackend: TranscriptionBackend {
    let client: TranscriptionClient
    let serverURL: String
    let apiKey: String
    /// Sprecher-Embeddings anfordern (Server hat TitaNet geladen, Stimmerkennung an).
    let speakerEmbeddings: Bool
    let embeddingModel: String?
    var provider: TranscriptionProvider = .server

    func transcribe(fileURL: URL) async throws -> TranscriptionResult {
        var result = try await client.transcribe(fileURL: fileURL, serverURL: serverURL, apiKey: apiKey,
                                                 speakerEmbeddings: speakerEmbeddings)
        if !result.speakerEmbeddings.isEmpty { result.embeddingModel = embeddingModel }
        return result
    }
}

// MARK: - Sprecher-Embeddings (Stimmerkennung)

/// Quelle für Stimm-Embeddings einzelner Sprecher-Ausschnitte („Stimmen analysieren“).
/// Heute nur der eigene Server mit TitaNet; ein lokaler Extraktor (z. B. Core ML) kann
/// später dieselbe Schnittstelle bedienen – Embeddings verschiedener Modelle werden nie
/// verglichen (`SpeakerEmbeddingModel`).
protocol SpeakerEmbeddingSource {
    /// Modellname, wird mit jedem Embedding gespeichert.
    var modelName: String? { get }
    func embedding(clip: URL) async throws -> SpeakerEmbedding
}

struct ServerEmbeddingSource: SpeakerEmbeddingSource {
    let client: TranscriptionClient
    let serverURL: String
    let apiKey: String
    let modelName: String?

    func embedding(clip: URL) async throws -> SpeakerEmbedding {
        try await client.speakerEmbedding(clip: clip, serverURL: serverURL, apiKey: apiKey)
    }
}

/// Embeddings sind nur innerhalb einer Modellfamilie vergleichbar. Alte Daten ohne
/// Modellnamen stammen vom Server mit TitaNet. Eigene GGUF-Dateien der lokalen Engine heißen
/// `file:<dateiname>` und bilden immer eine eigene Familie (auch wenn „titanet“ im Namen steht –
/// Tiro kann nicht wissen, ob sie mit den Profilen vergleichbar sind).
enum SpeakerEmbeddingModel {
    static let customPrefix = "file:"

    static func family(_ model: String?) -> String {
        guard let m = model?.lowercased().trimmingCharacters(in: .whitespaces), !m.isEmpty else { return "titanet" }
        if m.hasPrefix(customPrefix) { return m }
        return m.contains("titanet") ? "titanet" : m
    }

    /// Kennung für eine eigene GGUF-Datei als Sprechermodell.
    static func customTag(path: String) -> String {
        customPrefix + (path as NSString).lastPathComponent
    }

    static func compatible(_ a: String?, _ b: String?) -> Bool { family(a) == family(b) }
}

// MARK: - Grenzen, die Tiro beim Hochladen gelernt hat

/// Vom Server gemeldete bzw. ausprobierte Längengrenze pro Server-URL (bis zum Neustart).
/// So wird nach einem „zu lang“ die nächste Aufnahme gleich geteilt.
final class LearnedLimits: @unchecked Sendable {
    static let shared = LearnedLimits()
    private let lock = NSLock()
    private var limits: [String: Double] = [:]

    func limit(for key: String) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return limits[key]
    }

    func set(_ seconds: Double, for key: String) {
        lock.lock(); limits[key] = seconds; lock.unlock()
    }
}
