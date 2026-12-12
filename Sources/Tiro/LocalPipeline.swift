import Foundation
import Combine

/// Anbieter „Auf diesem Mac“: Zustand der lokal installierten NeMo-Speech.cpp-Pipeline
/// (Programm, Version, Modelle, Updates) und Vorbereitung einer Transkription (fehlende Modelle
/// laden, Engine starten). Die Engine selbst steuert `LocalEngine`.
@MainActor
final class LocalPipeline: ObservableObject {
    static let shared = LocalPipeline(engine: .shared, settings: .shared)
    /// Grenze von `nemo-speech serve`, solange die Engine keine gemeldet hat.
    nonisolated static let defaultMaxAudioSeconds: Double = 3600

    enum Status: Equatable {
        case checking, notInstalled
        case modelsMissing([String])
        case ready, starting, running
        case failed(String)
    }

    /// Laufender Download/Installationsschritt (Paket).
    struct Activity: Equatable {
        var text: String
        var fraction: Double?
    }

    let engine: LocalEngine
    private let settings: Settings

    /// Programm, das Tiro startet (geprüft: ausführbar), nil = nicht installiert.
    @Published private(set) var binary: URL?
    @Published private(set) var version: String?
    /// `current` zeigt auf eine von Tiro installierte Version.
    @Published private(set) var managedByTiro = false
    /// Programm unter `<Pipeline-Ordner>/current`, aber nicht von Tiro installiert.
    @Published private(set) var foreignInstallation = false
    @Published private(set) var usesOwnProgram = false
    @Published private(set) var modelList: EngineModelList?
    /// Programm da, aber nicht lauffähig bzw. Modellliste nicht lesbar.
    @Published private(set) var problem: String?
    @Published private(set) var isChecking = false
    @Published private(set) var hasChecked = false
    @Published private(set) var latest: EngineRelease?
    @Published private(set) var releaseError: String?
    @Published private(set) var isCheckingRelease = false
    @Published private(set) var activity: Activity?
    @Published private(set) var installError: String?
    /// Modelle, die gerade geladen werden → Anteil (nil = Größe unbekannt).
    @Published private(set) var pulls: [String: Double?] = [:]
    @Published private(set) var removing = Set<String>()
    @Published private(set) var modelError: String?
    /// Zuletzt von der Engine gemeldete Grenzen (bleiben nach dem Stoppen bekannt).
    @Published var lastLimits: ServerLimits?

    private var pullTasks: [String: Task<String?, Error>] = [:]
    private var cancellables = Set<AnyCancellable>()

