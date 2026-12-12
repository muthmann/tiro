import Foundation

// KI-Titel und -Zusammenfassung: Prompts, Transkript-Format, Aufteilen langer Transkripte.
//
// Lange Transkripte (Map-Reduce): Passt der Prompt nicht ins eingestellte Kontextfenster
// (geschätzt mit großzügigen 3 Zeichen pro Token, abzüglich Platz für die Antwort), wird das
// Transkript an Sprecherblöcken in gleich große Teile geschnitten; jeder Teil wird zu Notizen
// verdichtet, die Notizen gehen dann in den normalen Zusammenfassungs-Prompt. So wird nie etwas
// stillschweigend abgeschnitten – auch nicht bei kleinen lokalen Modellen.

// MARK: - Gespeicherte Zusammenfassung

/// `"summary": {"text": "<markdown>", "model": "<dienst/modell>", "createdAt": "<ISO8601>"}` im
/// Transkript-JSON – genau diese Schlüssel (ein externes CLI liest sie).
struct AISummary: Equatable {
    var text: String
    var model: String
    var createdAt: Date

    private static func formatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }

    var payload: [String: Any] {
        ["text": text, "model": model, "createdAt": Self.formatter().string(from: createdAt)]
    }

    init(text: String, model: String, createdAt: Date) {
        self.text = text
        self.model = model
        self.createdAt = createdAt
    }

    init?(payload: Any?) {
        guard let obj = payload as? [String: Any], let text = obj["text"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.text = text
        self.model = obj["model"] as? String ?? ""
        self.createdAt = (obj["createdAt"] as? String).flatMap { Self.formatter().date(from: $0) } ?? .distantPast
    }
}

// MARK: - Eingabe

/// Alles, was die Prompts brauchen – auf dem Haupt-Thread aus dem Dokument kopiert.
struct AITranscriptInput: Equatable {
    var title: String
    var date: String
    var duration: String
    var participants: [String]
    var myName: String
    /// "[mm:ss] Name: Text" pro Sprecherblock.
    var lines: [String]

    var transcript: String { lines.joined(separator: "\n") }

    static func make(doc: TranscriptDocument, myName: String) -> AITranscriptInput {
        make(sessionName: doc.sessionName, title: doc.title, segments: doc.segments, speakerIDs: doc.speakerIDs,
             names: doc.speakers, selfSpeaker: doc.selfSpeaker, duration: doc.duration, myName: myName)
    }

    static func make(sessionName: String, title: String, segments: [TranscriptSegment], speakerIDs: [Int],
                     names: [Int: String], selfSpeaker: Int?, duration: Double, myName: String) -> AITranscriptInput {
        let me = myName.trimmingCharacters(in: .whitespaces)
        let participants = speakerIDs.map { sp -> String in
            let name = TranscriptMarkdown.speakerLabel(sp, names)
            let isMe = sp == selfSpeaker && names[sp] == nil || (!me.isEmpty && name.caseInsensitiveCompare(me) == .orderedSame)
            return isMe ? "\(name) \(AIPrompts.meMarker)" : name
        }
        let lines = segments.map { "[\(TranscriptMarkdown.mmss($0.start))] \(TranscriptMarkdown.speakerLabel($0.speaker, names)): \($0.text)" }
        return AITranscriptInput(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                 date: sessionDate(sessionName), duration: TranscriptMarkdown.mmss(duration),
                                 participants: participants, myName: me, lines: lines)
    }

