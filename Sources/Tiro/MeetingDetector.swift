import Foundation
import AppKit
import CoreAudio
import Darwin

/// Erkennt, ob in einer Meeting-App (Webex/Teams/Zoom) oder einem Browser (Google Meet,
/// Jitsi, Teams/Zoom/Webex im Browser) gerade wirklich ein Meeting läuft – nicht nur, ob
/// die App geöffnet ist.
///
/// Signal: Core-Audio-Prozessobjekte (macOS 14+) melden pro Prozess, ob er gerade
/// Audio-Input (Mikrofon) bzw. -Output betreibt. Die Prozesse einer App (inkl. Helper,
/// z. B. Teams-WebView2-Helper, Chrome-Audio-Helper) werden per Bundle-ID-Präfix oder
/// Executable-Pfad zugeordnet.
///
/// Desktop-Apps:
/// - **Start:** Mic-Input UND Audio-Output der App laufen ≥ `startDelay` Sekunden.
///   Mic allein reicht nicht (Webex hält das Mic für Ultraschall-Proximity dauerhaft offen,
///   Pre-Join-Pegeltests); Output allein auch nicht (Benachrichtigungstöne, Klingeln).
/// - **Ende:** Audio-Output der App läuft ≥ `stopGrace` Sekunden nicht mehr (oder die App ist
///   beendet). Bewusst nur Output: Ist man stummgeschaltet, schließen manche Apps das Mic,
///   der Remote-Ton läuft aber weiter.
///
/// Browser:
/// - **Start:** Mic-Input eines Browser-Prozesses läuft ≥ `startDelay` Sekunden. Output allein
///   (YouTube, Musik) zählt nie; Output ist kein Kriterium, weil WebRTC den Ton teils erst
///   spät startet und andere Tabs ihn ohnehin dauerhaft belegen können.
/// - **Ende:** Mic-Input läuft ≥ `stopGrace` Sekunden nicht mehr (Meet/Jitsi/Teams-Web halten
///   das Mic auch stummgeschaltet offen – nur `track.enabled = false`).
/// - Läuft gleichzeitig ein Desktop-Meeting, hat die Desktop-App Vorrang (übernimmt auch ein
///   bereits erkanntes Browser-Meeting).
/// - Browser erscheinen in `runningApps` nur, solange sie das Mic nutzen (sonst stünde jeder
///   offene Browser als „Meeting-App geöffnet“ im Menü).
///
/// Lesen der Prozess-Properties braucht keine TCC-Berechtigung. Polling alle 2 s
/// (HAL-Abfragen auf eigener Queue, Auswertung + Callback auf dem Haupt-Thread).
final class MeetingDetector {
    struct Status: Equatable {
        /// Laufende Meeting-Apps (Desktop: Haupt-App geöffnet; Browser: Mic aktiv).
        /// Desktop-Apps zuerst.
        var runningApps: [MeetingApp] = []
        /// App, in der gerade ein Meeting läuft (entprellt).
        var activeMeeting: MeetingApp?
    }

    /// Audio-Aktivität einer App (über alle ihre Prozesse).
    struct AudioActivity: Equatable {
        var input = false
        var output = false
        var bundleIDs: Set<String> = []
    }

    /// Haupt-Thread.
    var onChange: ((Status) -> Void)?
    private(set) var status = Status()

    let startDelay: TimeInterval = 6
    let stopGrace: TimeInterval = 15
    let pollInterval: TimeInterval = 2

    private let queue = DispatchQueue(label: "tiro.detector", qos: .utility)
    private var timer: Timer?
    private var started = false
    private var pollInFlight = false
    private var candidateSince: [String: Date] = [:]
    /// Seit wann das Ende-Signal fehlt (Desktop: Output, Browser: Mic).
    private var signalLostSince: Date?
    private var lastActivity: [String: AudioActivity] = [:]

    // MARK: - Lifecycle (Haupt-Thread)

