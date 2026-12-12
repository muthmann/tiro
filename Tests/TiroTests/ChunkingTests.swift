import Foundation
import Testing
@testable import Tiro

@Suite struct ChunkPlannerTests {
    /// Energie pro 100 ms: überall laut, an `quiet` (Sekunden) 1 s lang still.
    static func energy(duration: Double, quiet: [Double]) -> [Float] {
        var e = [Float](repeating: 0.2, count: Int(duration * 10))
        for q in quiet {
            for i in Int((q - 0.5) * 10)..<Int((q + 0.5) * 10) where e.indices.contains(i) { e[i] = 0.001 }
        }
        return e
    }

    @Test func shortAudioIsOneChunk() {
        #expect(ChunkPlanner.plan(to: 50, limit: 60, energy: []) == [AudioChunk(start: 0, end: 50)])
    }

    @Test func cutsAtQuietestPointBeforeMark() {
        // 180 s, Grenze 60 s → max. 57 s pro Teil → 4 Teile à ~45 s; Suchbereich 14,25 s vor jeder Marke.
        let e = Self.energy(duration: 180, quiet: [40, 85, 128])
        let chunks = ChunkPlanner.plan(to: 180, limit: 60, energy: e)
        #expect(chunks.count == 4)
        #expect(chunks.allSatisfy { $0.duration <= 57 + 1e-9 })
        #expect(chunks.first?.start == 0 && chunks.last?.end == 180)
        for (a, b) in zip(chunks, chunks.dropFirst()) { #expect(a.end == b.start) }
        // Schnitte in den stillen Abschnitten.
        #expect(abs(chunks[0].end - 40) <= 0.5)
        #expect(abs(chunks[1].end - 85) <= 0.5)
        #expect(abs(chunks[2].end - 128) <= 0.5)
    }

    @Test func withoutEnergyCutsEvenly() {
        let chunks = ChunkPlanner.plan(to: 7200, limit: 3600, energy: [])
        #expect(chunks.count == 3)
        #expect(chunks.allSatisfy { $0.duration <= 3570 })
        #expect(abs(chunks[0].duration - 2400) < 1)
    }

    @Test func longMeetingWithLevels() {
        // 2 h, Grenze 60 min, leise Stelle 50 s vor der Marke bei 2400 s.
        let e = Self.energy(duration: 7200, quiet: [2350, 4790])
        let chunks = ChunkPlanner.plan(to: 7200, limit: 3600, energy: e)
        #expect(chunks.count == 3)
        #expect(abs(chunks[0].end - 2350) <= 0.5)
        #expect(chunks.allSatisfy { $0.duration <= 3570 })
        // Kein winziger Rest am Ende.
        #expect(chunks.last!.duration > 1000)
    }

    @Test func planFromOffset() {
        let chunks = ChunkPlanner.plan(from: 100, to: 200, limit: 60, energy: [])
        #expect(chunks.first?.start == 100 && chunks.last?.end == 200)
        #expect(chunks.count == 2)
    }
}

@Suite struct MergeTests {
    static func words(_ list: [(String, Double, Double, Int)]) -> [TranscriptionWord] {
        list.map { TranscriptionWord(word: $0.0, start: $0.1, end: $0.2, speaker: $0.3, confidence: nil) }
    }

    @Test func offsetsAndTextWithoutEmbeddings() {
        let a = TranscriptionResult(text: "Hallo du.", language: "de",
                                    words: Self.words([("Hallo", 1, 1.5, 1), ("du.", 2, 2.4, 2)]))
        let b = TranscriptionResult(text: "Ja genau.", language: "de",
                                    words: Self.words([("Ja", 0.5, 0.8, 1), ("genau.", 1, 1.6, 2)]))
        let m = ChunkMerger.merge([.init(chunk: AudioChunk(start: 0, end: 50), result: a),
                                   .init(chunk: AudioChunk(start: 50, end: 100), result: b)])
        #expect(m.result.text == "Hallo du. Ja genau.")
        #expect(m.result.words.map(\.start) == [1, 2, 50.5, 51])
        #expect(m.result.words.map(\.end) == [1.5, 2.4, 50.8, 51.6])
        // Ohne Embeddings: keine Verknüpfung, neue Nummern.
        #expect(m.result.words.map(\.speaker) == [1, 2, 3, 4])
        #expect(m.speakersBefore == 4 && m.speakersAfter == 4 && m.linked == 0 && !m.usedEmbeddings)
        #expect(m.result.chunks == [AudioChunk(start: 0, end: 50), AudioChunk(start: 50, end: 100)])
        #expect(m.result.language == "de")
    }

