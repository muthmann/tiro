import Combine
import Foundation

/// KI-Titel und -Zusammenfassung für Transkripte: wann sie laufen, Status fürs UI.
///
/// - **Titel:** direkt nach dem Transkript, nur wenn der Titel noch leer ist (kein Kalendertitel,
///   nichts getippt) – geprüft vor dem Start und noch einmal vor dem Setzen.
/// - **Zusammenfassung:** direkt nach dem Transkript, wenn keine Sprecher offen sind; sonst,
///   sobald der letzte offene Sprecher benannt ist (8 s nach der letzten Namensänderung – Namen
///   werden Buchstabe für Buchstabe gespeichert). Wartende Meetings überleben einen Neustart.
///   Werden Namen später geändert, gilt die Zusammenfassung als veraltet (kein automatisches Neu-Erzeugen).
/// - Aufrufe laufen nacheinander (lokale Modelle) und unabhängig von der Transkription; Fehler
///   landen in `onError` (Fehlerzeile im Menü) und blockieren nichts.
///
/// Nur vom Haupt-Thread benutzen.
final class AIAssistant: ObservableObject {
    enum CheckState: Equatable {
        case idle, checking
        case ok(String)
        case warning(String)
        case failed(String)
    }

    /// Art der Aufgabe – die Ansichten unterscheiden daran Titel und Zusammenfassung
    /// (nicht am übersetzten Statustext).
    enum Job: Equatable {
        case title, summary

        /// Statustext fürs Menü, optional mit Fortschritt („Teil 2/5“).
        func status(step: String? = nil) -> String {
            switch (self, step) {
            case (.title, nil): return String(localized: "Suggesting title …")
            case let (.title, step?): return String(localized: "Suggesting title (\(step)) …")
            case (.summary, nil): return String(localized: "Creating summary …")
            case let (.summary, step?): return String(localized: "Creating summary (\(step)) …")
            }
        }

        var failureMessage: String {
            switch self {
            case .title: return String(localized: "AI title failed")
            case .summary: return String(localized: "AI summary failed")
            }
        }
    }

    /// Laufende Aufgabe pro Session (Statustext).
    @Published private(set) var busy: [String: String] = [:]
    /// Laufende Aufgabe pro Session (Art).
    @Published private(set) var busyTask: [String: Job] = [:]
    /// Letzter Fehler pro Session.
    @Published private(set) var errors: [String: String] = [:]
    /// Modelle des gewählten Dienstes (nach „Prüfen“).
    @Published private(set) var models: [LLMModelInfo] = []
    @Published private(set) var check: CheckState = .idle

    /// Fehlermeldung fürs Menü.
    var onError: ((String) -> Void)?

    private let settings: Settings
    private var chain: Task<Void, Never>?
    private var watchers: [String: AnyCancellable] = [:]
    private var checkGeneration = 0
    private var cancellables = Set<AnyCancellable>()

    private static let pendingKey = "aiPendingSummaries"
    static let namingDebounce: TimeInterval = 8

    init(settings: Settings = .shared) {
        self.settings = settings
        // Dienst gewechselt → alte Modell-Liste passt nicht mehr.
        settings.$aiService.dropFirst().removeDuplicates()
            .sink { [weak self] _ in
                self?.checkGeneration += 1
                self?.models = []
                self?.check = .idle
            }
            .store(in: &cancellables)
    }

    // MARK: - Auslöser

    /// Direkt nach einem neuen finalen Transkript.
    func transcriptSaved(_ doc: TranscriptDocument) {
        guard settings.aiEnabled else { return }
        if settings.aiAutoTitle, doc.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !doc.segments.isEmpty {
            suggestTitle(doc, onlyIfEmpty: true)
        }
        guard settings.aiAutoSummary, doc.summary == nil, !doc.segments.isEmpty else { return }
        if doc.openSpeakers.isEmpty {
            summarize(doc)
        } else {
            Log.info(.ai, "Zusammenfassung wartet auf Sprechernamen (\(doc.sessionName), \(doc.openSpeakers.count) offen)")
            setPending(doc.sessionName, true)
            watch(doc)
        }
    }

