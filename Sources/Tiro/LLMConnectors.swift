import Foundation

// KI-Anbindung für Titel und Zusammenfassung: zwei Schnittstellen.
//
// 1. OpenAI-kompatibel (Chat Completions) – Ollama, LM Studio, OpenAI, OpenRouter, Mistral, eigene URL.
//    - `POST {baseURL}/chat/completions`, `Authorization: Bearer <key>` (optional),
//      Body `{"model", "messages":[{"role":"system"|"user","content"}]}`; Antwort
//      `choices[0].message.content`, `choices[0].finish_reason`, `usage.prompt_tokens`.
//      https://developers.openai.com/api/reference/resources/chat (früher platform.openai.com/docs/api-reference/chat/create)
//      Bewusst ohne `temperature`/`max_tokens`: Reasoning-Modelle lehnen sie ab bzw. brauchen
//      `max_completion_tokens`; ohne beides funktioniert jeder kompatible Server.
//    - Modelle: `GET {baseURL}/models` → `{"data":[{"id", …}]}`. OpenRouter liefert zusätzlich
//      `context_length` (https://openrouter.ai/docs/api/api-reference/models/get-models), Mistral
//      `max_context_length` + `capabilities.completion_chat` (https://docs.mistral.ai/api/endpoint/models,
//      teils als nacktes Array dokumentiert – beides wird gelesen).
//    - Ollama (http://localhost:11434/v1, https://docs.ollama.com/api/openai-compatibility): Die
//      OpenAI-Schnittstelle kennt keine Kontextgröße; Ollama nimmt dann seinen Standard (je nach VRAM
//      nur 4k, https://docs.ollama.com/context-length) und kürzt längere Prompts stillschweigend.
//      Deshalb chattet Tiro mit Ollama über die native API `POST /api/chat` mit `"stream": false`
//      und `options.num_ctx` = eingestellter Kontext (https://docs.ollama.com/api/chat); Antwort
//      `message.content`, `done_reason`, `prompt_eval_count`.
//    - LM Studio (http://localhost:1234/v1, https://lmstudio.ai/docs/app/api/endpoints/openai): Der
//      Kontext wird beim Laden des Modells in LM Studio festgelegt.
//
// 2. Anthropic Messages API (https://platform.claude.com/docs/en/api/messages)
//    - `POST https://api.anthropic.com/v1/messages`, Header `x-api-key`, `anthropic-version`
//      (https://platform.claude.com/docs/en/api/versioning – neueste Version 2026-10-21; sie verbietet
//      `temperature`/`top_p`/`top_k`, die Tiro ohnehin nicht sendet), Body `{"model", "max_tokens",
//      "system", "messages":[{"role":"user","content"}]}`; Antwort `content[].text` (type `text`),
//      `stop_reason`, `usage.input_tokens`.
//    - Modelle: `GET /v1/models?limit=1000` → `data[].id`, `display_name`, `max_input_tokens`
//      (https://platform.claude.com/docs/en/api/models/list).
//
// Schutz gegen stilles Kürzen (alle Anbieter): Meldet die Antwort deutlich weniger Prompt-Tokens
// als geschätzt, hat der Server gekürzt → `LLMError.contextTruncated`; die Zusammenfassung läuft
// dann in Teilen (s. `AISummarizer`).

// MARK: - Anbieter

/// Schnittstelle (Picker „Schnittstelle“).
enum LLMConnector: String, CaseIterable, Identifiable {
    case openAICompatible, anthropic
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .openAICompatible: return String(localized: "OpenAI-compatible")
        case .anthropic: return "Anthropic"
        }
    }
}

/// Konkreter Dienst: Vorlage der OpenAI-kompatiblen Schnittstelle oder Anthropic.
/// Einstellungen (URL, Modell, Kontext, Key) gelten pro Dienst.
enum AIService: String, CaseIterable, Identifiable {
    case ollama, lmStudio, openAI, openRouter, mistral, custom, anthropic

    var id: String { rawValue }
    static let openAIPresets: [AIService] = [.ollama, .lmStudio, .openAI, .openRouter, .mistral, .custom]

