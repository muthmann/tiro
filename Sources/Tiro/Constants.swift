import Foundation

/// Eine beobachtete Meeting-App inkl. ihrer Helper-Prozesse.
struct MeetingApp: Equatable, Hashable {
    /// Desktop-Meeting-App (Webex/Teams/Zoom) oder Browser (Web-Meetings: Google Meet,
    /// Jitsi, Teams/Zoom/Webex im Browser).
    enum Kind: Hashable { case desktop, browser }

    /// Kurzname für Session-Ordner ("webex", "teams", "zoom", "chrome", …).
    let id: String
    let displayName: String
    /// Bundle-IDs der Haupt-App (NSWorkspace).
    let mainBundleIDs: [String]
    /// Präfixe, über die Helper-Prozesse (Audio-/Media-Prozesse) zugeordnet werden.
    let helperBundleIDPrefixes: [String]
    /// Zusätzliche, bekannte Bundle-IDs für den Systemaudio-Tap (Helper, die Audio abspielen).
    let extraTapBundleIDs: [String]
    var kind: Kind = .desktop
    /// Startet ein erkanntes Meeting dieser App automatisch eine Aufnahme? Browser nicht:
    /// Mic im Browser ist nicht immer ein Meeting (Diktat, Sprachnachricht). Für Browser
    /// überschreibt die Einstellung „Browser-Meetings automatisch aufnehmen“ den Wert,
    /// s. `autoRecords(browserMeetings:)`.
    var autoRecordByDefault = true
    /// Bundle-IDs von Prozessen, die sich mehrere Apps teilen (WebKit-XPC-Dienste wie
    /// `com.apple.WebKit.GPU` – Safari, Mail, Podcasts, … haben je einen eigenen).
    /// Solche Prozesse zählen nur zur App, solange sie läuft und der Prozess Mic-Input
    /// betreibt (bzw. schon betrieben hat), s. `CoreAudioProcesses.aggregate`.
    var sharedProcessBundleIDs: [String] = []

    var isBrowser: Bool { kind == .browser }

    func matches(bundleID: String) -> Bool {
        guard !bundleID.isEmpty else { return false }
        return mainBundleIDs.contains(bundleID)
            || helperBundleIDPrefixes.contains { bundleID.hasPrefix($0) }
    }

    /// Soll ein erkanntes Meeting dieser App automatisch aufgenommen werden?
    /// (zusätzlich zum globalen Schalter „Meetings automatisch aufnehmen“)
    func autoRecords(browserMeetings: Bool) -> Bool {
        isBrowser ? browserMeetings : autoRecordByDefault
    }

    /// Ein Browser-Eintrag: Chromium-Browser spielen Audio aus einem Utility-Helper
    /// (`<ID>.helper`) ab und nehmen dort auch das Mic auf.
    fileprivate static func browser(id: String, name: String, bundleIDs: [String],
                                    helperPrefixes: [String], extraTap: [String] = [],
                                    shared: [String] = []) -> MeetingApp {
        MeetingApp(id: id, displayName: "Browser (\(name))", mainBundleIDs: bundleIDs,
                   helperBundleIDPrefixes: helperPrefixes, extraTapBundleIDs: extraTap,
                   kind: .browser, autoRecordByDefault: false, sharedProcessBundleIDs: shared)
    }
}

/// Zentrale Konstanten.
enum AppConstants {
    /// Desktop-Meeting-Apps. Helper-IDs per Inspektion der installierten Bundles
    /// (Webex 46.x, Teams 2) ermittelt. Prozesse, deren Executable im Bundle einer
    /// laufenden Haupt-App liegt, werden zusätzlich über den Pfad zugeordnet.
    static let desktopMeetingApps: [MeetingApp] = [
        MeetingApp(
            id: "webex", displayName: "Webex",
            mainBundleIDs: ["Cisco-Systems.Spark", "com.ciscowebex.app.webex", "com.webex.webex"],
            helperBundleIDPrefixes: ["Cisco-Systems.Spark", "com.cisco.webex", "com.ciscowebex", "com.webex"],
            extraTapBundleIDs: []),
        MeetingApp(
            id: "teams", displayName: "Teams",
            mainBundleIDs: ["com.microsoft.teams2", "com.microsoft.teams"],
            helperBundleIDPrefixes: ["com.microsoft.teams"],
            // Teams 2 spielt Call-Audio über WebView2-/ModuleHost-Helper ab.
            extraTapBundleIDs: ["com.microsoft.teams2.helper", "com.microsoft.teams2.modulehost",
                                "com.microsoft.edgewebview2.helper"]),
        MeetingApp(
            id: "zoom", displayName: "Zoom",
            mainBundleIDs: ["us.zoom.xos"],
            helperBundleIDPrefixes: ["us.zoom."],
            extraTapBundleIDs: [])
    ]

