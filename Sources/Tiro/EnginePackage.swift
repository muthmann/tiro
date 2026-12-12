import Foundation
import CryptoKit

// Anbieter „Auf diesem Mac“: Tiro lädt das macOS-Paket von NeMo-Speech.cpp aus den
// GitHub-Releases, prüft und entpackt es und verwaltet die Modelle über die Kommandozeile der
// Pipeline (`nemo-speech model …`). Tiro selbst enthält weder Engine noch Modelle.
//
// Vertrag mit der Pipeline:
// - Release-Assets `nemo-speech-<version>-macos-arm64.tar.gz` + `.sha256` („<hex>  <datei>“),
//   Archiv mit genau einem Ordner `nemo-speech-<version>-macos-arm64/` (`bin/nemo-speech`, `lib/`).
// - `nemo-speech --version`
// - `nemo-speech model list --json` → `{"model_dir", "models": [{name, role, …}]}`
// - `nemo-speech model pull <name> --progress-json` → JSON-Zeilen (progress/done/error)
// - `nemo-speech model rm <name>`
// - Modellordner per `NEMO_SPEECH_MODEL_DIR`.

// MARK: - Fehler

enum EngineError: LocalizedError, Equatable {
    case rateLimited(resetAt: Date?)
    case releaseRequest(String)
    case noMacRelease(repo: String)
    case invalidRepo(String)
    case checksumMissing
    case checksumMismatch
    case extractFailed(String)
    case versionCheckFailed(String)
    case foreignInstallation(String)
    case notInstalled
    case commandFailed(String)
    case modelPullFailed(name: String, message: String)
    case modelFileMissing(String)
    case startFailed(String)
    case exited(code: Int32, detail: String)
    case startTimeout(seconds: Int)

    var errorDescription: String? {
        switch self {
        case let .rateLimited(reset?):
            let time = reset.formatted(date: .omitted, time: .shortened)
            return String(localized: "GitHub limits requests without an account – please try again after \(time).")
        case .rateLimited(nil):
            return String(localized: "GitHub limits requests without an account – please try again later.")
        case let .releaseRequest(message): return String(localized: "Couldn't check the releases: \(message)")
        case let .noMacRelease(repo): return String(localized: "No release for Macs with Apple silicon found in \(repo).")
        case let .invalidRepo(repo): return String(localized: "Invalid release source “\(repo)” (expected: owner/repository).")
        case .checksumMissing: return String(localized: "The release has no checksum file (.sha256).")
        case .checksumMismatch: return String(localized: "The download is damaged (checksum doesn't match) – nothing was installed.")
        case let .extractFailed(message): return String(localized: "Couldn't unpack the engine: \(message)")
        case let .versionCheckFailed(message): return String(localized: "The engine doesn't start on this Mac: \(message)")
        case let .foreignInstallation(path):
            return String(localized: "\(path) wasn't installed by Tiro – Tiro doesn't change it.")
        case .notInstalled: return String(localized: "The local engine isn't installed (Settings → Transcription).")
        case let .commandFailed(message): return message
        case let .modelPullFailed(name, message): return String(localized: "Model \(name) couldn't be downloaded: \(message)")
        case let .modelFileMissing(path): return String(localized: "Model file not found: \(path)")
        case let .startFailed(message): return String(localized: "The local engine couldn't start: \(message)")
        case let .exited(code, detail):
            return detail.isEmpty
                ? String(localized: "The local engine stopped unexpectedly (exit code \(Int(code))). Details: engine.log")
                : String(localized: "The local engine stopped unexpectedly (exit code \(Int(code))): \(detail)")
        case let .startTimeout(seconds):
            return String(localized: "The local engine didn't get ready within \(seconds) s. Details: engine.log")
        }
    }
}

// MARK: - Versionen

enum EngineVersion {
    /// „v0.4.0“ → „0.4.0“.
    static func normalized(_ v: String) -> String {
        var s = v.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        return s
    }