    func start() {
        guard !started else { return }
        started = true
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(appsChanged),
                       name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appsChanged),
                       name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        let t = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in self?.poll() }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        poll()
    }

    func stop() {
        guard started else { return }
        started = false
        timer?.invalidate()
        timer = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// App, für die eine jetzt startende Aufnahme gedacht ist – dieselbe Wahl wie
    /// `SessionManager.startManually` (erkanntes Meeting, sonst erste laufende App).
    var recordingTarget: MeetingApp? { status.activeMeeting ?? status.runningApps.first }

    /// Bundle-IDs für den Systemaudio-Tap: bekannte IDs der Desktop-Apps + alle zuletzt
    /// gesehenen Audio-Prozesse der Desktop-Apps (z. B. Helper mit eigener Bundle-ID).
    /// Ist das Ziel ein Browser, kommen dessen IDs dazu (Haupt-App + alle Helper) – das nimmt
    /// den GESAMTEN Ton dieses Browsers auf, auch anderer Tabs (bekannte Einschränkung).
    /// Andere Browser bleiben draußen, damit z. B. YouTube nicht in einem Teams-Meeting landet.
    func tapBundleIDs() -> [String] {
        Self.tapBundleIDs(target: recordingTarget, activity: lastActivity)
    }

    /// Reine Logik zu `tapBundleIDs()` (testbar).
    static func tapBundleIDs(target: MeetingApp?, activity: [String: AudioActivity]) -> [String] {
        var ids = AppConstants.staticTapBundleIDs
        for app in AppConstants.desktopMeetingApps {
            ids.formUnion(activity[app.id]?.bundleIDs ?? [])
        }
        if let browser = target, browser.isBrowser {
            ids.formUnion(browser.mainBundleIDs + browser.extraTapBundleIDs)
            ids.formUnion(activity[browser.id]?.bundleIDs ?? [])
        }
        return ids.sorted()
    }

    /// Lesbarer Zustand fürs Menü.
    var description: String {
        if let app = status.activeMeeting { return String(localized: "Meeting detected in \(app.displayName)") }
        if status.runningApps.isEmpty { return String(localized: "No meeting app open") }
        let names = status.runningApps.map(\.displayName).joined(separator: ", ")
        let pending = status.runningApps.contains { candidateSince[$0.id] != nil }
        return pending ? String(localized: "\(names): meeting starting …") : String(localized: "\(names) open – no meeting")
    }

    @objc private func appsChanged() { poll() }

    // MARK: - Polling

    private func poll() {
        guard started, !pollInFlight else { return }
        pollInFlight = true

        // NSWorkspace auf dem Haupt-Thread lesen. Browser zählen hier noch nicht als
        // „laufend“ (erst mit Mic, s. evaluate) – ihre Bundle-Pfade braucht aber die
        // Zuordnung (Firefox-plugin-container, Helper mit fremder Bundle-ID, Safari-Heuristik).
        var runningApps: [MeetingApp] = []
        var bundlePaths: [(appID: String, path: String)] = []
        let running = NSWorkspace.shared.runningApplications
        for app in AppConstants.meetingApps {
            let instances = running.filter { app.mainBundleIDs.contains($0.bundleIdentifier ?? "") }
            guard !instances.isEmpty else { continue }
            if !app.isBrowser { runningApps.append(app) }
            for inst in instances {
                if let path = inst.bundleURL?.path { bundlePaths.append((app.id, path + "/")) }
            }
        }

        queue.async { [weak self] in
            let activity = CoreAudioProcesses.activity(apps: AppConstants.meetingApps, bundlePaths: bundlePaths)
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                self.evaluate(runningApps: runningApps, activity: activity, now: Date())
            }
        }
    }

    /// Zustandsmaschine (Haupt-Thread). Intern statt privat, damit sie sich mit
    /// simulierten Zeitreihen testen lässt.
    /// - Parameter runningApps: laufende Desktop-Meeting-Apps (Browser werden ignoriert und
    ///   anhand ihrer Mic-Aktivität ergänzt).
    func evaluate(runningApps desktopRunning: [MeetingApp], activity: [String: AudioActivity], now: Date) {
        // Diagnose: nur Änderungen loggen (Poll läuft im Sekundentakt).
        for app in AppConstants.meetingApps {
            let a = activity[app.id] ?? AudioActivity()
            let old = lastActivity[app.id] ?? AudioActivity()
            if a.input != old.input || a.output != old.output {
                Log.info(.detector, "\(app.displayName): Mic \(a.input ? "an" : "aus"), Ausgabe \(a.output ? "an" : "aus")")
            }
        }
        let desktop = desktopRunning.filter { !$0.isBrowser }
        lastActivity = activity
        var active = status.activeMeeting

        if let current = active {
            let a = activity[current.id] ?? AudioActivity()
            // Browser: Mic hält das Meeting (andere Tabs können dauerhaft Ton spielen);
            // Desktop: Output (stummgeschaltet schließen manche Apps das Mic).
            let signal = current.isBrowser ? a.input : a.output
            if signal {
                signalLostSince = nil
            } else if signalLostSince == nil {
                signalLostSince = now
                Log.info(.detector, "\(current.displayName): \(current.isBrowser ? "Mic" : "Ausgabe") weg – Meeting endet nach \(Int(stopGrace)) s ohne \(current.isBrowser ? "Mic" : "Ton")")
            }
            let appQuit = !current.isBrowser && !desktop.contains(current) && !a.input && !a.output
            if appQuit || (signalLostSince.map { now.timeIntervalSince($0) >= stopGrace } ?? false) {
                active = nil
                signalLostSince = nil
            }
        }

        // Kandidaten suchen: ohne Meeting alle Apps; während eines Browser-Meetings nur
        // Desktop-Apps (Vorrang). Reihenfolge von `meetingApps` = Desktop vor Browser.
        if active == nil || active?.isBrowser == true {
            let replacing = active
            var next: MeetingApp?
            for app in AppConstants.meetingApps where replacing == nil || !app.isBrowser {
                let a = activity[app.id] ?? AudioActivity()
                guard Self.isCandidate(app, a) else {
                    candidateSince[app.id] = nil
                    continue
                }
                let since = candidateSince[app.id] ?? now
                candidateSince[app.id] = since
                if next == nil, now.timeIntervalSince(since) >= startDelay {
                    next = app
                }
            }
            if let next {
                if let replacing {
                    Log.notice(.detector, "\(next.displayName)-Meeting hat Vorrang vor \(replacing.displayName)")
                }
                active = next
                candidateSince.removeAll()
                signalLostSince = nil
            }
        }

        // Browser zählen als „laufend“, solange sie das Mic nutzen oder ihr Meeting aktiv ist.
        let micBrowsers = AppConstants.browserApps.filter {
            (activity[$0.id]?.input ?? false) || $0 == active
        }
        let runningApps = desktop + micBrowsers
        if runningApps != status.runningApps {
            let names = runningApps.map(\.displayName).joined(separator: ", ")
            Log.info(.detector, "Laufende Meeting-Apps: \(names.isEmpty ? "keine" : names)")
        }

        let new = Status(runningApps: runningApps, activeMeeting: active)
        if new != status {
            if new.activeMeeting != status.activeMeeting {
                Log.notice(.detector, "Meeting-Erkennung: \(new.activeMeeting.map { "aktiv (\($0.displayName))" } ?? "beendet")")
            }
            status = new
            onChange?(new)
        }
    }

    /// Start-Signal einer App: Desktop braucht Mic UND Ton, Browser nur Mic (Output allein
    /// – YouTube – löst nie aus).
    static func isCandidate(_ app: MeetingApp, _ a: AudioActivity) -> Bool {
        app.isBrowser ? a.input : (a.input && a.output)
    }
}

