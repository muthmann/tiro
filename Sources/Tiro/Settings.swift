import Foundation
import Combine

/// Benutzereinstellungen (UserDefaults, im Menü editierbar).
final class Settings: ObservableObject {
    static let shared = Settings()

    private let defaults: UserDefaults
    private enum Key {
        static let serverURL = "serverURL"
        /// Nur noch zur einmaligen Migration in den Schlüsselbund.
        static let legacyAPIKey = "apiKey"
        static let provider = "transcriptionProvider"
        static let elevenLabsModel = "elevenLabsModel"
        static let deepgramModel = "deepgramModel"
        static let cloudLanguage = "cloudLanguage"
        static let micGain = "micGain"
        static let cancelEcho = "cancelEcho"
        static let autoRecord = "autoRecord"
        static let autoRecordBrowsers = "autoRecordBrowserMeetings"
        static let recordingsPath = "recordingsPath"
        static let transcriptsPath = "transcriptsPath"
        static let myName = "myName"
        static let useCalendar = "useCalendar"
        static let knownNames = "knownSpeakerNames"
        static let voiceProfiles = "voiceProfilesEnabled"
        static let postTranscriptCommand = "postTranscriptCommand"
        static let retentionDays = "recordingRetentionDays"
        static let aiEnabled = "aiEnabled"
        static let aiService = "aiService"
        static let aiBaseURLs = "aiBaseURLs"
        static let aiModels = "aiModels"
        static let aiContexts = "aiContextTokens"
        static let aiAutoTitle = "aiAutoTitle"
        static let aiAutoSummary = "aiAutoSummary"
        static let aiTitlePrompt = "aiTitlePrompt"
        static let aiSummaryPrompt = "aiSummaryPrompt"
        static let localPipelinePath = "localPipelinePath"
        static let localProgramPath = "localProgramPath"
        static let localModelPath = "localModelPath"
        static let localReleaseRepo = "localReleaseRepo"
        static let localModels = "localModels"
    }

    @Published var serverURL: String {
        didSet { defaults.set(serverURL, forKey: Key.serverURL) }
    }
    /// Transkriptions-Anbieter (eigener Server oder Cloud).
    @Published var provider: TranscriptionProvider {
        didSet { defaults.set(provider.rawValue, forKey: Key.provider) }
    }
    // API-Keys liegen im Schlüsselbund (`Keychain`), je Anbieter ein Eintrag.
    @Published var serverAPIKey: String {
        didSet { if serverAPIKey != oldValue { Keychain.write(serverAPIKey, account: TranscriptionProvider.server.keychainAccount) } }
    }
    @Published var elevenLabsAPIKey: String {
        didSet { if elevenLabsAPIKey != oldValue { Keychain.write(elevenLabsAPIKey, account: TranscriptionProvider.elevenLabs.keychainAccount) } }
    }
    @Published var deepgramAPIKey: String {
        didSet { if deepgramAPIKey != oldValue { Keychain.write(deepgramAPIKey, account: TranscriptionProvider.deepgram.keychainAccount) } }
    }
    /// Modell bei ElevenLabs/Deepgram (leer = Standard des Anbieters).
    @Published var elevenLabsModel: String {
        didSet { defaults.set(elevenLabsModel, forKey: Key.elevenLabsModel) }
    }
    @Published var deepgramModel: String {
        didSet { defaults.set(deepgramModel, forKey: Key.deepgramModel) }
    }
    /// Sprache für Cloud-Anbieter (ISO-Code, leer = automatisch erkennen).
    @Published var cloudLanguage: String {
        didSet { defaults.set(cloudLanguage, forKey: Key.cloudLanguage) }
    }
    /// Mikrofongain im Mix (1.0 = unverändert).
    @Published var micGain: Double {
        didSet { defaults.set(micGain, forKey: Key.micGain) }
    }
    /// Lautsprecher-Echo aus dem Mic filtern (Meetings ohne Kopfhörer).
    @Published var cancelEcho: Bool {
        didSet { defaults.set(cancelEcho, forKey: Key.cancelEcho) }
    }
    /// Automatisch aufnehmen, sobald ein Meeting erkannt wird.
    @Published var autoRecord: Bool {
        didSet { defaults.set(autoRecord, forKey: Key.autoRecord) }
    }
    /// Browser-Meetings (Mikrofon im Browser aktiv) ebenfalls automatisch aufnehmen.
    /// Standard aus: Mikrofon im Browser kann auch Diktat oder eine Sprachnachricht sein.
    @Published var autoRecordBrowsers: Bool {
        didSet { defaults.set(autoRecordBrowsers, forKey: Key.autoRecordBrowsers) }
    }