    @Test func linksSpeakersAcrossChunksByEmbedding() {
        let anna: [Float] = [1, 0, 0], bernd: [Float] = [0, 1, 0], clara: [Float] = [0, 0, 1]
        var a = TranscriptionResult(text: "", language: nil,
                                    words: Self.words([("a", 0, 5, 1), ("b", 6, 10, 2)]))
        a.speakerEmbeddings = [1: SpeakerEmbedding(embedding: anna, seconds: 20),
                               2: SpeakerEmbedding(embedding: bernd, seconds: 10)]
        a.embeddingModel = "titanet-large.f32"
        // Teil 2: Reihenfolge vertauscht, leicht verrauscht, plus neue Person.
        var b = TranscriptionResult(text: "", language: nil,
                                    words: Self.words([("c", 0, 4, 1), ("d", 5, 9, 2), ("e", 10, 14, 3)]))
        b.speakerEmbeddings = [1: SpeakerEmbedding(embedding: [0.1, 0.95, 0.05], seconds: 10),
                               2: SpeakerEmbedding(embedding: [0.9, 0.1, 0.1], seconds: 20),
                               3: SpeakerEmbedding(embedding: clara, seconds: 8)]
        let m = ChunkMerger.merge([.init(chunk: AudioChunk(start: 0, end: 60), result: a),
                                   .init(chunk: AudioChunk(start: 60, end: 120), result: b)])
        #expect(m.result.words.map(\.speaker) == [1, 2, 2, 1, 3])
        #expect(m.speakersBefore == 5 && m.speakersAfter == 3 && m.linked == 2)
        #expect(m.result.embeddingModel == "titanet-large.f32")
        // Gewichtet gemittelt (Sprechzeit) und normiert.
        let merged = m.result.speakerEmbeddings[1]!
        #expect(merged.seconds == 40)
        #expect(abs(merged.embedding.reduce(0) { $0 + $1 * $1 } - 1) < 1e-4)
        #expect(merged.embedding[0] > 0.95)
    }

    @Test func neverMergesTwoSpeakersOfTheSameChunk() {
        var a = TranscriptionResult(text: "", language: nil, words: Self.words([("a", 0, 5, 1)]))
        a.speakerEmbeddings = [1: SpeakerEmbedding(embedding: [1, 0], seconds: 20)]
        // Beide Sprecher in Teil 2 ähneln Sprecher 1 – nur der ähnlichere wird verknüpft.
        var b = TranscriptionResult(text: "", language: nil, words: Self.words([("b", 0, 5, 1), ("c", 6, 9, 2)]))
        b.speakerEmbeddings = [1: SpeakerEmbedding(embedding: [0.9, 0.3], seconds: 10),
                               2: SpeakerEmbedding(embedding: [0.99, 0.05], seconds: 10)]
        let m = ChunkMerger.merge([.init(chunk: AudioChunk(start: 0, end: 10), result: a),
                                   .init(chunk: AudioChunk(start: 10, end: 20), result: b)])
        #expect(m.result.words.map(\.speaker) == [1, 2, 1])
        #expect(m.speakersAfter == 2)
    }

