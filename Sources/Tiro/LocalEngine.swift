import Foundation
import Darwin

/// Lebenszyklus der lokalen Engine (`nemo-speech serve` auf 127.0.0.1, Anbieter „Auf diesem Mac“).
///
/// - Startet nur, wenn etwas zu transkribieren ist (`acquire`), auf einem freien Port; wartet
///   auf `GET /health` (großzügiges Zeitlimit: Modelle laden).
/// - Ausgabe der Engine → `~/Library/Logs/Tiro/engine.log` (gekürzt, sobald > 5 MB).
/// - Nach `idleTimeout` ohne Benutzer (`release`) und beim Beenden der App: SIGTERM, nach der
///   Gnadenfrist SIGKILL. Immer höchstens eine Instanz; ein Absturz setzt `.failed` (kein
///   erneuter Start, bis wieder jemand die Engine braucht).
/// - PID-Datei: Stirbt Tiro, ohne die Engine zu beenden, wird sie beim nächsten Start beendet.
@MainActor
final class LocalEngine: ObservableObject {
    struct Config: Equatable {
        var binary: URL
        /// `NEMO_SPEECH_MODEL_DIR`, nil = Standard der Pipeline.
        var modelDir: URL?
        /// Modellname der Pipeline oder Pfad zu einer GGUF-Datei.
        var asrModel: String
        var diarizationModel: String
        var speakerModel: String?

        /// `apiKey`: Zufallsschlüssel pro Start – andere Programme (auch Webseiten im Browser)
        /// können die Engine so nicht benutzen. `--no-ui`: keine Browser-Spielwiese.
        func arguments(port: Int, apiKey: String? = nil) -> [String] {
            var args = ["serve", "--host", "127.0.0.1", "--port", String(port), "--no-ui",
                        EngineTask.asr.serveOption, asrModel,
                        EngineTask.diarization.serveOption, diarizationModel]
            if let speakerModel { args += [EngineTask.speaker.serveOption, speakerModel] }
            if let apiKey { args += ["--api-key", apiKey] }
            return args
        }

        var environment: [String: String] { EngineCLI(binary: binary, modelDir: modelDir).environment }
    }

    enum State: Equatable {
        case stopped, starting
        case running(port: Int)
        case failed(String)
    }

    static let shared = LocalEngine()

    @Published private(set) var state: State = .stopped
    /// Nach so vielen Sekunden ohne Benutzer stoppen.
    var idleTimeout: TimeInterval = 120
    /// Höchstens so lange auf `/health` warten (Modelle laden, Metal-Shader beim ersten Start).
    var startTimeout: TimeInterval = 300
    /// Zwischen SIGTERM und SIGKILL.
    var gracePeriod: TimeInterval = 5

    let logURL: URL
    let pidURL: URL?
    private(set) var config: Config?
    private var process: Process?
    private var startTask: Task<String, Error>?
    private var users = 0
    private var idleTask: Task<Void, Never>?
    /// Prozesse, die absichtlich beendet werden (kein „Absturz“).
    private var stopping = Set<ObjectIdentifier>()

    nonisolated static let maxLogBytes: UInt64 = 5 * 1024 * 1024
    nonisolated static var defaultLogURL: URL { Log.directory.appendingPathComponent("engine.log") }
    nonisolated static var defaultPidURL: URL {
        AppConstants.defaultRecordingsRoot.deletingLastPathComponent().appendingPathComponent("engine.pid")
    }

    init(logURL: URL = LocalEngine.defaultLogURL, pidURL: URL? = LocalEngine.defaultPidURL) {
        self.logURL = logURL
        self.pidURL = pidURL
    }

    var baseURL: String? {
        if case let .running(port) = state { return "http://127.0.0.1:\(port)" }
        return nil
    }

    /// Schlüssel der laufenden Engine (`Authorization: Bearer`).
    private(set) var apiKey = ""

    var isRunning: Bool { process?.isRunning == true }
    /// Gerade in Benutzung (Transkription, Stimmanalyse).
    var inUse: Bool { users > 0 }

    // MARK: - Benutzen

    /// Engine (falls nötig) starten und als benutzt markieren → Basis-URL. Danach `release()`.
    /// Läuft sie mit anderer Konfiguration und benutzt sie niemand sonst, startet sie neu.
    func acquire(_ config: Config) async throws -> String {
        users += 1
        idleTask?.cancel()
        idleTask = nil
        do {
            return try await ensureRunning(config)
        } catch {
            release()
            throw error
        }
    }

