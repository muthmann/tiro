import Foundation
import Testing
@testable import Tiro

/// Kommandozeile: Meetings finden, REF auflösen, suchen, Zusammenfassung – mit Fixture-Ordnern.
@Suite struct CLITests {
    /// Temporäre Tiro-Ablage: Session-Wurzel + eigener Transkript-Ordner.
    final class Fixture {
        let base: URL
        var meetings: URL { base.appendingPathComponent("meetings") }
        var transcripts: URL { base.appendingPathComponent("transcripts") }
        let now = Date()

        init() throws {
            base = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-cli-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: meetings, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)

            try session("2026-12-01_10-00_webex", title: "Budget Planung", attendees: ["Anna Beispiel", "Ben"],
                        words: [("Wir", 0, 1), ("brauchen", 1, 2), ("mehr", 2, 3), ("Haushalt.", 3, 4)].map { ($0.0, $0.1, $0.2, 1) }
                            + [("Ich", 10, 11, 2), ("schicke", 11, 12, 2), ("den", 12, 13, 2), ("Überblick.", 13, 14, 2)],
                        speakers: ["1": "Anna Beispiel", "2": "Mika"], selfSpeaker: 2,
                        summary: ["text": "Budget wird erhöht.", "model": "test-model", "createdAt": "2026-12-01T11:00:00Z"])
            // Ohne Titel in meta.json: Titel aus der Überschrift des Markdowns, Dateiname transcript.md.
            try session("2026-12-02_09-30_teams", title: nil, mdTitle: "Team Sync", baseName: "transcript",
                        words: [("Haushalt", 125, 126, 1), ("ist", 126, 127, 1), ("knapp", 127, 128, 1)],
                        speakers: ["1": "Carla"], selfSpeaker: nil, summary: nil)
            try session("2026-12-02_16-00_webex", title: "Leer", words: [], speakers: [:], selfSpeaker: nil, summary: nil)
            try emptySession("2026-12-02_14-00_zoom", modified: now.addingTimeInterval(-24 * 3600))
            try emptySession("2026-12-03_08-00_webex", modified: now.addingTimeInterval(-600))
            try FileManager.default.createDirectory(at: meetings.appendingPathComponent("notizen"), withIntermediateDirectories: true)
            // Transkript im eigenen Ordner, Session-Ordner ohne Transkript.
            try emptySession("2026-12-04_11-00_teams", modified: now.addingTimeInterval(-24 * 3600))
            try writeTranscript(dir: transcripts, base: "2026-12-04_11-00_Retro", session: "2026-12-04_11-00_teams",
                                title: "Retro", words: [("Danke", 0, 1, 1), ("allen", 1, 200, 1)],
                                speakers: ["1": "Dora"], selfSpeaker: 1, summary: nil)
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        var library: MeetingLibrary { MeetingLibrary(sessionRoots: [meetings], transcriptRoots: [transcripts], now: now) }

        func session(_ name: String, title: String?, mdTitle: String? = nil, baseName: String? = nil, attendees: [String] = [],
                     words: [(String, Double, Double, Int)], speakers: [String: String], selfSpeaker: Int?,
                     summary: [String: String]?) throws {
            let dir = meetings.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var meta: [String: Any] = ["app": String(name.split(separator: "_").last!)]
            if let title { meta["title"] = title }
            if !attendees.isEmpty { meta["attendees"] = attendees }
            try JSONSerialization.data(withJSONObject: meta).write(to: dir.appendingPathComponent("meta.json"))
            try JSONSerialization.data(withJSONObject: ["1": [0.1]]).write(to: dir.appendingPathComponent("speaker-embeddings.json"))
            let base = baseName ?? TranscriptFiles.baseName(sessionName: name, title: title ?? "") ?? "transcript"
            try writeTranscript(dir: dir, base: base, session: name, title: mdTitle ?? title, words: words,
                                speakers: speakers, selfSpeaker: selfSpeaker, summary: summary, attendees: attendees)
        }

