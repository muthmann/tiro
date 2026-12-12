import Foundation

// Reine Logik der Kommandozeile (`tiro list|show|info|path|summary|search`): Meetings finden,
// REF auflösen, durchsuchen. Kein AppKit, keine Einstellungen – Wurzeln kommen von außen
// (`TiroCLI.roots`), damit die Tests mit temporären Ordnern laufen.
//
// Kompatibel zum früheren Python-CLI (`tiro.py`): gleiche Felder, Reihenfolge, REF-Regeln,
// Statuswerte und Fehlermeldungen, damit vorhandene Skills weiter funktionieren.

// MARK: - JSON mit fester Schlüsselreihenfolge

/// JSON-Wert mit geordneten Objekten. Ausgabe wie Pythons
/// `json.dumps(…, ensure_ascii=False, indent=1)` – byte-gleich zum alten CLI.
indirect enum CLIJSON: Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([CLIJSON])
    case object([(String, CLIJSON)])

    static func == (a: CLIJSON, b: CLIJSON) -> Bool { a.render(indent: nil) == b.render(indent: nil) }

    /// Wert eines Objekt-Schlüssels (für Tests und Filter).
    subscript(key: String) -> CLIJSON? {
        if case let .object(pairs) = self { return pairs.first { $0.0 == key }?.1 }
        return nil
    }

    var stringValue: String? { if case let .string(s) = self { return s }; return nil }
    var intValue: Int? { if case let .int(i) = self { return i }; return nil }
    var arrayValue: [CLIJSON]? { if case let .array(a) = self { return a }; return nil }

    /// `indent: nil` = kompakt in einer Zeile (`{"a": 1, "b": 2}` wie Python ohne indent).
    func render(indent: Int? = 1) -> String {
        var out = ""
        write(to: &out, indent: indent, level: 0)
        return out
    }

    private func write(to out: inout String, indent: Int?, level: Int) {
        switch self {
        case let .string(s): Self.escape(s, into: &out)
        case let .int(i): out += String(i)
        case let .double(d):
            if d.isFinite, d == d.rounded(), abs(d) < 1e15 { out += String(format: "%.1f", d) } else { out += "\(d)" }
        case let .bool(b): out += b ? "true" : "false"
        case .null: out += "null"
        case let .array(items):
            guard !items.isEmpty else { out += "[]"; return }
            out += "["
            for (i, item) in items.enumerated() {
                if i > 0 { out += indent == nil ? ", " : "," }
                Self.newline(&out, indent, level + 1)
                item.write(to: &out, indent: indent, level: level + 1)
            }
            Self.newline(&out, indent, level)
            out += "]"
        case let .object(pairs):
            guard !pairs.isEmpty else { out += "{}"; return }
            out += "{"
            for (i, (key, value)) in pairs.enumerated() {
                if i > 0 { out += indent == nil ? ", " : "," }
                Self.newline(&out, indent, level + 1)
                Self.escape(key, into: &out)
                out += ": "
                value.write(to: &out, indent: indent, level: level + 1)
            }
            Self.newline(&out, indent, level)
            out += "}"
        }
    }

    private static func newline(_ out: inout String, _ indent: Int?, _ level: Int) {
        guard let indent else { return }
        out += "\n" + String(repeating: " ", count: indent * level)
    }

    private static func escape(_ s: String, into out: inout String) {
        out += "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }
}

// MARK: - Fehler

/// Fehler der Kommandozeile → `{"error": …}` auf stderr, Exit-Code ≠ 0.
struct CLIError: Error, Equatable {
    let message: String
    var extra: [(String, CLIJSON)] = []
    var exitCode: Int32 = 1

    static func == (a: CLIError, b: CLIError) -> Bool { a.json == b.json && a.exitCode == b.exitCode }

    var json: CLIJSON { .object([("error", .string(message))] + extra) }
}

// MARK: - Meeting

