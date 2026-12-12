import Foundation

/// Befehl `tiro` im Terminal: Symlink `~/.local/bin/tiro` → Binary der laufenden App
/// (`TiroCLI.handles` erkennt den Aufruf über den Namen). Ersetzt nie still etwas Fremdes:
/// Liegt dort etwas anderes, heißt der Zustand `occupied` und erst `replace()` (nach
/// Bestätigung im UI) räumt es weg – ein Symlink wird nur gelöst (sein Ziel bleibt), eine
/// Datei wandert in den Papierkorb.
struct CommandLinkInstaller {
    enum State: Equatable {
        case absent
        /// Zeigt auf dieses Binary.
        case installed
        /// Tiros Link, aber auf eine andere Tiro-Kopie (alter Ort, Entwickler-Build, gelöscht).
        case otherTiro(target: String)
        /// Etwas Fremdes (z. B. ein eigenes Skript). `isDirectory`: lässt sich nicht ersetzen.
        case occupied(description: String, isDirectory: Bool)
    }

    enum LinkError: LocalizedError, Equatable {
        case occupied(String)
        case notOwnLink
        case isDirectory
        var errorDescription: String? {
            switch self {
            case let .occupied(d): return String(localized: "~/.local/bin/tiro is taken by \(d).")
            case .notOwnLink: return String(localized: "~/.local/bin/tiro isn't a link from Tiro – leaving it unchanged.")
            case .isDirectory: return String(localized: "~/.local/bin/tiro is a folder – Tiro won't replace it.")
            }
        }
    }

    let home: URL
    /// Binary, auf das der Link zeigen soll (aufgelöst, z. B. /Applications/Tiro.app/Contents/MacOS/Tiro).
    let executable: URL

    var binDirectory: URL { home.appendingPathComponent(".local/bin", isDirectory: true) }
    var linkURL: URL { binDirectory.appendingPathComponent(TiroCLI.linkName) }

    /// Binary der laufenden App (Symlinks aufgelöst).
    static var currentExecutable: URL? { Bundle.main.executableURL?.resolvingSymlinksInPath() }

    /// Läuft die App von einem Ort, an dem ein Link nicht hält (DMG, App Translocation)?
    static func isTransient(_ executable: URL) -> Bool {
        let p = executable.path
        return p.contains("/AppTranslocation/") || p.hasPrefix("/Volumes/")
    }

    func state() -> State {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: linkURL.path),
              let type = attrs[.type] as? FileAttributeType else { return .absent }
        switch type {
        case .typeSymbolicLink:
            guard let raw = try? fm.destinationOfSymbolicLink(atPath: linkURL.path) else {
                return .occupied(description: linkURL.path, isDirectory: false)
            }
            let target = URL(fileURLWithPath: raw, relativeTo: binDirectory).standardizedFileURL
            if target.resolvingSymlinksInPath().path == executable.resolvingSymlinksInPath().path { return .installed }
            if Self.looksLikeTiro(target, executableName: executable.lastPathComponent) {
                return .otherTiro(target: target.path)
            }
            return .occupied(description: target.path, isDirectory: false)
        case .typeDirectory:
            return .occupied(description: String(localized: "folder \(linkURL.path)"), isDirectory: true)
        default:
            return .occupied(description: String(localized: "file \(linkURL.path)"), isDirectory: false)
        }
    }

    /// Anlegen bzw. auf dieses Binary umbiegen – nur wenn frei oder schon Tiros Link.
    func install() throws {
        switch state() {
        case .installed: return
        case .absent: break
        case .otherTiro: try FileManager.default.removeItem(at: linkURL)
        case let .occupied(d, _): throw LinkError.occupied(d)
        }
        try createLink()
    }

    /// Fremden Eintrag ersetzen (nur nach ausdrücklicher Bestätigung aufrufen).
    func replace() throws {
        let fm = FileManager.default
        switch state() {
        case .absent, .installed, .otherTiro: return try install()
        case .occupied(_, isDirectory: true): throw LinkError.isDirectory
        case .occupied:
            let attrs = try fm.attributesOfItem(atPath: linkURL.path)
            if attrs[.type] as? FileAttributeType == .typeSymbolicLink {
                try fm.removeItem(at: linkURL)  // nur der Link, das Ziel bleibt
            } else {
                try fm.trashItem(at: linkURL, resultingItemURL: nil)
            }
        }
        try createLink()
    }

    /// Nur Tiros eigenen Link entfernen.
    func remove() throws {
        switch state() {
        case .absent: return
        case .installed, .otherTiro: try FileManager.default.removeItem(at: linkURL)
        case .occupied: throw LinkError.notOwnLink
        }
    }

    private func createLink() throws {
        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: executable.path)
    }

    /// Ziel sieht nach einem Tiro-Binary aus (auch wenn es nicht mehr existiert).
    static func looksLikeTiro(_ target: URL, executableName: String) -> Bool {
        let p = target.path
        guard target.lastPathComponent == executableName else { return false }
        return p.hasSuffix(".app/Contents/MacOS/\(executableName)") || p.contains("/.build/")
    }
}

