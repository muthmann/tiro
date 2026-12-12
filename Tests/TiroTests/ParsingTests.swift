import Foundation
import Testing
@testable import Tiro

/// Antworten der Anbieter → `TranscriptionResult`. Fixtures nach den dokumentierten Beispielen.
@Suite struct ParsingTests {
    // NeMo-Speech.cpp verbose_json (live v0.3.0: speaker int 1-basiert; Fork mit TitaNet: `speakers`).
    static let serverJSON = """
    {"text":"Hallo zusammen. Guten Morgen.","language":"de","duration":4.2,
     "words":[{"word":"Hallo","start":0.32,"end":0.71,"speaker":1,"confidence":0.98},
              {"word":"zusammen.","start":0.75,"end":1.3,"speaker":1},
              {"word":"Guten","start":2.1,"end":2.4,"speaker":"spk:1"},
              {"word":"Morgen.","start":2.45,"end":2.9,"speaker":2}],
     "speakers":[{"speaker":1,"embedding":[0.6,0.8],"embedding_seconds":12.5},
                 {"speaker":2,"embedding":[1.0,0.0],"embedding_seconds":3.1}]}
    """

    @Test func serverVerboseJSON() throws {
        let r = try TranscriptionClient.parse(data: Data(Self.serverJSON.utf8))
        #expect(r.text == "Hallo zusammen. Guten Morgen.")
        #expect(r.language == "de")
        #expect(r.words.map(\.speaker) == [1, 1, 2, 2])
        #expect(r.words[0].start == 0.32 && r.words[0].end == 0.71)
        #expect(r.speakerEmbeddings[1]?.embedding == [0.6, 0.8])
        #expect(r.speakerEmbeddings[2]?.seconds == 3.1)
    }

    // https://elevenlabs.io/docs/api-reference/speech-to-text/convert (SpeechToTextChunkResponseModel)
    static let elevenLabsJSON = """
    {"language_code":"deu","language_probability":0.98,"text":"Hallo Welt! Ja.",
     "words":[{"text":"Hallo","type":"word","logprob":-0.12,"start":0.0,"end":0.5,"speaker_id":"speaker_0"},
              {"text":" ","type":"spacing","logprob":0,"start":0.5,"end":0.52,"speaker_id":"speaker_0"},
              {"text":"Welt!","type":"word","logprob":-0.3,"start":0.52,"end":0.9,"speaker_id":"speaker_0"},
              {"text":"(lacht)","type":"audio_event","logprob":0,"start":1.0,"end":1.4,"speaker_id":"speaker_1"},
              {"text":"Ja.","type":"word","logprob":-0.05,"start":1.5,"end":1.7,"speaker_id":"speaker_1"}],
     "transcription_id":"abc","audio_duration_secs":1.8}
    """

    @Test func elevenLabs() throws {
        let r = try ElevenLabsAPI.parse(data: Data(Self.elevenLabsJSON.utf8))
        #expect(r.text == "Hallo Welt! Ja.")
        #expect(r.language == "deu")
        #expect(r.words.map(\.word) == ["Hallo", "Welt!", "Ja."])
        #expect(r.words.map(\.speaker) == [1, 1, 2])
        #expect(r.words[2].start == 1.5 && r.words[2].end == 1.7)
        #expect(r.speakerEmbeddings.isEmpty)
        #expect(ElevenLabsAPI.speakerNumber(nil) == 1)
        #expect(ElevenLabsAPI.speakerNumber("speaker_11") == 12)
    }

    // https://developers.deepgram.com/reference/speech-to-text/listen-pre-recorded,
    // https://developers.deepgram.com/docs/diarization, …/language-detection
    static let deepgramJSON = """
    {"metadata":{"request_id":"r1","sha256":"x","created":"2026-12-11T10:00:00Z","duration":25.93,"channels":1,
                 "models":["m"],"diarize_info":{"model_uuid":"u","arch":"v2"}},
     "results":{"channels":[{"detected_language":"de","language_confidence":0.97,
        "alternatives":[{"transcript":"hallo zusammen ja genau","confidence":0.99,
          "words":[{"word":"hallo","start":15.26,"end":15.34,"confidence":0.97,"speaker":0,"speaker_confidence":0.58,"punctuated_word":"Hallo"},
                   {"word":"zusammen","start":15.4,"end":15.9,"confidence":0.95,"speaker":0,"speaker_confidence":0.6,"punctuated_word":"zusammen."},
                   {"word":"ja","start":16.5,"end":16.7,"confidence":0.9,"speaker":1,"speaker_confidence":0.7},
                   {"word":"genau","start":16.8,"end":17.1,"confidence":0.9,"speaker":1,"speaker_confidence":0.7}]}]}]}}
    """

    @Test func deepgram() throws {
        let r = try DeepgramAPI.parse(data: Data(Self.deepgramJSON.utf8))
        #expect(r.language == "de")
        #expect(r.text == "hallo zusammen ja genau")
        #expect(r.words.map(\.word) == ["Hallo", "zusammen.", "ja", "genau"])
        #expect(r.words.map(\.speaker) == [1, 1, 2, 2])
        #expect(r.words[0].start == 15.26)
        #expect(throws: TranscriptionError.self) { try DeepgramAPI.parse(data: Data("{}".utf8)) }
    }