    init(engine: LocalEngine, settings: Settings) {
        self.engine = engine
        self.settings = settings
        engine.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - Orte

    var installer: EngineInstaller { EngineInstaller(root: settings.localPipelineRoot) }
    var cli: EngineCLI? { binary.map { EngineCLI(binary: $0, modelDir: settings.localModelDir) } }
    /// Modellordner: eingestellt, sonst wie von der Pipeline gemeldet.
    var modelDirectory: URL? {
        settings.localModelDir ?? modelList.map { URL(fileURLWithPath: $0.modelDir, isDirectory: true) }
    }

    // MARK: - Zustand

    var status: Status {
        if binary == nil {
            if let problem { return .failed(problem) }
            return hasChecked ? .notInstalled : .checking
        }
        if let problem { return .failed(problem) }
        guard modelList != nil else { return .checking }   // Modellliste wird noch gelesen
        switch engine.state {
        case .running: return .running
        case .starting: return .starting
        case let .failed(message): return .failed(message)
        case .stopped: break
        }
        let missing = missingModels(voiceProfiles: settings.voiceProfilesEnabled)
        return missing.isEmpty ? .ready : .modelsMissing(missing)
    }

    /// Kurzer Text für Statuszeile und Menü-Fuß.
    var statusText: String {
        switch status {
        case .checking: return String(localized: "checking …")
        case .notInstalled: return String(localized: "not installed")
        case let .modelsMissing(names):
            return names.count == 1 ? String(localized: "model missing") : String(localized: "\(names.count) models missing")
        case .ready: return String(localized: "ready")
        case .starting: return String(localized: "starting …")
        case .running: return String(localized: "running")
        case .failed: return String(localized: "error")
        }
    }

    var updateAvailable: Bool {
        guard managedByTiro, !usesOwnProgram, let latest, let version else { return false }
        return EngineVersion.compare(latest.version, version) == .orderedDescending
    }

    // MARK: - Modelle wählen

    static func isPath(_ selection: String) -> Bool { selection.hasPrefix("/") || selection.hasPrefix("~") }
    static func expand(_ path: String) -> String { (path as NSString).expandingTildeInPath }

    /// Modell für die Aufgabe: eingestellt, sonst Standard der Pipeline (nil = keins verfügbar).
    func selection(for task: EngineTask) -> String? {
        settings.localModel(for: task) ?? modelList?.defaultModel(for: task)?.name
    }

    func isOnDisk(_ selection: String) -> Bool {
        if Self.isPath(selection) { return FileManager.default.fileExists(atPath: Self.expand(selection)) }
        return modelList?.model(named: selection)?.downloaded == true
    }

    /// Gewählte Modelle, die noch fehlen (Stimmabdruck nur mit Stimmerkennung).
    func missingModels(voiceProfiles: Bool) -> [String] {
        var tasks: [EngineTask] = [.asr, .diarization]
        if voiceProfiles { tasks.append(.speaker) }
        return tasks.compactMap { task in
            guard let sel = selection(for: task) else { return task == .speaker ? nil : task.title }
            return isOnDisk(sel) ? nil : sel
        }
    }

    /// Ein Sprechermodell ist gewählt bzw. verfügbar (Stimmerkennung möglich).
    var speakerModelAvailable: Bool { binary != nil && selection(for: .speaker) != nil }

    /// Kennung des Sprechermodells für die Stimmprofile: Modellname der Pipeline bzw.
    /// `file:<datei>` für eine eigene GGUF-Datei (eigene Familie, s. `SpeakerEmbeddingModel`).
    func speakerTag() -> String? {
        guard let sel = selection(for: .speaker) else { return nil }
        return Self.isPath(sel) ? SpeakerEmbeddingModel.customTag(path: sel) : sel
    }

    /// Start-Konfiguration aus den Einstellungen (Sprechermodell nur, wenn es auf der Platte liegt).
    func launchConfig() throws -> LocalEngine.Config {
        guard let binary else { throw EngineError.notInstalled }
        func arg(_ task: EngineTask) throws -> String {
            guard let sel = selection(for: task) else {
                throw EngineError.commandFailed(String(localized: "The pipeline offers no model for \(task.title)."))
            }
            return Self.isPath(sel) ? Self.expand(sel) : sel
        }
        let spk = selection(for: .speaker).flatMap { isOnDisk($0) ? (Self.isPath($0) ? Self.expand($0) : $0) : nil }
        return LocalEngine.Config(binary: binary, modelDir: settings.localModelDir,
                                  asrModel: try arg(.asr), diarizationModel: try arg(.diarization),
                                  speakerModel: spk)
    }

    // MARK: - Prüfen

    /// Programm suchen, Version und Modellliste lesen (startet keine Engine).
    func refresh() async {
        guard !isChecking else {
            while isChecking { try? await Task.sleep(nanoseconds: 100_000_000) }
            return
        }
        isChecking = true
        defer { isChecking = false; hasChecked = true }
        let own = settings.localProgramURL
        let installer = self.installer
        let installed = own == nil ? installer.installed() : nil
        usesOwnProgram = own != nil
        managedByTiro = installed?.managedByTiro ?? false
        foreignInstallation = installed.map { !$0.managedByTiro } ?? false
        guard let candidate = own ?? installed?.binary else {
            reset(problem: nil)
            return
        }
        guard FileManager.default.isExecutableFile(atPath: candidate.path) else {
            reset(problem: own != nil ? String(localized: "Program not found: \(candidate.path)") : nil)
            return
        }
        let cli = EngineCLI(binary: candidate, modelDir: settings.localModelDir)
        binary = candidate
        do {
            // Version, die das Programm selbst meldet (bei Tiro-Paketen = Version des Release).
            version = try await cli.version()
            let list = try await cli.listModels()
            if list != modelList { Log.info(.engine, "Modelle: " + list.relevant.map { "\($0.name) (\($0.role), \($0.downloaded ? "geladen" : "fehlt"))" }.joined(separator: ", ")) }
            modelList = list
            problem = nil
        } catch {
            Log.error(.engine, "Engine-Prüfung (\(candidate.path))", error: error)
            problem = error.localizedDescription
        }
    }

    private func reset(problem: String?) {
        binary = nil
        version = nil
        modelList = nil
        self.problem = problem
    }

    private func refreshModels() async {
        guard let cli else { return }
        if let list = try? await cli.listModels() { modelList = list }
    }

    // MARK: - Installieren, aktualisieren, entfernen

    func checkForUpdate() async {
        guard !isCheckingRelease else { return }
        isCheckingRelease = true
        defer { isCheckingRelease = false }
        do {
            latest = try await EngineReleases.fetchLatest(repo: settings.localRepo)
            releaseError = nil
        } catch {
            Log.warning(.engine, "Release-Prüfung (\(settings.localRepo)): \(error.localizedDescription)")
            releaseError = error.localizedDescription
        }
    }

    /// Neuestes Paket laden und installieren (auch als Update).
    func installLatest() async {
        guard activity == nil, !usesOwnProgram else { return }
        installError = nil
        activity = Activity(text: String(localized: "Looking for the latest release …"), fraction: nil)
        // Download läuft weiter, wenn das Fenster in den Hintergrund geht → kein App Nap.
        let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                          reason: "Installing nemo-speech")
        defer {
            activity = nil
            ProcessInfo.processInfo.endActivity(awake)
        }
        do {
            let release = try await EngineReleases.fetchLatest(repo: settings.localRepo)
            latest = release
            releaseError = nil
            if engine.isRunning {
                guard !engine.inUse else { throw EngineError.commandFailed(String(localized: "The engine is transcribing right now – please try again afterwards.")) }
                await engine.stopAndWait()
            }
            activity = Activity(text: String(localized: "Downloading \(release.version) …"), fraction: 0)
            let size = release.assetSize
            try await installer.install(release: release, progress: { [weak self] done, total in
                Task { @MainActor in self?.downloadProgress(done, total ?? (size > 0 ? size : nil)) }
            }, status: { [weak self] text in
                Task { @MainActor in self?.activity = Activity(text: text, fraction: nil) }
            })
        } catch {
            Log.error(.engine, "Installation fehlgeschlagen", error: error)
            installError = error.localizedDescription
        }
        await refresh()
    }

