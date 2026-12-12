import Foundation
import Testing
@testable import Tiro

/// KI-Anbindung: Anfragen/Antworten der Schnittstellen (Fixtures nach den dokumentierten
/// Beispielen), Prompts, Aufteilen langer Transkripte, `summary` im Transkript-JSON.
@Suite struct AIConnectorTests {
    static func endpoint(_ service: AIService, key: String = "sk-test", model: String = "m1",
                         context: Int = 8192) -> LLMEndpoint {
        LLMEndpoint(service: service, baseURL: Settings.aiURL(service.defaultBaseURL.isEmpty
                                                              ? "http://example.test/v1" : service.defaultBaseURL)!,
                    apiKey: key, model: model, contextTokens: context)
    }

    static func body(_ req: URLRequest) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any])
    }

    static let request = LLMRequest(system: "SYS", user: "USER", maxOutputTokens: 4096)

    // MARK: OpenAI-kompatibel

    @Test func openAIChatRequest() throws {
        let req = try OpenAICompatibleAPI.chatRequest(Self.endpoint(.openAI, model: "gpt-x"), Self.request)
        #expect(req.url?.absoluteString == "https://api.openai.com/v1/chat/completions")
        #expect(req.httpMethod == "POST")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try Self.body(req)
        #expect(body["model"] as? String == "gpt-x")
        #expect(body["stream"] as? Bool == false)
        let messages = try #require(body["messages"] as? [[String: String]])
        #expect(messages == [["role": "system", "content": "SYS"], ["role": "user", "content": "USER"]])
        // Reasoning-Modelle lehnen diese Parameter ab.
        #expect(body["temperature"] == nil && body["max_tokens"] == nil)
    }

    @Test func openAIWithoutKeySendsNoAuthorization() throws {
        let req = try OpenAICompatibleAPI.chatRequest(Self.endpoint(.lmStudio, key: ""), Self.request)
        #expect(req.url?.absoluteString == "http://localhost:1234/v1/chat/completions")
        #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
    }

    // https://developers.openai.com/api/reference/resources/chat (Beispielantwort)
    static let openAIResponse = """
    {"id":"chatcmpl-B9MBs8CjcvOU2jLn4n570S5qMJKcT","object":"chat.completion","created":1741569952,"model":"gpt-x",
     "choices":[{"index":0,"message":{"role":"assistant","content":"Hello! How can I assist you today?","refusal":null,"annotations":[]},
                 "logprobs":null,"finish_reason":"stop"}],
     "usage":{"prompt_tokens":19,"completion_tokens":10,"total_tokens":29}}
    """

    @Test func openAIParse() throws {
        let r = try OpenAICompatibleAPI.parseChat(Data(Self.openAIResponse.utf8))
        #expect(r == LLMReply(text: "Hello! How can I assist you today?", promptTokens: 19, hitOutputLimit: false))
        let cut = try OpenAICompatibleAPI.parseChat(Data(#"{"choices":[{"message":{"content":"abc"},"finish_reason":"length"}]}"#.utf8))
        #expect(cut.hitOutputLimit && cut.promptTokens == nil)
        #expect(throws: LLMError.invalidResponse) { try OpenAICompatibleAPI.parseChat(Data("{}".utf8)) }
    }

    @Test func openAIModels() throws {
        // OpenAI/Ollama/LM Studio: {"object":"list","data":[{"id",…}]}; Embeddings werden ausgeblendet.
        let openAI = """
        {"object":"list","data":[{"id":"llama3.2:latest","object":"model","created":1,"owned_by":"library"},
          {"id":"text-embedding-bge-m3","object":"model","owned_by":"organization_owner"},
          {"id":"whisper-1","object":"model"}]}
        """
        #expect(try OpenAICompatibleAPI.parseModels(Data(openAI.utf8)).map(\.id) == ["llama3.2:latest"])
        // OpenRouter: context_length (https://openrouter.ai/docs/api/api-reference/models/get-models)
        let openRouter = """
        {"data":[{"id":"openai/gpt-4","name":"GPT-4","context_length":8192,
                  "top_provider":{"context_length":8192,"is_moderated":true,"max_completion_tokens":4096}}],"total_count":1}
        """
        #expect(try OpenAICompatibleAPI.parseModels(Data(openRouter.utf8))
                == [LLMModelInfo(id: "openai/gpt-4", displayName: "GPT-4", contextTokens: 8192)])
        // Mistral: als nacktes Array dokumentiert, capabilities.completion_chat, max_context_length
        let mistral = """
        [{"id":"mistral-large-latest","capabilities":{"completion_chat":true},"max_context_length":131072},
         {"id":"codestral-embed","capabilities":{"completion_chat":false},"max_context_length":8192}]
        """
        #expect(try OpenAICompatibleAPI.parseModels(Data(mistral.utf8))
                == [LLMModelInfo(id: "mistral-large-latest", contextTokens: 131072)])
    }

    // MARK: Ollama (native API)

    @Test func ollamaChatRequestSetsNumCtx() throws {
        let req = try OllamaAPI.chatRequest(Self.endpoint(.ollama, key: "", model: "gemma4", context: 16384), Self.request)
        #expect(req.url?.absoluteString == "http://localhost:11434/api/chat")
        #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try Self.body(req)
        #expect(body["model"] as? String == "gemma4")
        #expect(body["stream"] as? Bool == false)
        #expect((body["options"] as? [String: Any])?["num_ctx"] as? Int == 16384)
        #expect((body["messages"] as? [[String: String]])?.count == 2)
        #expect(OllamaAPI.root(of: URL(string: "http://host:11434/v1/")!).absoluteString == "http://host:11434")
        #expect(OllamaAPI.root(of: URL(string: "http://host:11434")!).absoluteString == "http://host:11434")
    }

    // https://docs.ollama.com/api/chat (Beispielantwort, stream: false)
    static let ollamaResponse = """
    {"model":"gemma4","created_at":"2025-10-17T23:14:07.414671Z",
     "message":{"role":"assistant","content":"Hello! How can I help you today?"},
     "done":true,"done_reason":"stop","total_duration":174560334,"load_duration":101397084,
     "prompt_eval_count":11,"prompt_eval_duration":13074791,"eval_count":18,"eval_duration":52479709}
    """

    @Test func ollamaParse() throws {
        let r = try OllamaAPI.parseChat(Data(Self.ollamaResponse.utf8))
        #expect(r == LLMReply(text: "Hello! How can I help you today?", promptTokens: 11, hitOutputLimit: false))
    }

    // MARK: Anthropic

    @Test func anthropicRequest() throws {
        let req = try AnthropicAPI.messagesRequest(Self.endpoint(.anthropic, key: "ak", model: "claude-x"), Self.request)
        #expect(req.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(req.value(forHTTPHeaderField: "x-api-key") == "ak")
        #expect(req.value(forHTTPHeaderField: "anthropic-version") == AnthropicAPI.version)
        #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try Self.body(req)
        #expect(body["model"] as? String == "claude-x")
        #expect(body["max_tokens"] as? Int == 4096)
        #expect(body["system"] as? String == "SYS")
        #expect(body["messages"] as? [[String: String]] == [["role": "user", "content": "USER"]])
        #expect(body["temperature"] == nil)
        let models = AnthropicAPI.modelsRequest(Self.endpoint(.anthropic, key: "ak"))
        #expect(models.url?.absoluteString == "https://api.anthropic.com/v1/models?limit=1000")
        #expect(models.value(forHTTPHeaderField: "x-api-key") == "ak")
    }

    // https://platform.claude.com/docs/en/api/messages
    static let anthropicResponse = """
    {"id":"msg_01XFDUDYJgAACzvnptvVoYEL","type":"message","role":"assistant",
     "content":[{"type":"text","text":"Large language models are "},{"type":"text","text":"AI systems."}],
     "model":"claude-x","stop_reason":"end_turn","stop_sequence":null,
     "usage":{"input_tokens":15,"output_tokens":120}}
    """

    @Test func anthropicParse() throws {
        let r = try AnthropicAPI.parseMessages(Data(Self.anthropicResponse.utf8))
        #expect(r == LLMReply(text: "Large language models are AI systems.", promptTokens: 15, hitOutputLimit: false))
        let cut = try AnthropicAPI.parseMessages(Data(#"{"content":[{"type":"text","text":"x"}],"stop_reason":"max_tokens"}"#.utf8))
        #expect(cut.hitOutputLimit)
    }

    // https://platform.claude.com/docs/en/api/models/list
    @Test func anthropicModels() throws {
        let json = """
        {"data":[{"id":"claude-opus-5-5","created_at":"2026-09-21T00:00:00Z","display_name":"Claude Opus 5.5",
                  "lifecycle":"active","max_input_tokens":200000,"max_tokens":64000,"type":"model"},
                 {"id":"claude-old","display_name":"Old","lifecycle":"retired","max_input_tokens":0,"type":"model"},
                 {"id":"claude-mini","display_name":"Mini","max_input_tokens":0,"type":"model"}],
         "first_id":"claude-opus-5-5","has_more":false,"last_id":"claude-mini"}
        """
        #expect(try AnthropicAPI.parseModels(Data(json.utf8)) == [
            LLMModelInfo(id: "claude-opus-5-5", displayName: "Claude Opus 5.5", contextTokens: 200000),
            LLMModelInfo(id: "claude-mini", displayName: "Mini", contextTokens: nil)
        ])
    }

    @Test func errorMessages() {
        #expect(LLMError.message(fromBody: #"{"type":"error","error":{"type":"not_found_error","message":"model: x"}}"#) == "model: x")
        #expect(LLMError.message(fromBody: #"{"error":"model 'llama9' not found"}"#) == "model 'llama9' not found")
        #expect(LLMError.message(fromBody: "") == nil)
        #expect(LLMError.httpStatus(400, #"{"error":{"message":"bad"}}"#).localizedDescription == "HTTP 400: bad")
    }

    @Test func settingsHelpers() {
        #expect(Settings.aiURL(" http://localhost:11434/v1/ ")?.absoluteString == "http://localhost:11434/v1")
        #expect(Settings.aiURL("localhost:11434") == nil)
        #expect(Settings.aiURL("") == nil)
    }
}

