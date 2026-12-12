import Foundation

/// Kurzinfo zu einem finalen Transkript – für die Meeting-Auswahl im Menü.
struct TranscriptSummary: Identifiable, Equatable {
    let jsonURL: URL
    let sessionName: String
    let title: String
    let duration: Double
    /// Sprecher, die noch geprüft werden sollten (Regel wie `TranscriptDocument.openSpeakers`).
    let openSpeakers: Int
    var id: String { sessionName }
}

/// Findet die neuesten finalen Transkripte: `.json` in den Session-Ordnern der Aufnahme-Wurzeln
/// und direkt im eigenen Transkript-Ordner. Liest nur Titel, Namen und Wörter (Decodable) und
/// merkt sich das Ergebnis pro Datei und Änderungsdatum – ein erneutes Öffnen des Menüs liest
/// nur geänderte Dateien.
final class TranscriptIndex: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tiro.transcript-index", qos: .utility)
    /// Nur auf `queue`.
    private var cache: [String: (modified: Date, summary: TranscriptSummary?)] = [:]

    private static let sessionPrefix = #/^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}/#
    /// Tiro-Hilfsdateien im Session-Ordner – JSON, aber keine Transkripte.
    private static let helperFiles: Set<String> = ["meta.json", "metadata.json", SpeakerEmbeddingsFile.fileName]

    /// Ergebnis kommt auf dem Haupt-Thread, neuestes zuerst.
    func recent(limit: Int, roots: [URL], completion: @escaping ([TranscriptSummary]) -> Void) {
        queue.async {
            let list = self.scan(limit: limit, roots: roots)
            DispatchQueue.main.async { completion(list) }
        }
    }

    private func scan(limit: Int, roots: [URL]) -> [TranscriptSummary] {
        let fm = FileManager.default
        var candidates: [(sortKey: String, url: URL)] = []
        var scannedRoots = Set<String>()
        for root in roots where scannedRoots.insert(root.standardizedFileURL.path).inserted {
            guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for entry in entries where entry.lastPathComponent.prefixMatch(of: Self.sessionPrefix) != nil {
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                if isDir {
                    let files = (try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil)) ?? []
                    for f in files where f.pathExtension == "json" && !Self.helperFiles.contains(f.lastPathComponent.lowercased()) {
                        candidates.append((entry.lastPathComponent, f))
                    }
                } else if entry.pathExtension == "json" {
                    candidates.append((entry.lastPathComponent, entry))
                }
            }
        }
        // Session-Ordner und Transkript-Dateien beginnen beide mit Datum + Uhrzeit.
        candidates.sort { $0.sortKey > $1.sortKey }
        var sessions = Set<String>()
        var result: [TranscriptSummary] = []
        for c in candidates where result.count < limit {
            guard let s = summary(for: c.url), sessions.insert(s.sessionName).inserted else { continue }
            result.append(s)
        }
        return result
    }

    private struct Payload: Decodable {
        struct Match: Decodable { let name: String? }
        struct Word: Decodable { let word: String?; let start: Double?; let end: Double?; let speaker: Int? }
        let session: String?
        let title: String?
        let speakers: [String: String]?
        let speakerMatches: [String: Match]?
        let words: [Word]?
    }

    private func summary(for url: URL) -> TranscriptSummary? {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if let hit = cache[url.path], hit.modified == modified { return hit.summary }
        var summary: TranscriptSummary?
        if let data = try? Data(contentsOf: url),
           let p = try? JSONDecoder().decode(Payload.self, from: data), let raw = p.words {
            let words = raw.map {
                TranscriptionWord(word: $0.word ?? "", start: $0.start ?? 0, end: $0.end ?? 0,
                                  speaker: $0.speaker ?? 1, confidence: nil)
            }
            let segments = TranscriptSegment.make(from: words)
            var order: [Int] = []
            for s in segments where !order.contains(s.speaker) { order.append(s.speaker) }
            var names: [Int: String] = [:]
            for (k, v) in p.speakers ?? [:] { if let i = Int(k) { names[i] = v } }
            var recognized = Set<Int>()
            for (k, m) in p.speakerMatches ?? [:] {
                if let i = Int(k), let n = m.name, names[i] == n { recognized.insert(i) }
            }
            let open = TranscriptDocument.openSpeakers(speakerIDs: order, segments: segments,
                                                       speakers: names, recognized: recognized)
            summary = TranscriptSummary(jsonURL: url,
                                        sessionName: p.session ?? url.deletingPathExtension().lastPathComponent,
                                        title: p.title ?? "", duration: words.last?.end ?? 0,
                                        openSpeakers: open.count)
        }
        cache[url.path] = (modified, summary)
        return summary
    }
}
