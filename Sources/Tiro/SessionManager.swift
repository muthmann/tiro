import Foundation
import AppKit
import AVFoundation
import Combine

/// Orchestriert Meeting-Sessions: Auto-Start/-Stop über den `MeetingDetector`,
/// Capture-Pipeline (Tap + Mic → Mix → WAV), serielle Uploads.
///
/// - **Auto:** Startet, sobald der Detector ein laufendes Meeting meldet (Mic + Audio der
///   Meeting-App aktiv) – nicht schon beim App-Start von Webex/Teams/Zoom. Stoppt, wenn
///   das Meeting endet. Nach manuellem Stopp wird für dasselbe Meeting nicht neu gestartet.
/// - **Manuell:** Start/Stop nur über das Menü (Detector stoppt eine manuelle Session nicht).
///
/// Modell (s. docs/research.md): Aufnahme nach `meeting.wav`; am Meeting-Ende wird das
/// komplette `meeting.wav` in einem Durchgang transkribiert (Sprecher-Nummern damit über
/// das ganze Meeting konsistent). `meeting.wav` bleibt immer. Die Finalisierung läuft im Hintergrund weiter – eine
/// neue Aufnahme (Folge-Meeting) kann sofort starten.
///
/// Unfertige Sessions (`UnfinishedSessions`): Jede Session ist vom Aufnahme-Start bis zum
/// gespeicherten finalen Transkript registriert. Endet sie ohne Transkript (Server offline,
/// App beendet/abgestürzt), wird die Transkription beim nächsten App-Start, danach alle
/// 10 min und per „Jetzt nachholen“ fortgesetzt.
///
/// Thread-Modell: Public-API + @Published nur vom Haupt-Thread. Capture-Callbacks laufen
/// auf den Audio-Queues; Mix-/WAV-Zugriffe sind auf der AudioMixer-Queue seriell.
final class SessionManager: ObservableObject, @unchecked Sendable {
    enum State { case idle, capturing, finalizing }
    enum Trigger { case auto, manual }

    // MARK: - Status (UI, Haupt-Thread)

    @Published private(set) var isCapturing = false
    @Published private(set) var trigger: Trigger?
    @Published private(set) var pendingFinals = 0
    @Published private(set) var statusText = String(localized: "Ready") {
        didSet { showsTranscriptReady = false }
    }
    /// Status ist „Transkript fertig“ – den Sprecher-Hinweis bildet das Menü live aus dem
    /// Dokument (sonst bliebe „bitte Sprecher prüfen“ nach dem Benennen stehen).
    @Published private(set) var showsTranscriptReady = false
    @Published private(set) var lastError: String?
    @Published private(set) var warning: String?
    /// Name der laufenden Session (z. B. "2026-11-20_14-00_teams").
    @Published private(set) var sessionName: String?
    @Published private(set) var detection = MeetingDetector.Status()
    @Published private(set) var detectionText = String(localized: "Meeting detection is starting …")
    /// Sessions ohne Transkript, die auf den nächsten Versuch warten (weder laufend noch
    /// gerade in der Upload-Kette).
    @Published private(set) var unfinished: [SessionPaths] = []
    /// Zuletzt geschriebenes finales Transkript – Umbenennen im Menü, Sprecher-Fenster.
    @Published private(set) var lastTranscript: TranscriptDocument? {
        didSet {
            // Nach Umbenennen den neuen Pfad merken (überlebt Neustart).
            lastTranscriptSub = lastTranscript?.$jsonURL.sink { url in
                UserDefaults.standard.set(url.path, forKey: SessionManager.lastTranscriptKey)
            }
        }
    }
    private var lastTranscriptSub: AnyCancellable?
    /// Im Menü gewähltes älteres Meeting (nil = das letzte).
    @Published private(set) var shownTranscript: TranscriptDocument?
    /// Neueste Transkripte für die Meeting-Auswahl im Menü.
    @Published private(set) var recentTranscripts: [TranscriptSummary] = []
    /// Meeting, das das Menü zum Benennen zeigt.
    var displayedTranscript: TranscriptDocument? { shownTranscript ?? lastTranscript }
    private let transcriptIndex = TranscriptIndex()
    /// KI-Titel und -Zusammenfassung (aus, bis in den Einstellungen eingeschaltet).
    let ai = AIAssistant()
    /// Geöffnete Transkripte (schwach) – Menü und Sprecher-Fenster teilen sich so ein Objekt
    /// pro Session, statt sich gegenseitig die Datei zu überschreiben.
    private let documents = NSMapTable<NSString, TranscriptDocument>.strongToWeakObjects()
    /// Meeting-Name der laufenden (bzw. gerade finalisierten) Session – landet im Transkript.
    @Published private(set) var draftTitle = ""
    /// Teilnehmer aus dem Kalender für die laufende Session (nur Anzeige).
    @Published private(set) var draftAttendees: [String] = []
    /// Session, auf die sich `draftTitle` bezieht (bis ihr finales Transkript da ist).
    @Published private(set) var titleTarget: SessionPaths?
    /// Live-Pegel während der Aufnahme.
    let levels = LevelMonitor()
    /// Erreichbarkeit des Transkriptions-Anbieters (Server: regelmäßiger `GET /health`;
    /// Cloud: Key-Prüfung beim Start, nach Änderungen und per „Prüfen“).
    @Published private(set) var serverStatus: ServerStatus = .unknown
    /// Grund, wenn der Anbieter nicht bereit ist (z. B. „Kein API-Key eingetragen“).
    @Published private(set) var serverStatusDetail: String?
    /// Geladene Modelle des Servers (Fähigkeit → Modell), nil = unbekannt.
    @Published private(set) var serverCapabilities: [String: String]?
    /// Vom Server gemeldete Grenzen (`limits`), nil = nicht gemeldet (älterer Server).
    @Published private(set) var serverLimits: ServerLimits?
    /// Sessions, deren Stimmen gerade nachträglich analysiert werden.
    @Published private(set) var analyzingVoices = Set<String>()

    enum ServerStatus { case unknown, checking, online, offline, unauthorized }

    /// Aktueller Anbieter liefert Sprecher-Embeddings (eigener Server mit TitaNet).
    var serverSupportsVoiceProfiles: Bool { embeddingSource != nil }

