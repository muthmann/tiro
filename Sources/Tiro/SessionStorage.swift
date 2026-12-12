import Foundation

/// Ablageorte einer Session. Werden beim Aufnahme-Start aus den Einstellungen festgelegt –
/// spätere Änderungen gelten erst für die nächste Aufnahme, eine Session wird nie verteilt.
///
/// | Was | Standard | Mit eigenem Ordner |
/// |---|---|---|
/// | `meeting.wav` | `<Aufnahmen>/<session>/` | – |
/// | finales Transkript | `<session>/transcript.md/.json` | `<Transkripte>/<session>.md/.json` |
struct SessionPaths: Equatable {
    /// z. B. "2026-11-20_14-00_teams"
    let name: String
    /// Session-Ordner mit meeting.wav.
    let sessionDir: URL
    /// Ordner + Basisname des finalen Transkripts.
    let transcriptDir: URL
    let transcriptBaseName: String

    var meetingWAV: URL { sessionDir.appendingPathComponent("meeting.wav") }
    var transcriptMarkdown: URL { transcriptDir.appendingPathComponent("\(transcriptBaseName).md") }
    var transcriptJSON: URL { transcriptDir.appendingPathComponent("\(transcriptBaseName).json") }
    var transcriptsSeparate: Bool { transcriptDir.standardizedFileURL != sessionDir.standardizedFileURL }

    /// Eindeutige Pfade: Gibt es den Namen in einem der Ziele schon (zwei Sessions in
    /// derselben Minute), wird "-2", "-3", … angehängt – nie etwas überschreiben.
    static func make(date: Date, app: String, recordingsRoot: URL,
                     transcriptsRoot: URL?) -> SessionPaths {
        let base = AppConstants.sessionDirectoryName(at: date, app: app)
        var n = 1
        while true {
            let name = n == 1 ? base : "\(base)-\(n)"
            let sessionDir = recordingsRoot.appendingPathComponent(name, isDirectory: true)
            let paths = SessionPaths(
                name: name,
                sessionDir: sessionDir,
                transcriptDir: transcriptsRoot ?? sessionDir,
                transcriptBaseName: transcriptsRoot == nil ? "transcript" : name)
            if !paths.isTaken { return paths }
            n += 1
        }
    }

    private var isTaken: Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: sessionDir.path) { return true }
        if transcriptsSeparate && (fm.fileExists(atPath: transcriptMarkdown.path)
                                   || fm.fileExists(atPath: transcriptJSON.path)) { return true }
        return false
    }

    /// Fallback, wenn der Transkript-Ordner nicht beschreibbar ist.
    func withTranscriptsInSessionDir() -> SessionPaths {
        SessionPaths(name: name, sessionDir: sessionDir,
                     transcriptDir: sessionDir, transcriptBaseName: "transcript")
    }

    /// Eindeutiger Schlüssel einer Session (der Session-Ordner).
    var id: String { sessionDir.standardizedFileURL.path }
}

// MARK: - Unfertige Sessions (überleben Neustart/Absturz)

extension SessionPaths {
    /// Als Property-List lesbar (`defaults read dev.uthmann.tiro unfinishedSessions`).
    var plist: [String: String] {
        ["name": name, "sessionDir": sessionDir.path,
         "transcriptDir": transcriptDir.path, "transcriptBaseName": transcriptBaseName]
    }

    init?(plist: [String: String]) {
        guard let name = plist["name"], let session = plist["sessionDir"],
              let transcript = plist["transcriptDir"], let base = plist["transcriptBaseName"],
              !name.isEmpty, !session.isEmpty, !transcript.isEmpty, !base.isEmpty
        else { return nil }
        self.init(name: name,
                  sessionDir: URL(fileURLWithPath: session, isDirectory: true),
                  transcriptDir: URL(fileURLWithPath: transcript, isDirectory: true),
                  transcriptBaseName: base)
    }
}