    // Ablageorte – leer = Standard. Gelten ab der nächsten Aufnahme.

    /// Wurzel der Session-Ordner (meeting.wav). Leer = ~/Library/Application Support/Tiro/meetings
    @Published var recordingsPath: String {
        didSet { defaults.set(recordingsPath, forKey: Key.recordingsPath) }
    }
    /// Ordner für finale Transkripte (<session>.md/.json). Leer = im Session-Ordner
    /// (transcript.md/.json).
    @Published var transcriptsPath: String {
        didSet { defaults.set(transcriptsPath, forKey: Key.transcriptsPath) }
    }

    /// Eigener Name – für den automatisch erkannten eigenen Sprecher.
    @Published var myName: String {
        didSet { defaults.set(myName, forKey: Key.myName) }
    }
    /// Meeting-Titel + Teilnehmer aus dem laufenden Kalendertermin übernehmen.
    @Published var useCalendar: Bool {
        didSet { defaults.set(useCalendar, forKey: Key.useCalendar) }
    }
    /// Zuletzt vergebene Sprechernamen (neueste zuerst) – Vorschläge im Sprecher-Fenster.
    @Published private(set) var knownNames: [String] {
        didSet { defaults.set(knownNames, forKey: Key.knownNames) }
    }

    /// Sprecher an der Stimme wiedererkennen und Stimmprofile lokal lernen.
    @Published var voiceProfilesEnabled: Bool {
        didSet { defaults.set(voiceProfilesEnabled, forKey: Key.voiceProfiles) }
    }
    /// Befehl nach jedem fertigen Transkript (Shell, Argumente: .md, .json). Leer = aus.
    @Published var postTranscriptCommand: String {
        didSet { defaults.set(postTranscriptCommand, forKey: Key.postTranscriptCommand) }
    }
    /// `meeting.wav` fertig transkribierter Sessions nach so vielen Tagen in den Papierkorb
    /// (0 = immer behalten).
    @Published var recordingRetentionDays: Int {
        didSet { defaults.set(recordingRetentionDays, forKey: Key.retentionDays) }
    }
    static let retentionChoices = [0, 7, 30, 90]

    // MARK: Lokale Engine („Auf diesem Mac“) – leer = Standard.

    /// Ordner der Pipeline (Versionen + `current`). Leer = ~/Library/Application Support/NeMoSpeech
    @Published var localPipelinePath: String {
        didSet { defaults.set(localPipelinePath, forKey: Key.localPipelinePath) }
    }
    /// Eigenes Programm (`nemo-speech`, z. B. ein Entwickler-Build) statt des geladenen Pakets.
    @Published var localProgramPath: String {
        didSet { defaults.set(localProgramPath, forKey: Key.localProgramPath) }
    }
    /// Modellordner (`NEMO_SPEECH_MODEL_DIR`). Leer = Standard der Pipeline.
    @Published var localModelPath: String {
        didSet { defaults.set(localModelPath, forKey: Key.localModelPath) }
    }
    /// GitHub-Repository der Releases („owner/name“). Leer = muthmann/NeMo-Speech.cpp
    @Published var localReleaseRepo: String {
        didSet { defaults.set(localReleaseRepo, forKey: Key.localReleaseRepo) }
    }
    /// Gewähltes Modell pro Aufgabe (`EngineTask.rawValue` → Modellname oder Pfad zu einer
    /// GGUF-Datei); fehlt = Standard der Pipeline.
    @Published var localModels: [String: String] {
        didSet { defaults.set(localModels, forKey: Key.localModels) }
    }