    @Test func belowThresholdStaysSeparate() {
        var a = TranscriptionResult(text: "", language: nil, words: Self.words([("a", 0, 5, 1)]))
        a.speakerEmbeddings = [1: SpeakerEmbedding(embedding: [1, 0], seconds: 20)]
        var b = TranscriptionResult(text: "", language: nil, words: Self.words([("b", 0, 5, 1)]))
        b.speakerEmbeddings = [1: SpeakerEmbedding(embedding: [0.5, 0.866], seconds: 20)]   // cos 0,5
        let m = ChunkMerger.merge([.init(chunk: AudioChunk(start: 0, end: 10), result: a),
                                   .init(chunk: AudioChunk(start: 10, end: 20), result: b)])
        #expect(m.result.words.map(\.speaker) == [1, 2])
    }
}

@Suite struct WAVAndTranscriberTests {
    /// 16-kHz-mono-s16-WAV: `seconds` lang, Ton (laut) außer in `quiet` (je 1 s Stille).
    static func makeWAV(seconds: Double, quiet: [Double] = []) throws -> URL {
        let rate = 16_000
        let n = Int(seconds * Double(rate))
        var samples = [Int16](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / Double(rate)
            if quiet.contains(where: { abs($0 - t) < 0.5 }) { continue }
            samples[i] = Int16(8000 * sin(2 * Double.pi * 220 * t))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-test-\(UUID().uuidString).wav")
        let w = try WAVWriter(url: url)
        try w.write(samples)
        try w.close()
        return url
    }

    @Test func infoSliceEnergy() throws {
        let url = try Self.makeWAV(seconds: 10, quiet: [5])
        defer { try? FileManager.default.removeItem(at: url) }
        let info = try WAVFile.info(url)
        #expect(info.sampleRate == 16_000 && info.channels == 1 && abs(info.duration - 10) < 0.001)
        let slice = url.deletingPathExtension().appendingPathExtension("slice.wav")
        defer { try? FileManager.default.removeItem(at: slice) }
        try WAVFile.writeSlice(of: url, info: info, start: 2, end: 4.5, to: slice)
        let sliceInfo = try WAVFile.info(slice)
        #expect(abs(sliceInfo.duration - 2.5) < 0.001)
        let energy = try WAVFile.energy(of: url, info: info)
        #expect(energy.count == 100)
        #expect(energy[50] < 0.001 && energy[20] > 0.1)
    }

    /// Fake-Backend wie ein alter Server mit `--max-audio-seconds 60`: über 60 s → „zu lang“
    /// ohne Zahl; sonst ein Wort pro Sekunde, Sprecher wechselt alle 10 s.
    final class FakeBackend: TranscriptionBackend, @unchecked Sendable {
        let maxSeconds: Double
        let reportsLimit: Bool
        var calls: [Double] = []
        init(maxSeconds: Double, reportsLimit: Bool) { self.maxSeconds = maxSeconds; self.reportsLimit = reportsLimit }
        var provider: TranscriptionProvider { .server }
        func transcribe(fileURL: URL) async throws -> TranscriptionResult {
            let d = try WAVFile.info(fileURL).duration
            calls.append(d)
            if d > maxSeconds {
                throw TranscriptionError.audioTooLong(maxSeconds: reportsLimit ? maxSeconds : nil, audioSeconds: d)
            }
            let words = (0..<Int(d)).map {
                TranscriptionWord(word: "w\($0)", start: Double($0), end: Double($0) + 0.5,
                                  speaker: $0 / 10 % 2 + 1, confidence: nil)
            }
            return TranscriptionResult(text: words.map(\.word).joined(separator: " "), language: "de", words: words)
        }
    }

    @Test func oldServerLimitTriggersChunkingWithoutRetryLoop() async throws {
        let url = try Self.makeWAV(seconds: 180, quiet: [40, 85, 130])
        defer { try? FileManager.default.removeItem(at: url) }
        let backend = FakeBackend(maxSeconds: 60, reportsLimit: false)
        var learned: Double?
        var transcriber = LongAudioTranscriber(backend: backend, knownLimit: nil, levelsURL: nil)
        transcriber.onLimitLearned = { learned = $0 }
        let result = try await transcriber.transcribe(wav: url)
        // 180 s abgelehnt → Grenze 90 s geschätzt → Teil abgelehnt → 45 s → Rest in Teilen ≤ 45 s.
        #expect(backend.calls.first == 180)
        #expect(backend.calls.filter { $0 > 60 }.count == 2)
        #expect(result.chunks?.count ?? 0 >= 4)
        #expect(result.chunks?.allSatisfy { $0.duration <= 60 } == true)
        #expect(result.chunks?.last?.end == 180)
        #expect(learned != nil && learned! <= 60)
        // Zeiten monoton, Wörter aus allen Teilen.
        let starts = result.words.map(\.start)
        #expect(starts == starts.sorted())
        #expect(result.words.count >= 170)
    }

    @Test func reportedLimitIsUsedDirectly() async throws {
        let url = try Self.makeWAV(seconds: 130)
        defer { try? FileManager.default.removeItem(at: url) }
        let backend = FakeBackend(maxSeconds: 60, reportsLimit: true)
        let result = try await LongAudioTranscriber(backend: backend, knownLimit: nil, levelsURL: nil).transcribe(wav: url)
        #expect(backend.calls.filter { $0 > 60 }.count == 1)   // nur der erste Versuch am Stück
        #expect(result.chunks?.count == 3)
    }

    @Test func knownLimitSkipsWholeUpload() async throws {
        let url = try Self.makeWAV(seconds: 100)
        defer { try? FileManager.default.removeItem(at: url) }
        let backend = FakeBackend(maxSeconds: 60, reportsLimit: true)
        let result = try await LongAudioTranscriber(backend: backend, knownLimit: 60, levelsURL: nil).transcribe(wav: url)
        #expect(backend.calls.allSatisfy { $0 <= 60 })
        #expect(result.chunks?.count == 2)
    }

    @Test func shortAudioGoesInOnePiece() async throws {
        let url = try Self.makeWAV(seconds: 20)
        defer { try? FileManager.default.removeItem(at: url) }
        let backend = FakeBackend(maxSeconds: 60, reportsLimit: false)
        let result = try await LongAudioTranscriber(backend: backend, knownLimit: nil, levelsURL: nil).transcribe(wav: url)
        #expect(backend.calls == [20])
        #expect(result.chunks == nil)
    }
}
