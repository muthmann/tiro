import Foundation

/// Kommandozeile im App-Binary: `tiro list|show|info|path|summary|search` – Transkripte für
/// Agenten (Claude Code, Codex, …) und Skripte, nur lesend.
///
/// Start: `TiroMain` ruft `TiroCLI.handles` vor allem anderen auf. Die CLI läuft, wenn
/// - das erste Argument ein bekannter Befehl ist (`Tiro.app/Contents/MacOS/Tiro list`),
/// - das erste Argument ein Wort ohne „-“ ist (Tippfehler wie `lsit` → Fehlermeldung statt
///   einer zweiten App-Instanz) oder
/// - das Binary als `tiro` aufgerufen wird (Symlink `~/.local/bin/tiro`, s. `CommandLinkInstaller`).
/// Sonst startet die App wie gewohnt – auch mit den Argumenten, die LaunchServices oder Xcode
/// mitgeben (`-psn_…`, `-NSDocumentRevisionsDebugMode YES`): die beginnen immer mit „-“.
///
/// Wurzeln wie die App: `recordingsPath`/`transcriptsPath` aus den Einstellungen der App
/// (Domain = Bundle-ID) plus Standardordner. `TIRO_MEETINGS` (Doppelpunkt-getrennt) ersetzt
/// sie wie beim früheren Python-CLI, optional mit `TIRO_TRANSCRIPTS`.
enum TiroCLI {
    static let commands: Set<String> = ["list", "show", "info", "path", "summary", "search",
                                        "help", "--help", "-h", "--version", "version"]
    /// Name des Symlinks auf das Binary (`~/.local/bin/tiro`).
    static let linkName = "tiro"
    /// Domain der App-Einstellungen, wenn das Binary ohne Bundle läuft (`.build/debug/Tiro`,
    /// Symlink). Muss zu `BUNDLE_ID` in app.env passen.
    static let fallbackDefaultsDomain = "dev.uthmann.tiro"

    /// Soll dieser Aufruf die Kommandozeile ausführen (statt die App zu starten)?
    static func handles(_ arguments: [String]) -> Bool {
        if let first = arguments.dropFirst().first, commands.contains(first) || !first.hasPrefix("-") { return true }
        return URL(fileURLWithPath: arguments.first ?? "").lastPathComponent == linkName
    }

    /// Ausführen, Ausgabe schreiben, Exit-Code zurückgeben.
    static func run(_ arguments: [String]) -> Int32 {
        let env = ProcessInfo.processInfo.environment
        let info = appInfo()
        let roots = Self.roots(environment: env, home: FileManager.default.homeDirectoryForCurrentUser) {
            CFPreferencesCopyAppValue($0 as CFString, info.defaultsDomain as CFString) as? String
        }
        let result = execute(Array(arguments.dropFirst()),
                             library: MeetingLibrary(sessionRoots: roots.sessions, transcriptRoots: roots.transcripts),
                             version: info.version)
        if !result.stdout.isEmpty { fputs(result.stdout, stdout) }
        if !result.stderr.isEmpty { fputs(result.stderr, stderr) }
        fflush(stdout)
        return result.code
    }

    // MARK: - Wurzeln

    /// Session- und Transkript-Wurzeln. `setting`: Wert aus den App-Einstellungen.
    static func roots(environment env: [String: String], home: URL,
                      setting: (String) -> String?) -> (sessions: [URL], transcripts: [URL]) {
        func split(_ s: String?) -> [URL] {
            (s ?? "").split(separator: ":").compactMap { Settings.directoryURL(String($0)) }
        }
        let override = split(env["TIRO_MEETINGS"])
        if !override.isEmpty { return (override, split(env["TIRO_TRANSCRIPTS"])) }
        let standard = home.appendingPathComponent("Library/Application Support/Tiro/meetings", isDirectory: true)
        var sessions: [URL] = []
        if let custom = setting("recordingsPath").flatMap(Settings.directoryURL) { sessions.append(custom) }
        if !sessions.contains(where: { $0.standardizedFileURL.path == standard.standardizedFileURL.path }) {
            sessions.append(standard)
        }
        let transcripts = setting("transcriptsPath").flatMap(Settings.directoryURL).map { [$0] } ?? []
        return (sessions, transcripts)
    }

    // MARK: - Version / Bundle