@Suite struct AIPromptTests {
    @Test func fillReplacesPlaceholdersOnce() {
        let out = AIPrompts.fill("T={title} D={date} X={unknown} {transcript}",
                                 ["title": "Jour fixe", "date": "11.12.2026", "transcript": "[00:01] A: {title} {"])
        #expect(out == "T=Jour fixe D=11.12.2026 X={unknown} [00:01] A: {title} {")
        #expect(AIPrompts.fill("{", [:]) == "{")
        #expect(AIPrompts.fill("a}{b", ["b": "x"]) == "a}{b")
        #expect(AIPrompts.fill("{{b}", ["b": "x"]) == "{x")
        #expect(AIPrompts.ensureTranscript("Fasse zusammen.").hasSuffix("{transcript}"))
        #expect(AIPrompts.ensureTranscript("A {transcript} B") == "A {transcript} B")
        for template in [AIPrompts.defaultTitle, AIPrompts.defaultSummary, AIPrompts.part] {
            #expect(template.contains("{transcript}"))
        }
    }

    @Test func inputFormat() {
        let words = [TranscriptionWord(word: "Hallo", start: 1, end: 1.5, speaker: 1, confidence: nil),
                     TranscriptionWord(word: "zusammen.", start: 1.6, end: 2, speaker: 1, confidence: nil),
                     TranscriptionWord(word: "Morgen.", start: 65, end: 66, speaker: 2, confidence: nil),
                     TranscriptionWord(word: "Ja.", start: 70, end: 71, speaker: 3, confidence: nil)]
        let segments = TranscriptSegment.make(from: words)
        let input = AITranscriptInput.make(sessionName: "2026-12-11_14-05_teams", title: " ", segments: segments,
                                           speakerIDs: [1, 2, 3], names: [1: "Anna", 2: "Mika"], selfSpeaker: 2,
                                           duration: 71, myName: "Mika")
        // Ohne App-Bundle (swift test) ist die Sprache Englisch: „Speaker 3“.
        #expect(input.lines == ["[00:01] Anna: Hallo zusammen.", "[01:05] Mika: Morgen.", "[01:10] Speaker 3: Ja."])
        #expect(input.participants == ["Anna", "Mika (me)", "Speaker 3"])
        #expect(input.date == "2026-12-11 14:05")
        let v = input.placeholderValues
        #expect(v["title"] == "(untitled)" && v["myName"] == "Mika" && v["participants"] == "Anna, Mika (me), Speaker 3")
    }