    private func downloadProgress(_ done: Int64, _ total: Int64?) {
        guard activity != nil else { return }
        let text: String
        if let total {
            text = String(localized: "Downloading: \(ByteCountFormatter.string(fromByteCount: done, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
        } else {
            text = String(localized: "Downloading: \(ByteCountFormatter.string(fromByteCount: done, countStyle: .file))")
        }
        activity = Activity(text: text, fraction: total.map { Double(done) / Double(max(1, $0)) })
    }

    /// Von Tiro installierte Engine entfernen; Modelle gehören der Pipeline und bleiben,
    /// außer `deleteModels`.
    func uninstall(deleteModels: Bool) async {
        guard activity == nil, managedByTiro, !usesOwnProgram else { return }
        installError = nil
        guard !engine.inUse else {
            installError = String(localized: "The engine is transcribing right now – please try again afterwards.")
            return
        }
        activity = Activity(text: String(localized: "Removing …"), fraction: nil)
        defer { activity = nil }
        await engine.stopAndWait()
        if deleteModels, let cli, let list = modelList {
            for m in list.models where m.downloaded {
                do { try await cli.removeModel(m.name); Log.notice(.engine, "Modell gelöscht: \(m.name)") } catch {
                    Log.warning(.engine, "Modell \(m.name) nicht löschbar: \(error.localizedDescription)")
                }
            }
        }
        do { try installer.remove() } catch {
            Log.error(.engine, "Entfernen fehlgeschlagen", error: error)
            installError = error.localizedDescription
        }
        await refresh()
    }

    // MARK: - Modelle laden/löschen

    /// Modell über `nemo-speech model pull` laden. `status` bekommt Texte für das Menü.
    func pull(_ name: String, status: (@MainActor (String) -> Void)? = nil) async throws {
        if let running = pullTasks[name] {
            _ = try await running.value
            return
        }
        guard let cli else { throw EngineError.notInstalled }
        modelError = nil
        pulls[name] = .some(nil)
        Log.notice(.engine, "Modell wird geladen: \(name)")
        let task = Task<String?, Error> { [weak self] in
            try await cli.pull(name) { event in
                guard case let .progress(_, done, total) = event else { return }
                Task { @MainActor in self?.pullProgress(name, done, total, status) }
            }
        }
        pullTasks[name] = task
        let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                          reason: "Downloading model \(name)")
        defer {
            pullTasks[name] = nil
            pulls[name] = nil
            ProcessInfo.processInfo.endActivity(awake)
        }
        do {
            let path = try await task.value
            Log.notice(.engine, "Modell geladen: \(name)\(path.map { " → \($0)" } ?? "")")
        } catch {
            Log.error(.engine, "Modell \(name) nicht geladen", error: error)
            modelError = error.localizedDescription
            await refreshModels()
            throw error
        }
        await refreshModels()
    }