    /// Version und Einstellungs-Domain. Läuft das Binary über den Symlink, kennt `Bundle.main`
    /// das App-Bundle nicht unbedingt → Info.plist neben dem aufgelösten Binary lesen.
    static func appInfo() -> (version: String, defaultsDomain: String) {
        var plist: [String: Any]?
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let macOS = exe.deletingLastPathComponent()
            if macOS.lastPathComponent == "MacOS" {
                let url = macOS.deletingLastPathComponent().appendingPathComponent("Info.plist")
                plist = NSDictionary(contentsOf: url) as? [String: Any]
            }
        }
        let version = plist?["CFBundleShortVersionString"] as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let domain = plist?["CFBundleIdentifier"] as? String ?? Bundle.main.bundleIdentifier ?? fallbackDefaultsDomain
        return (version, domain)
    }

    // MARK: - Befehle

    struct Output: Equatable {
        var stdout = ""
        var stderr = ""
        var code: Int32 = 0
    }

    /// Reine Ausführung (testbar): Argumente ohne Programmnamen.
    static func execute(_ args: [String], library: MeetingLibrary, version: String) -> Output {
        var out = Output()
        do {
            try dispatch(args, library: library, version: version, out: &out)
        } catch let e as CLIError {
            out.stderr += e.json.render(indent: nil) + "\n"
            out.code = e.exitCode
        } catch {
            out.stderr += CLIError(message: error.localizedDescription).json.render(indent: nil) + "\n"
            out.code = 1
        }
        return out
    }

    private static func dispatch(_ args: [String], library: MeetingLibrary, version: String, out: inout Output) throws {
        guard let command = args.first else {
            out.stdout = help
            return
        }
        var parser = ArgParser(Array(args.dropFirst()))
        switch command {
        case "help", "--help", "-h":
            out.stdout = help
        case "--version", "version":
            out.stdout = "Tiro \(version)\n"
        case "list":
            let limit = try parser.int("-n") ?? 10
            let query = try parser.value("-q")
            let all = parser.flag("--all")
            try parser.finish(maxPositional: 0)
            let items = MeetingLibrary.list(try library.meetings(includeEmpty: all), query: query, limit: limit)
            out.stdout = CLIJSON.array(items.map(\.listJSON)).render() + "\n"
        case "info", "show", "path":
            try parser.finish(maxPositional: .max)
            let (m, hint) = try library.resolve(parser.positionalText)
            if let hint { out.stderr += hint.render(indent: nil) + "\n" }
            switch command {
            case "info": out.stdout = m.infoJSON.render() + "\n"
            case "path": out.stdout = (m.transcript?.path ?? "None") + "\n"
            default:
                guard let md = m.transcript else { throw CLIError(message: "Kein Transkript: \(m.session)") }
                let text = try String(contentsOf: md, encoding: .utf8)
                out.stdout = m.showHeader + "\n" + text
            }
        case "summary":
            let asJSON = parser.flag("--json")
            try parser.finish(maxPositional: .max)
            let (m, hint) = try library.resolve(parser.positionalText)
            if let hint { out.stderr += hint.render(indent: nil) + "\n" }
            let s = try library.summary(of: m)
            if asJSON {
                out.stdout = CLIJSON.object([
                    ("ref", m.ref.map(CLIJSON.int) ?? .null), ("session", .string(m.session)),
                    ("date", .string(m.date)), ("time", .string(m.time)), ("title", .string(m.title)),
                    ("summary", .object([("text", .string(s.text)),
                                         ("model", s.model.map(CLIJSON.string) ?? .null),
                                         ("createdAt", s.createdAt.map(CLIJSON.string) ?? .null)]))
                ]).render() + "\n"
            } else {
                var head = "<!-- tiro: Zusammenfassung Meeting \(m.ref.map(String.init) ?? "None") · \(m.date) \(m.time)"
                if !m.title.isEmpty { head += " · \(m.title)" }
                if let model = s.model { head += " · Modell \(model)" }
                if let created = s.createdAt { head += " · \(created)" }
                out.stdout = head + " -->\n" + s.text + "\n"
            }
        case "search":
            let limit = try parser.int("-n") ?? 20
            let scope = try parser.value("--in")
            try parser.finish(maxPositional: .max)
            guard let query = parser.positionalText else {
                throw CLIError(message: "Suchtext fehlt: tiro search TEXT [-n 20] [--in REF]", exitCode: 2)
            }
            let meetings: [MeetingEntry]
            if let scope {
                let (m, hint) = try library.resolve(scope)
                if let hint { out.stderr += hint.render(indent: nil) + "\n" }
                meetings = [m]
            } else {
                meetings = try library.meetings()
            }
            let hits = library.search(query, in: meetings, limit: max(0, limit))
            out.stdout = CLIJSON.array(hits.map(\.json)).render() + "\n"
        default:
            throw CLIError(message: "Unbekannter Befehl '\(command)'. 'tiro help' zeigt alle.", exitCode: 2)
        }
    }

    /// Hilfetext in der App-Sprache (Befehle, Optionen und JSON-Ausgabe bleiben gleich).
    static var help: String {
        String(localized: """
        tiro – find and read meeting transcripts from the Tiro app (read-only).

        Commands:
          tiro list [-n 10] [-q TEXT] [--all]   meetings, newest first (JSON); -n 0 = all
          tiro show [REF]                       transcript as Markdown (first line: header, “ich = <name>” is you)
          tiro info [REF]                       metadata of a meeting (JSON)
          tiro path [REF]                       only the path to the Markdown transcript
          tiro summary [REF] [--json]           AI summary, if available (otherwise error, exit 3)
          tiro search TEXT [-n 20] [--in REF]   full-text search in the transcripts (JSON); -n 0 = all
          tiro --version

        REF (default: the newest meeting with a transcript):
          1, 2, 3 …          1 = newest, 2 = second newest, …
          2026-12-08         newest meeting of that day
          session folder     e.g. 2026-12-08_16-36_webex
          text               part of the title, the session or a speaker name

        Errors are written to stderr as JSON ({"error": …}), exit code ≠ 0.
        Folders: as set in Tiro; TIRO_MEETINGS=<folder[:folder]> overrides them.

        """)
    }
}