    @Test func cleanup() {
        #expect(AITextCleanup.title(from: "Titel: „Budgetplanung Q1 2027“.\nWeitere Erklärung") == "Budgetplanung Q1 2027")
        #expect(AITextCleanup.title(from: "\n\n**Release-Planung Tiro**") == "Release-Planung Tiro")
        #expect(AITextCleanup.title(from: "eins zwei drei vier fünf sechs sieben acht neun zehn elf") == "eins zwei drei vier fünf sechs")
        #expect(AITextCleanup.title(from: "  ") == nil)
        #expect(AITextCleanup.stripThinking("<think>hm\nalso</think>\nJour fixe") == "Jour fixe")
        #expect(AITextCleanup.summaryMarkdown("# Zusammenfassung\nText\n## Aufgaben\n- [ ] x\n### ok\n#hashtag")
                == "### Zusammenfassung\nText\n### Aufgaben\n- [ ] x\n### ok\n#hashtag")
    }

    @Test func truncationHeuristic() {
        #expect(!AITokens.looksTruncated(promptCharacters: 5000, reportedTokens: 10))
        #expect(!AITokens.looksTruncated(promptCharacters: 60_000, reportedTokens: 15_000))
        #expect(AITokens.looksTruncated(promptCharacters: 60_000, reportedTokens: 4096))
        #expect(!AITokens.looksTruncated(promptCharacters: 60_000, reportedTokens: nil))
    }
}