    var connector: LLMConnector { self == .anthropic ? .anthropic : .openAICompatible }

    var displayName: String {
        switch self {
        case .ollama: return "Ollama"
        case .lmStudio: return "LM Studio"
        case .openAI: return "OpenAI"
        case .openRouter: return "OpenRouter"
        case .mistral: return "Mistral"
        case .custom: return String(localized: "Custom URL")
        case .anthropic: return "Anthropic"
        }
    }

    /// Name im Picker.
    var pickerName: String { isLocalPreset ? String(localized: "\(displayName) (local)") : displayName }

    var defaultBaseURL: String {
        switch self {
        case .ollama: return "http://localhost:11434/v1"
        case .lmStudio: return "http://localhost:1234/v1"
        case .openAI: return "https://api.openai.com/v1"
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .mistral: return "https://api.mistral.ai/v1"
        case .custom: return ""
        case .anthropic: return "https://api.anthropic.com/v1"
        }
    }

    /// Läuft standardmäßig auf dem eigenen Mac.
    var isLocalPreset: Bool { self == .ollama || self == .lmStudio }

    /// Ohne Key geht es nicht (Cloud-Dienste).
    var requiresKey: Bool { !isLocalPreset && self != .custom }

    /// Kontextfenster in Tokens, wenn nichts eingetragen ist. Ollama: wird als `num_ctx` gesendet
    /// (mehr = mehr Arbeitsspeicher); LM Studio: muss zum beim Laden gewählten Kontext passen.
    var defaultContextTokens: Int {
        switch self {
        case .ollama: return 16_384
        case .lmStudio, .custom: return 8_192
        case .openAI, .openRouter, .mistral: return 128_000
        case .anthropic: return 200_000
        }
    }

    var keychainAccount: String { "ai-\(rawValue)-api-key" }
}

// MARK: - Anfrage / Antwort

/// Ein Aufruf: Systemanweisung + Nutzer-Prompt.
struct LLMRequest: Equatable {
    var system: String
    var user: String
    /// Obergrenze der Antwort (nur Anthropic, dort Pflicht).
    var maxOutputTokens: Int
}

struct LLMReply: Equatable {
    var text: String
    /// Vom Server gezählte Prompt-Tokens (nil = nicht gemeldet).
    var promptTokens: Int?
    /// Antwort an der Längengrenze abgeschnitten.
    var hitOutputLimit: Bool
}

/// Modell aus der Modell-Liste.
struct LLMModelInfo: Equatable, Identifiable, Hashable {
    let id: String
    var displayName: String?
    /// Kontextfenster laut Anbieter (nil = nicht gemeldet).
    var contextTokens: Int?
}

/// Alles für einen Aufruf – aus den Einstellungen kopiert (läuft asynchron weiter).
struct LLMEndpoint: Equatable {
    var service: AIService
    var baseURL: URL
    var apiKey: String
    var model: String
    var contextTokens: Int

    /// Für `summary.model` im JSON, z. B. "ollama/llama3.2".
    var modelLabel: String { "\(service.rawValue)/\(model)" }
}

enum LLMError: LocalizedError, Equatable {
    case notConfigured(String)
    case unauthorized(service: String)
    case modelNotFound(String)
    case httpStatus(Int, String)
    case network(String)
    case invalidResponse
    case emptyReply
    /// Server hat den Prompt gekürzt (gemeldete Prompt-Tokens).
    case contextTruncated(promptTokens: Int)

    var errorDescription: String? {
        switch self {
        case let .notConfigured(what): return what
        case let .unauthorized(service): return String(localized: "\(service) rejects the API key")
        case let .modelNotFound(model): return String(localized: "Model “\(model)” not found")
        case let .httpStatus(code, body):
            let detail = LLMError.message(fromBody: body)
            return "HTTP \(code)" + (detail.map { ": \($0)" } ?? "")
        case let .network(msg): return String(localized: "No connection (\(msg))")
        case .invalidResponse: return String(localized: "Unexpected response")
        case .emptyReply: return String(localized: "Empty reply from the model")
        case let .contextTruncated(n): return String(localized: "Prompt truncated by the server to \(n) tokens")
        }
    }