/// Ein Meeting (Session-Ordner bzw. Transkript im eigenen Transkript-Ordner).
struct MeetingEntry: Equatable {
    /// 1 = neuestes Meeting mit Transkript; nil für Meetings ohne (fertiges) Transkript.
    var ref: Int?
    let session: String
    let date: String
    let time: String
    let app: String
    var title: String
    var status: String
    /// Markdown-Transkript.
    let transcript: URL?
    /// JSON-Transkript (Wörter, Sprecher, selfSpeaker, ggf. summary).
    let json: URL?
    let folder: URL
    var chars: Int?
    /// nil = kein Transkript gelesen.
    var speakers: [String]?
    /// Name des eigenen Sprechers („ich“); nur gesetzt, wenn ein Transkript gelesen wurde.
    var me: String?
    var minutes: Int?
    var attendees: [String]?

    static let statusOK = "ok"
    static let statusRunning = "läuft/wird transkribiert"
    static let statusMissing = "kein Transkript"
    static let statusEmpty = "leer"

    var isOK: Bool { status == Self.statusOK }

    /// Alle Felder (`tiro info`), Reihenfolge wie im Python-CLI.
    var infoJSON: CLIJSON {
        var pairs: [(String, CLIJSON)] = [
            ("ref", ref.map(CLIJSON.int) ?? .null),
            ("session", .string(session)),
            ("date", .string(date)),
            ("time", .string(time)),
            ("app", .string(app)),
            ("title", .string(title)),
            ("status", .string(status)),
            ("transcript", transcript.map { .string($0.path) } ?? .null),
            ("folder", .string(folder.path))
        ]
        guard transcript != nil else { return .object(pairs) }
        if let chars { pairs.append(("chars", .int(chars))) }
        pairs.append(("speakers", .array((speakers ?? []).map(CLIJSON.string))))
        pairs.append(("me", me.map(CLIJSON.string) ?? .null))
        if let minutes { pairs.append(("minutes", .int(minutes))) }
        if let attendees, !attendees.isEmpty { pairs.append(("attendees", .array(attendees.map(CLIJSON.string)))) }
        return .object(pairs)
    }

    /// Kurzform (`tiro list`): nur gesetzte Felder.
    var listJSON: CLIJSON {
        var pairs: [(String, CLIJSON)] = []
        if let ref { pairs.append(("ref", .int(ref))) }
        pairs.append(("date", .string(date)))
        pairs.append(("time", .string(time)))
        pairs.append(("app", .string(app)))
        pairs.append(("title", .string(title)))
        if let speakers { pairs.append(("speakers", .array(speakers.map(CLIJSON.string)))) }
        if let minutes { pairs.append(("minutes", .int(minutes))) }
        pairs.append(("status", .string(status)))
        return .object(pairs)
    }

    /// Kopfzeile von `tiro show` (wie im Python-CLI; `ich = …` ist der Nutzer).
    var showHeader: String {
        var head = "<!-- tiro: Meeting \(ref.map(String.init) ?? "None") · \(date) \(time) · \(app)"
        if let me { head += " · ich = \(me)" }
        if let minutes { head += " · ca. \(minutes) min" }
        return head + " -->"
    }

    /// Passt der Text (klein geschrieben) auf Titel, Session oder einen Sprecher?
    func matches(_ lowercasedQuery: String) -> Bool {
        title.lowercased().contains(lowercasedQuery)
            || session.lowercased().contains(lowercasedQuery)
            || (speakers ?? []).contains { $0.lowercased().contains(lowercasedQuery) }
    }
}

/// KI-Zusammenfassung im Transkript-JSON (`"summary": {"text", "model", "createdAt"}`).
struct MeetingAISummary: Equatable {
    let text: String
    let model: String?
    let createdAt: String?
}

/// Treffer der Volltextsuche.
struct MeetingSearchHit: Equatable {
    let meeting: MeetingEntry
    /// Sekunden ab Aufnahmebeginn (Start des Sprechblocks).
    let seconds: Double
    let speaker: String
    let isMe: Bool
    let snippet: String