        func writeTranscript(dir: URL, base: String, session: String, title: String?, words: [(String, Double, Double, Int)],
                             speakers: [String: String], selfSpeaker: Int?, summary: [String: String]?,
                             attendees: [String] = []) throws {
            var payload: [String: Any] = [
                "session": session, "title": title ?? NSNull(), "speakers": speakers,
                "selfSpeaker": selfSpeaker ?? NSNull(),
                "words": words.map { ["word": $0.0, "start": $0.1, "end": $0.2, "speaker": $0.3] }
            ]
            if let summary { payload["summary"] = summary }
            try JSONSerialization.data(withJSONObject: payload).write(to: dir.appendingPathComponent("\(base).json"))
            let tw = words.map { TranscriptionWord(word: $0.0, start: $0.1, end: $0.2, speaker: $0.3, confidence: nil) }
            var names: [Int: String] = [:]
            for (k, v) in speakers { names[Int(k)!] = v }
            let md = TranscriptMarkdown.render(title: title, sessionName: session, source: "meeting.wav", language: "de",
                                               text: "", words: tw, speakers: names, attendees: attendees)
            try md.write(to: dir.appendingPathComponent("\(base).md"), atomically: true, encoding: .utf8)
        }

        func emptySession(_ name: String, modified: Date) throws {
            let dir = meetings.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: dir.appendingPathComponent("meta.json"))
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: dir.path)
        }
    }

    // MARK: Liste

    @Test func listingOrderAndRefs() throws {
        let f = try Fixture()
        let ok = try f.library.meetings()
        #expect(ok.map(\.session) == ["2026-12-04_11-00_teams", "2026-12-02_09-30_teams", "2026-12-01_10-00_webex"])
        #expect(ok.map(\.ref) == [1, 2, 3])
        #expect(ok[0].title == "Retro")
        #expect(ok[0].transcript?.deletingLastPathComponent().lastPathComponent == "transcripts")
        #expect(ok[1].title == "Team Sync")
        #expect(ok[1].minutes == 2)  // 128 s → round(2.13)
        #expect(ok[2].me == "Mika")
        #expect(ok[2].speakers == ["Anna Beispiel", "Mika"])
        #expect(ok[2].attendees == ["Anna Beispiel", "Ben"])

        let all = try f.library.meetings(includeEmpty: true)
        let status = Dictionary(uniqueKeysWithValues: all.map { ($0.session, $0.status) })
        #expect(all.first?.session == "2026-12-04_11-00_teams")
        #expect(status["2026-12-03_08-00_webex"] == MeetingEntry.statusRunning)
        #expect(status["2026-12-02_14-00_zoom"] == MeetingEntry.statusMissing)
        #expect(status["2026-12-02_16-00_webex"] == MeetingEntry.statusEmpty)
        #expect(all.first { $0.session == "2026-12-02_16-00_webex" }?.ref == nil)
        #expect(!all.contains { $0.session == "notizen" })

        let filtered = MeetingLibrary.list(all, query: "anna", limit: 0)
        #expect(filtered.map(\.session) == ["2026-12-01_10-00_webex"])
        #expect(MeetingLibrary.list(ok, query: nil, limit: 2).count == 2)
    }

    @Test func missingRootIsAnError() {
        let lib = MeetingLibrary(sessionRoots: [URL(fileURLWithPath: "/nonexistent/tiro")], transcriptRoots: [])
        #expect(throws: CLIError(message: "Tiro-Ordner nicht gefunden: /nonexistent/tiro")) { try lib.meetings() }
    }

    // MARK: REF

    @Test func refResolution() throws {
        let f = try Fixture()
        let lib = f.library
        #expect(try lib.resolve(nil).meeting.ref == 1)
        #expect(try lib.resolve("2").meeting.session == "2026-12-02_09-30_teams")
        #expect(try lib.resolve("2026-12-02").meeting.session == "2026-12-02_09-30_teams")  // nur mit Transkript
        #expect(try lib.resolve("2026-12-01_10-00_webex").meeting.title == "Budget Planung")
        #expect(try lib.resolve("budget").meeting.ref == 3)
        #expect(try lib.resolve("Carla").meeting.ref == 2)  // Sprechername
        #expect(throws: CLIError(message: "Nur 3 Meetings mit Transkript vorhanden.")) { try lib.resolve("7") }
        #expect(throws: CLIError(message: "Kein Meeting passt zu 'xyz'. 'tiro list' zeigt alle.")) { try lib.resolve("xyz") }

        let (m, hint) = try lib.resolve("teams")
        #expect(m.ref == 1)
        #expect(hint?["andere"]?.arrayValue?.compactMap(\.stringValue) == ["2: 2026-12-02 09:30 Team Sync"])
    }

    // MARK: Suche

    @Test func search() throws {
        let f = try Fixture()
        let lib = f.library
        let hits = lib.search("haushalt", in: try lib.meetings(), limit: 0)
        #expect(hits.map(\.meeting.session) == ["2026-12-02_09-30_teams", "2026-12-01_10-00_webex"])
        #expect(hits[0].speaker == "Carla")
        #expect(hits[0].json["at"]?.stringValue == "02:05")
        #expect(hits[1].speaker == "Anna Beispiel" && !hits[1].isMe)
        #expect(hits[1].snippet == "Wir brauchen mehr Haushalt.")

        // Akzente egal, eigener Sprecher markiert.
        let me = lib.search("uberblick", in: try lib.meetings(), limit: 0)
        #expect(me.count == 1 && me[0].isMe && me[0].speaker == "Mika")

        #expect(lib.search("haushalt", in: try lib.meetings(), limit: 1).count == 1)
        #expect(lib.search("   ", in: try lib.meetings(), limit: 0).isEmpty)
    }

    @Test func snippetIsShortenedAtWordBoundaries() {
        let text = (1...60).map { "wort\($0)" }.joined(separator: " ")
        let r = text.range(of: "wort30")!
        let s = MeetingLibrary.snippet(text, around: r, context: 20)
        #expect(s.hasPrefix("…wort") && s.hasSuffix("…") && s.contains("wort30"))
        #expect(!s.dropFirst().hasPrefix("ort"))
    }

    // MARK: Zusammenfassung

    @Test func summary() throws {
        let f = try Fixture()
        let lib = f.library
        let s = try lib.summary(of: try lib.resolve("budget").meeting)
        #expect(s == MeetingAISummary(text: "Budget wird erhöht.", model: "test-model", createdAt: "2026-12-01T11:00:00Z"))

        let out = TiroCLI.execute(["summary", "2"], library: lib, version: "1.0")
        #expect(out.code == 3 && out.stdout.isEmpty)
        #expect(out.stderr.hasPrefix(#"{"error": "Für dieses Meeting gibt es keine KI-Zusammenfassung.""#))
    }

    // MARK: Befehle

    @Test func executeCommands() throws {
        let f = try Fixture()
        let lib = f.library
        let list = TiroCLI.execute(["list", "-n", "1"], library: lib, version: "1.0")
        #expect(list.code == 0)
        #expect(list.stdout == """
        [
         {
          "ref": 1,
          "date": "2026-12-04",
          "time": "11:00",
          "app": "teams",
          "title": "Retro",
          "speakers": [
           "Dora"
          ],
          "minutes": 3,
          "status": "ok"
         }
        ]

        """)

        let show = TiroCLI.execute(["show", "budget"], library: lib, version: "1.0")
        #expect(show.stdout.hasPrefix("<!-- tiro: Meeting 3 · 2026-12-01 10:00 · webex · ich = Mika · ca. 0 min -->\n# Budget Planung\n"))

        let path = TiroCLI.execute(["path", "Team", "Sync"], library: lib, version: "1.0")
        #expect(path.stdout.hasSuffix("2026-12-02_09-30_teams/transcript.md\n"))

        let search = TiroCLI.execute(["search", "Haushalt", "--in", "3"], library: lib, version: "1.0")
        #expect(search.stdout.contains(#""speaker": "Anna Beispiel""#))
        #expect(!search.stdout.contains("Carla"))

        #expect(TiroCLI.execute(["--version"], library: lib, version: "1.2.3").stdout == "Tiro 1.2.3\n")
        #expect(TiroCLI.execute(["help"], library: lib, version: "1").stdout.contains("tiro search"))
        #expect(TiroCLI.execute(["lsit"], library: lib, version: "1").code == 2)
        #expect(TiroCLI.execute(["list", "-n", "x"], library: lib, version: "1").code == 2)
        #expect(TiroCLI.execute(["list", "--bogus"], library: lib, version: "1").code == 2)
        #expect(TiroCLI.execute(["search"], library: lib, version: "1").code == 2)
    }

    @Test func dispatchOnlyForCommands() {
        let app = "/Applications/Tiro.app/Contents/MacOS/Tiro"
        #expect(!TiroCLI.handles([app]))
        #expect(!TiroCLI.handles([app, "-psn_0_12345"]))
        #expect(!TiroCLI.handles([app, "-NSDocumentRevisionsDebugMode", "YES"]))
        #expect(TiroCLI.handles([app, "list"]))
        #expect(TiroCLI.handles([app, "--version"]))
        #expect(TiroCLI.handles([app, "lsit"]))  // Tippfehler → Fehlermeldung statt zweiter App
        #expect(TiroCLI.handles(["/Users/x/.local/bin/tiro"]))
        #expect(TiroCLI.handles(["tiro", "-psn_0_1"]))
    }

    @Test func roots() {
        let home = URL(fileURLWithPath: "/Users/test")
        let standard = "/Users/test/Library/Application Support/Tiro/meetings"
        let plain = TiroCLI.roots(environment: [:], home: home) { _ in nil }
        #expect(plain.sessions.map(\.path) == [standard] && plain.transcripts.isEmpty)

        let custom = TiroCLI.roots(environment: [:], home: home) {
            ["recordingsPath": "/Volumes/A/rec", "transcriptsPath": "/Volumes/A/tx"][$0]
        }
        #expect(custom.sessions.map(\.path) == ["/Volumes/A/rec", standard])
        #expect(custom.transcripts.map(\.path) == ["/Volumes/A/tx"])

        let env = TiroCLI.roots(environment: ["TIRO_MEETINGS": "/tmp/a:/tmp/b"], home: home) { _ in "/ignored" }
        #expect(env.sessions.map(\.path) == ["/tmp/a", "/tmp/b"] && env.transcripts.isEmpty)
    }

    @Test func jsonLikePython() {
        let v = CLIJSON.object([("a", .int(1)), ("b", .array([])), ("c", .array([.string("ä\"\n"), .null])),
                                ("d", .object([])), ("e", .double(41.5)), ("f", .double(2))])
        #expect(v.render() == "{\n \"a\": 1,\n \"b\": [],\n \"c\": [\n  \"ä\\\"\\n\",\n  null\n ],\n \"d\": {},\n \"e\": 41.5,\n \"f\": 2.0\n}")
        #expect(v.render(indent: nil) == #"{"a": 1, "b": [], "c": ["ä\"\n", null], "d": {}, "e": 41.5, "f": 2.0}"#)
    }

    /// Markdown-Köpfe in beiden App-Sprachen (ältere Transkripte sind deutsch).
    @Test func readsGermanAndEnglishHeaders() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-header-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cases = [
            ("# Transkript 2026-12-01_10-00_webex\n\n_Session: x · Quelle: meeting.wav_\n_Sprecher: Anna, Sprecher 2_\n", "", ["Anna", "Sprecher 2"]),
            ("# Transcript 2026-12-01_10-00_webex\n\n_Session: x · Source: meeting.wav_\n_Speakers: Anna, Speaker 2_\n", "", ["Anna", "Speaker 2"]),
            ("# Transcript review\n\n_Speakers: Ben_\n", "Transcript review", ["Ben"])
        ]
        for (i, (text, heading, speakers)) in cases.enumerated() {
            let md = dir.appendingPathComponent("\(i).md")
            try text.write(to: md, atomically: true, encoding: .utf8)
            let header = MeetingLibrary.readHeader(md)
            #expect(header.heading == heading && header.speakers == speakers)
        }
    }
}
