import Foundation
import os

/// Zentrales Logging für die Fehlersuche im Nachhinein.
///
/// Jede Zeile geht an drei Stellen:
/// 1. **Datei** `~/Library/Logs/Tiro/tiro.log` – rotierend (5 MB, 5 Generationen
///    `tiro.1.log` … `tiro.4.log`), überlebt Neustarts, per „Logs“ im Menü erreichbar.
/// 2. **Session-Log** `session.log` im Session-Ordner, solange eine Aufnahme läuft –
///    alles, was zu einem Meeting gehört, liegt so direkt neben `meeting.wav`.
/// 3. **Unified Log** (`log show --predicate 'subsystem == "<Bundle-ID>"' --info --debug`)
///    und stdout (für `open --stdout`).
///
/// Format: `2026-11-22 21:12:58.123 ERROR [tap] Nachricht  {queue · Datei:Zeile}`.
/// Abstürze: Uncaught-Exception- und Signal-Handler schreiben Grund + Stacktrace noch
/// in die Datei (`Log.installCrashHandlers()`).
///
/// Threadsicher: Schreiben seriell auf einer eigenen Queue; `error`/`fault` werden sofort
/// auf die Platte gebracht (falls die App direkt danach stirbt).
enum Log {
    enum Level: Int, Comparable {
        case debug, info, notice, warning, error, fault
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
        var label: String {
            switch self {
            case .debug: return "DEBUG"
            case .info: return "INFO "
            case .notice: return "NOTE "
            case .warning: return "WARN "
            case .error: return "ERROR"
            case .fault: return "FAULT"
            }
        }
        var osType: OSLogType {
            switch self {
            case .debug: return .debug
            case .info: return .info
            case .notice, .warning: return .default
            case .error: return .error
            case .fault: return .fault
            }
        }
    }

    enum Category: String {
        case app, session, detector, tap, mic, mixer, wav, devices, upload, health,
             storage, calendar, transcript, updater, ui, voice, hook, ai, engine
    }

    static let subsystem = Bundle.main.bundleIdentifier ?? "Tiro"
    /// `TIRO_LOG_DIR` überschreibt den Ort; Tests (`swift test`) loggen ins Temp-Verzeichnis
    /// statt ins Log der installierten App.
    static let directory: URL = {
        let env = ProcessInfo.processInfo.environment
        if let dir = env["TIRO_LOG_DIR"], !dir.isEmpty { return URL(fileURLWithPath: dir, isDirectory: true) }
        let process = ProcessInfo.processInfo
        if env["XCTestConfigurationFilePath"] != nil || process.processName == "xctest"
            || process.processName == "swiftpm-testing-helper"
            || process.arguments.contains(where: { $0.contains(".xctest/") }) {
            return FileManager.default.temporaryDirectory.appendingPathComponent("TiroTestLogs", isDirectory: true)
        }
        return FileManager.default
            .urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Tiro", isDirectory: true)
    }()
    static var fileURL: URL { directory.appendingPathComponent("tiro.log") }

    private static let maxFileBytes: UInt64 = 5 * 1024 * 1024
    private static let generations = 5
    private static let queue = DispatchQueue(label: "tiro.log", qos: .utility)
    private static var file: FileHandle?
    private static var fileBytes: UInt64 = 0
    private static var sessionFile: FileHandle?
    private static var loggers: [Category: Logger] = [:]
    /// Datei-Deskriptor für den Signal-Handler (dort ist nur `write` erlaubt).
    nonisolated(unsafe) fileprivate static var crashFD: Int32 = -1
    nonisolated(unsafe) fileprivate static var sessionCrashFD: Int32 = -1

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    // MARK: - API

