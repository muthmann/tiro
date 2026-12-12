import Foundation
import Testing
@testable import Tiro

/// Gegen einen echten Server, nur mit Umgebungsvariablen:
/// `TIRO_E2E_SERVER=http://127.0.0.1:18201 TIRO_E2E_WAV=/pfad/test.wav swift test --filter EndToEnd`
/// Optional `TIRO_E2E_KNOWN_LIMIT=<s>` (sonst Grenze aus `/v1/models` bzw. Fehlerantwort).
@Suite struct EndToEndTests {
    static let env = ProcessInfo.processInfo.environment

    @Test(.enabled(if: env["TIRO_E2E_SERVER"] != nil && env["TIRO_E2E_WAV"] != nil))
    func chunkedTranscriptionAgainstServer() async throws {
        let server = Self.env["TIRO_E2E_SERVER"]!
        let wav = URL(fileURLWithPath: Self.env["TIRO_E2E_WAV"]!)
        let client = TranscriptionClient()
        let models = await client.models(serverURL: server, apiKey: "")
        let spk = models?.capabilities[TranscriptionClient.speakerEmbeddingCapability]
        let caps = ProviderCapabilities.server(models: models?.capabilities, limits: models?.limits)
        print("E2E: Modelle \(models?.capabilities ?? [:]), Grenzen \(String(describing: models?.limits))")
        let backend = ServerBackend(client: client, serverURL: server, apiKey: "",
                                    speakerEmbeddings: spk != nil, embeddingModel: spk)
        let known = Self.env["TIRO_E2E_KNOWN_LIMIT"].flatMap(Double.init) ?? caps.effectiveMaxSeconds
        var transcriber = LongAudioTranscriber(backend: backend, knownLimit: known, levelsURL: nil)
        transcriber.onLimitLearned = { print("E2E: Grenze gelernt: \($0) s") }
        let started = Date()
        let result = try await transcriber.transcribe(wav: wav)
        let duration = try WAVFile.info(wav).duration
        let speakers = Set(result.words.map(\.speaker)).sorted()
        print("E2E: \(Int(Date().timeIntervalSince(started))) s, Teile \(result.chunks?.count ?? 1): \(result.chunks?.map { "\(Int($0.start))–\(Int($0.end))" } ?? []), Wörter \(result.words.count), Sprecher \(speakers), Embeddings \(result.speakerEmbeddings.keys.sorted())")
        for c in result.chunks ?? [] {
            let inChunk = Set(result.words.filter { $0.start >= c.start && $0.start < c.end }.map(\.speaker)).sorted()
            print("E2E:   Teil \(Int(c.start))–\(Int(c.end)) s: Sprecher \(inChunk)")
        }
        #expect(!result.words.isEmpty)
        #expect(result.chunks?.last?.end ?? duration >= duration - 0.1)
        let starts = result.words.map(\.start)
        #expect(starts == starts.sorted())
        #expect((result.words.last?.end ?? 0) <= duration + 1)
    }
}
