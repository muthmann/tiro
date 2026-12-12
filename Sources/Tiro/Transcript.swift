import Foundation
import Combine

// MARK: - Session-Metadaten (meta.json)

/// Metadaten einer Session (`meta.json` im Session-Ordner): Titel und Kalender-Teilnehmer.
/// Geschrieben beim Aufnahme-Start (Kalender) und beim Benennen während der Aufnahme,
/// gelesen beim Schreiben des finalen Transkripts.
struct SessionMeta: Codable, Equatable {
    var title: String?
    /// Teilnehmer des passenden Kalendertermins (Namensvorschläge).
    var attendees: [String]?
    /// Titel des Kalendertermins, aus dem `attendees` stammen.
    var calendarEvent: String?
    var app: String?

    static func url(in sessionDir: URL) -> URL { sessionDir.appendingPathComponent("meta.json") }

    static func load(from sessionDir: URL) -> SessionMeta {
        guard let data = try? Data(contentsOf: url(in: sessionDir)),
              let meta = try? JSONDecoder().decode(SessionMeta.self, from: data) else { return SessionMeta() }
        return meta
    }

    func save(to sessionDir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Self.url(in: sessionDir), options: .atomic)
    }
}

// MARK: - Dateinamen

enum TranscriptFiles {
    /// "<YYYY-MM-DD_HH-mm>_<Titel>" – Datum/Uhrzeit aus dem Session-Namen, Titel bereinigt.
    /// Leerer Titel → nil.
    static func baseName(sessionName: String, title: String) -> String? {
        let cleaned = sanitize(title)
        guard !cleaned.isEmpty else { return nil }
        return "\(sessionName.prefix(16))_\(cleaned)"
    }

    /// Für Dateinamen ungeeignete Zeichen ersetzen, Leerraum zusammenfassen, Länge begrenzen.
    static func sanitize(_ s: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.newlines).union(.controlCharacters)
        var out = s.components(separatedBy: forbidden).joined(separator: "-")
        out = out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
        if out.count > 80 { out = String(out.prefix(80)).trimmingCharacters(in: .whitespaces) }
        return out
    }

    /// `desired`, außer dort liegt schon das Transkript einer anderen Session → "-2", "-3", …
    /// `current` (eigener aktueller Name) gilt als frei.
    static func uniqueBaseName(_ desired: String, in dir: URL, session: String, current: String? = nil) -> String {
        var candidate = desired
        var n = 1
        while candidate != current && isTaken(candidate, in: dir, session: session) {
            n += 1
            candidate = "\(desired)-\(n)"
        }
        return candidate
    }

    /// Belegt durch eine andere Session – oder eine Markdown-Datei ohne JSON (Fremddatei).
    private static func isTaken(_ base: String, in dir: URL, session: String) -> Bool {
        if let owner = sessionOwning(dir.appendingPathComponent("\(base).json")) { return owner != session }
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(base).md").path)
    }

    /// Session-Name aus einer vorhandenen Transkript-JSON ("" = Datei ohne Session-Feld), nil = keine Datei.
    private static func sessionOwning(_ json: URL) -> String? {
        guard FileManager.default.fileExists(atPath: json.path) else { return nil }
        guard let data = try? Data(contentsOf: json),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        return obj["session"] as? String ?? ""
    }
}

// MARK: - Segmente + Markdown

/// Sprechblock: Sprecherwechsel oder Pause > 3 s beginnt einen neuen Block.
struct TranscriptSegment: Identifiable {
    let id: Int
    let speaker: Int
    let start: Double
    let end: Double
    let text: String

    static func make(from words: [TranscriptionWord]) -> [TranscriptSegment] {
        var segments: [TranscriptSegment] = []
        var speaker: Int?
        var start = 0.0, lastEnd = 0.0
        var parts: [String] = []
        func close() {
            guard let sp = speaker else { return }
            segments.append(TranscriptSegment(id: segments.count, speaker: sp, start: start, end: lastEnd,
                                              text: parts.joined(separator: " ")))
        }
        for w in words {
            if speaker == nil || w.speaker != speaker || w.start - lastEnd > 3.0 {
                close()
                speaker = w.speaker
                start = w.start
                parts = [w.word]
            } else {
                parts.append(w.word)
            }
            lastEnd = w.end
        }
        close()
        return segments
    }
}