// MARK: - Core-Audio-Prozessobjekte

enum CoreAudioProcesses {
    /// Momentaufnahme eines Core-Audio-Prozessobjekts.
    struct Snapshot: Equatable {
        var objectID: AudioObjectID
        var bundleID: String
        var pid: pid_t
        /// Executable-Pfad (nur gelesen, wenn die Bundle-ID nicht schon zuordnet).
        var path: String?
        var input: Bool
        var output: Bool
    }

    /// Geteilte Prozesse (WebKit-GPU), die einer App zugeordnet sind – vom Detector gepflegt,
    /// vom Tap gelesen (deshalb gesperrt). Zuordnung bleibt „klebrig“, solange der Prozess
    /// existiert und die App läuft: Schließt Safari das Mic kurz, bleibt sein GPU-Prozess im Tap.
    static let sharedPIDsDidChange = Notification.Name("tiro.sharedProcessPIDsDidChange")
    private static let sharedLock = NSLock()
    nonisolated(unsafe) private static var sharedPIDStore: Set<pid_t> = []
    static var sharedPIDs: Set<pid_t> {
        sharedLock.lock(); defer { sharedLock.unlock() }
        return sharedPIDStore
    }
    private static func setSharedPIDs(_ pids: Set<pid_t>) {
        sharedLock.lock()
        let changed = pids != sharedPIDStore
        let added = pids.subtracting(sharedPIDStore)
        sharedPIDStore = pids
        sharedLock.unlock()
        guard changed else { return }
        Log.info(.detector, "Geteilte Audio-Prozesse (WebKit-GPU) zugeordnet: "
                 + (pids.isEmpty ? "keine" : pids.sorted().map { "PID \($0)" }.joined(separator: ", ")))
        if !added.isEmpty { NotificationCenter.default.post(name: sharedPIDsDidChange, object: nil) }
    }