    /// Semver-artig: Zahlen der Kernversion, dann Vorabversion („0.4.0-rc1“ < „0.4.0“).
    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        func split(_ v: String) -> (core: [Int], pre: String?) {
            let s = normalized(v)
            let parts = s.split(separator: "-", maxSplits: 1).map(String.init)
            let core = (parts.first ?? "").split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
            return (core, parts.count > 1 ? parts[1] : nil)
        }
        let (ca, pa) = split(a), (cb, pb) = split(b)
        for i in 0..<max(ca.count, cb.count) {
            let x = i < ca.count ? ca[i] : 0, y = i < cb.count ? cb[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        switch (pa, pb) {
        case (nil, nil): return .orderedSame
        case (nil, _?): return .orderedDescending
        case (_?, nil): return .orderedAscending
        case let (x?, y?): return x.compare(y, options: .numeric)
        }
    }

    /// Ausgabe von `nemo-speech --version` („nemo-speech 0.4.0 (abc123)“, „v0.4.0“, „0.4.0“) → „0.4.0“.
    static func parse(versionOutput: String) -> String? {
        let firstLine = versionOutput.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let token = firstLine.split(whereSeparator: \.isWhitespace).map(String.init)
            .first { normalized($0).first?.isNumber == true }
        return token.map(normalized)
    }
}

// MARK: - Releases (GitHub)

struct EngineRelease: Equatable {
    var tag: String
    var version: String
    var prerelease: Bool
    var publishedAt: Date?
    var assetName: String
    var assetURL: URL
    var assetSize: Int64
    var checksumURL: URL?
}

enum EngineReleases {
    static let defaultRepo = "muthmann/NeMo-Speech.cpp"
    static let platform = "macos-arm64"
    static let assetPrefix = "nemo-speech-"
    static let assetSuffix = "-\(platform).tar.gz"

    /// GitHub-REST-API; `TIRO_ENGINE_API` überschreibt sie (Tests mit lokalem Fake-Server).
    static var apiBase: URL {
        if let s = ProcessInfo.processInfo.environment["TIRO_ENGINE_API"], let url = URL(string: s), url.host != nil {
            return url
        }
        return URL(string: "https://api.github.com")!
    }

    static func isValidRepo(_ repo: String) -> Bool {
        repo.wholeMatch(of: #/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/#) != nil && !repo.contains("..")
    }

    /// „nemo-speech-0.4.0-macos-arm64.tar.gz“ → „0.4.0“.
    static func version(fromAsset name: String) -> String? {
        guard name.hasPrefix(assetPrefix), name.hasSuffix(assetSuffix) else { return nil }
        let v = String(name.dropFirst(assetPrefix.count).dropLast(assetSuffix.count))
        return v.isEmpty ? nil : v
    }

    /// Antwort von `GET /repos/<repo>/releases` → alle Releases mit macOS-Paket (ohne Entwürfe),
    /// neuestes zuerst. Vorabversionen zählen mit – Linux-CUDA-Vorabversionen ohne macOS-Paket
    /// fallen weg.
    static func parse(data: Data) throws -> [EngineRelease] {
        guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw EngineError.releaseRequest(String(localized: "unexpected answer"))
        }
        let iso = ISO8601DateFormatter()
        var out: [EngineRelease] = []
        for r in list where (r["draft"] as? Bool) != true {
            let assets = r["assets"] as? [[String: Any]] ?? []
            for a in assets {
                guard let name = a["name"] as? String, let version = version(fromAsset: name),
                      let urlString = a["browser_download_url"] as? String, let url = URL(string: urlString) else { continue }
                let checksum = assets.first { $0["name"] as? String == name + ".sha256" }
                    .flatMap { $0["browser_download_url"] as? String }.flatMap(URL.init(string:))
                out.append(EngineRelease(
                    tag: r["tag_name"] as? String ?? version, version: version,
                    prerelease: r["prerelease"] as? Bool ?? false,
                    publishedAt: (r["published_at"] as? String).flatMap(iso.date(from:)),
                    assetName: name, assetURL: url,
                    assetSize: (a["size"] as? NSNumber)?.int64Value ?? 0, checksumURL: checksum))
                break
            }
        }
        // GitHub sortiert nach Erstellung; nach Veröffentlichung sortieren (stabil).
        return out.enumerated().sorted { x, y in
            switch (x.element.publishedAt, y.element.publishedAt) {
            case let (a?, b?) where a != b: return a > b
            default: return x.offset < y.offset
            }
        }.map(\.element)
    }

    static func newest(in data: Data) throws -> EngineRelease? { try parse(data: data).first }