    /// Fähigkeiten des eingestellten Anbieters.
    var capabilities: ProviderCapabilities {
        switch Settings.shared.provider {
        case .server: return .server(models: serverCapabilities, limits: serverLimits)
        case .local:
            // Läuft die Engine, gilt, was sie meldet; sonst die Konfiguration.
            return MainActor.assumeIsolated {
                let pipeline = LocalPipeline.shared
                if pipeline.engine.baseURL != nil, let caps = serverCapabilities {
                    return .server(models: caps, limits: serverLimits ?? pipeline.lastLimits)
                }
                return .local(speakerModel: pipeline.speakerModelAvailable, limits: pipeline.lastLimits)
            }
        case .elevenLabs: return .elevenLabs
        case .deepgram: return .deepgram
        }
    }

    /// Quelle für Stimm-Embeddings („Stimmen analysieren“) – nil, wenn der Anbieter keine liefert.
    var embeddingSource: SpeakerEmbeddingSource? {
        let settings = Settings.shared
        if settings.provider == .local {
            // Startet die Engine bei Bedarf (Sprechermodell wird dann ggf. geladen).
            return MainActor.assumeIsolated {
                let pipeline = LocalPipeline.shared
                return pipeline.speakerModelAvailable
                    ? LocalEmbeddingSource(client: client, modelName: pipeline.speakerTag()) : nil
            }
        }
        guard settings.provider == .server,
              let model = serverCapabilities?[TranscriptionClient.speakerEmbeddingCapability] else { return nil }
        return ServerEmbeddingSource(client: client, serverURL: settings.serverURL,
                                     apiKey: settings.apiKey(for: .server), modelName: model)
    }