    /// "2026-12-11_14-00_teams" → "2026-12-11 14:00" (sprachneutral – das Modell schreibt in
    /// der Sprache des Transkripts).
    static func sessionDate(_ sessionName: String) -> String {
        guard sessionName.prefix(16).wholeMatch(of: #/\d{4}-\d{2}-\d{2}_\d{2}-\d{2}/#) != nil else { return sessionName }
        let s = String(sessionName.prefix(16))
        return "\(s.prefix(10)) \(s.suffix(5).replacingOccurrences(of: "-", with: ":"))"
    }

    /// Werte der Platzhalter (ohne {transcript}). Englisch wie die Prompts – die Antwort
    /// kommt in der Sprache des Transkripts.
    var placeholderValues: [String: String] {
        ["title": title.isEmpty ? "(untitled)" : title,
         "date": date,
         "duration": duration,
         "participants": participants.isEmpty ? "unknown" : participants.joined(separator: ", "),
         "myName": myName.isEmpty ? "me" : myName]
    }
}

// MARK: - Prompts

// Die Prompts sind englisch (unabhängig von der App-Sprache); das Modell antwortet in der
// Sprache des Transkripts – auch die Abschnittsüberschriften. Eigene Prompts aus den
// Einstellungen bleiben unverändert.
enum AIPrompts {
    /// Markierung des eigenen Sprechers in {participants}.
    static let meMarker = "(me)"

    static let system = "You write factual notes on meetings based on an automatically generated transcript (it may contain recognition errors). Reply only with the requested content, without an introduction."

    static let defaultTitle = """
    Suggest a short, fitting title for this meeting: at most 6 words, in the language of the transcript, no date, no quotation marks. Reply only with the title.

    Participants: {participants}

    Transcript:
    {transcript}
    """

    static let defaultSummary = """
    Summarize the following meeting as Markdown with exactly these three sections. Write everything in the language of the transcript, including the section headings (for a German transcript: "Zusammenfassung", "Entscheidungen", "Aufgaben").

    ### Summary
    3–6 sentences: what it was about and what came out of it.

    ### Decisions
    Bullet points; "None" if nothing was decided.

    ### Action items
    Checklist "- [ ] Task – Person (deadline)". Person and deadline only if they emerge from the conversation. Mark tasks of {myName} (that's me) with "(me)" after the name, translated into the language of the transcript.

    Don't make up anything that isn't in the transcript. Keep the labels of unnamed speakers (such as "Speaker 3") as they appear in the transcript.

    Meeting: {title}
    Date: {date} · Duration: {duration}
    Participants: {participants}

    Transcript:
    {transcript}
    """

    /// Map-Schritt für lange Transkripte (nicht editierbar).
    static let part = """
    This is part {part} of {parts} of a meeting transcript. Take notes as bullet points in the language of the transcript: topics discussed, decisions, action items (with person and deadline, if mentioned), important numbers and open questions. Keep names and timestamps [mm:ss]. Only the notes.

    Participants: {participants}

    Transcript, part {part}/{parts}:
    {transcript}
    """

    /// Notizen weiter verdichten, wenn sie zusammen noch zu lang sind.
    static let combine = """
    Condense these notes from several parts of a meeting into a shorter bullet list. Keep all decisions and action items (with person and deadline) and the names. Only the notes.

    {transcript}
    """

    /// Dokumentation der Platzhalter (Einstellungen).
    static var placeholderHelp: String {
        String(localized: "{transcript} transcript as “[mm:ss] Name: Text” · {title} meeting name · {date} date and time · {duration} duration · {participants} speakers (your own marked “(me)”) · {myName} my name")
    }

    /// Platzhalter in einem Durchgang ersetzen – Text aus dem Transkript wird nicht erneut
    /// ausgewertet. Unbekannte `{…}` bleiben stehen.
    static func fill(_ template: String, _ values: [String: String]) -> String {
        var out = ""
        out.reserveCapacity(template.count + (values["transcript"]?.count ?? 0))
        var rest = template[...]
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            let afterOpen = rest.index(after: open)
            if let close = rest[afterOpen...].firstIndex(of: "}"),
               let value = values[String(rest[afterOpen..<close])] {
                out += value
                rest = rest[rest.index(after: close)...]
            } else {
                out += "{"
                rest = rest[afterOpen...]
            }
        }
        out += rest
        return out
    }

    /// Ohne {transcript} im eigenen Prompt würde das Modell nichts sehen → anhängen.
    static func ensureTranscript(_ template: String) -> String {
        template.contains("{transcript}") ? template : template + "\n\nTranscript:\n{transcript}"
    }
}

// MARK: - Tokens & Aufteilen

enum AITokens {
    /// Großzügige Schätzung (3 Zeichen pro Token) – lieber einmal zu oft teilen als kürzen.
    static func estimate(_ text: String) -> Int { (text.count + 2) / 3 }