    /// Neuestes Release mit macOS-Paket. Öffentliche API ohne Token (60 Anfragen/h pro IP).
    static func fetchLatest(repo: String, apiBase: URL = EngineReleases.apiBase) async throws -> EngineRelease {
        guard isValidRepo(repo) else { throw EngineError.invalidRepo(repo) }
        var comps = URLComponents(url: apiBase.appendingPathComponent("repos/\(repo)/releases"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "per_page", value: "30")]
        var req = URLRequest(url: comps.url!, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Tiro", forHTTPHeaderField: "User-Agent")
        let data: Data, resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            throw EngineError.releaseRequest(error.localizedDescription)
        }
        guard let http = resp as? HTTPURLResponse else { throw EngineError.releaseRequest(String(localized: "no answer")) }
        return try latest(from: data, response: http, repo: repo)
    }

    /// Antwort der Releases-API auswerten: Ratenlimit (403/429), 404, neuestes macOS-Release.
    static func latest(from data: Data, response http: HTTPURLResponse, repo: String) throws -> EngineRelease {
        if http.statusCode == 429
            || (http.statusCode == 403 && http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0") {
            let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(Double.init)
                .map { Date(timeIntervalSince1970: $0) }
            Log.warning(.engine, "GitHub-Ratenlimit erreicht (HTTP \(http.statusCode), Reset \(reset.map { "\($0)" } ?? "?"))")
            throw EngineError.rateLimited(resetAt: reset)
        }
        if http.statusCode == 404 { throw EngineError.noMacRelease(repo: repo) }
        guard http.statusCode == 200 else {
            throw EngineError.releaseRequest("HTTP \(http.statusCode)")
        }
        guard let latest = try newest(in: data) else { throw EngineError.noMacRelease(repo: repo) }
        return latest
    }
}

// MARK: - Prüfsumme

enum Checksum {
    /// Inhalt einer `.sha256`-Datei („<hex>  <datei>“ oder nur „<hex>“) → Hex-Wert (klein).
    /// Mit `file`: Zeile zu genau dieser Datei (mehrzeilige Dateien), sonst nil.
    static func parse(_ text: String, file: String? = nil) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let hex = parts.first?.lowercased(), hex.count == 64,
                  hex.allSatisfy({ $0.isHexDigit }) else { continue }
            if let file, parts.count > 1 {
                // „*datei“ = Binärmodus (sha256sum -b).
                var name = parts[1]
                if name.hasPrefix("*") { name.removeFirst() }
                guard (name as NSString).lastPathComponent == file else { continue }
            }
            return hex
        }
        return nil
    }

    static func sha256(of url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while let block = try fh.read(upToCount: 4 << 20), !block.isEmpty { hasher.update(data: block) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Modelle

/// Aufgabe, für die Tiro ein Modell der Pipeline braucht (`role` in `model list`).
enum EngineTask: String, CaseIterable, Identifiable {
    case asr, diarization, speaker

    var id: String { rawValue }

    var title: String {
        switch self {
        case .asr: return String(localized: "Speech recognition")
        case .diarization: return String(localized: "Speaker separation")
        case .speaker: return String(localized: "Voice fingerprint")
        }
    }

    /// Option von `nemo-speech serve`.
    var serveOption: String {
        switch self {
        case .asr: return "--asr-model"
        case .diarization: return "--diar-model"
        case .speaker: return "--spk-model"
        }
    }
}

struct EngineModel: Codable, Equatable, Identifiable {
    var name: String
    var role: String
    var description: String?
    var sizeBytes: Int64?
    var downloaded: Bool
    var path: String?
    var isDefault: Bool
    var license: String?
    var source: String?

    var id: String { name }
    var task: EngineTask? { EngineTask(rawValue: role) }

    enum CodingKeys: String, CodingKey {
        case name, role, description, downloaded, path, license, source
        case sizeBytes = "size_bytes"
        case isDefault = "default"
    }

    init(name: String, role: String, description: String? = nil, sizeBytes: Int64? = nil, downloaded: Bool,
         path: String? = nil, isDefault: Bool = false, license: String? = nil, source: String? = nil) {
        self.name = name; self.role = role; self.description = description; self.sizeBytes = sizeBytes
        self.downloaded = downloaded; self.path = path; self.isDefault = isDefault
        self.license = license; self.source = source
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description)
        sizeBytes = try c.decodeIfPresent(Int64.self, forKey: .sizeBytes)
        downloaded = try c.decodeIfPresent(Bool.self, forKey: .downloaded) ?? false
        path = try c.decodeIfPresent(String.self, forKey: .path)
        isDefault = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        license = try c.decodeIfPresent(String.self, forKey: .license)
        source = try c.decodeIfPresent(String.self, forKey: .source)
    }
}

struct EngineModelList: Codable, Equatable {
    var modelDir: String
    var models: [EngineModel]

    enum CodingKeys: String, CodingKey {
        case modelDir = "model_dir"
        case models
    }

    static func parse(_ data: Data) throws -> EngineModelList {
        do { return try JSONDecoder().decode(EngineModelList.self, from: data) } catch {
            throw EngineError.commandFailed(String(localized: "Unexpected model list from the engine: \(error.localizedDescription)"))
        }
    }

    /// Modelle für Tiros Aufgaben (Spracherkennung, Sprechertrennung, Stimmabdruck).
    var relevant: [EngineModel] {
        models.filter { $0.task != nil }
            .sorted { ($0.task!.sortIndex, $0.isDefault ? 0 : 1, $0.name) < ($1.task!.sortIndex, $1.isDefault ? 0 : 1, $1.name) }
    }

    func models(for task: EngineTask) -> [EngineModel] { relevant.filter { $0.task == task } }

    /// Standard der Pipeline für die Aufgabe (sonst das erste Modell dieser Rolle).
    func defaultModel(for task: EngineTask) -> EngineModel? {
        let list = models(for: task)
        return list.first(where: \.isDefault) ?? list.first
    }

    func model(named name: String) -> EngineModel? { models.first { $0.name == name } }

    /// Belegter Platz der heruntergeladenen Modelle (Tiros Aufgaben).
    var downloadedBytes: Int64 { relevant.filter(\.downloaded).reduce(0) { $0 + ($1.sizeBytes ?? 0) } }
}

extension EngineTask {
    var sortIndex: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

/// Eine Zeile von `nemo-speech model pull <name> --progress-json`.
enum EnginePullEvent: Equatable {
    case progress(name: String, downloaded: Int64, total: Int64?)
    case done(name: String, path: String?)
    case error(String)

    static func parse(line: String) -> EnginePullEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let event = obj["event"] as? String else { return nil }
        let name = obj["name"] as? String ?? ""
        switch event {
        case "progress":
            let total = (obj["total_bytes"] as? NSNumber)?.int64Value
            return .progress(name: name, downloaded: (obj["downloaded_bytes"] as? NSNumber)?.int64Value ?? 0,
                             total: total.flatMap { $0 > 0 ? $0 : nil })
        case "done": return .done(name: name, path: obj["path"] as? String)
        case "error": return .error(obj["message"] as? String ?? line)
        default: return nil
        }
    }
}

// MARK: - Prozesse

/// Kommandozeilenprogramm ausführen und auf das Ende warten (blockiert keinen Thread des
/// Aufrufers). Optional zeilenweise Ausgabe (Fortschritt), Zeitlimit und Abbruch.
enum ProcessRunner {
    struct Output {
        var status: Int32
        var stdout: String
        var stderr: String
        /// Letzte nicht leere Zeile der Fehlerausgabe (für Fehlermeldungen).
        var lastErrorLine: String {
            (stderr.split(whereSeparator: \.isNewline).last.map(String.init) ?? stdout.split(whereSeparator: \.isNewline).last.map(String.init) ?? "")
                .trimmingCharacters(in: .whitespaces)
        }
    }

    static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
                    timeout: TimeInterval? = nil,
                    onLine: (@Sendable (String) -> Void)? = nil) async throws -> Output {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Output, Error>) in
                let group = DispatchGroup()
                let lock = NSLock()
                var stdoutData = Data(), stderrData = Data()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    var pending = Data()
                    while true {
                        let chunk = out.fileHandleForReading.availableData
                        if chunk.isEmpty { break }
                        lock.lock(); stdoutData.append(chunk); lock.unlock()
                        guard let onLine else { continue }
                        pending.append(chunk)
                        while let nl = pending.firstIndex(of: 0x0A) {
                            let line = String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)
                            pending.removeSubrange(pending.startIndex...nl)
                            if !line.isEmpty { onLine(line) }
                        }
                    }
                    if let onLine, !pending.isEmpty { onLine(String(decoding: pending, as: UTF8.self)) }
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = err.fileHandleForReading.readDataToEndOfFile()
                    lock.lock(); stderrData = data; lock.unlock()
                    group.leave()
                }
                // Ende über den terminationHandler (waitUntilExit auf einem Dispatch-Thread ohne
                // Runloop kann hängen bleiben).
                process.terminationHandler = { p in
                    DispatchQueue.global(qos: .utility).async {
                        group.wait()
                        lock.lock()
                        let result = Output(status: p.terminationStatus,
                                            stdout: String(decoding: stdoutData, as: UTF8.self),
                                            stderr: String(decoding: stderrData, as: UTF8.self))
                        lock.unlock()
                        cont.resume(returning: result)
                    }
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    // Lesende Threads beenden (EOF), dann den Fehler melden.
                    try? out.fileHandleForWriting.close()
                    try? err.fileHandleForWriting.close()
                    cont.resume(throwing: EngineError.commandFailed("\(executable.path): \(error.localizedDescription)"))
                    return
                }
                // Schreibenden Enden im eigenen Prozess schließen, sonst kommt nie EOF.
                try? out.fileHandleForWriting.close()
                try? err.fileHandleForWriting.close()
                if let timeout {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak process] in
                        if let p = process, p.isRunning { p.terminate() }
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}