    var json: CLIJSON {
        .object([
            ("ref", meeting.ref.map(CLIJSON.int) ?? .null),
            ("session", .string(meeting.session)),
            ("date", .string(meeting.date)),
            ("title", .string(meeting.title)),
            ("at", .string(TranscriptMarkdown.mmss(seconds))),
            ("seconds", .double((seconds * 100).rounded() / 100)),
            ("speaker", .string(speaker)),
            ("me", .bool(isMe)),
            ("snippet", .string(snippet))
        ])
    }
}

// MARK: - Bibliothek

/// Liest Meetings aus den Session-Wurzeln (Ordner `YYYY-MM-DD_HH-MM_app`) und aus eigenen
/// Transkript-Ordnern (`<YYYY-MM-DD_HH-MM>_<Titel>.md/.json`, s. `SessionPaths`). Nur lesen.
struct MeetingLibrary {
    let sessionRoots: [URL]
    let transcriptRoots: [URL]
    var now: Date = Date()

    private static let sessionRegex = #/^(\d{4}-\d{2}-\d{2})_(\d{2})-(\d{2})_(.+)$/#
    private static let datePrefix = #/^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}/#
    private static let dateOnly = #/^\d{4}-\d{2}-\d{2}$/#
    /// Tiro-Hilfsdateien – JSON, aber keine Transkripte (wie `TranscriptIndex`).
    private static let helperJSON: Set<String> = ["meta.json", "metadata.json", "speaker-embeddings.json"]
    /// Ohne Transkript gilt eine Session so lange als „läuft/wird transkribiert“.
    static let runningWindow: TimeInterval = 3 * 3600

    /// Alle Meetings, neuestes zuerst. Nummern nur für Meetings mit Transkript, damit „2“ immer
    /// dasselbe meint. `includeEmpty`: auch laufende/fehlgeschlagene/leere.
    func meetings(includeEmpty: Bool = false) throws -> [MeetingEntry] {
        let fm = FileManager.default
        let existing = (sessionRoots + transcriptRoots).filter { isDirectory($0) }
        guard !existing.isEmpty else {
            throw CLIError(message: "Tiro-Ordner nicht gefunden: \((sessionRoots.first ?? transcriptRoots.first)?.path ?? "–")")
        }
        let external = externalTranscripts()
        var seen = Set<String>()
        var items: [MeetingEntry] = []
        for root in uniqued(sessionRoots) {
            let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for dir in dirs where isDirectory(dir) && seen.insert(dir.lastPathComponent).inserted {
                if let entry = load(sessionDir: dir, external: external[dir.lastPathComponent]) { items.append(entry) }
            }
        }
        // Transkripte im eigenen Ordner, deren Session-Ordner fehlt (gelöscht, anderer Rechner).
        for (session, files) in external where !seen.contains(session) {
            if let entry = load(orphan: session, files: files) { items.append(entry) }
        }
        items.sort { $0.session > $1.session }
        var n = 0
        for i in items.indices where items[i].isOK {
            n += 1
            items[i].ref = n
        }
        return includeEmpty ? items : items.filter(\.isOK)
    }

    /// REF → Meeting. nil/leer = neuestes. Mehrere Text-Treffer → neuestes, die anderen als
    /// Hinweis (für stderr).
    func resolve(_ ref: String?) throws -> (meeting: MeetingEntry, hint: CLIJSON?) {
        try Self.resolve(ref, in: meetings())
    }