    /// Browser für Web-Meetings. Chrome/Edge/Firefox per Inspektion der installierten
    /// Bundles ermittelt (Chrome 158: alle Audio-/Utility-Helper `com.google.Chrome.helper`,
    /// Renderer `….helper.renderer`; Firefox: Content-/Audio-Prozesse
    /// `org.mozilla.plugincontainer` im Firefox-Bundle). Brave/Arc/Vivaldi/Opera nach
    /// Chromium-Schema; Helper im Bundle der laufenden App greifen ohnehin über den Pfad.
    /// Präfixe mit „.“ am Ende, damit z. B. Chrome-Remote-Desktop nicht mitzählt;
    /// PWA-Shims (`com.google.Chrome.app.<id>`, z. B. Google Meet als App) zählen zum Browser.
    static let browserApps: [MeetingApp] = [
        .browser(id: "chrome", name: "Chrome", bundleIDs: ["com.google.Chrome"],
                 helperPrefixes: ["com.google.Chrome."], extraTap: ["com.google.Chrome.helper"]),
        .browser(id: "edge", name: "Edge", bundleIDs: ["com.microsoft.edgemac"],
                 helperPrefixes: ["com.microsoft.edgemac."], extraTap: ["com.microsoft.edgemac.helper"]),
        .browser(id: "brave", name: "Brave", bundleIDs: ["com.brave.Browser"],
                 helperPrefixes: ["com.brave.Browser."], extraTap: ["com.brave.Browser.helper"]),
        .browser(id: "arc", name: "Arc", bundleIDs: ["company.thebrowser.Browser"],
                 helperPrefixes: ["company.thebrowser."], extraTap: ["company.thebrowser.browser.helper"]),
        .browser(id: "vivaldi", name: "Vivaldi", bundleIDs: ["com.vivaldi.Vivaldi"],
                 helperPrefixes: ["com.vivaldi.Vivaldi."], extraTap: ["com.vivaldi.Vivaldi.helper"]),
        .browser(id: "opera", name: "Opera", bundleIDs: ["com.operasoftware.Opera"],
                 helperPrefixes: ["com.operasoftware.Opera."], extraTap: ["com.operasoftware.Opera.helper"]),
        // Firefox: Mic im Hauptprozess, Ton aus den Content-Prozessen (plugin-container).
        .browser(id: "firefox", name: "Firefox", bundleIDs: ["org.mozilla.firefox"],
                 helperPrefixes: ["org.mozilla.firefox."], extraTap: ["org.mozilla.plugincontainer"]),
        // Safari: Mic + Ton laufen im WebKit-GPU-Prozess (XPC-Dienst, PPID launchd, Bundle-ID
        // ohne Safari-Präfix). Ohne private API (responsible PID) nicht eindeutig zuordenbar –
        // daher Heuristik: GPU-Prozess mit Mic-Input, solange Safari läuft (s. sharedProcessBundleIDs).
        .browser(id: "safari", name: "Safari", bundleIDs: ["com.apple.Safari"],
                 helperPrefixes: ["com.apple.Safari."], shared: ["com.apple.WebKit.GPU"])
    ]

    /// Alle beobachteten Apps. Reihenfolge = Vorrang: Desktop-Apps vor Browsern
    /// (laufen beide, gewinnt die Desktop-App).
    static let meetingApps: [MeetingApp] = desktopMeetingApps + browserApps

    /// Statische Bundle-IDs für den Tap (Desktop-Apps + bekannte Helper). Browser kommen
    /// nur dazu, wenn ein Browser-Meeting aufgenommen wird (s. `MeetingDetector.tapBundleIDs`).
    static var staticTapBundleIDs: Set<String> {
        Set(desktopMeetingApps.flatMap { $0.mainBundleIDs + $0.extraTapBundleIDs })
    }

    /// Bundle-IDs geteilter Prozesse (nur per PID-Zuordnung tappen, s. `SystemTapCapture`).
    static let sharedProcessBundleIDs: Set<String> = Set(meetingApps.flatMap(\.sharedProcessBundleIDs))

    /// Ausgabeformat: 16 kHz mono s16 (NeMo-Speech.cpp resamplet ohnehin).
    static let outputSampleRate: Double = 16_000
    static let outputChannels: Int = 1

    /// Standard-Ablage der Session-Ordner: ~/Library/Application Support/Tiro/meetings/<…>/
    /// (in den Einstellungen änderbar, s. `Settings.recordingsRoot`).
    static var defaultRecordingsRoot: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)) ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent("Tiro/meetings", isDirectory: true)
    }

    /// Session-Ordner-Name: YYYY-MM-DD_HH-MM_<app>
    static func sessionDirectoryName(at date: Date, app: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd_HH-mm"
        return "\(f.string(from: date))_\(app)"
    }
}