enum TranscriptMarkdown {
    /// Name des Sprechers oder „Speaker 3“ (in der App-Sprache). `localized: false` für die
    /// maschinenlesbare CLI-Ausgabe – dort bleibt es beim bisherigen „Sprecher 3“.
    static func speakerLabel(_ speaker: Int, _ names: [Int: String], localized: Bool = true) -> String {
        if let n = names[speaker]?.trimmingCharacters(in: .whitespaces), !n.isEmpty { return n }
        return localized ? String(localized: "Speaker \(speaker)") : "Sprecher \(speaker)"
    }

    static func render(title: String?, sessionName: String, source: String, language: String?,
                       text: String, words: [TranscriptionWord], speakers: [Int: String],
                       attendees: [String], summary: AISummary? = nil) -> String {
        // Überschriften und Kopfzeilen in der App-Sprache beim Erzeugen; `MeetingLibrary.readHeader`
        // liest deutsche und englische Dateien.
        let heading = title.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Transcript \(sessionName)")
        var lines: [String] = ["# \(heading)", ""]
        lines.append(String(localized: "_Session: \(sessionName) · Source: \(source)_"))
        if let language, !language.isEmpty { lines.append(String(localized: "_Language: \(language)_")) }

        let segments = TranscriptSegment.make(from: words)
        var order: [Int] = []
        for s in segments where !order.contains(s.speaker) { order.append(s.speaker) }
        if !order.isEmpty {
            lines.append(String(localized: "_Speakers: \(order.map { speakerLabel($0, speakers) }.joined(separator: ", "))_"))
        }
        if !attendees.isEmpty {
            lines.append(String(localized: "_Invited (calendar): \(attendees.joined(separator: ", "))_"))
        }
        lines.append("")
        if let summary {
            lines += summaryLines(summary)
            lines.append("## " + String(localized: "Transcript"))
            lines.append("")
        }

        guard !segments.isEmpty else {
            lines.append(text.isEmpty ? "_" + String(localized: "No words recognized.") + "_" : text)
            return lines.joined(separator: "\n") + "\n"
        }
        for seg in segments {
            lines.append("**\(mmss(seg.start)) · \(speakerLabel(seg.speaker, speakers)):** \(seg.text)")
            lines.append("")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Überschrift der KI-Zusammenfassung im Markdown.
    static var summaryHeading: String { "## " + String(localized: "Summary (AI-generated)") }

    static func summaryLines(_ summary: AISummary) -> [String] {
        var parts = [String(localized: "Created automatically")]
        if !summary.model.isEmpty { parts.append(String(localized: "with \(summary.model)")) }
        if summary.createdAt > .distantPast {
            parts.append(String(localized: "on \(summary.createdAt.formatted(date: .numeric, time: .shortened))"))
        }
        let origin = "_" + parts.joined(separator: " ") + " – " + String(localized: "may contain errors.") + "_"
        return [summaryHeading, "", origin, "", summary.text.trimmingCharacters(in: .whitespacesAndNewlines), ""]
    }

    static func mmss(_ t: Double) -> String {
        let s = Int(t.rounded())
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// "meeting.wav", wenn das Transkript im Session-Ordner liegt, sonst der Pfad.
    static func source(audio: URL, transcriptDir: URL) -> String {
        audio.deletingLastPathComponent().standardizedFileURL == transcriptDir.standardizedFileURL
            ? audio.lastPathComponent
            : (audio.path as NSString).abbreviatingWithTildeInPath
    }
}

// MARK: - Bearbeitbares Transkript (Titel + Sprechernamen)

/// Ein finales Transkript (`.json` = source of truth + `.md`). Titel und Sprechernamen sind
/// editierbar; Änderungen werden nach kurzer Pause gespeichert: JSON aktualisiert, Markdown neu
/// erzeugt, bei geändertem Titel beide Dateien umbenannt. Nur vom Haupt-Thread benutzen.
///
/// Stimmprofile: `recognized` sind Namen, die Tiro an der Stimme erkannt, der Nutzer aber noch
/// nicht bestätigt hat. Alle anderen Namen gelten als bestätigt und werden beim Speichern ins
/// Stimmprofil der Person übernommen (sofern es ein Embedding für den Sprecher gibt).
final class TranscriptDocument: ObservableObject, Identifiable {
    enum DocumentError: LocalizedError {
        case notATranscript(String)
        var errorDescription: String? {
            switch self {
            case let .notATranscript(name):
                return String(localized: "“\(name)” isn't a Tiro transcript (the words with timestamps are missing). Choose the .json next to the .md with the same name – not meta.json or speaker-embeddings.json.")
            }
        }
    }

    @Published var title: String {
        didSet {
            guard title != oldValue else { return }
            if !settingAITitle { titleIsAI = false }
            scheduleSave()
        }
    }
    /// Titel stammt von der KI (`"titleSource": "ai"` im JSON) – bis der Nutzer ihn ändert.
    @Published private(set) var titleIsAI: Bool
    private var settingAITitle = false
    /// KI-Zusammenfassung (`summary` im JSON).
    @Published private(set) var summary: AISummary?
    /// Sprechernamen beim Erstellen der Zusammenfassung (`summarySpeakers`) – geänderte Namen
    /// machen sie veraltet.
    @Published private(set) var summarySpeakers: [String: String]?
    @Published private(set) var speakers: [Int: String] { didSet { if speakers != oldValue { scheduleSave() } } }
    /// An der Stimme erkannt, noch nicht bestätigt: Sprecher → Ähnlichkeit.
    @Published private(set) var recognized: [Int: Float] { didSet { if recognized != oldValue { scheduleSave() } } }
    /// Embedding pro Sprecher (aus `speaker-embeddings.json` im Session-Ordner).
    @Published private(set) var embeddings: [Int: SpeakerEmbedding]
    /// Modell der Embeddings (nil = ältere Datei → TitaNet vom Server).
    private(set) var embeddingModel: String?
    @Published private(set) var jsonURL: URL
    @Published private(set) var saveError: String?

    let sessionName: String
    let words: [TranscriptionWord]
    let segments: [TranscriptSegment]
    /// Sprecher in Reihenfolge des ersten Auftretens.
    let speakerIDs: [Int]
    let attendees: [String]
    /// Per Mic-Pegel als „ich“ erkannter Sprecher (Vorbelegung).
    let selfSpeaker: Int?
    let audioURL: URL?
    let duration: Double
    /// In so vielen Teilen transkribiert (`chunks` im JSON; 1 = am Stück).
    let chunkCount: Int
    /// Session-Ordner (dort liegen meeting.wav und die Embeddings).
    var sessionDir: URL? { audioURL?.deletingLastPathComponent() }
    /// meeting.wav noch vorhanden (Hörproben, Stimmen nachträglich analysieren)?
    var audioAvailable: Bool { audioURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    private var payload: [String: Any]
    private var saveWork: DispatchWorkItem?

    var id: String { sessionName }
    var markdownURL: URL { jsonURL.deletingPathExtension().appendingPathExtension("md") }

    init(jsonURL: URL) throws {
        let data = try Data(contentsOf: jsonURL)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // metadata/meta.json & Co. sind auch JSON – ohne Wörter ist es kein Transkript.
        guard obj["words"] is [Any] else { throw DocumentError.notATranscript(jsonURL.lastPathComponent) }
        self.jsonURL = jsonURL
        self.payload = obj
        self.sessionName = obj["session"] as? String ?? jsonURL.deletingPathExtension().lastPathComponent
        self.title = obj["title"] as? String ?? ""
        self.titleIsAI = obj["titleSource"] as? String == "ai"
        self.summary = AISummary(payload: obj["summary"])
        self.summarySpeakers = obj["summarySpeakers"] as? [String: String]
        var names: [Int: String] = [:]
        for (k, v) in obj["speakers"] as? [String: String] ?? [:] {
            if let i = Int(k) { names[i] = v }
        }
        self.speakers = names
        var recognized: [Int: Float] = [:]
        for (k, v) in obj["speakerMatches"] as? [String: [String: Any]] ?? [:] {
            // Nur gültig, solange der Name noch der vorgeschlagene ist.
            if let i = Int(k), let n = v["name"] as? String, names[i] == n {
                recognized[i] = (v["score"] as? NSNumber)?.floatValue ?? 0
            }
        }
        self.recognized = recognized
        self.attendees = obj["attendees"] as? [String] ?? []
        self.selfSpeaker = (obj["selfSpeaker"] as? NSNumber)?.intValue
        self.audioURL = (obj["audio"] as? String).map { URL(fileURLWithPath: $0) }
        self.chunkCount = max(1, (obj["chunks"] as? [Any])?.count ?? 1)
        let words = (obj["words"] as? [[String: Any]] ?? []).map { w in
            TranscriptionWord(word: w["word"] as? String ?? "",
                              start: (w["start"] as? NSNumber)?.doubleValue ?? 0,
                              end: (w["end"] as? NSNumber)?.doubleValue ?? 0,
                              speaker: (w["speaker"] as? NSNumber)?.intValue ?? 1,
                              confidence: (w["confidence"] as? NSNumber)?.doubleValue)
        }
        self.words = words
        self.segments = TranscriptSegment.make(from: words)
        var order: [Int] = []
        for s in segments where !order.contains(s.speaker) { order.append(s.speaker) }
        self.speakerIDs = order
        self.duration = words.last?.end ?? 0
        let stored = audioURL.map { SpeakerEmbeddingsFile.loadWithModel(from: $0.deletingLastPathComponent()) }
        self.embeddings = stored?.embeddings ?? [:]
        self.embeddingModel = stored?.model
    }

    static func matchesPayload(_ matches: [Int: VoiceMatch]) -> [String: [String: Any]] {
        Dictionary(uniqueKeysWithValues: matches.map {
            (String($0.key), ["name": $0.value.name,
                               "score": NSDecimalNumber(string: String(format: "%.3f", $0.value.score))])
        })
    }

    // MARK: Namen & Stimmprofile

    /// Name setzen (getippt oder gewählt) – gilt damit als bestätigt.
    func setName(_ name: String, for speaker: Int) {
        speakers[speaker] = name
        recognized[speaker] = nil
    }

    func confirm(_ speaker: Int) { recognized[speaker] = nil }
    func confirmAll() { recognized = [:] }

    /// Für diesen Sprecher liegt ein Embedding vor, das ins Stimmprofil gehen kann.
    func canLearn(_ speaker: Int) -> Bool {
        (embeddings[speaker]?.seconds ?? 0) >= VoiceProfileStore.minSeconds
    }

    /// Nachträglich berechnete Embeddings (ältere Transkripte) übernehmen: speichern,
    /// unbenannte Sprecher mit den Profilen abgleichen, bestätigte Namen lernen.
    func applyEmbeddings(_ new: [Int: SpeakerEmbedding], model: String?) {
        embeddings = new
        embeddingModel = model
        if let dir = sessionDir {
            do { try SpeakerEmbeddingsFile.save(new, model: model, to: dir) } catch {
                Log.error(.voice, "speaker-embeddings.json nicht schreibbar", error: error)
            }
        }
        let named = Set(speakers.values.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        let open = new.filter { (speakers[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
        let matches = VoiceProfileStore.shared.match(open, model: model, excluding: named, skipSession: sessionName)
        for (speaker, m) in matches {
            speakers[speaker] = m.name
            recognized[speaker] = m.score
        }
        Log.info(.voice, "Stimmen nachträglich analysiert (\(sessionName)): \(new.count) Sprecher, \(matches.count) wiedererkannt")
        scheduleSave()
    }

    func displayName(_ speaker: Int) -> String { TranscriptMarkdown.speakerLabel(speaker, speakers) }

    // MARK: KI

    /// Bereinigte Sprechernamen wie im JSON (`speakers`).
    var namePayload: [String: String] {
        var names: [String: String] = [:]
        for (k, v) in speakers {
            let n = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !n.isEmpty { names[String(k)] = n }
        }
        return names
    }

    /// Namen seit dem Erstellen der Zusammenfassung geändert → „Neu erzeugen“ anbieten.
    var summaryIsStale: Bool {
        guard summary != nil, let then = summarySpeakers else { return false }
        return then != namePayload
    }

    /// KI-Titelvorschlag übernehmen (Aufrufer prüft, dass der Titel noch automatisch ist).
    func setAITitle(_ newTitle: String) {
        settingAITitle = true
        title = newTitle
        settingAITitle = false
        titleIsAI = true
        scheduleSave()
    }

    /// Zusammenfassung speichern; `names` = Sprechernamen, mit denen sie erstellt wurde.
    func setSummary(_ new: AISummary, names: [String: String]) {
        summary = new
        summarySpeakers = names
        scheduleSave()
    }

    /// Sprecher, die noch geprüft werden sollten (ohne Namen oder erkannt, aber nicht bestätigt).
    var openSpeakers: [Int] {
        Self.openSpeakers(speakerIDs: speakerIDs, segments: segments, speakers: speakers,
                          recognized: Set(recognized.keys))
    }

    /// Gemeinsame Regel für Menü und Meeting-Liste. Sehr kurze Sprecher (< 3 s, meist ein
    /// Artefakt der Sprechertrennung) zählen nicht – sie würden sonst ewig „offen“ bleiben.
    static func openSpeakers(speakerIDs: [Int], segments: [TranscriptSegment], speakers: [Int: String],
                             recognized: Set<Int>) -> [Int] {
        var time: [Int: Double] = [:]
        for s in segments { time[s.speaker, default: 0] += max(0, s.end - s.start) }
        return speakerIDs.filter { sp in
            let unnamed = (speakers[sp] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
            return (unnamed || recognized.contains(sp)) && (time[sp] ?? 0) >= VoiceProfileStore.minSeconds
        }
    }

    /// Gesamte Sprechzeit pro Sprecher (Sekunden).
    func speakingTime(_ speaker: Int) -> Double {
        segments.filter { $0.speaker == speaker }.reduce(0) { $0 + max(0, $1.end - $1.start) }
    }

    /// Hörprobe: der längste Block des Sprechers (bevorzugt 4–15 s, nicht ganz am Anfang).
    func sample(for speaker: Int) -> TranscriptSegment? {
        let own = segments.filter { $0.speaker == speaker }
        let good = own.filter { $0.end - $0.start >= 4 && $0.start > 5 }
        return (good.isEmpty ? own : good).max { $0.end - $0.start < $1.end - $1.start }
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// Sofort speichern (z. B. beim Schließen des Fensters).
    func saveNow() {
        guard let work = saveWork else { return }
        work.cancel()
        saveWork = nil
        save()
    }

    private func save() {
        saveWork = nil
        let fm = FileManager.default
        let dir = jsonURL.deletingLastPathComponent()
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = namePayload
        payload["title"] = cleanTitle.isEmpty ? NSNull() : cleanTitle
        payload["titleSource"] = titleIsAI && !cleanTitle.isEmpty ? "ai" : nil
        payload["speakers"] = names
        payload["summary"] = summary?.payload
        payload["summarySpeakers"] = summary == nil ? nil : summarySpeakers
        var matches: [Int: VoiceMatch] = [:]
        for (k, score) in recognized { if let n = names[String(k)] { matches[k] = VoiceMatch(name: n, score: score) } }
        payload["speakerMatches"] = Self.matchesPayload(matches)

        // Dateiname: aus dem Titel, sonst wie beim Anlegen (transcript bzw. <session>).
        let currentBase = jsonURL.deletingPathExtension().lastPathComponent
        let inSessionDir = audioURL?.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL
        let fallback = inSessionDir ? "transcript" : sessionName
        let desired = TranscriptFiles.baseName(sessionName: sessionName, title: cleanTitle) ?? fallback
        let base = TranscriptFiles.uniqueBaseName(desired, in: dir, session: sessionName, current: currentBase)
        let newJSON = dir.appendingPathComponent("\(base).json")
        let newMD = dir.appendingPathComponent("\(base).md")

        do {
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])
            try data.write(to: newJSON, options: .atomic)
            let source = audioURL.map { TranscriptMarkdown.source(audio: $0, transcriptDir: dir) } ?? "meeting.wav"
            let md = TranscriptMarkdown.render(
                title: cleanTitle.isEmpty ? nil : cleanTitle, sessionName: sessionName, source: source,
                language: payload["language"] as? String, text: payload["text"] as? String ?? "",
                words: words, speakers: speakers, attendees: attendees, summary: summary)
            try md.write(to: newMD, atomically: true, encoding: .utf8)
            if base != currentBase {
                try? fm.removeItem(at: jsonURL)
                try? fm.removeItem(at: markdownURL)
                jsonURL = newJSON
            }
            saveError = nil
            Settings.shared.rememberNames(names.values.sorted())
            if Settings.shared.voiceProfilesEnabled, !embeddings.isEmpty {
                var confirmed: [Int: String] = [:]
                for (k, v) in names { if let i = Int(k), matches[i] == nil { confirmed[i] = v } }
                VoiceProfileStore.shared.sync(session: sessionName, confirmed: confirmed, embeddings: embeddings,
                                              model: embeddingModel)
            }
        } catch {
            saveError = String(localized: "Saving failed: \(error.localizedDescription)")
            Log.error(.transcript, "Transkript speichern fehlgeschlagen (\(jsonURL.path))", error: error)
        }
    }
}