@Suite struct AIMapReduceTests {
    static func lines(_ n: Int, length: Int = 300) -> [String] {
        (0..<n).map { i in "[\(i)] Sprecher \(i % 3 + 1): " + String(repeating: "x", count: length) }
    }

    @Test func chunkerBalancesAndKeepsOrder() {
        let all = Self.lines(100)  // je ≈ 105 Tokens
        let parts = AIChunker.split(lines: all, maxTokens: 2000)
        #expect(parts.count == 6)
        #expect(Array(parts.joined()) == all)
        let sizes = parts.map { $0.reduce(0) { $0 + AITokens.estimate($1) + 1 } }
        #expect(sizes.allSatisfy { $0 <= 2000 })
        #expect((sizes.max() ?? 0) - (sizes.min() ?? 0) < 400)
        #expect(AIChunker.split(lines: ["kurz"], maxTokens: 2000) == [["kurz"]])
        #expect(AIChunker.split(lines: [], maxTokens: 2000).isEmpty)
        // Überlange Zeile wird geteilt.
        let long = AIChunker.split(lines: [String(repeating: "y", count: 1000)], maxTokens: 100)
        #expect(long.joined().joined() == String(repeating: "y", count: 1000))
        #expect(long.allSatisfy { $0.allSatisfy { AITokens.estimate($0) <= 100 } })
    }

    /// Zeichnet Prompts auf und antwortet mit kurzen Notizen.
    final class FakeModel: @unchecked Sendable {
        var prompts: [String] = []
        var truncateFirst = false
        func complete(_ r: LLMRequest) -> LLMReply {
            prompts.append(r.user)
            if truncateFirst && prompts.count == 1 {
                return LLMReply(text: "abgeschnitten", promptTokens: 2048, hitOutputLimit: false)
            }
            let tag = r.user.contains("This is part ") ? "Notiz \(prompts.count)" : "# Zusammenfassung\nFertig"
            return LLMReply(text: tag, promptTokens: nil, hitOutputLimit: false)
        }
    }