    static func resolve(_ ref: String?, in items: [MeetingEntry]) throws -> (meeting: MeetingEntry, hint: CLIJSON?) {
        guard let first = items.first else { throw CLIError(message: "Keine Meetings mit Transkript gefunden.") }
        let r = (ref ?? "").trimmingCharacters(in: .whitespaces)
        guard !r.isEmpty else { return (first, nil) }
        if r.allSatisfy(\.isASCIIDigit), let n = Int(r), n < 1000 {
            guard n >= 1, n <= items.count else {
                throw CLIError(message: "Nur \(items.count) Meetings mit Transkript vorhanden.")
            }
            return (items[n - 1], nil)
        }
        if let exact = items.first(where: { $0.session == r }) { return (exact, nil) }
        let hits: [MeetingEntry]
        if r.wholeMatch(of: dateOnly) != nil {
            hits = items.filter { $0.date == r }
        } else {
            let q = r.lowercased()
            hits = items.filter { $0.matches(q) }
        }
        guard let best = hits.first else {
            throw CLIError(message: "Kein Meeting passt zu '\(r)'. 'tiro list' zeigt alle.")
        }
        guard hits.count > 1 else { return (best, nil) }
        let others = hits.dropFirst().prefix(5).map {
            CLIJSON.string("\($0.ref.map(String.init) ?? "None"): \($0.date) \($0.time) \($0.title)")
        }
        return (best, .object([("hinweis", .string("mehrere Treffer, neuestes gewählt")), ("andere", .array(Array(others)))]))
    }

    /// `tiro list`: Filter wie im Python-CLI, `limit` 0 = alle.
    static func list(_ items: [MeetingEntry], query: String?, limit: Int) -> [MeetingEntry] {
        var result = items
        if let q = query?.lowercased(), !q.isEmpty { result = result.filter { $0.matches(q) } }
        if limit > 0 { result = Array(result.prefix(limit)) }
        return result
    }

    // MARK: Zusammenfassung

