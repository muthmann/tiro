import AppKit
import Sparkle

/// Auto-Updates über Sparkle.
///
/// Feed-URL (`SUFeedURL`), öffentlicher EdDSA-Schlüssel (`SUPublicEDKey`) und ggf. der
/// Lese-Token für die private GitLab-Package-Registry (`TiroUpdateAuthorization`) schreibt
/// `build.sh` in die Info.plist. Fehlt die Feed-URL (lokaler Entwickler-Build ohne
/// `release.env`), bleibt der Updater aus – dann gibt es keine Fehlermeldungen.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    private let controller: SPUStandardUpdaterController?

    /// Anzeige-Version aus dem Bundle, z. B. „0.2.0“.
    let version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

    var isAvailable: Bool { controller != nil }

    private init() {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let feed = info["SUFeedURL"] as? String, !feed.isEmpty,
              let key = info["SUPublicEDKey"] as? String, !key.isEmpty else {
            Log.info(.updater, "Updates aus (kein SUFeedURL/SUPublicEDKey im Bundle)")
            controller = nil
            return
        }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
        // Private Registry: Sparkle schickt diese Header bei Appcast, Release-Notes und Download mit.
        if let auth = info["TiroUpdateAuthorization"] as? String, !auth.isEmpty {
            controller.updater.httpHeaders = ["Authorization": auth]
        }
        controller.startUpdater()
        self.controller = controller
        Log.info(.updater, "Updates an: \(feed)")
    }

    /// „Nach Updates suchen …“ – zeigt immer ein Ergebnis (auch „aktuell“).
    func checkForUpdates() {
        // Accessory-App: ohne Aktivierung landet das Sparkle-Fenster hinter anderen Apps.
        NSApp.activate()
        controller?.checkForUpdates(nil)
    }
}