    /// Platz für den Prompt: 90 % des Kontexts abzüglich der Antwort.
    static func promptBudget(context: Int, reserve: Int) -> Int {
        max(500, Int(Double(context) * 0.9) - reserve)
    }

    /// Hat der Server den Prompt gekürzt? Selbst sparsame Tokenizer brauchen für deutschen
    /// und englischen Text mehr als ein Token pro 6 Zeichen.
    static func looksTruncated(promptCharacters: Int, reportedTokens: Int?) -> Bool {
        guard let n = reportedTokens, promptCharacters > 6000 else { return false }
        return n < promptCharacters / 6
    }
}

enum AIChunker {
    /// Zeilen in möglichst gleich große Teile mit höchstens `maxTokens` (geschätzt) schneiden;
    /// Schnitte nur zwischen Zeilen, überlange Zeilen werden geteilt.
    static func split(lines: [String], maxTokens: Int) -> [[String]] {
        let limit = max(50, maxTokens)
        var pieces: [String] = []
        for line in lines {
            if AITokens.estimate(line) <= limit {
                pieces.append(line)
            } else {
                var rest = Substring(line)
                let chars = limit * 3 - 2
                while !rest.isEmpty {
                    pieces.append(String(rest.prefix(chars)))
                    rest = rest.dropFirst(chars)
                }
            }
        }
        let cost = pieces.map { AITokens.estimate($0) + 1 }
        let total = cost.reduce(0, +)
        guard total > limit else { return pieces.isEmpty ? [] : [pieces] }
        let count = Int((Double(total) / Double(limit)).rounded(.up))
        let target = Double(total) / Double(count)
        var parts: [[String]] = []
        var current: [String] = []
        var size = 0
        for (piece, c) in zip(pieces, cost) {
            // Neuer Teil, wenn das Limit überschritten würde oder das Soll erreicht ist.
            if !current.isEmpty && (size + c > limit || (Double(size) >= target && parts.count < count - 1)) {
                parts.append(current)
                current = []
                size = 0
            }
            current.append(piece)
            size += c
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }
}

// MARK: - Ablauf

/// Titel und Zusammenfassung erzeugen. `complete` ist der Modellaufruf (im Test ersetzbar).
struct AISummarizer {
    var contextTokens: Int
    var complete: (LLMRequest) async throws -> LLMReply
    /// Fortschritt („Teil 2/5“), auf beliebigem Thread.
    var onProgress: ((String) -> Void)?

    static let summaryReserve = 4096
    static let titleReserve = 512
    static let notesReserve = 1500

    // MARK: Titel

    /// Titelvorschlag; bei langen Transkripten aus dem Anfang (passend zum Kontext).
    func title(_ input: AITranscriptInput, template: String) async throws -> String {
        let tmpl = AIPrompts.ensureTranscript(template)
        let overhead = AITokens.estimate(AIPrompts.system + AIPrompts.fill(tmpl, values(input, transcript: "")))
        let budget = AITokens.promptBudget(context: contextTokens, reserve: Self.titleReserve) - overhead
        var head: [String] = []
        var used = 0
        for line in input.lines {
            let c = AITokens.estimate(line) + 1
            if used + c > budget { break }
            head.append(line)
            used += c
        }
        if head.isEmpty, let first = input.lines.first { head = [String(first.prefix(max(100, budget * 3)))] }
        let prompt = AIPrompts.fill(tmpl, values(input, transcript: head.joined(separator: "\n")))
        let reply = try await complete(LLMRequest(system: AIPrompts.system, user: prompt, maxOutputTokens: 256))
        guard let title = AITextCleanup.title(from: reply.text) else { throw LLMError.emptyReply }
        return title
    }

    // MARK: Zusammenfassung