    func summary(of meeting: MeetingEntry) throws -> MeetingAISummary {
        let missing = CLIError(
            message: "Für dieses Meeting gibt es keine KI-Zusammenfassung.",
            extra: [("session", .string(meeting.session)), ("ref", meeting.ref.map(CLIJSON.int) ?? .null),
                    ("hint", .string("Transkript lesen: tiro show \(meeting.ref.map(String.init) ?? meeting.session)"))],
            exitCode: 3)
        guard let json = meeting.json, let obj = Self.readJSON(json),
              let s = obj["summary"] as? [String: Any],
              let text = (s["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
        else { throw missing }
        return MeetingAISummary(text: text, model: (s["model"] as? String)?.nilIfEmpty,
                                createdAt: (s["createdAt"] as? String)?.nilIfEmpty)
    }

    // MARK: Volltextsuche

    /// Sucht `query` (Groß-/Kleinschreibung und Akzente egal) in den Sprechblöcken der
    /// Transkripte, neueste Meetings zuerst. `limit` 0 = alle Treffer.
    func search(_ query: String, in meetings: [MeetingEntry], limit: Int) -> [MeetingSearchHit] {
        let needle = query.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !needle.isEmpty else { return [] }
        var hits: [MeetingSearchHit] = []
        for m in meetings {
            guard let json = m.json, let obj = Self.readJSON(json),
                  let raw = obj["words"] as? [[String: Any]] else { continue }
            let words = raw.map { w in
                TranscriptionWord(word: w["word"] as? String ?? "",
                                  start: (w["start"] as? NSNumber)?.doubleValue ?? 0,
                                  end: (w["end"] as? NSNumber)?.doubleValue ?? 0,
                                  speaker: (w["speaker"] as? NSNumber)?.intValue ?? 1, confidence: nil)
            }
            var names: [Int: String] = [:]
            for (k, v) in obj["speakers"] as? [String: String] ?? [:] { if let i = Int(k) { names[i] = v } }
            let selfSpeaker = (obj["selfSpeaker"] as? NSNumber)?.intValue
            for seg in TranscriptSegment.make(from: words) {
                var searchRange = seg.text.startIndex..<seg.text.endIndex
                while let r = seg.text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange) {
                    hits.append(MeetingSearchHit(meeting: m, seconds: seg.start,
                                                 speaker: TranscriptMarkdown.speakerLabel(seg.speaker, names, localized: false),
                                                 isMe: seg.speaker == selfSpeaker,
                                                 snippet: Self.snippet(seg.text, around: r)))
                    if limit > 0 && hits.count >= limit { return hits }
                    searchRange = r.upperBound..<seg.text.endIndex
                }
            }
        }
        return hits
    }

    /// Ausschnitt um den Treffer (≈ 70 Zeichen davor und danach, an Wortgrenzen).
    static func snippet(_ text: String, around r: Range<String.Index>, context: Int = 70) -> String {
        var start = text.index(r.lowerBound, offsetBy: -context, limitedBy: text.startIndex) ?? text.startIndex
        var end = text.index(r.upperBound, offsetBy: context, limitedBy: text.endIndex) ?? text.endIndex
        if start > text.startIndex, let space = text[start..<r.lowerBound].firstIndex(of: " ") {
            start = text.index(after: space)
        }
        if end < text.endIndex, let space = text[r.upperBound..<end].lastIndex(of: " ") { end = space }
        return (start > text.startIndex ? "…" : "") + text[start..<end] + (end < text.endIndex ? "…" : "")
    }

    // MARK: Laden

    private struct TranscriptPair { let md: URL?; let json: URL? }

    /// Session-Ordner → Meeting (Logik wie `load` im Python-CLI). `external`: Transkript im
    /// eigenen Transkript-Ordner, falls im Session-Ordner keins liegt.
    private func load(sessionDir dir: URL, external: TranscriptPair?) -> MeetingEntry? {
        guard let m = dir.lastPathComponent.wholeMatch(of: Self.sessionRegex) else { return nil }
        let meta = Self.readJSON(dir.appendingPathComponent("meta.json")) ?? [:]
        var files = transcriptFiles(in: dir)
        if files.md == nil, let external { files = external }
        return build(session: dir.lastPathComponent, date: String(m.1), time: "\(m.2):\(m.3)", folderApp: String(m.4),
                     folder: dir, meta: meta, files: files, folderModified: modified(dir))
    }

    private func load(orphan session: String, files: TranscriptPair) -> MeetingEntry? {
        let name = session.wholeMatch(of: Self.sessionRegex)
        let base = (files.md ?? files.json)?.deletingPathExtension().lastPathComponent ?? session
        guard let prefix = (name != nil ? session : base).prefixMatch(of: Self.datePrefix) else { return nil }
        let p = String(prefix.output)  // YYYY-MM-DD_HH-MM
        let date = String(p.prefix(10))
        let time = String(p.suffix(5)).replacingOccurrences(of: "-", with: ":")
        let folder = (files.md ?? files.json)!.deletingLastPathComponent()
        return build(session: session, date: date, time: time, folderApp: name.map { String($0.4) } ?? "",
                     folder: folder, meta: [:], files: files, folderModified: nil)
    }

    private func build(session: String, date: String, time: String, folderApp: String, folder: URL,
                       meta: [String: Any], files: TranscriptPair, folderModified: Date?) -> MeetingEntry? {
        var entry = MeetingEntry(
            ref: nil, session: session, date: date, time: time,
            app: (meta["app"] as? String)?.nilIfEmpty ?? folderApp,
            title: (meta["title"] as? String)?.nilIfEmpty ?? (meta["calendarEvent"] as? String)?.nilIfEmpty ?? "",
            status: MeetingEntry.statusOK, transcript: files.md, json: files.md == nil ? nil : files.json,
            folder: folder)
        guard let md = files.md else {
            let recent = folderModified.map { now.timeIntervalSince($0) < Self.runningWindow } ?? false
            entry.status = recent ? MeetingEntry.statusRunning : MeetingEntry.statusMissing
            return entry
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: md.path)[.size] as? NSNumber)?.intValue ?? 0
        entry.chars = size
        if size < 400, let text = try? String(contentsOf: md, encoding: .utf8),
           Self.noWordsMarkers.contains(where: { text.contains($0) }) {
            entry.status = MeetingEntry.statusEmpty
        }
        var (heading, speakers) = Self.readHeader(md)
        if entry.title.isEmpty {
            let stem = md.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: session, with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: " _-"))
            entry.title = heading.nilIfEmpty ?? (stem == "transcript" ? "" : stem)
        }
        if let json = files.json, let obj = Self.readJSON(json) {
            let names = obj["speakers"] as? [String: String] ?? [:]
            if !names.isEmpty && speakers.isEmpty {
                speakers = names.sorted { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }.map(\.value)
            }
            if let me = obj["selfSpeaker"] as? NSNumber { entry.me = names[me.stringValue] }
            if let words = obj["words"] as? [[String: Any]], let last = words.last {
                let end = (last["end"] as? NSNumber)?.doubleValue ?? 0
                // Python `round()`: kaufmännisch zur geraden Zahl.
                entry.minutes = Int((end / 60).rounded(.toNearestOrEven))
            }
        }
        var unique: [String] = []
        for s in speakers where !unique.contains(s) { unique.append(s) }
        entry.speakers = unique
        if let attendees = meta["attendees"] as? [String], !attendees.isEmpty { entry.attendees = attendees }
        return entry
    }

    /// Erstes Markdown + erstes Transkript-JSON (sortiert). Gibt es ein JSON mit gleichem
    /// Namen wie das Markdown, gewinnt es.
    private func transcriptFiles(in dir: URL) -> TranscriptPair {
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let md = files.first { $0.pathExtension == "md" }
        let jsons = files.filter { $0.pathExtension == "json" && !Self.helperJSON.contains($0.lastPathComponent.lowercased()) }
        let sibling = md.map { $0.deletingPathExtension().appendingPathExtension("json") }
        let json = jsons.first { $0.lastPathComponent == sibling?.lastPathComponent } ?? jsons.first
        return TranscriptPair(md: md, json: json)
    }

    /// Transkripte direkt in den eigenen Transkript-Ordnern: Session (aus dem JSON) → Dateien.
    private func externalTranscripts() -> [String: TranscriptPair] {
        var result: [String: TranscriptPair] = [:]
        for root in uniqued(transcriptRoots) {
            let files = ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.prefixMatch(of: Self.datePrefix) != nil }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for json in files where json.pathExtension == "json" {
                let md = json.deletingPathExtension().appendingPathExtension("md")
                guard FileManager.default.fileExists(atPath: md.path) else { continue }
                let session = (Self.readJSON(json)?["session"] as? String)?.nilIfEmpty
                    ?? json.deletingPathExtension().lastPathComponent
                if result[session] == nil { result[session] = TranscriptPair(md: md, json: json) }
            }
        }
        return result
    }

    // Das Markdown entsteht in der App-Sprache (s. `TranscriptMarkdown.render`) – gelesen
    // werden deutsche und englische Dateien.
    private static let speakersPrefixes = ["_Sprecher:", "_Speakers:"]
    private static let defaultHeading = #/^(Transkript|Transcript) \d{4}-\d{2}-\d{2}_/#
    private static let noWordsMarkers = ["Keine Wörter erkannt", "No words recognized"]

    /// Überschrift und `_Sprecher: A, B_` (bzw. `_Speakers: …_`) aus den ersten 8 Zeilen des Markdowns.
    static func readHeader(_ md: URL) -> (heading: String, speakers: [String]) {
        guard let handle = try? FileHandle(forReadingFrom: md) else { return ("", []) }
        defer { try? handle.close() }
        let head = String(decoding: (try? handle.read(upToCount: 16_384)) ?? Data(), as: UTF8.self)
        var heading = ""
        var speakers: [String] = []
        for line in head.split(separator: "\n", omittingEmptySubsequences: false).prefix(8) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("# ") && heading.isEmpty { heading = String(l.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            if let prefix = speakersPrefixes.first(where: { l.hasPrefix($0) }), l.hasSuffix("_"), l.count > prefix.count + 1 {
                speakers = l.dropFirst(prefix.count).dropLast().split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
        }
        if heading.prefixMatch(of: defaultHeading) != nil { heading = "" }
        return (heading, speakers)
    }

    static func readJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func isDirectory(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
    }

    private func modified(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private func uniqued(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