// MARK: - Kommandozeile der Pipeline

struct EngineCLI {
    let binary: URL
    /// Eigener Modellordner (`NEMO_SPEECH_MODEL_DIR`), nil = Standard der Pipeline.
    let modelDir: URL?

    var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        if let modelDir { env["NEMO_SPEECH_MODEL_DIR"] = modelDir.path } else { env.removeValue(forKey: "NEMO_SPEECH_MODEL_DIR") }
        return env
    }

    private func run(_ args: [String], timeout: TimeInterval? = 60,
                     onLine: (@Sendable (String) -> Void)? = nil) async throws -> ProcessRunner.Output {
        try await ProcessRunner.run(binary, args, environment: environment, timeout: timeout, onLine: onLine)
    }

    /// `nemo-speech --version` → „0.4.0“.
    func version() async throws -> String {
        let out = try await run(["--version"], timeout: 30)
        guard out.status == 0 else {
            throw EngineError.versionCheckFailed("exit \(out.status): \(out.lastErrorLine)")
        }
        return EngineVersion.parse(versionOutput: out.stdout + "\n" + out.stderr)
            ?? out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func listModels() async throws -> EngineModelList {
        let out = try await run(["model", "list", "--json"])
        guard out.status == 0 else {
            throw EngineError.commandFailed(String(localized: "Model list failed (exit \(Int(out.status))): \(out.lastErrorLine)"))
        }
        return try EngineModelList.parse(Data(out.stdout.utf8))
    }

    /// Modell laden; `progress` bekommt jede Fortschrittszeile (anderer Thread). Rückgabe: Pfad.
    @discardableResult
    func pull(_ name: String, progress: @escaping @Sendable (EnginePullEvent) -> Void) async throws -> String? {
        /// Ergebnis aus den Fortschrittszeilen (anderer Thread).
        final class Outcome: @unchecked Sendable {
            private let lock = NSLock()
            private var path: String?
            private var failure: String?
            func record(_ event: EnginePullEvent) {
                lock.withLock {
                    switch event {
                    case let .done(_, p): path = p
                    case let .error(m): failure = m
                    case .progress: break
                    }
                }
            }
            var result: (path: String?, failure: String?) { lock.withLock { (path, failure) } }
        }
        let outcome = Outcome()
        let out = try await run(["model", "pull", name, "--progress-json"], timeout: nil) { line in
            guard let event = EnginePullEvent.parse(line: line) else { return }
            outcome.record(event)
            progress(event)
        }
        let (path, failure) = outcome.result
        if out.status != 0 || failure != nil {
            throw EngineError.modelPullFailed(name: name, message: failure ?? "exit \(out.status): \(out.lastErrorLine)")
        }
        return path
    }

    func removeModel(_ name: String) async throws {
        let out = try await run(["model", "rm", name])
        guard out.status == 0 else {
            throw EngineError.commandFailed(String(localized: "Removing model \(name) failed: \(out.lastErrorLine)"))
        }
    }
}