    /// Aggregiert Input-/Output-Aktivität pro Meeting-App über alle zugehörigen Prozesse.
    /// - Parameter bundlePaths: Bundle-Pfade laufender Haupt-Apps (mit "/" am Ende) –
    ///   Prozesse mit Executable darin zählen zur App (Helper mit fremder Bundle-ID).
    static func activity(apps: [MeetingApp],
                         bundlePaths: [(appID: String, path: String)]) -> [String: MeetingDetector.AudioActivity] {
        let procs = snapshots { bundleID in
            // Pfad nur lesen, wenn die Bundle-ID nichts zuordnet und Pfade helfen können.
            !bundlePaths.isEmpty && !apps.contains { $0.matches(bundleID: bundleID) }
        }
        let result = aggregate(procs, apps: apps, bundlePaths: bundlePaths, sharedPIDs: sharedPIDs)
        setSharedPIDs(result.sharedPIDs)
        return result.activity
    }

    /// Reine Zuordnung (testbar): Prozess → App, Aktivität pro App, neue Menge der
    /// zugeordneten geteilten Prozesse.
    ///
    /// Geteilte Bundle-IDs (`MeetingApp.sharedProcessBundleIDs`, z. B. `com.apple.WebKit.GPU`)
    /// zählen nur zur App, wenn sie läuft (Eintrag in `bundlePaths`) und der Prozess gerade
    /// Mic-Input betreibt oder schon zugeordnet war. Heuristik: Ein anderes WebKit-Programm,
    /// das gleichzeitig das Mic nutzt, würde ebenfalls Safari zugerechnet.
    static func aggregate(_ procs: [Snapshot], apps: [MeetingApp],
                          bundlePaths: [(appID: String, path: String)],
                          sharedPIDs known: Set<pid_t>)
        -> (activity: [String: MeetingDetector.AudioActivity], sharedPIDs: Set<pid_t>) {
        let runningIDs = Set(bundlePaths.map(\.appID))
        var result: [String: MeetingDetector.AudioActivity] = [:]
        var shared: Set<pid_t> = []
        for p in procs {
            var appID: String?
            if let owner = apps.first(where: { $0.sharedProcessBundleIDs.contains(p.bundleID) }) {
                guard runningIDs.contains(owner.id), p.pid > 0,
                      p.input || known.contains(p.pid) else { continue }
                shared.insert(p.pid)
                appID = owner.id
            } else {
                appID = apps.first { $0.matches(bundleID: p.bundleID) }?.id
                if appID == nil, let path = p.path {
                    appID = bundlePaths.first { path.hasPrefix($0.path) }?.appID
                }
            }
            guard let id = appID else { continue }
            var a = result[id] ?? MeetingDetector.AudioActivity()
            if !p.bundleID.isEmpty { a.bundleIDs.insert(p.bundleID) }
            if p.input { a.input = true }
            if p.output { a.output = true }
            result[id] = a
        }
        return (result, shared)
    }