    static func debug(_ c: Category, _ m: @autoclosure () -> String, file: String = #fileID, line: Int = #line) {
        write(.debug, c, m(), file, line)
    }
    static func info(_ c: Category, _ m: @autoclosure () -> String, file: String = #fileID, line: Int = #line) {
        write(.info, c, m(), file, line)
    }
    static func notice(_ c: Category, _ m: @autoclosure () -> String, file: String = #fileID, line: Int = #line) {
        write(.notice, c, m(), file, line)
    }
    static func warning(_ c: Category, _ m: @autoclosure () -> String, file: String = #fileID, line: Int = #line) {
        write(.warning, c, m(), file, line)
    }
    static func error(_ c: Category, _ m: @autoclosure () -> String, file: String = #fileID, line: Int = #line) {
        write(.error, c, m(), file, line)
    }
    static func fault(_ c: Category, _ m: @autoclosure () -> String, file: String = #fileID, line: Int = #line) {
        write(.fault, c, m(), file, line)
    }

    /// Level erst zur Laufzeit bekannt.
    static func write(_ level: Level, _ c: Category, _ m: String, file: String = #fileID, line: Int = #line) {
        write(level, c, m, file, line)
    }

    /// Fehler mit Typ/Domain/Code (nicht nur `localizedDescription`).
    static func error(_ c: Category, _ m: String, error: Error, file: String = #fileID, line: Int = #line) {
        write(.error, c, "\(m): \(describe(error))", file, line)
    }

    /// Ab jetzt zusätzlich in `<sessionDir>/session.log` schreiben (bis `endSessionLog`).
    static func beginSessionLog(in dir: URL) {
        let url = dir.appendingPathComponent("session.log")
        queue.sync {
            try? sessionFile?.close()
            FileManager.default.createFile(atPath: url.path, contents: nil)
            sessionFile = try? FileHandle(forWritingTo: url)
            sessionFile?.seekToEndOfFile()
            sessionCrashFD = sessionFile?.fileDescriptor ?? -1
        }
    }

    static func endSessionLog() {
        queue.sync {
            sessionCrashFD = -1
            try? sessionFile?.synchronize()
            try? sessionFile?.close()
            sessionFile = nil
        }
    }