    /// Jedes geöffnete Dokument: wartet es auf Namen, Namensänderungen beobachten.
    func watch(_ doc: TranscriptDocument) {
        let name = doc.sessionName
        guard pending.contains(name), watchers[name] == nil else { return }
        watchers[name] = doc.$speakers.map { _ in () }
            .merge(with: doc.$recognized.map { _ in () })
            .dropFirst(2)
            .debounce(for: .seconds(Self.namingDebounce), scheduler: DispatchQueue.main)
            .sink { [weak self, weak doc] in
                guard let self, let doc else { return }
                guard doc.summary == nil else {
                    self.stopWaiting(name)
                    return
                }
                guard doc.openSpeakers.isEmpty else { return }
                self.stopWaiting(name)
                guard self.settings.aiEnabled, self.settings.aiAutoSummary else { return }
                Log.info(.ai, "Alle Sprecher benannt (\(name)) – Zusammenfassung startet")
                self.summarize(doc)
            }
    }

    private func stopWaiting(_ name: String) {
        setPending(name, false)
        watchers[name] = nil
    }

    // MARK: - Aufgaben

    /// Titel vorschlagen. `onlyIfEmpty`: automatischer Lauf – nur setzen, wenn der Titel bis
    /// dahin leer geblieben ist (Nutzer oder Kalender haben Vorrang).
    func suggestTitle(_ doc: TranscriptDocument, onlyIfEmpty: Bool = false) {
        let session = doc.sessionName
        guard busy[session] == nil else { return }
        enqueue(doc, task: .title, what: "Titel") { summarizer, input in
            let title = try await summarizer.title(input, template: self.settings.effectiveTitlePrompt)
            return { endpoint in
                if onlyIfEmpty && !doc.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Log.info(.ai, "KI-Titel „\(title)“ verworfen – Titel inzwischen gesetzt (\(session))")
                    return
                }
                Log.info(.ai, "KI-Titel (\(endpoint.modelLabel)): „\(title)“ (\(session))")
                doc.setAITitle(title)
            }
        }
    }

    /// Zusammenfassung erstellen (automatisch oder per „Zusammenfassen“/„Neu erzeugen“).
    func summarize(_ doc: TranscriptDocument) {
        let session = doc.sessionName
        guard busyTask[session] != .summary else { return }
        let names = doc.namePayload
        enqueue(doc, task: .summary, what: "Zusammenfassung") { summarizer, input in
            let text = try await summarizer.summary(input, template: self.settings.effectiveSummaryPrompt)
            return { endpoint in
                Log.info(.ai, "Zusammenfassung erstellt (\(endpoint.modelLabel), \(text.count) Zeichen, \(session))")
                doc.setSummary(AISummary(text: text, model: endpoint.modelLabel, createdAt: Date()), names: names)
                self.stopWaiting(session)
            }
        }
    }

    /// Reiht einen Aufruf ein. `work` läuft asynchron und liefert, was auf dem Haupt-Thread
    /// übernommen wird. `what`: Name der Aufgabe fürs Log.
    private func enqueue(_ doc: TranscriptDocument, task: Job, what: String,
                         work: @escaping (AISummarizer, AITranscriptInput) async throws -> (LLMEndpoint) -> Void) {
        let session = doc.sessionName
        let endpoint: LLMEndpoint
        do { endpoint = try settings.aiEndpoint() } catch {
            report(session, task: task, what: what, error: error)
            return
        }
        let input = AITranscriptInput.make(doc: doc, myName: settings.myName)
        errors[session] = nil
        let status = task.status()
        if busy[session] == nil {
            busy[session] = status
            busyTask[session] = task
        }
        let previous = chain
        chain = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            self.busy[session] = status
            self.busyTask[session] = task
            let started = Date()
            Log.info(.ai, "\(what) startet: \(session) → \(endpoint.modelLabel) (Kontext \(endpoint.contextTokens), ≈ \(AITokens.estimate(input.transcript)) Tokens Transkript)")
            let client = LLMClient(endpoint: endpoint)
            let summarizer = AISummarizer(
                contextTokens: endpoint.contextTokens,
                complete: { try await client.complete($0) },
                onProgress: { step in
                    DispatchQueue.main.async {
                        guard self.busy[session] != nil else { return }
                        self.busy[session] = task.status(step: step)
                    }
                })
            do {
                let apply = try await work(summarizer, input)
                apply(endpoint)
                Log.info(.ai, "\(what) fertig nach \(Int(Date().timeIntervalSince(started))) s (\(session))")
            } catch {
                self.report(session, task: task, what: what, error: error)
            }
            self.busy[session] = nil
            self.busyTask[session] = nil
        }
    }

    private func report(_ session: String, task: Job, what: String, error: Error) {
        let msg = error.localizedDescription
        Log.error(.ai, "KI-\(what) fehlgeschlagen (\(session)): \(msg)")
        errors[session] = msg
        onError?("\(task.failureMessage): \(msg)")
    }

    // MARK: - Einstellungen: Verbindung prüfen

    /// Modell-Liste holen (prüft URL und Key).
    func refreshModels() {
        checkGeneration += 1
        let generation = checkGeneration
        let endpoint: LLMEndpoint
        do { endpoint = try settings.aiEndpoint(needsModel: false) } catch {
            check = .failed(error.localizedDescription)
            return
        }
        check = .checking
        Task { @MainActor [weak self] in
            do {
                let list = try await LLMClient(endpoint: endpoint).listModels()
                guard let self, generation == self.checkGeneration else { return }
                self.models = list
                let service = endpoint.service
                if self.settings.aiModel(for: service).isEmpty, list.count == 1 {
                    self.choose(list[0])
                }
                let model = self.settings.aiModel(for: service)
                if list.isEmpty {
                    self.check = .warning(service == .ollama
                        ? String(localized: "Connected, but no model installed (in Terminal: ollama pull <model>)")
                        : String(localized: "Connected, but no chat model available"))
                } else if !model.isEmpty, !list.contains(where: { $0.id == model }) {
                    self.check = .warning(String(localized: "Connected · model “\(model)” not in the list (\(list.count) available)"))
                } else {
                    self.check = .ok(String(localized: "Connected · \(list.count) models"))
                }
                Log.info(.ai, "\(service.displayName): \(list.count) Modelle")
            } catch {
                guard let self, generation == self.checkGeneration else { return }
                self.models = []
                self.check = .failed(error.localizedDescription)
                Log.warning(.ai, "\(endpoint.service.displayName): Prüfen fehlgeschlagen: \(error.localizedDescription)")
            }
        }
    }

    /// Modell aus der Liste wählen; meldet der Anbieter das Kontextfenster, wird es übernommen.
    func choose(_ model: LLMModelInfo) {
        let service = settings.aiService
        settings.aiModels[service.rawValue] = model.id
        if let ctx = model.contextTokens { settings.aiContexts[service.rawValue] = ctx }
        if case .warning = check { check = .ok(String(localized: "Connected · \(models.count) models")) }
    }

    // MARK: - Wartende Zusammenfassungen (UserDefaults)

    private var pending: [String] { UserDefaults.standard.stringArray(forKey: Self.pendingKey) ?? [] }

    private func setPending(_ session: String, _ on: Bool) {
        var list = pending.filter { $0 != session }
        if on { list.insert(session, at: 0) }
        UserDefaults.standard.set(Array(list.prefix(20)), forKey: Self.pendingKey)
    }
}