// MARK: - Installation

/// Installiert Pakete in `<root>/<version>/` und zeigt mit dem Symlink `<root>/current` auf die
/// aktive Version. Jeder von Tiro installierte Versionsordner bekommt eine Markierung
/// (`.installed-by-tiro`); nur solche Ordner werden aktualisiert oder entfernt.
struct EngineInstaller {
    let root: URL
    static let markerName = ".installed-by-tiro"
    static let binaryPath = "bin/nemo-speech"

    var currentLink: URL { root.appendingPathComponent("current") }
    var currentBinary: URL { currentLink.appendingPathComponent(Self.binaryPath) }

    struct Installed: Equatable {
        /// Aufgelöster Versionsordner.
        var directory: URL
        /// Version aus der Markierung (Tiro) bzw. dem Ordnernamen.
        var version: String?
        var managedByTiro: Bool
        var binary: URL { directory.appendingPathComponent(EngineInstaller.binaryPath) }
    }

    struct Marker: Codable, Equatable {
        var version: String
        var asset: String?
        var installedAt: Date
    }

    static func marker(in dir: URL) -> Marker? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(markerName)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Marker.self, from: data)
    }

    /// Was `current` gerade zeigt (nil = nichts installiert bzw. Link ins Leere).
    func installed() -> Installed? {
        let fm = FileManager.default
        guard let dest = try? fm.destinationOfSymbolicLink(atPath: currentLink.path) else {
            // Kein Link: ein echter Ordner `current` (selbst angelegt) zählt als fremd.
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: currentLink.path, isDirectory: &isDir), isDir.boolValue {
                return Installed(directory: currentLink, version: nil, managedByTiro: false)
            }
            return nil
        }
        let dir = (dest.hasPrefix("/") ? URL(fileURLWithPath: dest) : root.appendingPathComponent(dest)).standardizedFileURL
        guard fm.fileExists(atPath: dir.path) else { return nil }
        let marker = Self.marker(in: dir)
        return Installed(directory: dir, version: marker?.version ?? dir.lastPathComponent, managedByTiro: marker != nil)
    }

    /// Versionsordner, die Tiro installiert hat.
    func managedVersionDirs() -> [URL] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
        return dirs.filter { url in
            (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
                && Self.marker(in: url) != nil
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Paket installieren: Prüfsumme, entpacken (`/usr/bin/tar`), `bin/nemo-speech --version`
    /// testen, Markierung schreiben, `current` umstellen, alte Tiro-Versionen löschen.
    @discardableResult
    func install(archive: URL, version: String, expectedSHA256: String?, assetName: String? = nil,
                 status: @Sendable (String) -> Void = { _ in }) async throws -> Installed {
        let fm = FileManager.default
        if let current = installed(), !current.managedByTiro {
            throw EngineError.foreignInstallation(current.directory.path)
        }
        if let expected = expectedSHA256 {
            status(String(localized: "Checking download …"))
            let actual = try Checksum.sha256(of: archive)
            guard actual == expected.lowercased() else {
                Log.error(.engine, "Prüfsumme falsch: erwartet \(expected), erhalten \(actual)")
                throw EngineError.checksumMismatch
            }
        }
        let safeVersion = version.replacingOccurrences(of: "/", with: "_")
        guard !safeVersion.isEmpty, safeVersion != ".", safeVersion != "..", safeVersion != "current" else {
            throw EngineError.extractFailed("version „\(version)“")
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let dest = root.appendingPathComponent(safeVersion, isDirectory: true)
        if fm.fileExists(atPath: dest.path), Self.marker(in: dest) == nil {
            throw EngineError.foreignInstallation(dest.path)
        }

        status(String(localized: "Unpacking …"))
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        // bsdtar lehnt absolute Pfade und „..“ ohne -P ab.
        let tar = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/tar"),
                                              ["-xzf", archive.path, "-C", staging.path], timeout: 600)
        guard tar.status == 0 else { throw EngineError.extractFailed(tar.lastErrorLine) }
        let top = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { !$0.lastPathComponent.hasPrefix(".") }
        guard top.count == 1, (try? top[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw EngineError.extractFailed(String(localized: "expected exactly one folder in the archive"))
        }
        let package = top[0]
        let binary = package.appendingPathComponent(Self.binaryPath)
        guard fm.isExecutableFile(atPath: binary.path) else {
            throw EngineError.extractFailed(String(localized: "\(Self.binaryPath) missing in the archive"))
        }

        status(String(localized: "Checking engine …"))
        let reported: String
        do {
            reported = try await EngineCLI(binary: binary, modelDir: nil).version()
        } catch let e as EngineError {
            throw e
        } catch {
            throw EngineError.versionCheckFailed(error.localizedDescription)
        }
        if EngineVersion.compare(reported, version) != .orderedSame {
            Log.warning(.engine, "Paket \(version) meldet Version „\(reported)“")
        }

        let marker = Marker(version: version, asset: assetName, installedAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(marker).write(to: package.appendingPathComponent(Self.markerName))
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: package, to: dest)

        // `current` atomar umstellen (rename über den alten Link).
        let tmpLink = root.appendingPathComponent(".current-\(UUID().uuidString)")
        try fm.createSymbolicLink(atPath: tmpLink.path, withDestinationPath: safeVersion)
        guard rename(tmpLink.path, currentLink.path) == 0 else {
            let message = String(cString: strerror(errno))
            try? fm.removeItem(at: tmpLink)
            throw EngineError.extractFailed("current: \(message)")
        }
        for old in managedVersionDirs() where old.standardizedFileURL != dest.standardizedFileURL {
            do { try fm.removeItem(at: old); Log.info(.engine, "Alte Engine-Version entfernt: \(old.path)") } catch {
                Log.warning(.engine, "Alte Engine-Version nicht entfernbar (\(old.path)): \(Log.describe(error))")
            }
        }
        Log.notice(.engine, "Engine \(version) installiert: \(dest.path)")
        return Installed(directory: dest.standardizedFileURL, version: version, managedByTiro: true)
    }

    /// Von Tiro installierte Versionen und den Link `current` entfernen. Fremde Ordner bleiben;
    /// der Pipeline-Ordner selbst nur, wenn danach nichts mehr darin liegt.
    func remove() throws {
        let fm = FileManager.default
        if let current = installed(), !current.managedByTiro {
            throw EngineError.foreignInstallation(current.directory.path)
        }
        if (try? fm.destinationOfSymbolicLink(atPath: currentLink.path)) != nil {
            try fm.removeItem(at: currentLink)
        }
        for dir in managedVersionDirs() {
            try fm.removeItem(at: dir)
            Log.notice(.engine, "Engine entfernt: \(dir.path)")
        }
        let rest = (try? fm.contentsOfDirectory(atPath: root.path))?.filter { $0 != ".DS_Store" } ?? []
        if rest.isEmpty { try? fm.removeItem(at: root) }
    }
}

// MARK: - Download mit Fortschritt

/// Lädt eine Datei mit Fortschritt (URLSession-Download-Task) an `destination`.
final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let progress: @Sendable (Int64, Int64?) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?
    private let lock = NSLock()

    private init(destination: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    static func download(_ url: URL, to destination: URL,
                         progress: @escaping @Sendable (Int64, Int64?) -> Void = { _, _ in }) async throws {
        let delegate = FileDownloader(destination: destination, progress: progress)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 6 * 3600
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: url)
        req.setValue("Tiro", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: req)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                delegate.lock.lock(); delegate.continuation = cont; delegate.lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten, totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Die Temp-Datei verschwindet nach dieser Methode – sofort verschieben.
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        lock.lock(); defer { lock.unlock() }
        guard status == 200 else {
            moveError = EngineError.releaseRequest("HTTP \(status) – \(downloadTask.originalRequest?.url?.lastPathComponent ?? "")")
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let failure = error ?? moveError
        lock.unlock()
        if let failure { cont?.resume(throwing: failure) } else { cont?.resume() }
    }
}

// MARK: - Installation aus einem Release

extension EngineInstaller {
    /// Release laden (Paket + `.sha256`), prüfen und installieren. `progress`: Bytes geladen/gesamt.
    @discardableResult
    func install(release: EngineRelease, progress: @escaping @Sendable (Int64, Int64?) -> Void,
                 status: @Sendable (String) -> Void = { _ in }) async throws -> Installed {
        guard let checksumURL = release.checksumURL else { throw EngineError.checksumMissing }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("tiro-engine-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let sumFile = tmp.appendingPathComponent(release.assetName + ".sha256")
        try await FileDownloader.download(checksumURL, to: sumFile)
        let text = (try? String(contentsOf: sumFile, encoding: .utf8)) ?? ""
        guard let expected = Checksum.parse(text, file: release.assetName) else { throw EngineError.checksumMissing }
        let archive = tmp.appendingPathComponent(release.assetName)
        Log.info(.engine, "Lade \(release.assetURL.absoluteString) (\(release.assetSize) Bytes)")
        try await FileDownloader.download(release.assetURL, to: archive, progress: progress)
        return try await install(archive: archive, version: release.version, expectedSHA256: expected,
                                 assetName: release.assetName, status: status)
    }
}