    /// Liest alle Prozessobjekte. `needsPath` entscheidet pro Bundle-ID, ob der
    /// Executable-Pfad gebraucht wird (spart proc_pidpath für zugeordnete Prozesse).
    static func snapshots(needsPath: (String) -> Bool = { _ in false }) -> [Snapshot] {
        processObjectIDs().map { obj in
            let bundleID = string(obj, kAudioProcessPropertyBundleID) ?? ""
            let pid = pid(obj) ?? -1
            return Snapshot(objectID: obj, bundleID: bundleID, pid: pid,
                            path: pid > 0 && needsPath(bundleID) ? executablePath(pid) : nil,
                            input: bool(obj, kAudioProcessPropertyIsRunningInput),
                            output: bool(obj, kAudioProcessPropertyIsRunningOutput))
        }
    }

    /// Prozessobjekte, deren Bundle-ID in `bundleIDs` liegt oder mit „<ID>.“ beginnt
    /// (Helper wie `com.microsoft.teams2.helper`) – ohne Groß-/Kleinschreibung (Arc:
    /// `company.thebrowser.Browser` vs. Helper `company.thebrowser.browser.helper`).
    /// Geteilte Bundle-IDs (WebKit-GPU) nur mit zugeordneter PID. Für den Tap über
    /// Prozessobjekte (< macOS 26 bzw. bei geteilten Prozessen).
    static func objectIDs(matchingBundleIDs bundleIDs: [String]) -> [(id: AudioObjectID, bundleID: String)] {
        let procs = processObjectIDs().map { obj in
            Snapshot(objectID: obj, bundleID: string(obj, kAudioProcessPropertyBundleID) ?? "",
                     pid: pid(obj) ?? -1, path: nil, input: false, output: false)
        }
        return match(procs, bundleIDs: bundleIDs, sharedPIDs: sharedPIDs)
            .map { ($0.objectID, $0.bundleID) }
    }

    /// Reine Logik zu `objectIDs(matchingBundleIDs:)` (testbar).
    static func match(_ procs: [Snapshot], bundleIDs: [String], sharedPIDs: Set<pid_t>) -> [Snapshot] {
        let wanted = Set(bundleIDs.map { $0.lowercased() })
        let sharedIDs = Set(AppConstants.sharedProcessBundleIDs.map { $0.lowercased() })
        return procs.filter { p in
            let bid = p.bundleID.lowercased()
            guard !bid.isEmpty else { return false }
            if sharedIDs.contains(bid) { return wanted.contains(bid) && sharedPIDs.contains(p.pid) }
            return wanted.contains(bid) || wanted.contains { bid.hasPrefix($0 + ".") }
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func processObjectIDs() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func bool(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var addr = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr && value != 0
    }

    private static func pid(_ obj: AudioObjectID) -> pid_t? {
        var addr = address(kAudioProcessPropertyPID)
        var value: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)   // PROC_PIDPATHINFO_MAXSIZE
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }
}