    static func input(lines: [String]) -> AITranscriptInput {
        AITranscriptInput(title: "Planung", date: "2026-12-11 14:00", duration: "90:00",
                          participants: ["Anna", "Mika (me)"], myName: "Mika", lines: lines)
    }

    @Test func shortTranscriptOneCall() async throws {
        let model = FakeModel()
        let s = AISummarizer(contextTokens: 16_384, complete: { model.complete($0) })
        let text = try await s.summary(Self.input(lines: Self.lines(10)), template: AIPrompts.defaultSummary)
        #expect(model.prompts.count == 1)
        #expect(text == "### Zusammenfassung\nFertig")
        #expect(model.prompts[0].contains("[9] Sprecher 1:"))
        #expect(model.prompts[0].contains("Mark tasks of Mika"))
    }

    @Test func longTranscriptMapReduce() async throws {
        // ≈ 30 000 Tokens bei 8k Kontext → mehrere Teile, nichts geht verloren.
        let all = Self.lines(300)
        let model = FakeModel()
        let s = AISummarizer(contextTokens: 8192, complete: { model.complete($0) })
        let parts = s.plan(Self.input(lines: all))
        #expect(parts.count > 3)
        #expect(Array(parts.joined()) == all)
        let text = try await s.summary(Self.input(lines: all), template: AIPrompts.defaultSummary)
        #expect(text == "### Zusammenfassung\nFertig")
        #expect(model.prompts.count == parts.count + 1)
        for p in model.prompts.dropLast() {
            #expect(AITokens.estimate(AIPrompts.system + p) <= AITokens.promptBudget(context: 8192, reserve: AISummarizer.notesReserve))
        }
        #expect(model.prompts[0].contains("part 1/\(parts.count)"))
        let final = try #require(model.prompts.last)
        #expect(final.contains("Notiz 1") && final.contains("Notiz \(parts.count)"))
        #expect(final.contains("notes from \(parts.count) parts"))
        // Jede Zeile kam in genau einem Teil-Prompt vor.
        for line in all.prefix(20) {
            #expect(model.prompts.dropLast().filter { $0.contains(line) }.count == 1)
        }
    }

    @Test func truncatedReplyFallsBackToParts() async throws {
        // Server meldet viel weniger Prompt-Tokens als geschickt → in Teilen neu.
        let all = Self.lines(60)  // ≈ 6 300 Tokens: passt rechnerisch in 32k
        let model = FakeModel()
        model.truncateFirst = true
        let s = AISummarizer(contextTokens: 32_768, complete: { model.complete($0) })
        let text = try await s.summary(Self.input(lines: all), template: AIPrompts.defaultSummary)
        #expect(text == "### Zusammenfassung\nFertig")
        #expect(model.prompts.count > 3)
        #expect(model.prompts[1].contains("part 1/"))
    }

    @Test func titleUsesBeginningWhenLong() async throws {
        let model = FakeModel()
        let s = AISummarizer(contextTokens: 4096, complete: { r in
            model.prompts.append(r.user)
            return LLMReply(text: "Titel: Planung 2027.", promptTokens: nil, hitOutputLimit: false)
        })
        let title = try await s.title(Self.input(lines: Self.lines(300)), template: AIPrompts.defaultTitle)
        #expect(title == "Planung 2027")
        #expect(AITokens.estimate(model.prompts[0]) <= AITokens.promptBudget(context: 4096, reserve: AISummarizer.titleReserve))
        #expect(model.prompts[0].contains("[0] Sprecher 1:"))
    }
}

@Suite struct AISummaryStorageTests {
    @Test func summaryRoundTripKeepsOtherKeys() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-ai-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original: [String: Any] = [
            "session": "2026-12-11_14-00_teams",
            "title": NSNull(),
            "provider": "server",
            "audio": "/nonexistent/2026-12-11_14-00_teams/meeting.wav",
            "selfSpeaker": 2,
            "speakers": ["1": "Anna", "2": "Mika"],
            // Erkannt, noch nicht bestätigt (bleibt nur, solange der Name passt).
            "speakerMatches": ["1": ["name": "Anna", "score": 0.5]],
            "chunks": [["start": 0, "end": 1800], ["start": 1800, "end": 3600]],
            "words": [["word": "Hallo", "start": 0.5, "end": 0.9, "speaker": 1],
                      ["word": "Morgen", "start": 1.0, "end": 1.4, "speaker": 2]],
            "customKey": ["nested": true]
        ]
        let json = dir.appendingPathComponent("2026-12-11_14-00_teams.json")
        try JSONSerialization.data(withJSONObject: original).write(to: json)