// MARK: - PATH der Login-Shell

/// PATH, wie ihn ein neues Terminal-Fenster hat. Der PATH der App selbst taugt nicht:
/// GUI-Apps bekommen von launchd nur `/usr/bin:/bin:/usr/sbin:/sbin`. Deshalb wird die
/// Login-Shell des Nutzers (aus der Benutzerdatenbank) interaktiv gestartet
/// (`-l -i -c`, liest .zprofile **und** .zshrc) und gibt `$PATH` hinter einer Markierung aus –
/// Ausgaben von Prompts/Plugins stören so nicht. Abbruch nach `timeout` Sekunden.
enum LoginShell {
    private static let marker = "__TIRO_PATH__="

    static var userShell: String {
        if let pw = getpwuid(getuid()), let shell = pw.pointee.pw_shell {
            let s = String(cString: shell)
            if !s.isEmpty { return s }
        }
        return "/bin/zsh"
    }

    /// Blockiert bis zu `timeout` – nicht auf dem Haupt-Thread aufrufen. nil = nicht ermittelbar.
    static func path(timeout: TimeInterval = 4) -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: userShell)
        process.arguments = ["-l", "-i", "-c", "printf '\\n\(marker)%s\\n' \"$PATH\""]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let buffer = LockedData()
        pipe.fileHandleForReading.readabilityHandler = { buffer.append($0.availableData) }
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            // Interaktive Shells ignorieren SIGTERM.
            kill(process.processIdentifier, SIGKILL)
            pipe.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        pipe.fileHandleForReading.readabilityHandler = nil
        buffer.append((try? pipe.fileHandleForReading.readToEnd()) ?? Data())
        return parse(String(decoding: buffer.data, as: UTF8.self))
    }

    static func parse(_ output: String) -> [String]? {
        guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix(marker) }) else { return nil }
        let value = line.dropFirst(marker.count).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(separator: ":").map(String.init).filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts
    }

    /// Enthält `path` den Ordner (auch als `~/…` oder mit abschließendem `/`)?
    static func contains(_ path: [String], directory: URL, home: URL) -> Bool {
        let target = directory.standardizedFileURL.path
        return path.contains { entry in
            var e = entry
            if e == "~" || e.hasPrefix("~/") { e = home.path + e.dropFirst() }
            if e.hasPrefix("$HOME") { e = home.path + e.dropFirst(5) }
            return URL(fileURLWithPath: e).standardizedFileURL.path == target
        }
    }

    /// Zeile zum Ergänzen, passend zur Shell.
    static func exportHint(shell: String = userShell) -> String {
        switch URL(fileURLWithPath: shell).lastPathComponent {
        case "fish": return "fish_add_path ~/.local/bin"
        case "bash": return "echo 'export PATH=\"$HOME/.local/bin:$PATH\"' >> ~/.bash_profile"
        default: return "echo 'export PATH=\"$HOME/.local/bin:$PATH\"' >> ~/.zshrc"
        }
    }

    private final class LockedData: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        func append(_ d: Data) {
            lock.lock(); defer { lock.unlock() }
            if storage.count < 1_048_576 { storage.append(d) }
        }
        var data: Data { lock.lock(); defer { lock.unlock() }; return storage }
    }
}