/// Sessions ohne finales Transkript. Eintrag beim Aufnahme-Start, entfernt erst nach
/// erfolgreich gespeichertem Transkript – so werden Sessions nach Absturz, Beenden während
/// der Aufnahme oder fehlgeschlagenem Upload beim nächsten Start fortgesetzt.
/// Pfade werden mitgespeichert: Ein späteres Ändern der Speicherorte verteilt keine Session.
enum UnfinishedSessions {
    static let defaultsKey = "unfinishedSessions"

    static func all(_ defaults: UserDefaults = .standard) -> [SessionPaths] {
        let raw = defaults.array(forKey: defaultsKey) as? [[String: String]] ?? []
        return raw.compactMap(SessionPaths.init(plist:))
    }

    static func add(_ paths: SessionPaths, _ defaults: UserDefaults = .standard) {
        save(all(defaults).filter { $0.id != paths.id } + [paths], defaults)
    }

    static func remove(_ paths: SessionPaths, _ defaults: UserDefaults = .standard) {
        save(all(defaults).filter { $0.id != paths.id }, defaults)
    }

    private static func save(_ list: [SessionPaths], _ defaults: UserDefaults) {
        defaults.set(list.map(\.plist), forKey: defaultsKey)
    }
}

// MARK: - Dateien schreiben / aufräumen

extension SessionPaths {
    /// Final: `.md` (lesbar) + `.json` (vollständig, source of truth). Ist der
    /// Transkript-Ordner nicht beschreibbar (z. B. Netzlaufwerk weg), landen die Dateien
    /// im Session-Ordner. Titel/Teilnehmer kommen aus `meta.json`; der Sprecher, der
    /// überwiegend bei lautem Mic spricht, wird mit `myName` vorbelegt.
    ///
    /// Stimmprofile (`voiceProfiles`): Embeddings landen in `speaker-embeddings.json` im
    /// Session-Ordner; übrige Sprecher bekommen den Namen des passenden Profils als
    /// **Vorschlag** (`speakerMatches`, erst nach Bestätigung gelernt). Der eigene Sprecher
    /// wird direkt gelernt, solange er dem eigenen Profil nicht widerspricht.
    @discardableResult
    func writeFinalTranscripts(_ result: TranscriptionResult, provider: TranscriptionProvider = .server,
                               source: String, myName: String,
                               voiceProfiles: Bool) throws -> (markdown: URL, json: URL, fellBack: Bool) {
        do {
            let json = try writeFinal(result, provider: provider, source: source, myName: myName, voiceProfiles: voiceProfiles)
            return (json.deletingPathExtension().appendingPathExtension("md"), json, false)
        } catch {
            guard transcriptsSeparate else { throw error }
            Log.error(.storage, "Transkript-Ordner nicht beschreibbar (\(Log.describe(error))) – speichere im Session-Ordner")
            let json = try withTranscriptsInSessionDir().writeFinal(result, provider: provider, source: source,
                                                                    myName: myName, voiceProfiles: voiceProfiles)
            return (json.deletingPathExtension().appendingPathExtension("md"), json, true)
        }
    }

