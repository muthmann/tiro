import Foundation

/// „Nach dem Transkript ausführen“: ein eigener Befehl, der nach jedem fertigen Transkript
/// läuft – z. B. zusammenfassen lassen, per Mail verschicken, in ein Wiki legen.
///
/// Läuft in einer Login-Shell (`/bin/zsh -l`, damit PATH wie im Terminal ist) als
/// `<Befehl> "<transcript.md>" "<transcript.json>"` – ein Skript bekommt die Pfade also als
/// `$1`/`$2`. Nutzt der Befehl selbst `$1`, `$2`, `$@` oder `$TIRO_…` (z. B. eine Pipeline),
/// wird nichts angehängt. Immer gesetzt:
/// `TIRO_TRANSCRIPT_MD`, `TIRO_TRANSCRIPT_JSON`, `TIRO_AUDIO`, `TIRO_TITLE`, `TIRO_SESSION`.
/// Ausgabe und Exit-Code landen im Log; Tiro wartet nicht darauf.
enum PostTranscriptHook {
    /// Ausgabe, die höchstens ins Log geschrieben wird.
    private static let maxLoggedOutput = 4000

    static func run(command: String, markdown: URL, json: URL, title: String, session: String,
                    audio: URL?, onFailure: @escaping (String) -> Void) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // $0 = "tiro", $1 = .md, $2 = .json; ohne eigene Platzhalter werden sie angehängt.
        let usesArgs = ["$1", "$2", "$@", "${1", "${2", "$TIRO_", "${TIRO_"].contains { command.contains($0) }
        let script = usesArgs ? command : "\(command) \"$@\""
        process.arguments = ["-l", "-c", script, "tiro", markdown.path, json.path]
        var env = ProcessInfo.processInfo.environment
        env["TIRO_TRANSCRIPT_MD"] = markdown.path
        env["TIRO_TRANSCRIPT_JSON"] = json.path
        env["TIRO_AUDIO"] = audio?.path ?? ""
        env["TIRO_TITLE"] = title
        env["TIRO_SESSION"] = session
        process.environment = env
        process.currentDirectoryURL = markdown.deletingLastPathComponent()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice

        // Laufend lesen – sonst blockiert der Befehl, sobald der Pipe-Puffer (64 KB) voll ist.
        let buffer = OutputBuffer()
        pipe.fileHandleForReading.readabilityHandler = { h in buffer.append(h.availableData) }

        let started = Date()
        process.terminationHandler = { p in
            pipe.fileHandleForReading.readabilityHandler = nil
            buffer.append((try? pipe.fileHandleForReading.readToEnd()) ?? Data())
            let data = buffer.data
            var output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if output.count > maxLoggedOutput { output = String(output.prefix(maxLoggedOutput)) + " …" }
            let secs = Int(Date().timeIntervalSince(started))
            if p.terminationStatus == 0 {
                Log.info(.hook, "Befehl nach dem Transkript fertig (\(secs) s)" + (output.isEmpty ? "" : ":\n\(output)"))
            } else {
                Log.warning(.hook, "Befehl nach dem Transkript: Exit \(p.terminationStatus) nach \(secs) s" + (output.isEmpty ? "" : ":\n\(output)"))
                let last = output.split(separator: "\n").last.map(String.init) ?? ""
                onFailure(String(localized: "Command after the transcript failed (exit \(p.terminationStatus))") + (last.isEmpty ? "" : ": \(last.prefix(150))"))
            }
        }
        do {
            try process.run()
            Log.info(.hook, "Befehl nach dem Transkript gestartet: \(command) \(markdown.lastPathComponent)")
        } catch {
            Log.error(.hook, "Befehl nach dem Transkript nicht startbar", error: error)
            onFailure(String(localized: "Couldn't start the command after the transcript: \(error.localizedDescription)"))
        }
    }

    /// Thread-sicherer Puffer für die Befehlsausgabe (nur die ersten 64 KB).
    private final class OutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        func append(_ d: Data) {
            lock.lock(); defer { lock.unlock() }
            if storage.count < 65_536 { storage.append(d.prefix(65_536 - storage.count)) }
        }
        var data: Data { lock.lock(); defer { lock.unlock() }; return storage }
    }
}