        let doc = try TranscriptDocument(jsonURL: json)
        #expect(doc.summary == nil && !doc.summaryIsStale)
        let created = Date(timeIntervalSince1970: 1_797_000_000)
        doc.setSummary(AISummary(text: "### Zusammenfassung\nAlles gut.\n\n### Aufgaben\n- [ ] Mika (ich): Folien",
                                 model: "ollama/llama3.2", createdAt: created), names: doc.namePayload)
        doc.saveNow()

        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: doc.jsonURL)) as? [String: Any])
        let summary = try #require(saved["summary"] as? [String: Any])
        #expect(Set(summary.keys) == ["text", "model", "createdAt"])
        #expect(summary["model"] as? String == "ollama/llama3.2")
        #expect(summary["createdAt"] as? String == ISO8601DateFormatter().string(from: created))
        for key in ["session", "provider", "audio", "selfSpeaker", "speakers", "speakerMatches", "chunks", "words", "customKey"] {
            let a = try JSONSerialization.data(withJSONObject: ["v": original[key]!], options: .sortedKeys)
            let b = try JSONSerialization.data(withJSONObject: ["v": try #require(saved[key])], options: .sortedKeys)
            #expect(a == b, "Schlüssel \(key) verändert")
        }
        #expect(saved["title"] is NSNull)
        #expect(saved["titleSource"] == nil)

        let md = try String(contentsOf: doc.markdownURL, encoding: .utf8)
        #expect(md.contains("## Summary (AI-generated)"))
        #expect(md.contains("Created automatically with ollama/llama3.2"))
        #expect(md.contains("- [ ] Mika (ich): Folien"))
        #expect(md.contains("## Transcript"))
        let summaryAt = try #require(md.range(of: "Alles gut."))
        let transcriptAt = try #require(md.range(of: "· Anna:**"))
        #expect(summaryAt.lowerBound < transcriptAt.lowerBound)

        // Neu laden: gleiche Zusammenfassung, nicht veraltet; Namensänderung → veraltet.
        let again = try TranscriptDocument(jsonURL: doc.jsonURL)
        #expect(again.summary == AISummary(text: "### Zusammenfassung\nAlles gut.\n\n### Aufgaben\n- [ ] Mika (ich): Folien",
                                           model: "ollama/llama3.2", createdAt: created))
        #expect(!again.summaryIsStale)
        again.setName("Bernd", for: 1)
        #expect(again.summaryIsStale)
        again.setName("Anna", for: 1)
        #expect(!again.summaryIsStale)

        // KI-Titel: Marker im JSON, bis der Nutzer den Titel ändert.
        again.setAITitle("Folienplanung")
        again.saveNow()
        var reread = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: again.jsonURL)) as? [String: Any])
        #expect(reread["title"] as? String == "Folienplanung")
        #expect(reread["titleSource"] as? String == "ai")
        #expect(again.jsonURL.lastPathComponent == "2026-12-11_14-00_Folienplanung.json")
        #expect(try TranscriptDocument(jsonURL: again.jsonURL).titleIsAI)
        again.title = "Folien für Q1"
        again.saveNow()
        reread = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: again.jsonURL)) as? [String: Any])
        #expect(reread["titleSource"] == nil)
        #expect(reread["summary"] != nil)
        #expect(!again.titleIsAI)
    }

    @Test func invalidSummaryIgnored() {
        #expect(AISummary(payload: nil) == nil)
        #expect(AISummary(payload: ["text": "  "]) == nil)
        #expect(AISummary(payload: ["text": "x"])?.createdAt == .distantPast)
    }
}