    func summary(_ input: AITranscriptInput, template: String) async throws -> String {
        let tmpl = AIPrompts.ensureTranscript(template)
        let full = AIPrompts.fill(tmpl, values(input, transcript: input.transcript))
        let budget = AITokens.promptBudget(context: contextTokens, reserve: Self.summaryReserve)
        if AITokens.estimate(AIPrompts.system + full) <= budget {
            do {
                return try await finalCall(full)
            } catch let LLMError.contextTruncated(n) {
                // Server hat weniger Kontext als eingestellt – mit dem gemeldeten Wert in Teilen.
                Log.warning(.ai, "Prompt gekürzt (\(n) Tokens) – Kontext kleiner als eingestellt (\(contextTokens)), fasse in Teilen zusammen")
                var smaller = self
                smaller.contextTokens = max(2048, n)
                return try await smaller.mapReduce(input, template: tmpl)
            }
        }
        return try await mapReduce(input, template: tmpl)
    }

    /// Teile → Notizen → (ggf. weiter verdichten) → Zusammenfassung.
    func mapReduce(_ input: AITranscriptInput, template: String) async throws -> String {
        let parts = plan(input)
        Log.info(.ai, "Transkript zu lang für \(contextTokens) Tokens Kontext – fasse in \(parts.count) Teilen zusammen")
        var notes: [String] = []
        for (i, part) in parts.enumerated() {
            onProgress?(String(localized: "part \(i + 1)/\(parts.count)"))
            var v = values(input, transcript: part.joined(separator: "\n"))
            v["part"] = String(i + 1)
            v["parts"] = String(parts.count)
            let prompt = AIPrompts.fill(AIPrompts.part, v)
            notes.append(try await call(prompt, reserve: Self.notesReserve))
        }
        let finalOverhead = AITokens.estimate(AIPrompts.system + AIPrompts.fill(template, values(input, transcript: ""))) + 30
        let available = AITokens.promptBudget(context: contextTokens, reserve: Self.summaryReserve) - finalOverhead
        var round = 0
        while AITokens.estimate(notes.joined(separator: "\n\n")) > available && notes.count > 1 && round < 3 {
            round += 1
            let combineBudget = AITokens.promptBudget(context: contextTokens, reserve: Self.notesReserve)
                - AITokens.estimate(AIPrompts.system + AIPrompts.combine)
            let groups = AIChunker.split(lines: notes, maxTokens: combineBudget)
            guard groups.count < notes.count else { break }
            onProgress?(String(localized: "condensing notes"))
            var merged: [String] = []
            for g in groups {
                merged.append(try await call(AIPrompts.fill(AIPrompts.combine, ["transcript": g.joined(separator: "\n\n")]),
                                             reserve: Self.notesReserve))
            }
            notes = merged
        }
        onProgress?(String(localized: "final summary"))
        let header = "(The transcript was too long for one pass – here are notes from \(parts.count) parts in chronological order.)\n\n"
        let prompt = AIPrompts.fill(template, values(input, transcript: header + notes.joined(separator: "\n\n")))
        return try await finalCall(prompt)
    }

    /// Teile für den Map-Schritt.
    func plan(_ input: AITranscriptInput) -> [[String]] {
        let overhead = AITokens.estimate(AIPrompts.system + AIPrompts.fill(AIPrompts.part, values(input, transcript: "")))
            + 10
        let budget = AITokens.promptBudget(context: contextTokens, reserve: Self.notesReserve) - overhead
        return AIChunker.split(lines: input.lines, maxTokens: budget)
    }

    private func finalCall(_ prompt: String) async throws -> String {
        let text = try await call(prompt, reserve: Self.summaryReserve)
        return AITextCleanup.summaryMarkdown(text)
    }

    private func call(_ prompt: String, reserve: Int) async throws -> String {
        let reply = try await complete(LLMRequest(system: AIPrompts.system, user: prompt, maxOutputTokens: reserve))
        if AITokens.looksTruncated(promptCharacters: prompt.count, reportedTokens: reply.promptTokens) {
            throw LLMError.contextTruncated(promptTokens: reply.promptTokens ?? 0)
        }
        if reply.hitOutputLimit { Log.warning(.ai, "Antwort an der Längengrenze abgeschnitten") }
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw LLMError.emptyReply }
        return text
    }

    private func values(_ input: AITranscriptInput, transcript: String) -> [String: String] {
        var v = input.placeholderValues
        v["transcript"] = transcript
        return v
    }
}