    /// Fehlermeldung aus `{"error":{"message":…}}` (OpenAI, Anthropic, Mistral) oder `{"error":"…"}` (Ollama).
    static func message(fromBody body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(200))
        }
        if let e = obj["error"] as? [String: Any], let m = e["message"] as? String { return String(m.prefix(300)) }
        if let m = obj["error"] as? String { return String(m.prefix(300)) }
        if let m = obj["message"] as? String { return String(m.prefix(300)) }
        return nil
    }
}

// MARK: - OpenAI-kompatibel

enum OpenAICompatibleAPI {
    static func chatRequest(_ endpoint: LLMEndpoint, _ request: LLMRequest) throws -> URLRequest {
        var req = URLRequest(url: endpoint.baseURL.appendingPathComponent("chat/completions"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !endpoint.apiKey.isEmpty { req.setValue("Bearer \(endpoint.apiKey)", forHTTPHeaderField: "Authorization") }
        let body: [String: Any] = [
            "model": endpoint.model,
            "stream": false,
            "messages": [["role": "system", "content": request.system],
                         ["role": "user", "content": request.user]]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return req
    }

    static func parseChat(_ data: Data) throws -> LLMReply {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choice = (obj["choices"] as? [[String: Any]])?.first else { throw LLMError.invalidResponse }
        let message = choice["message"] as? [String: Any]
        let text = message?["content"] as? String ?? ""
        let usage = obj["usage"] as? [String: Any]
        return LLMReply(text: text, promptTokens: (usage?["prompt_tokens"] as? NSNumber)?.intValue,
                        hitOutputLimit: choice["finish_reason"] as? String == "length")
    }

    static func modelsRequest(_ endpoint: LLMEndpoint) -> URLRequest {
        var req = URLRequest(url: endpoint.baseURL.appendingPathComponent("models"), timeoutInterval: 15)
        if !endpoint.apiKey.isEmpty { req.setValue("Bearer \(endpoint.apiKey)", forHTTPHeaderField: "Authorization") }
        return req
    }

    /// Modell-IDs, die sicher keine Chat-Modelle sind (Embeddings, Audio, Bilder, Moderation).
    static let nonChatPattern = #/(?i)(embed|whisper|tts|dall-e|moderation|transcribe|realtime|audio|image|rerank|babbage|davinci)/#

    static func parseModels(_ data: Data) throws -> [LLMModelInfo] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { throw LLMError.invalidResponse }
        let list: [[String: Any]]
        if let obj = json as? [String: Any], let d = obj["data"] as? [[String: Any]] { list = d }
        else if let arr = json as? [[String: Any]] { list = arr }  // Mistral-Doku: nacktes Array
        else { throw LLMError.invalidResponse }
        var seen = Set<String>()
        return list.compactMap { m -> LLMModelInfo? in
            guard let id = m["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { return nil }
            if let caps = m["capabilities"] as? [String: Any], let chat = caps["completion_chat"] as? Bool, !chat { return nil }
            if id.contains(nonChatPattern) { return nil }
            let ctx = (m["context_length"] as? NSNumber) ?? (m["max_context_length"] as? NSNumber)
                ?? ((m["top_provider"] as? [String: Any])?["context_length"] as? NSNumber)
            let name = m["name"] as? String
            return LLMModelInfo(id: id, displayName: name == id ? nil : name,
                                contextTokens: ctx.map { $0.intValue }.flatMap { $0 > 0 ? $0 : nil })
        }
    }
}

// MARK: - Ollama (native Chat-API wegen num_ctx)

enum OllamaAPI {
    /// "http://localhost:11434/v1" → "http://localhost:11434" (native API liegt unter /api).
    static func root(of baseURL: URL) -> URL {
        var s = baseURL.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/v1") { s.removeLast(3) }
        return URL(string: s) ?? baseURL
    }

    static func chatRequest(_ endpoint: LLMEndpoint, _ request: LLMRequest) throws -> URLRequest {
        var req = URLRequest(url: root(of: endpoint.baseURL).appendingPathComponent("api/chat"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !endpoint.apiKey.isEmpty { req.setValue("Bearer \(endpoint.apiKey)", forHTTPHeaderField: "Authorization") }
        let body: [String: Any] = [
            "model": endpoint.model,
            "stream": false,
            "messages": [["role": "system", "content": request.system],
                         ["role": "user", "content": request.user]],
            "options": ["num_ctx": endpoint.contextTokens]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return req
    }

    static func parseChat(_ data: Data) throws -> LLMReply {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = obj["message"] as? [String: Any] else { throw LLMError.invalidResponse }
        return LLMReply(text: message["content"] as? String ?? "",
                        promptTokens: (obj["prompt_eval_count"] as? NSNumber)?.intValue,
                        hitOutputLimit: obj["done_reason"] as? String == "length")
    }
}

// MARK: - Anthropic

enum AnthropicAPI {
    static let version = "2026-10-21"

    private static func headers(_ req: inout URLRequest, _ endpoint: LLMEndpoint) {
        req.setValue(endpoint.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(version, forHTTPHeaderField: "anthropic-version")
    }

    static func messagesRequest(_ endpoint: LLMEndpoint, _ request: LLMRequest) throws -> URLRequest {
        var req = URLRequest(url: endpoint.baseURL.appendingPathComponent("messages"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers(&req, endpoint)
        let body: [String: Any] = [
            "model": endpoint.model,
            "max_tokens": request.maxOutputTokens,
            "system": request.system,
            "messages": [["role": "user", "content": request.user]]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return req
    }

    static func parseMessages(_ data: Data) throws -> LLMReply {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = obj["content"] as? [[String: Any]] else { throw LLMError.invalidResponse }
        let text = content.filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }.joined()
        let usage = obj["usage"] as? [String: Any]
        return LLMReply(text: text, promptTokens: (usage?["input_tokens"] as? NSNumber)?.intValue,
                        hitOutputLimit: obj["stop_reason"] as? String == "max_tokens")
    }

    static func modelsRequest(_ endpoint: LLMEndpoint) -> URLRequest {
        var c = URLComponents(url: endpoint.baseURL.appendingPathComponent("models"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "limit", value: "1000")]
        var req = URLRequest(url: c.url!, timeoutInterval: 15)
        headers(&req, endpoint)
        return req
    }

    static func parseModels(_ data: Data) throws -> [LLMModelInfo] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { throw LLMError.invalidResponse }
        return list.compactMap { m in
            guard let id = m["id"] as? String, !id.isEmpty else { return nil }
            if m["lifecycle"] as? String == "retired" { return nil }
            let ctx = (m["max_input_tokens"] as? NSNumber)?.intValue
            return LLMModelInfo(id: id, displayName: m["display_name"] as? String,
                                contextTokens: ctx.flatMap { $0 > 0 ? $0 : nil })
        }
    }
}

// MARK: - Client

/// Führt Aufrufe aus (2 Versuche bei Netzwerkfehlern, 429 und 5xx).
struct LLMClient {
    let endpoint: LLMEndpoint

    static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        // Lokale Modelle brauchen für ein langes Transkript mehrere Minuten (erst Laden, dann Prompt).
        cfg.timeoutIntervalForRequest = 900
        cfg.timeoutIntervalForResource = 1800
        return URLSession(configuration: cfg)
    }()

    func request(for llm: LLMRequest) throws -> URLRequest {
        switch endpoint.service {
        case .anthropic: return try AnthropicAPI.messagesRequest(endpoint, llm)
        case .ollama: return try OllamaAPI.chatRequest(endpoint, llm)
        default: return try OpenAICompatibleAPI.chatRequest(endpoint, llm)
        }
    }

    func parse(_ data: Data) throws -> LLMReply {
        switch endpoint.service {
        case .anthropic: return try AnthropicAPI.parseMessages(data)
        case .ollama: return try OllamaAPI.parseChat(data)
        default: return try OpenAICompatibleAPI.parseChat(data)
        }
    }

    func complete(_ llm: LLMRequest) async throws -> LLMReply {
        let req = try request(for: llm)
        var lastError: Error = LLMError.invalidResponse
        for attempt in 0..<2 {
            do {
                let (data, resp) = try await Self.session.data(for: req)
                let reply = try parse(try check(data, resp))
                return LLMReply(text: AITextCleanup.stripThinking(reply.text), promptTokens: reply.promptTokens,
                                hitOutputLimit: reply.hitOutputLimit)
            } catch let LLMError.httpStatus(code, body) where code == 429 || (500..<600).contains(code) {
                lastError = LLMError.httpStatus(code, body)
            } catch let e as LLMError {
                throw e
            } catch {
                lastError = LLMError.network(error.localizedDescription)
            }
            Log.warning(.ai, "\(endpoint.service.displayName): Versuch \(attempt + 1) fehlgeschlagen: \(lastError.localizedDescription)")
            if attempt == 0 { try? await Task.sleep(nanoseconds: 3_000_000_000) }
        }
        throw lastError
    }

    func listModels() async throws -> [LLMModelInfo] {
        let req = endpoint.service == .anthropic ? AnthropicAPI.modelsRequest(endpoint)
                                                 : OpenAICompatibleAPI.modelsRequest(endpoint)
        let data: Data
        do {
            let (d, resp) = try await Self.session.data(for: req)
            data = try check(d, resp)
        } catch let e as LLMError {
            throw e
        } catch {
            throw LLMError.network(error.localizedDescription)
        }
        let models = endpoint.service == .anthropic ? try AnthropicAPI.parseModels(data)
                                                    : try OpenAICompatibleAPI.parseModels(data)
        return models.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    /// 200 → Daten; 401/403 → `.unauthorized`; 404 mit Modell-Hinweis → `.modelNotFound`.
    private func check(_ data: Data, _ resp: URLResponse) throws -> Data {
        guard let http = resp as? HTTPURLResponse else { throw LLMError.invalidResponse }
        guard http.statusCode == 200 else {
            let body = String(data: data.prefix(2000), encoding: .utf8) ?? ""
            Log.warning(.ai, "\(endpoint.service.displayName): HTTP \(http.statusCode): \(body.prefix(300))")
            switch http.statusCode {
            case 401, 403: throw LLMError.unauthorized(service: endpoint.service.displayName)
            case 404 where body.lowercased().contains("model"): throw LLMError.modelNotFound(endpoint.model)
            default: throw LLMError.httpStatus(http.statusCode, body)
            }
        }
        return data
    }
}

// MARK: - Antwort aufräumen

enum AITextCleanup {
    /// `<think>…</think>` (Reasoning-Modelle über die OpenAI-Schnittstelle) entfernen.
    static func stripThinking(_ text: String) -> String {
        var s = text
        while let open = s.range(of: "<think>"), let close = s.range(of: "</think>", range: open.upperBound..<s.endIndex) {
            s.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Erste sinnvolle Zeile, ohne „Titel:“, Anführungszeichen, Markdown und Schlusspunkt;
    /// mehr als 10 Wörter → die ersten 6.
    static func title(from reply: String) -> String? {
        let line = reply.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        var t = line
        for prefix in ["Titel:", "Title:", "Meeting-Titel:", "**Titel:**"] where t.lowercased().hasPrefix(prefix.lowercased()) {
            t = String(t.dropFirst(prefix.count))
        }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: " #*_`\"'„“”«»‚‘’"))
        while let last = t.last, ".!:;".contains(last) { t.removeLast() }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: " \"'„“”«»"))
        var words = t.split(whereSeparator: \.isWhitespace)
        if words.count > 10 { words = Array(words.prefix(6)) }
        let result = words.joined(separator: " ")
        return result.isEmpty ? nil : String(result.prefix(80))
    }

    /// Überschriften der Antwort unter „## Zusammenfassung (KI-generiert)“ einordnen:
    /// `#`/`##` → `###`.
    static func summaryMarkdown(_ reply: String) -> String {
        reply.components(separatedBy: "\n").map { line -> String in
            let trimmed = line.drop { $0 == " " }
            let hashes = trimmed.prefix { $0 == "#" }.count
            guard hashes > 0, hashes < 3, trimmed.dropFirst(hashes).first == " " else { return line }
            return "###" + trimmed.dropFirst(hashes)
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
