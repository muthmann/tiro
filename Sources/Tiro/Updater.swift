import AppKit
import Sparkle

/// Auto-Updates über Sparkle.
///
/// Feed-URL (`SUFeedURL`, Appcast des neuesten GitHub-Releases) und öffentlichen
/// EdDSA-Schlüssel (`SUPublicEDKey`) schreibt `build.sh` nur in Release-Builds in die
/// Info.plist. Fehlen sie (lokaler Build), bleibt der Updater aus – ohne Fehlermeldungen.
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