    @Test func deepgramQuery() {
        let auto = DeepgramAPI.listenURL(model: "nova-3", language: "").absoluteString
        #expect(auto.hasPrefix("https://api.deepgram.com/v1/listen?"))
        #expect(auto.contains("model=nova-3") && auto.contains("diarize_model=latest")
                && auto.contains("smart_format=true") && auto.contains("detect_language=true"))
        let de = DeepgramAPI.listenURL(model: "nova-3", language: "de").absoluteString
        #expect(de.contains("language=de") && !de.contains("detect_language"))
    }

    // MARK: Grenzen des eigenen Servers

    @Test func oldServerTooLong() {
        // Alter Server (16-kHz-WAV): HTTP 400, Meldung mit Dateiname davor, ohne Zahl.
        let body = #"{"error":{"message":"meeting.wav: audio exceeds configured limit","type":"invalid_request_error","param":null,"code":null}}"#
        let info = TranscriptionError.tooLong(status: 400, body: body)
        #expect(info != nil && info?.maxSeconds == nil)
        // Andere Formate: mit Dauer und Grenze.
        let withNumbers = #"{"error":{"message":"audio is 11.0 s, the limit is 5 s","type":"invalid_request_error"}}"#
        #expect(TranscriptionError.tooLong(status: 400, body: withNumbers)?.maxSeconds == 5)
        #expect(TranscriptionError.tooLong(status: 400, body: withNumbers)?.audioSeconds == 11)
        // Anderer 400 ist kein „zu lang“.
        #expect(TranscriptionError.tooLong(status: 400, body: #"{"error":{"message":"speaker_embeddings requires diarization=true"}}"#) == nil)
        #expect(TranscriptionError.tooLong(status: 500, body: "audio exceeds configured limit") == nil)
    }

    @Test func newServerTooLong() {
        let body = #"{"error":{"type":"audio_too_long","max_audio_seconds":5,"audio_seconds":11.0,"message":"audio is 11.0 s long; this server accepts at most 5 s per upload","param":"file","code":null}}"#
        let info = TranscriptionError.tooLong(status: 413, body: body)
        #expect(info?.maxSeconds == 5 && info?.audioSeconds == 11)
        let bytes = #"{"error":{"type":"request_too_large","max_request_bytes":3204096,"message":"…"}}"#
        #expect(TranscriptionError.tooLong(status: 413, body: bytes)?.maxSeconds == 100)
        // Alter Server, Body über dem Upload-Limit.
        let old = #"{"error":{"message":"HTTP request failed","type":"invalid_request_error"}}"#
        #expect(TranscriptionError.tooLong(status: 413, body: old) != nil)
        #expect(TranscriptionError.tooLong(status: 413, body: old)?.maxSeconds == nil)
    }

    @Test func serverLimits() throws {
        let health = try JSONSerialization.jsonObject(with: Data(#"{"status":"ok","version":"0.3.0","limits":{"max_audio_seconds":3600,"max_request_bytes":536870912}}"#.utf8)) as! [String: Any]
        let limits = ServerLimits(json: health)
        #expect(limits?.maxAudioSeconds == 3600 && limits?.maxRequestBytes == 536_870_912)
        let old = try JSONSerialization.jsonObject(with: Data(#"{"status":"ok","version":"0.3.0"}"#.utf8)) as! [String: Any]
        #expect(ServerLimits(json: old) == nil)
        let caps = ProviderCapabilities.server(models: ["transcription": "a", "diarization": "b"], limits: limits)
        #expect(caps.maxAudioSeconds == 3600 && caps.diarization && !caps.speakerEmbeddings)
        #expect(caps.effectiveMaxSeconds == 3600)
        #expect(ProviderCapabilities.server(models: nil, limits: nil).effectiveMaxSeconds == nil)
        // Deepgram: nur Größengrenze (2 GB ≈ 17 h WAV).
        #expect((ProviderCapabilities.deepgram.effectiveMaxSeconds ?? 0) > 61_200.0)
        #expect(ProviderCapabilities.elevenLabs.effectiveMaxSeconds == 54_000.0)
    }

    @Test func minutesText() {
        #expect(TranscriptionError.minutes(3600) == "60 min")
        #expect(TranscriptionError.minutes(45) == "45 s")
        #expect(TranscriptionError.minutes(90, locale: Locale(identifier: "de_DE")) == "1,5 min")
        #expect(TranscriptionError.minutes(90, locale: Locale(identifier: "en_US")) == "1.5 min")
    }

    // MARK: Embedding-Modelle

    @Test func embeddingModelFamilies() {
        #expect(SpeakerEmbeddingModel.compatible(nil, "titanet-large.f32"))
        #expect(SpeakerEmbeddingModel.compatible("titanet-large", "TitaNet-Large.f32"))
        #expect(!SpeakerEmbeddingModel.compatible(nil, "wespeaker-resnet34"))
        #expect(!SpeakerEmbeddingModel.compatible("ecapa", "wespeaker"))
    }

    @Test func voiceProfilesNeverCompareAcrossModels() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-test-profiles-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = VoiceProfileStore(fileURL: url)
        let e = SpeakerEmbedding(embedding: [1, 0, 0], seconds: 10)
        // Alte Probe ohne Modell (= TitaNet).
        store.sync(session: "s1", confirmed: [1: "Anna"], embeddings: [1: e], model: nil)
        #expect(store.match([1: e], model: "titanet-large.f32")[1]?.name == "Anna")
        #expect(store.match([1: e], model: "other-model").isEmpty)
        #expect(store.score(e, name: "Anna", model: "other-model") == nil)
    }

    @Test func keychainRoundTrip() {
        let service = "Tiro-Tests-\(UUID().uuidString)"
        defer { Keychain.delete("test-key", service: service) }
        #expect(Keychain.read("test-key", service: service) == nil)
        #expect(Keychain.write("geheim", account: "test-key", service: service))
        #expect(Keychain.read("test-key", service: service) == "geheim")
        #expect(Keychain.write("neu", account: "test-key", service: service))
        #expect(Keychain.read("test-key", service: service) == "neu")
        #expect(Keychain.write("", account: "test-key", service: service))
        #expect(Keychain.read("test-key", service: service) == nil)
    }
}