    var localPipelineRoot: URL { Self.directoryURL(localPipelinePath) ?? Self.defaultLocalPipelineRoot }
    static var defaultLocalPipelineRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NeMoSpeech", isDirectory: true)
    }
    var localProgramURL: URL? {
        let p = localProgramPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? nil : URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL
    }
    var localModelDir: URL? { Self.directoryURL(localModelPath) }
    var localRepo: String {
        localReleaseRepo.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? EngineReleases.defaultRepo
    }
    /// Eingestelltes Modell (nil = Standard der Pipeline).
    func localModel(for task: EngineTask) -> String? {
        localModels[task.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
    func setLocalModel(_ value: String?, for task: EngineTask) {
        var m = localModels
        m[task.rawValue] = value?.nilIfEmpty
        if m != localModels { localModels = m }
    }

    // MARK: KI (Titel & Zusammenfassung) – alles aus, bis es eingeschaltet wird.

    /// Hauptschalter KI-Titel & -Zusammenfassung (Default aus).
    @Published var aiEnabled: Bool {
        didSet { defaults.set(aiEnabled, forKey: Key.aiEnabled) }
    }
    /// Gewählter Dienst; URL, Modell, Kontext und Key gelten pro Dienst.
    @Published var aiService: AIService {
        didSet {
            defaults.set(aiService.rawValue, forKey: Key.aiService)
            guard aiService != oldValue else { return }
            loadingAIKey = true
            aiAPIKey = Keychain.read(aiService.keychainAccount) ?? ""
            loadingAIKey = false
        }
    }
    /// API-Key des gewählten Dienstes (Schlüsselbund, Account `ai-<dienst>-api-key`).
    @Published var aiAPIKey: String {
        didSet {
            if !loadingAIKey, aiAPIKey != oldValue { Keychain.write(aiAPIKey, account: aiService.keychainAccount) }
        }
    }
    private var loadingAIKey = false
    /// Eigene Basis-URL pro Dienst (fehlt = Standard der Vorlage).
    @Published var aiBaseURLs: [String: String] {
        didSet { defaults.set(aiBaseURLs, forKey: Key.aiBaseURLs) }
    }
    @Published var aiModels: [String: String] {
        didSet { defaults.set(aiModels, forKey: Key.aiModels) }
    }
    /// Kontextfenster in Tokens pro Dienst (fehlt = Standard des Dienstes).
    @Published var aiContexts: [String: Int] {
        didSet { defaults.set(aiContexts, forKey: Key.aiContexts) }
    }
    @Published var aiAutoTitle: Bool {
        didSet { defaults.set(aiAutoTitle, forKey: Key.aiAutoTitle) }
    }
    @Published var aiAutoSummary: Bool {
        didSet { defaults.set(aiAutoSummary, forKey: Key.aiAutoSummary) }
    }
    /// Eigene Prompts (leer = Standard aus `AIPrompts`).
    @Published var aiTitlePrompt: String {
        didSet { defaults.set(aiTitlePrompt, forKey: Key.aiTitlePrompt) }
    }
    @Published var aiSummaryPrompt: String {
        didSet { defaults.set(aiSummaryPrompt, forKey: Key.aiSummaryPrompt) }
    }

    func aiBaseURL(for service: AIService) -> String {
        aiBaseURLs[service.rawValue]?.nilIfEmpty ?? service.defaultBaseURL
    }
    func aiModel(for service: AIService) -> String {
        (aiModels[service.rawValue] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func aiContextTokens(for service: AIService) -> Int {
        aiContexts[service.rawValue].flatMap { $0 >= 1024 ? $0 : nil } ?? service.defaultContextTokens
    }
    var effectiveTitlePrompt: String { aiTitlePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? AIPrompts.defaultTitle : aiTitlePrompt }
    var effectiveSummaryPrompt: String { aiSummaryPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? AIPrompts.defaultSummary : aiSummaryPrompt }

    /// Basis-URL ohne abschließenden Slash, nil = ungültig.
    static func aiURL(_ string: String) -> URL? {
        var s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), let scheme = url.scheme, ["http", "https"].contains(scheme),
              url.host != nil else { return nil }
        return url
    }

    /// Endpunkt des gewählten Dienstes. `needsModel: false` für die Modell-Liste.
    func aiEndpoint(needsModel: Bool = true) throws -> LLMEndpoint {
        let service = aiService
        guard let url = Self.aiURL(aiBaseURL(for: service)) else {
            throw LLMError.notConfigured(String(localized: "No valid base URL entered"))
        }
        let key = aiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if service.requiresKey && key.isEmpty { throw LLMError.notConfigured(String(localized: "No API key entered for \(service.displayName)")) }
        let model = aiModel(for: service)
        if needsModel && model.isEmpty { throw LLMError.notConfigured(String(localized: "No model chosen (Settings → AI)")) }
        return LLMEndpoint(service: service, baseURL: url, apiKey: key, model: model,
                           contextTokens: aiContextTokens(for: service))
    }

    /// Das Transkript verlässt den Mac (nicht localhost/127.0.0.1/::1).
    func aiSendsToCloud(_ service: AIService) -> Bool {
        guard let host = Self.aiURL(aiBaseURL(for: service))?.host?.lowercased() else { return !service.isLocalPreset }
        return !["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) && !host.hasSuffix(".localhost")
    }

    func rememberNames(_ names: [String]) {
        var seen = Set<String>()
        let fresh = names.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        guard !fresh.isEmpty else { return }
        let lower = Set(fresh.map { $0.lowercased() })
        let updated = Array((fresh + knownNames.filter {
            !lower.contains($0.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased())
        }).prefix(200))
        if updated != knownNames { knownNames = updated }
    }

    /// Namen aus den Vorschlägen entfernen (Schreibweise/Leerzeichen egal).
    func forgetName(_ name: String) {
        let key = VoiceProfileStore.key(name)
        let updated = knownNames.filter { VoiceProfileStore.key($0) != key }
        if updated != knownNames { knownNames = updated }
    }

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.serverURL = defaults.string(forKey: Key.serverURL) ?? "http://127.0.0.1:8100"
        self.provider = defaults.string(forKey: Key.provider).flatMap(TranscriptionProvider.init(rawValue:)) ?? .server
        self.serverAPIKey = Self.migrateServerKey(defaults)
        self.elevenLabsAPIKey = Keychain.read(TranscriptionProvider.elevenLabs.keychainAccount) ?? ""
        self.deepgramAPIKey = Keychain.read(TranscriptionProvider.deepgram.keychainAccount) ?? ""
        self.elevenLabsModel = defaults.string(forKey: Key.elevenLabsModel) ?? ""
        self.deepgramModel = defaults.string(forKey: Key.deepgramModel) ?? ""
        self.cloudLanguage = defaults.string(forKey: Key.cloudLanguage) ?? ""
        self.cancelEcho = defaults.bool(forKey: Key.cancelEcho)
        self.micGain = min(3, max(0, defaults.object(forKey: Key.micGain) as? Double ?? 1.0))
        self.autoRecord = defaults.object(forKey: Key.autoRecord) as? Bool ?? true
        self.autoRecordBrowsers = defaults.bool(forKey: Key.autoRecordBrowsers)
        self.recordingsPath = defaults.string(forKey: Key.recordingsPath) ?? ""
        self.transcriptsPath = defaults.string(forKey: Key.transcriptsPath) ?? ""
        let fullName = NSFullUserName()
        self.myName = defaults.string(forKey: Key.myName)
            ?? String(fullName.split(separator: " ").first ?? Substring(fullName))
        self.useCalendar = defaults.object(forKey: Key.useCalendar) as? Bool ?? true
        self.knownNames = defaults.stringArray(forKey: Key.knownNames) ?? []
        self.voiceProfilesEnabled = defaults.object(forKey: Key.voiceProfiles) as? Bool ?? true
        self.postTranscriptCommand = defaults.string(forKey: Key.postTranscriptCommand) ?? ""
        self.recordingRetentionDays = max(0, defaults.integer(forKey: Key.retentionDays))
        self.aiEnabled = defaults.bool(forKey: Key.aiEnabled)
        let service = defaults.string(forKey: Key.aiService).flatMap(AIService.init(rawValue:)) ?? .ollama
        self.aiService = service
        self.aiAPIKey = Keychain.read(service.keychainAccount) ?? ""
        self.aiBaseURLs = defaults.dictionary(forKey: Key.aiBaseURLs) as? [String: String] ?? [:]
        self.aiModels = defaults.dictionary(forKey: Key.aiModels) as? [String: String] ?? [:]
        self.aiContexts = defaults.dictionary(forKey: Key.aiContexts) as? [String: Int] ?? [:]
        self.aiAutoTitle = defaults.object(forKey: Key.aiAutoTitle) as? Bool ?? true
        self.aiAutoSummary = defaults.object(forKey: Key.aiAutoSummary) as? Bool ?? true
        self.aiTitlePrompt = defaults.string(forKey: Key.aiTitlePrompt) ?? ""
        self.aiSummaryPrompt = defaults.string(forKey: Key.aiSummaryPrompt) ?? ""
        self.localPipelinePath = defaults.string(forKey: Key.localPipelinePath) ?? ""
        self.localProgramPath = defaults.string(forKey: Key.localProgramPath) ?? ""
        self.localModelPath = defaults.string(forKey: Key.localModelPath) ?? ""
        self.localReleaseRepo = defaults.string(forKey: Key.localReleaseRepo) ?? ""
        self.localModels = defaults.dictionary(forKey: Key.localModels) as? [String: String] ?? [:]
    }

    /// Server-API-Key: früher Klartext in den UserDefaults (`apiKey`) → einmalig in den
    /// Schlüsselbund verschieben und aus den UserDefaults löschen (erst nach erfolgreichem Speichern).
    private static func migrateServerKey(_ defaults: UserDefaults) -> String {
        let account = TranscriptionProvider.server.keychainAccount
        let stored = Keychain.read(account)
        if let legacy = defaults.string(forKey: Key.legacyAPIKey) {
            if legacy.isEmpty || stored != nil || Keychain.write(legacy, account: account) {
                defaults.removeObject(forKey: Key.legacyAPIKey)
                if !legacy.isEmpty { Log.notice(.app, "API-Key aus den UserDefaults in den Schlüsselbund verschoben") }
            }
            return stored ?? legacy
        }
        return stored ?? ""
    }

    func apiKey(for provider: TranscriptionProvider) -> String {
        let key: String
        switch provider {
        case .server: key = serverAPIKey
        case .local: return ""
        case .elevenLabs: key = elevenLabsAPIKey
        case .deepgram: key = deepgramAPIKey
        }
        return key.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Modell für den Anbieter (eingetragen oder Standard; Server: nil = geladenes Modell).
    func model(for provider: TranscriptionProvider) -> String? {
        let custom: String
        switch provider {
        case .server, .local: return nil
        case .elevenLabs: custom = elevenLabsModel
        case .deepgram: custom = deepgramModel
        }
        return custom.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? provider.defaultModel
    }

    var recordingsRoot: URL { Self.directoryURL(recordingsPath) ?? AppConstants.defaultRecordingsRoot }
    var transcriptsRoot: URL? { Self.directoryURL(transcriptsPath) }

    /// Pfad-String (auch mit "~") → Ordner-URL; leer → nil.
    static func directoryURL(_ path: String) -> URL? {
        let p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return nil }
        return URL(fileURLWithPath: (p as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    }

    /// Server-URL als URL (ohne trailing Slash), sonst nil.
    var serverURLAsURL: URL? {
        var s = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return URL(string: s)
    }
}