    private func pullProgress(_ name: String, _ done: Int64, _ total: Int64?, _ status: (@MainActor (String) -> Void)?) {
        guard pulls[name] != nil else { return }
        let fraction = total.map { min(1, Double(done) / Double(max(1, $0))) }
        let percent = fraction.map { Int($0 * 100) }
        // Nur bei neuem Prozentwert aktualisieren (viele Zeilen pro Sekunde).
        if let old = pulls[name], let o = old, let p = percent, Int(o * 100) == p { return }
        pulls[name] = .some(fraction)
        if let percent {
            status?(String(localized: "Downloading model \(name) (\(percent) %) …"))
        }
    }

    func removeModel(_ name: String) async {
        guard let cli, !removing.contains(name) else { return }
        modelError = nil
        if engine.isRunning {
            guard !engine.inUse else {
                modelError = String(localized: "The engine is transcribing right now – please try again afterwards.")
                return
            }
            await engine.stopAndWait()
        }
        removing.insert(name)
        defer { removing.remove(name) }
        do {
            try await cli.removeModel(name)
            Log.notice(.engine, "Modell gelöscht: \(name)")
        } catch {
            modelError = error.localizedDescription
        }
        await refreshModels()
    }

    // MARK: - Transkription vorbereiten

    /// Vor einer lokalen Transkription: Programm prüfen, fehlende gewählte Modelle laden, Engine
    /// starten. Rückgabe: Basis-URL, Schlüssel und Kennung des Sprechermodells (nil = keins
    /// geladen). Danach `engine.release()`.
    func prepareTranscription(voiceProfiles: Bool,
                              status: @escaping @MainActor (String) -> Void) async throws -> (baseURL: String, apiKey: String, speakerTag: String?) {
        if binary == nil || modelList == nil || problem != nil { await refresh() }
        guard binary != nil else { throw problem.map(EngineError.commandFailed) ?? EngineError.notInstalled }
        if let problem { throw EngineError.commandFailed(problem) }
        var tasks: [EngineTask] = [.asr, .diarization]
        if voiceProfiles { tasks.append(.speaker) }
        for task in tasks {
            guard let sel = selection(for: task) else {
                if task == .speaker { continue }
                throw EngineError.commandFailed(String(localized: "The pipeline offers no model for \(task.title)."))
            }
            if Self.isPath(sel) {
                guard isOnDisk(sel) else { throw EngineError.modelFileMissing(Self.expand(sel)) }
                continue
            }
            guard !isOnDisk(sel) else { continue }
            status(String(localized: "Downloading model \(sel) …"))
            do {
                try await pull(sel, status: status)
            } catch where task == .speaker {
                // Ohne Stimmabdruck geht es weiter – nur ohne Stimmerkennung.
                Log.warning(.engine, "Sprechermodell fehlt – Transkription ohne Stimmerkennung: \(error.localizedDescription)")
            }
        }
        let config = try launchConfig()
        if engine.baseURL == nil || engine.config != config { status(String(localized: "Starting local engine …")) }
        let url = try await engine.acquire(config)
        return (url, engine.apiKey, config.speakerModel != nil ? speakerTag() : nil)
    }
}

/// Stimm-Embeddings über die lokale Engine („Stimmen analysieren“) – startet sie bei Bedarf.
struct LocalEmbeddingSource: SpeakerEmbeddingSource {
    let client: TranscriptionClient
    let modelName: String?

    func embedding(clip: URL) async throws -> SpeakerEmbedding {
        let pipeline = await LocalPipeline.shared
        let prepared = try await pipeline.prepareTranscription(voiceProfiles: true) { _ in }
        do {
            let e = try await client.speakerEmbedding(clip: clip, serverURL: prepared.baseURL, apiKey: prepared.apiKey)
            await pipeline.engine.release()
            return e
        } catch {
            await pipeline.engine.release()
            throw error
        }
    }
}