    /// Benutzung beenden; ist niemand mehr dran, stoppt die Engine nach `idleTimeout`.
    func release() {
        users = max(0, users - 1)
        guard users == 0, process != nil else { return }
        idleTask?.cancel()
        let timeout = idleTimeout
        Log.debug(.engine, "Engine frei – Stopp in \(Int(timeout)) s, falls niemand sie braucht")
        idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard let self, !Task.isCancelled, self.users == 0, self.process != nil else { return }
            Log.info(.engine, "Engine \(Int(timeout)) s unbenutzt – wird beendet")
            self.stop()
        }
    }

    private func ensureRunning(_ config: Config) async throws -> String {
        if let task = startTask {
            let url = try await task.value
            if self.config == config || users > 1 { return url }
        }
        if let url = baseURL, isRunning {
            if self.config == config { return url }
            if users > 1 {
                Log.warning(.engine, "Engine-Einstellungen geändert, Engine wird aber gerade benutzt – läuft unverändert weiter")
                return url
            }
            Log.info(.engine, "Engine-Einstellungen geändert – Neustart")
            await stopAndWait()
        }
        let task = Task { @MainActor in try await self.launch(config) }
        startTask = task
        defer { startTask = nil }
        return try await task.value
    }

    // MARK: - Starten

    private func launch(_ config: Config) async throws -> String {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: config.binary.path) else { throw EngineError.notInstalled }
        let port: Int
        do { port = try Self.freePort() } catch {
            throw EngineError.startFailed(String(localized: "no free port"))
        }
        let key = UUID().uuidString + UUID().uuidString
        let args = config.arguments(port: port, apiKey: key)
        let shownArgs = config.arguments(port: port, apiKey: "***").joined(separator: " ")
        Self.trimLog(logURL)
        let log = try Self.openLog(logURL)
        let header = "\n==== \(Date().formatted(.iso8601)) Tiro startet: \(config.binary.path) \(shownArgs)"
            + (config.modelDir.map { " (NEMO_SPEECH_MODEL_DIR=\($0.path))" } ?? "") + "\n"
        try? log.write(contentsOf: Data(header.utf8))

        let p = Process()
        p.executableURL = config.binary
        p.arguments = args
        p.environment = config.environment
        p.currentDirectoryURL = config.binary.deletingLastPathComponent()
        p.standardOutput = log
        p.standardError = log
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.exited(proc) } }
        }
        state = .starting
        do {
            try p.run()
        } catch {
            try? log.close()
            let e = EngineError.startFailed(error.localizedDescription)
            state = .failed(e.localizedDescription)
            Log.error(.engine, "Engine nicht startbar", error: error)
            throw e
        }
        try? log.close()   // das Kind hat eigene Deskriptoren
        process = p
        self.config = config
        apiKey = key
        writePid(p.processIdentifier)
        Log.notice(.engine, "Engine startet (PID \(p.processIdentifier), Port \(port)): \(config.binary.path) \(shownArgs)")

        let base = "http://127.0.0.1:\(port)"
        let started = Date()
        let deadline = started.addingTimeInterval(startTimeout)
        while Date() < deadline {
            guard p.isRunning else {
                // Beim Laden abgestürzt (Modell fehlt/kaputt, Port belegt …).
                process = nil
                self.config = nil
                removePid()
                let e = EngineError.exited(code: p.terminationStatus, detail: Self.logTail(logURL))
                state = .failed(e.localizedDescription)
                Log.error(.engine, "Engine beim Start beendet (Status \(p.terminationStatus)): \(Self.logTail(logURL))")
                throw e
            }
            if await Self.probe(base, apiKey: key) {
                state = .running(port: port)
                Log.notice(.engine, "Engine bereit nach \(String(format: "%.1f", Date().timeIntervalSince(started))) s (\(base))")
                return base
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        Log.error(.engine, "Engine nach \(Int(startTimeout)) s nicht bereit – wird beendet")
        stop()
        process = nil   // Ende nicht mehr als „gestoppt“ melden – der Fehler bleibt stehen
        self.config = nil
        removePid()
        let e = EngineError.startTimeout(seconds: Int(startTimeout))
        state = .failed(e.localizedDescription)
        throw e
    }

    /// `GET /health` mit kurzem Zeitlimit, ohne Log-Rauschen während des Starts.
    nonisolated private static let probeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2
        cfg.timeoutIntervalForResource = 3
        return URLSession(configuration: cfg)
    }()

    nonisolated static func probe(_ base: String, apiKey: String) async -> Bool {
        guard let url = URL(string: base + "/health") else { return false }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        guard let (_, resp) = try? await probeSession.data(for: req) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    private func exited(_ p: Process) {
        let intentional = stopping.remove(ObjectIdentifier(p)) != nil
        guard p === process else { return }
        process = nil
        config = nil
        idleTask?.cancel()
        idleTask = nil
        removePid()
        if intentional {
            state = .stopped
            Log.info(.engine, "Engine beendet")
        } else {
            let e = EngineError.exited(code: p.terminationStatus, detail: Self.logTail(logURL))
            state = .failed(e.localizedDescription)
            Log.error(.engine, "Engine unerwartet beendet (Status \(p.terminationStatus), Grund \(p.terminationReason == .uncaughtSignal ? "Signal" : "Exit")): \(Self.logTail(logURL))")
        }
    }

    // MARK: - Stoppen

    /// SIGTERM, nach `gracePeriod` SIGKILL (asynchron).
    func stop() {
        idleTask?.cancel()
        idleTask = nil
        guard let p = process, p.isRunning else { return }
        stopping.insert(ObjectIdentifier(p))
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + gracePeriod) {
            if p.isRunning {
                Log.warning(.engine, "Engine reagiert nicht auf SIGTERM – SIGKILL (PID \(pid))")
                kill(pid, SIGKILL)
            }
        }
    }

    /// Stoppen und warten, bis der Prozess weg ist.
    func stopAndWait() async {
        guard process != nil else { return }
        stop()
        let deadline = Date().addingTimeInterval(gracePeriod + 2)
        while process != nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Beim Beenden der App: synchron, höchstens `gracePeriod` (+ kurz für SIGKILL).
    func stopNow() {
        idleTask?.cancel()
        idleTask = nil
        guard let p = process else { return }
        stopping.insert(ObjectIdentifier(p))
        if p.isRunning { p.terminate() }
        let deadline = Date().addingTimeInterval(gracePeriod)
        while p.isRunning, Date() < deadline { usleep(50_000) }
        if p.isRunning {
            Log.warning(.engine, "Engine beim Beenden nicht reagiert – SIGKILL")
            kill(p.processIdentifier, SIGKILL)
            usleep(100_000)
        }
        process = nil
        config = nil
        state = .stopped
        removePid()
        Log.info(.engine, "Engine mit Tiro beendet")
    }

    /// Fehlerzustand zurücksetzen (z. B. „Prüfen“), solange nichts läuft.
    func clearFailure() {
        if case .failed = state, process == nil { state = .stopped }
    }

    // MARK: - PID-Datei

    private func writePid(_ pid: Int32) {
        guard let pidURL else { return }
        try? FileManager.default.createDirectory(at: pidURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "\(pid)\n".write(to: pidURL, atomically: true, encoding: .utf8)
    }

    private func removePid() {
        guard let pidURL else { return }
        try? FileManager.default.removeItem(at: pidURL)
    }

    /// Engine einer früheren Tiro-Instanz (Absturz) beenden – nur, wenn die PID wirklich zu
    /// einem `nemo-speech` gehört.
    func cleanUpOrphan() {
        guard process == nil, let pidURL,
              let text = try? String(contentsOf: pidURL, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return }
        removePid()
        guard kill(pid, 0) == 0 else { return }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return }
        let path = String(cString: buffer)
        guard path.hasSuffix("/nemo-speech") else { return }
        Log.warning(.engine, "Übrig gebliebene Engine einer früheren Tiro-Instanz wird beendet (PID \(pid), \(path))")
        kill(pid, SIGTERM)
    }

    // MARK: - Hilfen

    /// Freier TCP-Port auf 127.0.0.1 (Kernel wählt; kurz danach startet die Engine darauf).
    nonisolated static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EADDRINUSE) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard named == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL) }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    nonisolated static func openLog(_ url: URL) throws -> FileHandle {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        return handle
    }

    /// Über `maxLogBytes`: nur das letzte Megabyte behalten.
    nonisolated static func trimLog(_ url: URL, maxBytes: UInt64 = LocalEngine.maxLogBytes, keepBytes: UInt64 = 1024 * 1024) {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value,
              size > maxBytes, let fh = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? fh.close() }
        try? fh.seek(toOffset: size - min(size, keepBytes))
        guard var tail = try? fh.readToEnd() else { return }
        if let nl = tail.firstIndex(of: 0x0A) { tail = tail[tail.index(after: nl)...] }
        try? (Data("…(gekürzt)\n".utf8) + tail).write(to: url, options: .atomic)
    }

    /// Letzte aussagekräftige Zeilen des Logs (für Fehlermeldungen).
    nonisolated static func logTail(_ url: URL, lines: Int = 3) -> String {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        try? fh.seek(toOffset: size - min(size, 8192))
        let text = String(decoding: (try? fh.readToEnd()) ?? Data(), as: UTF8.self)
        let tail = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("====") }.suffix(lines)
        return String(tail.joined(separator: " · ").prefix(400))
    }
}