    private func writeFinal(_ result: TranscriptionResult, provider: TranscriptionProvider, source: String,
                            myName: String, voiceProfiles: Bool) throws -> URL {
        try FileManager.default.createDirectory(at: transcriptDir, withIntermediateDirectories: true)
        let meta = SessionMeta.load(from: sessionDir)
        let title = meta.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let attendees = meta.attendees ?? []
        let desired = title.flatMap { TranscriptFiles.baseName(sessionName: name, title: $0) } ?? transcriptBaseName
        let base = TranscriptFiles.uniqueBaseName(desired, in: transcriptDir, session: name)

        let me = LevelLog.read(sessionDir.appendingPathComponent(LevelLog.fileName))
            .flatMap { SelfSpeakerDetector.detect(words: result.words, levels: $0) }
        var speakers: [Int: String] = [:]
        let ownName = myName.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let me, let ownName { speakers[me] = ownName }
        if let me { Log.info(.transcript, "Eigene Stimme erkannt: Sprecher \(me)") } else { Log.info(.transcript, "Eigene Stimme nicht eindeutig erkannt") }

        // Stimmprofile: Embeddings sichern, Namen vorschlagen.
        let embeddings = result.speakerEmbeddings
        var matches: [Int: VoiceMatch] = [:]
        if !embeddings.isEmpty {
            do { try SpeakerEmbeddingsFile.save(embeddings, model: result.embeddingModel, to: sessionDir) } catch {
                Log.error(.voice, "speaker-embeddings.json nicht schreibbar", error: error)
            }
        }
        if voiceProfiles, !embeddings.isEmpty {
            let store = VoiceProfileStore.shared
            // Eigener Sprecher widerspricht dem eigenen Profil → nur Vorschlag, nicht lernen.
            if let me, let ownName, let e = embeddings[me],
               let score = store.score(e, name: ownName, model: result.embeddingModel),
               score < VoiceProfileStore.selfContradiction {
                Log.warning(.voice, "Mic-Sprecher \(me) passt nicht zum eigenen Profil (\(String(format: "%.2f", score))) – nur Vorschlag")
                matches[me] = VoiceMatch(name: ownName, score: score)
            }
            let taken = Set(speakers.values)
            let open = embeddings.filter { speakers[$0.key] == nil }
            for (speaker, m) in store.match(open, model: result.embeddingModel, excluding: taken, skipSession: name) {
                speakers[speaker] = m.name
                matches[speaker] = m
            }
            Log.info(.voice, matches.isEmpty ? "Keine Stimme wiedererkannt"
                : "Wiedererkannt: " + matches.keys.sorted().map { "S\($0) → \(matches[$0]!.name) (\(String(format: "%.2f", matches[$0]!.score)))" }.joined(separator: ", "))
        }

        var payload: [String: Any] = [
            "session": name,
            "title": title ?? NSNull(),
            "finishedAt": ISO8601DateFormatter().string(from: Date()),
            // `server`: Server-URL bzw. Anbieter + Modell (Feld bleibt für ältere Leser).
            "server": source,
            "provider": provider.rawValue,
            "audio": meetingWAV.path,
            "text": result.text,
            "language": result.language ?? NSNull(),
            "attendees": attendees,
            "selfSpeaker": me ?? NSNull(),
            "speakers": Dictionary(uniqueKeysWithValues: speakers.map { (String($0.key), $0.value) }),
            "speakerMatches": TranscriptDocument.matchesPayload(matches),
            "words": Self.wordsPayload(result)
        ]
        // In Teilen transkribiert: Zeitbereiche der Teile (Sprechernummern über Teile verknüpft).
        if let chunks = result.chunks, chunks.count > 1 {
            payload["chunks"] = chunks.map { ["start": Self.rounded($0.start), "end": Self.rounded($0.end)] }
        }
        let json = transcriptDir.appendingPathComponent("\(base).json")
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])
        try data.write(to: json, options: .atomic)
        let markdown = TranscriptMarkdown.render(
            title: title, sessionName: name,
            source: TranscriptMarkdown.source(audio: meetingWAV, transcriptDir: transcriptDir),
            language: result.language, text: result.text, words: result.words,
            speakers: speakers, attendees: attendees)
        try markdown.write(to: transcriptDir.appendingPathComponent("\(base).md"), atomically: true, encoding: .utf8)
        if voiceProfiles, !embeddings.isEmpty {
            VoiceProfileStore.shared.sync(session: name, confirmed: speakers.filter { matches[$0.key] == nil },
                                          embeddings: embeddings, model: result.embeddingModel)
        }
        return json
    }

    private static func rounded(_ t: Double) -> NSDecimalNumber {
        NSDecimalNumber(string: String(format: "%.2f", t))
    }

    private static func wordsPayload(_ result: TranscriptionResult) -> [[String: Any]] {
        result.words.map {
            [
                "word": $0.word,
                "start": $0.start,
                "end": $0.end,
                "speaker": $0.speaker
            ]
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