/// Minimaler Argument-Parser: Optionen an beliebiger Stelle (`-n 5`, `-n5`, `-n=5`),
/// Rest positionell.
struct ArgParser {
    private var args: [String]
    private(set) var positional: [String] = []

    init(_ args: [String]) { self.args = args }

    /// Positionelle Argumente als ein Text („tiro show Friedrich BB“).
    var positionalText: String? { positional.isEmpty ? nil : positional.joined(separator: " ") }

    mutating func flag(_ name: String) -> Bool {
        guard let i = args.firstIndex(of: name) else { return false }
        args.remove(at: i)
        return true
    }

    mutating func value(_ name: String) throws -> String? {
        if let i = args.firstIndex(of: name) {
            guard i + 1 < args.count else { throw CLIError(message: "\(name) braucht einen Wert", exitCode: 2) }
            let v = args[i + 1]
            args.removeSubrange(i...(i + 1))
            return v
        }
        if let i = args.firstIndex(where: { $0.hasPrefix(name) && $0.count > name.count }) {
            var v = String(args[i].dropFirst(name.count))
            // `-n5` nur bei kurzen Optionen; `--in=…` bzw. `-n=5` immer.
            if v.hasPrefix("=") { v.removeFirst() } else if name.hasPrefix("--") { return nil }
            args.remove(at: i)
            return v
        }
        return nil
    }

    mutating func int(_ name: String) throws -> Int? {
        guard let v = try value(name) else { return nil }
        guard let n = Int(v) else { throw CLIError(message: "\(name) erwartet eine Zahl, nicht '\(v)'", exitCode: 2) }
        return n
    }

    /// Übrige Argumente prüfen: unbekannte Optionen → Fehler, Rest positionell.
    mutating func finish(maxPositional: Int) throws {
        var rest: [String] = []
        var onlyPositional = false
        for a in args {
            if a == "--" && !onlyPositional { onlyPositional = true; continue }
            if !onlyPositional && a.hasPrefix("-") && a.count > 1 && Int(a) == nil {
                throw CLIError(message: "Unbekannte Option '\(a)'. 'tiro help' zeigt alle.", exitCode: 2)
            }
            rest.append(a)
        }
        guard rest.count <= maxPositional else {
            throw CLIError(message: "Unerwartete Argumente: \(rest.joined(separator: " "))", exitCode: 2)
        }
        positional = rest
    }
}