    /// Längengrenze für Uploads: gemeldet/dokumentiert, sonst früher gelernt (nil = unbekannt).
    private static func knownLimit(provider: TranscriptionProvider, capabilities: ProviderCapabilities,
                                   limitKey: String) -> Double? {
        let learned = LearnedLimits.shared.limit(for: limitKey)
        switch (capabilities.effectiveMaxSeconds, learned) {
        case let (a?, b?): return min(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        default: return nil
        }
    }

    var state: State {
        if isCapturing { return .capturing }
        return pendingFinals > 0 ? .finalizing : .idle
    }

    // MARK: - Pipeline

    /// Alles, was zu einer laufenden Aufnahme gehört.
    private final class CaptureSession {
        let id = UUID()
        let startedAt = Date()
        let paths: SessionPaths
        let trigger: Trigger
        let tap: SystemTapCapture
        let mic: MicCapture?
        let mixer: AudioMixer
        let wav: WAVWriter
        let levelLog: LevelLog

        init(paths: SessionPaths, trigger: Trigger, tap: SystemTapCapture, mic: MicCapture?,
             mixer: AudioMixer, wav: WAVWriter, levelLog: LevelLog) {
            self.paths = paths; self.trigger = trigger; self.tap = tap; self.mic = mic
            self.mixer = mixer; self.wav = wav; self.levelLog = levelLog
        }
    }

    private let detector = MeetingDetector()
    private let client = TranscriptionClient()
    private let calendar = CalendarLookup()
    private static let lastTranscriptKey = "lastTranscriptJSON"
    private var current: CaptureSession?
    /// Nach manuellem Stopp: kein Auto-Neustart, bis das aktuelle Meeting endet.
    private var suppressAutoStart = false
    /// Serieller Upload: jeder Task wartet auf den vorherigen (Finals nacheinander).
    private var uploadTask: Task<Void, Never>?
    /// Finale Uploads, die gerade in der Kette stehen (`SessionPaths.id`) – gegen Doppel-Einreihen.
    private var queuedFinals = Set<String>()
    private var retryTimer: Timer?
    private var healthTimer: Timer?
    /// Zählt Health-Checks hoch – Ergebnisse veralteter Checks (Settings inzwischen geändert)
    /// werden verworfen.
    private var healthGeneration = 0
    /// Zuletzt geloggter Health-Zustand (nur Wechsel loggen).
    private var lastLoggedHealth: Bool?
    private var lastLoggedLocal: LocalPipeline.Status?
    private var cancellables = Set<AnyCancellable>()

    /// Abstand der automatischen Versuche für unfertige Sessions.
    static let unfinishedRetryInterval: TimeInterval = 10 * 60
    /// Abstand der automatischen Server-Health-Checks.
    static let healthCheckInterval: TimeInterval = 60

    // MARK: - Setup

    init() {
        detector.onChange = { [weak self] status in self?.detectionChanged(status) }
        ai.onError = { [weak self] message in self?.lastError = message }
        Settings.shared.$autoRecord.combineLatest(Settings.shared.$autoRecordBrowsers)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reevaluateAutoStart() }
            .store(in: &cancellables)
        // Anbieter/Server-URL/API-Key geändert → nach kurzer Tipp-Pause neu prüfen.
        let s = Settings.shared
        s.$provider.map { _ in () }
            .merge(with: s.$serverURL.map { _ in () }, s.$serverAPIKey.map { _ in () },
                   s.$elevenLabsAPIKey.map { _ in () }, s.$deepgramAPIKey.map { _ in () })
            .merge(with: s.$localPipelinePath.map { _ in () }, s.$localProgramPath.map { _ in () },
                   s.$localModelPath.map { _ in () }, s.$localModels.map { _ in () })
            .dropFirst(9)
            .handleEvents(receiveOutput: { [weak self] in
                self?.healthGeneration += 1
                self?.serverStatus = .unknown
                self?.serverStatusDetail = nil
                self?.serverCapabilities = nil
                self?.serverLimits = nil
            })
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.refreshHealth() }
            .store(in: &cancellables)
        // Lokale Engine: Zustandswechsel (Start, Stopp, Absturz, Modelle) → Status übernehmen.
        MainActor.assumeIsolated {
            LocalPipeline.shared.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, Settings.shared.provider == .local else { return }
                    MainActor.assumeIsolated { self.applyLocalStatus() }
                }
                .store(in: &cancellables)
        }
        if let path = UserDefaults.standard.string(forKey: Self.lastTranscriptKey) {
            lastTranscript = try? register(TranscriptDocument(jsonURL: URL(fileURLWithPath: path)))
        }
        refreshRecentTranscripts()
    }

    // MARK: - Transkripte im Menü (Haupt-Thread)

    /// Liste der neuesten Meetings neu einlesen (nur geänderte Dateien werden gelesen).
    func refreshRecentTranscripts() {
        let settings = Settings.shared
        // Auch der Standardort: ältere Sessions liegen dort, wenn der Ordner später geändert wurde.
        let roots = [settings.transcriptsRoot, settings.recordingsRoot, AppConstants.defaultRecordingsRoot]
            .compactMap { $0 }
        transcriptIndex.recent(limit: 8, roots: roots) { [weak self] list in
            guard let self else { return }
            if self.recentTranscripts != list {
                self.recentTranscripts = list
                Log.debug(.ui, "Meeting-Liste: " + list.map { "\($0.sessionName) „\($0.title)“ (\($0.openSpeakers) offen)" }.joined(separator: ", "))
            }
            // Nichts gemerkt (Neuinstallation, Datei verschoben) → das neueste gefundene zeigen.
            if self.lastTranscript == nil, let newest = list.first {
                self.lastTranscript = try? self.document(for: newest.jsonURL)
            }
        }
    }

    /// Meeting aus der Liste im Menü zeigen (das letzte → Auswahl zurücksetzen).
    func showInMenu(_ summary: TranscriptSummary) {
        if summary.sessionName == lastTranscript?.sessionName {
            shownTranscript = nil
            return
        }
        do {
            shownTranscript = try document(for: summary.jsonURL)
        } catch {
            lastError = String(localized: "Transcript not readable: \(summary.jsonURL.lastPathComponent)")
            Log.error(.ui, "Transkript aus der Meeting-Liste nicht lesbar", error: error)
            refreshRecentTranscripts()
        }
    }

    @discardableResult
    private func register(_ doc: TranscriptDocument) -> TranscriptDocument {
        documents.setObject(doc, forKey: doc.sessionName as NSString)
        ai.watch(doc)
        return doc
    }

    // MARK: - Meeting-Name (Haupt-Thread)

    /// Meeting-Name für die laufende/gerade beendete Session setzen → `meta.json`.
    func setDraftTitle(_ title: String) {
        draftTitle = title
        guard let target = titleTarget else { return }
        var meta = SessionMeta.load(from: target.sessionDir)
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        meta.title = clean.isEmpty ? nil : clean
        do { try meta.save(to: target.sessionDir) } catch {
            Log.error(.session, "meta.json nicht schreibbar (\(target.sessionDir.path))", error: error)
        }
    }

    /// Kalendertermin zur Session suchen → Titel (falls noch keiner getippt) + Teilnehmer.
    private func lookUpCalendar(for paths: SessionPaths, app: MeetingApp?) {
        guard Settings.shared.useCalendar else { return }
        let calendar = self.calendar
        Task { @MainActor [weak self] in
            guard let match = await calendar.currentMeeting(app: app) else {
                Log.info(.calendar, "Kein passender Kalendertermin für \(paths.name)")
                return
            }
            guard let self, self.titleTarget?.id == paths.id else { return }
            var meta = SessionMeta.load(from: paths.sessionDir)
            meta.attendees = match.attendees
            meta.calendarEvent = match.title
            if self.draftTitle.trimmingCharacters(in: .whitespaces).isEmpty, !match.title.isEmpty {
                self.draftTitle = match.title
                meta.title = match.title
            }
            self.draftAttendees = match.attendees
            do { try meta.save(to: paths.sessionDir) } catch {
                Log.error(.session, "meta.json (Kalender) nicht schreibbar", error: error)
            }
            Log.info(.calendar, "Kalender: \(match.title) (\(match.attendees.count) Teilnehmer)")
        }
    }

    /// Startet die Meeting-Erkennung und setzt unfertige Transkriptionen fort (idempotent).
    /// Vom Haupt-Thread aufrufen.
    func startMonitoring() {
        MainActor.assumeIsolated { LocalEngine.shared.cleanUpOrphan() }
        detector.start()
        updateDetectionText()
        if healthTimer == nil {
            refreshHealth()
            let timer = Timer(timeInterval: Self.healthCheckInterval, repeats: true) { [weak self] _ in
                guard let self else { return }
                // Cloud-Key nicht jede Minute prüfen – nur, solange der Dienst nicht erreichbar war.
                if Settings.shared.provider.sendsAudioToCloud,
                   self.serverStatus == .online || self.serverStatus == .unauthorized { return }
                self.refreshHealth(background: true)
            }
            RunLoop.main.add(timer, forMode: .common)
            healthTimer = timer
        }
        guard retryTimer == nil else { return }
        resumeUnfinished()
        let timer = Timer(timeInterval: Self.unfinishedRetryInterval, repeats: true) { [weak self] _ in
            self?.resumeUnfinished()
        }
        RunLoop.main.add(timer, forMode: .common)
        retryTimer = timer
    }

    /// Health-Check gegen den NeMo-Speech.cpp-Server – minütlich, nach Änderung von
    /// Server-URL/API-Key und per „Prüfen“ im Menü. Vom Haupt-Thread aufrufen.
    /// `background`: minütlicher Check (lokale Engine: nur `/health`, falls sie läuft).
    func refreshHealth(background: Bool = false) {
        healthGeneration += 1
        let generation = healthGeneration
        let provider = Settings.shared.provider
        if provider.sendsAudioToCloud {
            refreshCloudKey(provider, generation: generation)
            return
        }
        if provider == .local {
            refreshLocal(generation: generation, full: !background)
            return
        }
        let server = Settings.shared.serverURL
        let key = Settings.shared.apiKey(for: .server)
        guard Settings.shared.serverURLAsURL?.host != nil else {
            if serverStatus != .offline { Log.warning(.health, "Server-URL ungültig/leer („\(server)“) – offline") }
            serverStatus = .offline
            serverStatusDetail = String(localized: "Invalid server URL")
            return
        }
        // Bekannten Status beim Hintergrund-Check stehen lassen (kein Flackern im Menü).
        if serverStatus == .unknown || serverStatus == .offline { serverStatus = .checking }
        let client = self.client
        Task { @MainActor [weak self] in
            let health = await client.health(serverURL: server, apiKey: key)
            guard let self, generation == self.healthGeneration else { return }
            let ok = health.ok
            // Nur Wechsel loggen (Check läuft minütlich).
            if self.lastLoggedHealth != ok {
                self.lastLoggedHealth = ok
                Log.write(ok ? .info : .warning, .health, "Server \(server): \(ok ? "online" : "offline")")
            }
            self.serverStatus = ok ? .online : (health.unauthorized ? .unauthorized : .offline)
            self.serverStatusDetail = health.unauthorized ? String(localized: "invalid API key") : nil
            guard ok else { return }
            let models = await client.models(serverURL: server, apiKey: key)
            guard generation == self.healthGeneration else { return }
            let caps = models?.capabilities
            if caps != self.serverCapabilities {
                Log.info(.health, "Server-Modelle: \(caps.map { $0.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", ") } ?? "nicht abfragbar")")
            }
            let limits = health.limits ?? models?.limits
            if limits != self.serverLimits {
                Log.info(.health, "Server-Grenzen: \(limits.map { "max. \($0.maxAudioSeconds.map { "\(Int($0)) s" } ?? "–"), \($0.maxRequestBytes.map { "\($0) Bytes" } ?? "–")" } ?? "nicht gemeldet")")
            }
            self.serverCapabilities = caps
            self.serverLimits = limits
        }
    }

    /// Lokale Engine: Programm + Modelle prüfen (startet nichts); läuft sie, zusätzlich
    /// Modelle und Grenzen von `/v1/models`.
    private func refreshLocal(generation: Int, full: Bool) {
        let client = self.client
        Task { @MainActor [weak self] in
            let pipeline = LocalPipeline.shared
            if full {
                pipeline.engine.clearFailure()
                await pipeline.refresh()
            } else if !pipeline.hasChecked {
                await pipeline.refresh()
            }
            guard let self, generation == self.healthGeneration else { return }
            if let base = pipeline.engine.baseURL {
                let models = await client.models(serverURL: base, apiKey: pipeline.engine.apiKey)
                guard generation == self.healthGeneration else { return }
                if let models {
                    self.serverCapabilities = models.capabilities
                    self.serverLimits = models.limits
                    if let limits = models.limits { pipeline.lastLimits = limits }
                }
            }
            self.applyLocalStatus()
        }
    }

    /// Zustand der lokalen Pipeline → `serverStatus` (Anzeige liest `LocalPipeline.status`).
    @MainActor
    private func applyLocalStatus() {
        let status = LocalPipeline.shared.status
        let (newStatus, detail): (ServerStatus, String?)
        switch status {
        case .checking: (newStatus, detail) = (.checking, nil)
        case .notInstalled: (newStatus, detail) = (.offline, String(localized: "not installed"))
        case let .failed(message): (newStatus, detail) = (.offline, message)
        case .modelsMissing, .ready, .starting, .running: (newStatus, detail) = (.online, nil)
        }
        if serverStatus != newStatus { serverStatus = newStatus }
        if serverStatusDetail != detail { serverStatusDetail = detail }
        if lastLoggedLocal != status {
            lastLoggedLocal = status
            Log.info(.health, "Lokale Engine: \(LocalPipeline.shared.statusText)\(detail.map { " – \($0)" } ?? "")")
        }
    }

    /// Cloud-Anbieter: Key über einen billigen Endpunkt prüfen (kein Audio).
    private func refreshCloudKey(_ provider: TranscriptionProvider, generation: Int) {
        serverCapabilities = nil
        serverLimits = nil
        let key = Settings.shared.apiKey(for: provider)
        guard !key.isEmpty else {
            serverStatus = .offline
            serverStatusDetail = String(localized: "No API key entered")
            return
        }
        let previous = serverStatus
        serverStatus = .checking
        Task { @MainActor [weak self] in
            let error: TranscriptionError?
            switch provider {
            case .elevenLabs: error = await ElevenLabsBackend.validate(apiKey: key)
            case .deepgram: error = await DeepgramBackend.validate(apiKey: key)
            case .server, .local: error = nil
            }
            guard let self, generation == self.healthGeneration else { return }
            switch error {
            case nil:
                self.serverStatus = .online
                self.serverStatusDetail = nil
                // Key (wieder) gültig → ausgesetzte Sessions nachholen (doppelt Einreihen ist ausgeschlossen).
                if previous != .online, self.retryTimer != nil { self.resumeUnfinished() }
            case .unauthorized?:
                self.serverStatus = .unauthorized
                self.serverStatusDetail = String(localized: "invalid API key")
            case let e?:
                self.serverStatus = .offline
                self.serverStatusDetail = e.localizedDescription
            }
            Log.info(.health, "\(provider.displayName): Key-Prüfung \(error.map { $0.localizedDescription } ?? "ok")")
        }
    }

    // MARK: - Meeting-Erkennung (Haupt-Thread)

    private func detectionChanged(_ status: MeetingDetector.Status) {
        let previous = detection.activeMeeting
        detection = status
        updateDetectionText()

        if status.activeMeeting == nil {
            suppressAutoStart = false
            if let s = current, s.trigger == .auto {
                Log.notice(.session, "Meeting beendet (\(previous?.displayName ?? "?")) – Aufnahme stoppt")
                stopSession()
            }
        } else {
            reevaluateAutoStart()
        }
    }

    private func reevaluateAutoStart() {
        updateDetectionText()
        guard current == nil, let app = detection.activeMeeting else { return }
        guard !suppressAutoStart else {
            Log.debug(.session, "Auto-Start unterdrückt (manuell gestoppt) – \(app.displayName)")
            return
        }
        guard Settings.shared.autoRecord else {
            Log.info(.session, "Meeting erkannt (\(app.displayName)), Auto-Aufnahme aus – kein Start")
            return
        }
        guard app.autoRecords(browserMeetings: Settings.shared.autoRecordBrowsers) else {
            Log.info(.session, "Meeting erkannt (\(app.displayName)), Browser-Auto-Aufnahme aus – kein Start")
            return
        }
        startSession(app: app, trigger: .auto)
    }

    private func updateDetectionText() {
        // „Auto-Aufnahme aus“ zeigt der Schalter direkt darunter.
        var text = detector.description
        let settings = Settings.shared
        if let app = detection.activeMeeting, current == nil, settings.autoRecord {
            if suppressAutoStart {
                text += " · " + String(localized: "stopped manually")
            } else if !app.autoRecords(browserMeetings: settings.autoRecordBrowsers) {
                text += " · " + String(localized: "record manually")
            }
        }
        detectionText = text
    }

    // MARK: - Manuelle Steuerung (Haupt-Thread)

    /// Manuelles Starten über das Menü (unabhängig von der Erkennung).
    func startManually() {
        guard current == nil else { return }
        Log.info(.session, "Manueller Start")
        suppressAutoStart = false
        let app = detection.activeMeeting ?? detection.runningApps.first
        startSession(app: app, trigger: .manual)
    }

    /// Manuelles Stoppen über das Menü. Läuft das Meeting weiter, wird es nicht
    /// automatisch neu aufgenommen.
    func stopManually() {
        guard current != nil else { return }
        Log.info(.session, "Manueller Stopp")
        if detection.activeMeeting != nil { suppressAutoStart = true }
        stopSession()
        updateDetectionText()
    }

    /// „Jetzt nachholen“: wartende Sessions sofort erneut senden.
    func retryUnfinished() {
        lastError = nil
        resumeUnfinished(manual: true)
    }

    // MARK: - Unfertige Sessions fortsetzen (Haupt-Thread)

    /// Reiht alle registrierten Sessions ohne Transkript zur finalen Transkription ein –
    /// außer der laufenden Aufnahme und bereits eingereihten. Beim Start, alle 10 min, per Menü.
    private func resumeUnfinished(manual: Bool = false) {
        // Abgelehnter bzw. fehlender Key: nicht alle 10 min dieselbe Aufnahme hochladen –
        // erst nach Änderung des Keys (Status wird dann neu geprüft) oder per „Jetzt nachholen“.
        let provider = Settings.shared.provider
        if !manual, serverStatus == .unauthorized
            || (provider.sendsAudioToCloud && Settings.shared.apiKey(for: provider).isEmpty) {
            if !UnfinishedSessions.all().isEmpty {
                Log.info(.session, "Nachholen ausgesetzt: \(serverStatusDetail ?? "API-Key fehlt oder ungültig")")
            }
            refreshUnfinished()
            return
        }
        let fm = FileManager.default
        var resumed: [String] = []
        for paths in UnfinishedSessions.all() {
            guard paths.id != current?.paths.id, !queuedFinals.contains(paths.id) else { continue }
            let wav = paths.meetingWAV
            guard fm.fileExists(atPath: wav.path) else {
                Log.warning(.session, "Unfertige Session \(paths.name): meeting.wav fehlt – ausgetragen")
                UnfinishedSessions.remove(paths)
                continue
            }
            do {
                // Nach einem Absturz stehen die Größen im Header noch auf dem Placeholder.
                let bytes = try WAVWriter.repairHeader(at: wav)
                let bytesPerSecond = UInt64(AppConstants.outputSampleRate) * UInt64(AppConstants.outputChannels) * 2
                if bytes < bytesPerSecond {
                    Log.warning(.session, "Unfertige Session \(paths.name): weniger als 1 s Audio (\(bytes) Bytes) – ausgetragen")
                    UnfinishedSessions.remove(paths)
                    continue
                }
            } catch {
                Log.warning(.wav, "Header-Prüfung \(wav.path): \(Log.describe(error)) – sende unverändert")
            }
            enqueueFinal(paths: paths)
            resumed.append(paths.name)
        }
        refreshUnfinished()
        cleanUpRecordings()
        guard !resumed.isEmpty else { return }
        Log.notice(.session, "Transkription wird nachgeholt: \(resumed.joined(separator: ", "))")
        if !isCapturing {
            statusText = resumed.count == 1
                ? String(localized: "Resuming transcription: \(resumed[0])")
                : String(localized: "Resuming \(resumed.count) transcriptions …")
        }
    }

    /// `meeting.wav` (+ Pegel) fertig transkribierter Sessions nach der eingestellten Frist in
    /// den Papierkorb – nie die laufende oder eine unfertige Session. Transkript, Meta-Daten und
    /// Stimm-Embeddings bleiben. Beim Start, alle 10 min und nach jedem Transkript.
    private func cleanUpRecordings() {
        let days = Settings.shared.recordingRetentionDays
        guard days > 0 else { return }
        let keep = Set(UnfinishedSessions.all().map(\.id) + [current?.paths.id].compactMap { $0 }).union(queuedFinals)
        let root = Settings.shared.recordingsRoot
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let pattern = #/^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}_/#
            guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
            for dir in dirs where dir.lastPathComponent.contains(pattern) {
                guard !keep.contains(dir.standardizedFileURL.path) else { continue }
                let wav = dir.appendingPathComponent("meeting.wav")
                guard let modified = (try? fm.attributesOfItem(atPath: wav.path))?[.modificationDate] as? Date,
                      modified < cutoff else { continue }
                do {
                    try fm.trashItem(at: wav, resultingItemURL: nil)
                    try? fm.trashItem(at: dir.appendingPathComponent(LevelLog.fileName), resultingItemURL: nil)
                    Log.info(.storage, "Aufnahme älter als \(days) Tage in den Papierkorb: \(wav.path)")
                } catch {
                    Log.warning(.storage, "Aufnahme nicht in den Papierkorb verschiebbar (\(wav.path)): \(Log.describe(error))")
                }
            }
        }
    }

    private func refreshUnfinished() {
        let active = current?.paths.id
        unfinished = UnfinishedSessions.all().filter { $0.id != active && !queuedFinals.contains($0.id) }
    }

    /// Beim Beenden der App: laufende Aufnahme synchron abschließen, damit `meeting.wav`
    /// einen gültigen Header hat. Kein Upload – die Session bleibt registriert und wird
    /// beim nächsten Start transkribiert.
    func prepareForTermination() {
        detector.stop()
        MainActor.assumeIsolated { LocalEngine.shared.stopNow() }
        guard let s = current else { return }
        current = nil
        s.tap.stop()
        s.mic?.stop()
        levels.reset()
        s.mixer.syncOnMixQueue {
            s.mixer.flushOnQueue()
            do { try s.wav.close() } catch {
                Log.error(.wav, "meeting.wav beim Beenden nicht sauber geschlossen", error: error)
            }
            s.levelLog.close()
        }
        Log.notice(.session, "App beendet während Aufnahme – \(s.paths.meetingWAV.path) gesichert, Transkription beim nächsten Start")
        Log.endSessionLog()
    }

    // MARK: - Session-Start

    private func startSession(app: MeetingApp?, trigger: Trigger) {
        let settings = Settings.shared
        let paths = SessionPaths.make(date: .now, app: app?.id ?? "meeting",
                                      recordingsRoot: settings.recordingsRoot,
                                      transcriptsRoot: settings.transcriptsRoot)
        let dir = paths.sessionDir
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            fail(String(localized: "Couldn't create the recording folder (\(dir.path)): \(error.localizedDescription)"), error: error)
            return
        }
        Log.beginSessionLog(in: dir)
        Log.notice(.session, "Session \(paths.name) startet (\(trigger == .auto ? "automatisch" : "manuell"), App \(app?.displayName ?? "–"))")
        Log.info(.session, "Einstellungen: Mic-Gain \(settings.micGain), Name \(settings.myName.isEmpty ? "–" : "gesetzt"), Kalender \(settings.useCalendar), Aufnahmen \(settings.recordingsRoot.path), Transkripte \(settings.transcriptsRoot?.path ?? "wie Aufnahmen")")
        Log.info(.devices, "Geräte beim Start:\n\(AudioDeviceInfo.summary())")
        // Transkript-Ordner früh prüfen – nicht erreichbar → Hinweis, die Aufnahme selbst
        // soll daran nie scheitern.
        var pathWarnings: [String] = []
        if paths.transcriptsSeparate {
            do { try fm.createDirectory(at: paths.transcriptDir, withIntermediateDirectories: true) } catch {
                pathWarnings.append(String(localized: "Transcript folder not reachable – will retry when saving."))
            }
        }

        // Bei Startfehlern: angelegte (leere) Ordner wieder entfernen.
        let discardDirs = { try? fm.removeItem(at: dir) }

        let wav: WAVWriter
        do {
            wav = try WAVWriter(url: paths.meetingWAV)
        } catch {
            fail(String(localized: "Couldn't create meeting.wav: \(error.localizedDescription)"), error: error)
            discardDirs()
            return
        }

        // Systemaudio-Tap: alle bekannten + aktuell gesehenen Bundle-IDs der Meeting-Apps
        // (inkl. Helper wie Teams-WebView2), damit auch der Remote-Ton aus Helpern ankommt.
        let tap = SystemTapCapture()
        let tapFormat: AVAudioFormat
        do {
            let ids = detector.tapBundleIDs()
            tapFormat = try tap.prepare(bundleIDs: ids)
        } catch {
            tap.stop()
            try? wav.close()
            discardDirs()
            fail(String(localized: "System audio: \(error.localizedDescription)"), error: error)
            return
        }

        // Mic: optional – ohne Berechtigung/Gerät geht es mit Systemaudio weiter.
        var mic: MicCapture? = MicCapture()
        var micFormat: AVAudioFormat?
        var micWarning: String?
        do {
            micFormat = try mic?.prepare()
        } catch {
            Log.warning(.session, "Mic nicht verfügbar – nur Systemaudio: \(Log.describe(error))")
            micWarning = error.localizedDescription
            mic = nil
        }

        let mixer = AudioMixer(tapFormat: tapFormat, micFormat: micFormat,
                               micGain: Settings.shared.micGain,
                               cancelEcho: Settings.shared.cancelEcho)
        let levelLog = LevelLog(url: dir.appendingPathComponent(LevelLog.fileName))
        let session = CaptureSession(paths: paths, trigger: trigger, tap: tap, mic: mic,
                                     mixer: mixer, wav: wav, levelLog: levelLog)
        let levels = self.levels
        mixer.onLevels = { [levelLog] system, mic in
            levelLog.append(system: system, mic: mic)
            levels.post(system: system, mic: mic)
        }

        // Mix-Queue: WAV schreiben (seriell). Lokale Referenzen –
        // keine Zugriffe auf Haupt-Thread-State von der Audio-Queue.
        var writeErrorLogged = false
        mixer.onFrames = { [wav] frames in
            do { try wav.write(frames) } catch {
                if !writeErrorLogged {
                    writeErrorLogged = true
                    Log.error(.wav, "meeting.wav-Write fehlgeschlagen (weitere Fehler werden nicht geloggt)", error: error)
                }
            }
        }


        do {
            try tap.start { [weak mixer] buffer, time in mixer?.enqueueTap(buffer, hostTime: time) }
        } catch {
            tap.stop()
            try? wav.close()
            discardDirs()
            fail(String(localized: "System audio: \(error.localizedDescription)"), error: error)
            return
        }
        if let m = mic {
            do {
                try m.start { [weak mixer] buffer, time in mixer?.enqueueMic(buffer, hostTime: time) }
            } catch {
                Log.warning(.session, "Mic-Start fehlgeschlagen – nur Systemaudio: \(Log.describe(error))")
                micWarning = error.localizedDescription
                mixer.removeMic()
            }
        }

        current = session
        UnfinishedSessions.add(paths)
        try? SessionMeta(app: app?.id).save(to: dir)
        titleTarget = paths
        draftTitle = ""
        draftAttendees = []
        lookUpCalendar(for: paths, app: app)
        isCapturing = true
        self.trigger = trigger
        lastError = nil
        let warnings = pathWarnings + (micWarning.map { [String(localized: "System audio only – \($0)")] } ?? [])
        warning = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
        sessionName = paths.name
        let mode = trigger == .auto ? "automatisch" : "manuell"
        let source = app?.displayName ?? String(localized: "in-person conversation")
        statusText = trigger == .auto ? String(localized: "Recording (\(source), automatic)")
            : String(localized: "Recording (\(source), manual)")
        Log.notice(.session, "Aufnahme gestartet: \(dir.path) (\(mode); Transkript: \(paths.transcriptMarkdown.path))"
                   + (warnings.isEmpty ? "" : " – Hinweise: \(warnings.joined(separator: " | "))"))
    }

    // MARK: - Session-Ende

    private func stopSession() {
        guard let s = current else { return }
        current = nil
        isCapturing = false
        trigger = nil
        warning = nil
        pendingFinals += 1
        // Sofort als eingereiht markieren: Der Upload wird erst nach dem Flush auf der
        // Mix-Queue angehängt – der Retry-Timer darf die Session bis dahin nicht doppelt starten.
        queuedFinals.insert(s.paths.id)
        statusText = String(localized: "Meeting ended – uploading for final transcription …")
        Log.notice(.session, "Aufnahme stoppt: \(s.paths.name) (\(s.trigger == .auto ? "automatisch" : "manuell") gestartet, Dauer \(Int(Date().timeIntervalSince(s.startedAt))) s)")

        s.tap.stop()
        s.mic?.stop()
        levels.reset()

        // Auf der Mix-Queue (seriell zu onFrames):
        // 1. Resampler-Reste → letzte gemixte Frames ins WAV
        // 2. WAV schließen, finalen Upload (Haupt-Thread) einreihen
        s.mixer.onMixQueue { [weak self] in
            s.mixer.flushOnQueue()
            do { try s.wav.close() } catch {
                Log.error(.wav, "meeting.wav nicht sauber geschlossen", error: error)
            }
            s.levelLog.close()
            Log.info(.session, "Aufnahme abgeschlossen: \(s.paths.name) – Upload wird eingereiht")
            Log.endSessionLog()
            DispatchQueue.main.async {
                self?.enqueueUpload(paths: s.paths, countsAsPending: true)
            }
        }
    }

    // MARK: - Uploads (Haupt-Thread, serielle Kette)

    private func enqueueFinal(paths: SessionPaths) {
        pendingFinals += 1
        queuedFinals.insert(paths.id)
        enqueueUpload(paths: paths, countsAsPending: true)
    }

    /// Hängt den Upload von `meeting.wav` an die serielle Kette.
    /// Settings werden am Aufrufzeitpunkt kopiert (Task läuft asynchron weiter).
    private func enqueueUpload(paths: SessionPaths, countsAsPending: Bool) {
        let url = paths.meetingWAV
        let settings = Settings.shared
        let provider = settings.provider
        let server = settings.serverURL
        let key = settings.apiKey(for: provider)
        let model = settings.model(for: provider) ?? ""
        let language = settings.cloudLanguage.trimmingCharacters(in: .whitespaces)
        let myName = settings.myName
        let voiceProfiles = settings.voiceProfilesEnabled
        let staticCapabilities = capabilities
        let client = self.client
        let previous = uploadTask
        uploadTask = Task { [weak self] in
            await previous?.value
            // Ohne sichtbares Fenster schickt macOS Tiro in den App Nap: Haupt-Thread mit
            // Hintergrund-Priorität, Timer gebündelt. Dann brauchte das Übernehmen des Transkripts
            // (Laden, Menü-Layout) statt ~1 s bis zu 40 s. Solange transkribiert wird → wach.
            let activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Transcribing \(paths.name)")
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? -1
            let started = Date()
            var target: String
            switch provider {
            case .server: target = server
            case .local: target = String(localized: "this Mac")   // Version nach dem Start der Engine
            case .elevenLabs, .deepgram: target = "\(provider.displayName) (\(model))"
            }
            /// Lokale Engine benutzt → am Ende freigeben (Leerlauf-Stopp).
            var usesLocalEngine = false
            Log.info(.upload, "Upload startet: \(paths.name)/\(url.lastPathComponent) (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))) → \(target)")
            do {
                let backend: TranscriptionBackend
                var capabilities = staticCapabilities
                switch provider {
                case .server:
                    // Aktuelle Modelle + Grenzen holen; Stimmprofile nur mit Sprechermodell.
                    let models = await client.models(serverURL: server, apiKey: key)
                    if let models {
                        capabilities = .server(models: models.capabilities, limits: models.limits)
                    }
                    let spkModel = voiceProfiles ? models?.capabilities[TranscriptionClient.speakerEmbeddingCapability] : nil
                    backend = ServerBackend(client: client, serverURL: server, apiKey: key,
                                            speakerEmbeddings: spkModel != nil, embeddingModel: spkModel)
                case .local:
                    // Fehlende Modelle laden, Engine starten (Status im Menü), dann wie beim Server.
                    let pipeline = await LocalPipeline.shared
                    let prepared = try await pipeline.prepareTranscription(voiceProfiles: voiceProfiles) { [weak self] text in
                        guard let self, !self.isCapturing else { return }
                        self.statusText = text
                    }
                    usesLocalEngine = true
                    let version = await MainActor.run { pipeline.version }
                    target = "nemo-speech \(version ?? "?") (\(String(localized: "this Mac")))"
                    await MainActor.run { [weak self] in
                        guard let self, !self.isCapturing else { return }
                        self.statusText = String(localized: "Transcribing on this Mac: \(paths.name)")
                    }
                    let models = await client.models(serverURL: prepared.baseURL, apiKey: prepared.apiKey)
                    if let models {
                        capabilities = .server(models: models.capabilities, limits: models.limits)
                        if let limits = models.limits { await MainActor.run { pipeline.lastLimits = limits } }
                    }
                    let spk = voiceProfiles && models?.capabilities[TranscriptionClient.speakerEmbeddingCapability] != nil
                    let tag = prepared.speakerTag ?? models?.capabilities[TranscriptionClient.speakerEmbeddingCapability]
                    backend = ServerBackend(client: client, serverURL: prepared.baseURL, apiKey: prepared.apiKey,
                                            speakerEmbeddings: spk, embeddingModel: spk ? tag : nil, provider: .local)
                case .elevenLabs:
                    backend = ElevenLabsBackend(apiKey: key, model: model, language: language)
                case .deepgram:
                    backend = DeepgramBackend(apiKey: key, model: model, language: language)
                }
                let limitKey = provider == .server ? server : provider.rawValue
                var transcriber = LongAudioTranscriber(
                    backend: backend,
                    knownLimit: Self.knownLimit(provider: provider, capabilities: capabilities, limitKey: limitKey),
                    levelsURL: paths.sessionDir.appendingPathComponent(LevelLog.fileName))
                transcriber.onLimitLearned = { LearnedLimits.shared.set($0, for: limitKey) }
                transcriber.onProgress = { part, total in
                    DispatchQueue.main.async {
                        guard let self, !self.isCapturing else { return }
                        self.statusText = String(localized: "Transcribing part \(part)/\(total): \(paths.name)")
                    }
                }
                let result = try await transcriber.transcribe(wav: url)
                let speakers = Set(result.words.map(\.speaker)).count
                Log.info(.upload, "Antwort nach \(Int(Date().timeIntervalSince(started))) s: \(result.words.count) Wörter, \(speakers) Sprecher, Sprache \(result.language ?? "?")" + (result.chunks.map { ", \($0.count) Teile" } ?? ""))
                let saved = try paths.writeFinalTranscripts(result, provider: provider, source: target, myName: myName,
                                                            voiceProfiles: voiceProfiles)
                // Gespeichertes Transkript hier lesen, nicht auf dem Haupt-Thread (lange Meetings: Sekunden).
                // Danach gehört es allein dem Haupt-Thread (hier nicht mehr angefasst).
                nonisolated(unsafe) let doc = try? TranscriptDocument(jsonURL: saved.json)
                DispatchQueue.main.async {
                    self?.uploadSucceeded(paths: paths, saved: saved, document: doc, countsAsPending: countsAsPending)
                }
            } catch {
                var msg = error.localizedDescription
                // Engine abgestürzt → deren Fehler statt „Verbindung verloren“.
                if usesLocalEngine, case let .failed(m)? = await MainActor.run(body: { LocalEngine.shared.state }) as LocalEngine.State? {
                    msg = m
                }
                let unauthorized: Bool
                if case TranscriptionError.unauthorized = error { unauthorized = true } else { unauthorized = false }
                Log.error(.upload, "Upload \(paths.name) nach \(Int(Date().timeIntervalSince(started))) s fehlgeschlagen", error: error)
                DispatchQueue.main.async {
                    if unauthorized {
                        self?.serverStatus = .unauthorized
                        self?.serverStatusDetail = String(localized: "invalid API key")
                    }
                    self?.uploadFailed(paths: paths, message: msg,
                                       countsAsPending: countsAsPending)
                }
            }
            if usesLocalEngine { await LocalEngine.shared.release() }
            // Haupt-Queue ist FIFO: nach diesem Sprung ist uploadSucceeded/-Failed durch → wieder schlafen lassen.
            await MainActor.run {}
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    private func uploadSucceeded(paths: SessionPaths, saved: (markdown: URL, json: URL, fellBack: Bool),
                                 document: TranscriptDocument?, countsAsPending: Bool) {
        serverStatus = .online
        serverStatusDetail = nil
        if countsAsPending { pendingFinals = max(0, pendingFinals - 1) }
        queuedFinals.remove(paths.id)
        UnfinishedSessions.remove(paths)
        refreshUnfinished()
        transcriptSaved(document, paths: paths)
        Log.notice(.transcript, "Transkript gespeichert: \(saved.markdown.path)\(saved.fellBack ? " (Fallback: Session-Ordner)" : "")")
        if saved.fellBack {
            lastError = String(localized: "Transcript folder not writable – saved in \(paths.name)/")
        }
        if !isCapturing {
            if !saved.fellBack { lastError = nil }
            statusText = String(localized: "Transcript ready: \(saved.markdown.lastPathComponent)")
            showsTranscriptReady = true
        }
        runPostTranscriptCommand(markdown: saved.markdown, json: saved.json, paths: paths)
        cleanUpRecordings()
    }

    // MARK: - Nach dem Transkript: eigener Befehl

    /// Einstellung „Nach dem Transkript ausführen“ für ein Transkript starten (automatisch nach
    /// jedem finalen Transkript, oder per „Jetzt ausführen“ fürs letzte).
    func runPostTranscriptCommand(for doc: TranscriptDocument) {
        doc.saveNow()
        runPostTranscriptCommand(markdown: doc.markdownURL, json: doc.jsonURL, paths: nil,
                                 title: doc.title, session: doc.sessionName, audio: doc.audioURL)
    }

    private func runPostTranscriptCommand(markdown: URL, json: URL, paths: SessionPaths?,
                                          title: String? = nil, session: String? = nil, audio: URL? = nil) {
        let command = Settings.shared.postTranscriptCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        let resolvedTitle = title ?? lastTranscript?.title ?? ""
        PostTranscriptHook.run(command: command, markdown: markdown, json: json,
                               title: resolvedTitle, session: session ?? paths?.name ?? "",
                               audio: audio ?? paths?.meetingWAV) { [weak self] message in
            DispatchQueue.main.async { self?.lastError = message }
        }
    }

    // MARK: - Stimmen nachträglich analysieren (ältere Transkripte)

    /// Pro Sprecher die längsten Abschnitte (bis 60 s) aus meeting.wav schneiden und beim
    /// Server das Embedding holen. Danach: unbenannte Sprecher erkennen, bestätigte lernen.
    func analyzeVoices(_ doc: TranscriptDocument) {
        guard let audio = doc.audioURL, doc.audioAvailable, !analyzingVoices.contains(doc.sessionName) else { return }
        guard let source = embeddingSource else {
            Log.warning(.voice, "Stimmen analysieren: Anbieter liefert keine Stimm-Embeddings")
            return
        }
        let model = source.modelName
        let ranges = Dictionary(grouping: doc.segments, by: \.speaker)
            .mapValues { $0.map { (start: $0.start, end: $0.end) } }
        analyzingVoices.insert(doc.sessionName)
        Task { @MainActor [weak self] in
            var result: [Int: SpeakerEmbedding] = [:]
            var failure: String?
            for (speaker, list) in ranges.sorted(by: { $0.key < $1.key }) {
                do {
                    let clip = try WAVClip.extract(from: audio, ranges: list)
                    defer { try? FileManager.default.removeItem(at: clip.url) }
                    guard clip.seconds >= VoiceProfileStore.minSeconds else { continue }
                    var e = try await source.embedding(clip: clip.url)
                    e.seconds = clip.seconds
                    result[speaker] = e
                } catch {
                    Log.error(.voice, "Embedding für Sprecher \(speaker) (\(doc.sessionName)) fehlgeschlagen", error: error)
                    failure = error.localizedDescription
                    break
                }
            }
            self?.analyzingVoices.remove(doc.sessionName)
            if let failure {
                self?.lastError = String(localized: "Analyzing voices failed: \(failure)")
            } else {
                doc.applyEmbeddings(result, model: model)
            }
        }
    }

    /// Finales Transkript geladen → „letztes Transkript“. Ein Name, der nach dem Lesen von
    /// meta.json noch getippt wurde, wird übernommen.
    private func transcriptSaved(_ loaded: TranscriptDocument?, paths: SessionPaths) {
        defer { refreshRecentTranscripts() }
        guard let doc = loaded.map(register) else { return }
        if titleTarget?.id == paths.id {
            let typed = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if typed != doc.title { doc.title = typed }
            titleTarget = nil
            draftTitle = ""
            draftAttendees = []
        }
        lastTranscript = doc
        shownTranscript = nil
        ai.transcriptSaved(doc)
    }

    /// Fürs Sprecher-Fenster und die Meeting-Auswahl: dasselbe Objekt, wenn die Session schon
    /// offen ist (Menü, Fenster), sonst neu laden.
    func document(for json: URL) throws -> TranscriptDocument {
        let path = json.standardizedFileURL.path
        let open = (documents.objectEnumerator()?.allObjects as? [TranscriptDocument] ?? [])
            + [lastTranscript, shownTranscript].compactMap { $0 }
        if let doc = open.first(where: { $0.jsonURL.standardizedFileURL.path == path }) { return doc }
        let doc = try TranscriptDocument(jsonURL: json)
        if let existing = documents.object(forKey: doc.sessionName as NSString) { return existing }
        return register(doc)
    }

    private func uploadFailed(paths: SessionPaths, message: String, countsAsPending: Bool) {
        if countsAsPending { pendingFinals = max(0, pendingFinals - 1) }
        queuedFinals.remove(paths.id)
        refreshUnfinished()   // bleibt registriert → nächster Versuch per Timer/Menü
        lastError = String(localized: "Transcription failed (\(paths.name)): \(message)")
        if !isCapturing {
            statusText = String(localized: "Audio saved – retrying in \(Int(Self.unfinishedRetryInterval / 60)) min")
        }
    }

    private func fail(_ message: String, error: Error? = nil) {
        Log.error(.session, "Start fehlgeschlagen: \(message)" + (error.map { " – \(Log.describe($0))" } ?? ""))
        Log.endSessionLog()
        lastError = message
        statusText = String(localized: "Recording couldn't start")
    }
}