    /// Alles Gepufferte auf die Platte (z. B. vor dem Beenden).
    static func flush() {
        queue.sync {
            try? file?.synchronize()
            try? sessionFile?.synchronize()
        }
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var s = "\(error.localizedDescription) [\(String(reflecting: type(of: error))) \(ns.domain)#\(ns.code)]"
        if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            s += " ← \(under.domain)#\(under.code) \(under.localizedDescription)"
        }
        return s
    }

    /// OSStatus lesbar machen (FourCC wie `'!obj'`, falls druckbar).
    static func status(_ s: OSStatus) -> String {
        let u = UInt32(bitPattern: s)
        let bytes = [UInt8(u >> 24 & 0xff), UInt8(u >> 16 & 0xff), UInt8(u >> 8 & 0xff), UInt8(u & 0xff)]
        if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) {
            return "\(s) '\(String(bytes: bytes, encoding: .ascii) ?? "")'"
        }
        return "\(s)"
    }

    // MARK: - Kern

    private static func write(_ level: Level, _ c: Category, _ message: String, _ fileID: String, _ line: Int) {
        let now = Date()
        let thread = Thread.isMainThread ? "main" : (String(cString: __dispatch_queue_get_label(nil), encoding: .utf8) ?? "?")
        let source = fileID.split(separator: "/").last.map(String.init) ?? fileID
        queue.async {
            let text = "\(timeFormatter.string(from: now)) \(level.label) [\(c.rawValue)] \(message)  {\(thread) · \(source):\(line)}\n"
            logger(c).log(level: level.osType, "\(message, privacy: .public)")
            fputs(text, stdout)
            let data = Data(text.utf8)
            appendToFile(data)
            if let sf = sessionFile { try? sf.write(contentsOf: data) }
            if level >= .error {
                try? file?.synchronize()
                try? sessionFile?.synchronize()
            }
        }
    }

    private static func logger(_ c: Category) -> Logger {
        if let l = loggers[c] { return l }
        let l = Logger(subsystem: subsystem, category: c.rawValue)
        loggers[c] = l
        return l
    }

    /// Nur auf `queue`.
    private static func appendToFile(_ data: Data) {
        if file == nil { openFile() }
        guard let f = file else { return }
        if fileBytes + UInt64(data.count) > maxFileBytes {
            rotate()
            guard let f2 = file else { return }
            try? f2.write(contentsOf: data)
        } else {
            try? f.write(contentsOf: data)
        }
        fileBytes += UInt64(data.count)
    }

    private static func openFile() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil)
        }
        file = try? FileHandle(forWritingTo: fileURL)
        fileBytes = (try? file?.seekToEnd()) ?? 0
        crashFD = file?.fileDescriptor ?? -1
    }

    private static func rotate() {
        try? file?.close()
        file = nil
        let fm = FileManager.default
        for i in stride(from: generations - 1, through: 1, by: -1) {
            let src = i == 1 ? fileURL : directory.appendingPathComponent("tiro.\(i - 1).log")
            let dst = directory.appendingPathComponent("tiro.\(i).log")
            try? fm.removeItem(at: dst)
            try? fm.moveItem(at: src, to: dst)
        }
        openFile()
        fileBytes = 0
    }

    // MARK: - Start

    /// Kopfzeilen beim App-Start: Version, System, Hardware, Berechtigungen, Geräte.
    static func logStartup() {
        let plist = Bundle.main.infoDictionary ?? [:]
        let version = plist["CFBundleShortVersionString"] as? String ?? "dev"
        let build = plist["CFBundleVersion"] as? String ?? "?"
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        notice(.app, "──────── Tiro \(version) (\(build)) startet · PID \(getpid()) · macOS \(os) · \(String(cString: model)) ────────")
        info(.app, "Bundle \(Bundle.main.bundlePath), Log \(fileURL.path)")
        info(.devices, "Audio-Geräte:\n\(AudioDeviceInfo.summary())")
    }

    // MARK: - Abstürze

    /// Uncaught NSException + fatale Signale (inkl. Swift-`fatalError`/Trap) → Grund und
    /// Stacktrace in die Log-Datei, danach normales Absturzverhalten (Crash-Report bleibt).
    static func installCrashHandlers() {
        queue.sync { if file == nil { openFile() } }
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.joined(separator: "\n    ")
            let text = "\n*** ABSTURZ: Uncaught \(exception.name.rawValue): \(exception.reason ?? "–")\n    \(stack)\n"
            Log.crashWrite(text)
        }
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            signal(sig, tiroSignalHandler)
        }
    }

    fileprivate static func crashWrite(_ text: String) {
        // Synchron und ohne Queue – der Prozess endet gleich.
        fputs(text, stderr)
        for fd in [crashFD, sessionCrashFD] where fd >= 0 {
            _ = text.withCString { Darwin.write(fd, $0, strlen($0)) }
            fsync(fd)
        }
    }
}

/// Signal-Handler: nur async-signal-sichere Aufrufe (write, backtrace_symbols_fd).
private func tiroSignalHandler(_ sig: Int32) {
    for fd in [Log.crashFD, Log.sessionCrashFD] where fd >= 0 {
        var msg: [UInt8] = Array("\n*** ABSTURZ: Signal ".utf8)
        var n = sig
        var digits: [UInt8] = []
        repeat { digits.insert(UInt8(48 + n % 10), at: 0); n /= 10 } while n > 0
        msg += digits + Array(" – Stacktrace:\n".utf8)
        _ = msg.withUnsafeBufferPointer { Darwin.write(fd, $0.baseAddress, $0.count) }
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
        let count = backtrace(&frames, 64)
        backtrace_symbols_fd(&frames, count, fd)
        fsync(fd)
    }
    signal(sig, SIG_DFL)
    raise(sig)
}
