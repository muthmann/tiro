import AppKit
import AVFoundation
import Combine
import SwiftUI

/// Einstieg: reine AppKit-App (LSUIElement) mit Menüleisten-Symbol + Fallback-Fenster.
///
/// Warum kein SwiftUI-`MenuBarExtra`: Auf MacBooks mit Notch verschwinden neue
/// Menüleisten-Symbole oft hinter der Kamera-Aussparung (macOS legt sie links neben die
/// vorhandenen). Mit `NSStatusItem` lässt sich die Startposition setzen, die Sichtbarkeit
/// prüfen und bei Bedarf das Fenster öffnen.
@main
enum TiroMain {
    @MainActor
    static func main() {
        // `tiro list|show|…` (oder Aufruf über den Symlink `tiro`): Kommandozeile statt App.
        if TiroCLI.handles(CommandLine.arguments) { exit(TiroCLI.run(CommandLine.arguments)) }
        // Logs zeilenweise ausgeben (sonst bei Umleitung in Dateien gepuffert).
        setvbuf(stdout, nil, _IOLBF, 0)
        Log.installCrashHandlers()
        Log.logStartup()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSOpenSavePanelDelegate {
    private let session = SessionManager()
    private let settings = Settings.shared
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var window: NSWindow?
    /// Offene Sprecher-Fenster (Schlüssel: Session-Name).
    private var editorWindows: [String: NSWindow] = [:]
    private var settingsWindow: NSWindow?
    private var settingsTabs: NSTabViewController?
    private var cancellables = Set<AnyCancellable>()

    /// Autosave-Name des Status-Items (Schlüssel für die gespeicherte Position).
    private static let statusItemName = "tiro-status"
    private static let launchedBeforeKey = "hasLaunchedBefore"

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = Updater.shared  // startet die automatische Update-Prüfung
        NSApp.mainMenu = Self.makeMainMenu()
        NSApp.applicationIconImage = Self.makeAppIcon()
        setupStatusItem()
        setupPopover()

        session.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateStatusIcon() }
            .store(in: &cancellables)

        session.startMonitoring()
        updateStatusIcon()
        requestMicrophoneAccessIfNeeded()

        let firstLaunch = !UserDefaults.standard.bool(forKey: Self.launchedBeforeKey)
        UserDefaults.standard.set(true, forKey: Self.launchedBeforeKey)
        // Menüleiste braucht einen Moment fürs Layout – danach Sichtbarkeit prüfen.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            let visible = self.isStatusItemVisible()
            let frame = self.statusItem.button?.window?.frame ?? .zero
            Log.write(visible ? .info : .warning, .ui, "Menüleisten-Symbol sichtbar: \(visible) (Frame \(frame))")
            if firstLaunch || !visible { self.showWindow() }
            // TIRO_OPEN_SETTINGS=<Tab-Nummer 0–5> öffnet die Einstellungen (zum Testen der UI).
            if let raw = ProcessInfo.processInfo.environment["TIRO_OPEN_SETTINGS"] {
                self.showSettings(Int(raw).flatMap(SettingsTab.init(rawValue:)))
            }
        }
    }

    /// App erneut gestartet (Finder, Spotlight, `open dist/Tiro.app`) → Fenster zeigen.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Log.notice(.app, "App wird beendet")
        session.prepareForTermination()
        Log.flush()
        return .terminateNow
    }

    // MARK: - Status-Item

    private func setupStatusItem() {
        // Startposition weit rechts (Abstand vom rechten Rand in pt; Systemsymbole liegen bei
        // ~130–500). Nur setzen, wenn der Nutzer das Symbol noch nie verschoben hat –
        // danach merkt sich macOS die per ⌘-Ziehen gewählte Position selbst.
        let positionKey = "NSStatusItem Preferred Position \(Self.statusItemName)"
        if UserDefaults.standard.object(forKey: positionKey) == nil {
            UserDefaults.standard.set(300, forKey: positionKey)
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.autosaveName = Self.statusItemName
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.setAccessibilityLabel("Tiro")
        }
    }

    private func setupPopover() {
        popover.behavior = .transient
        popover.animates = false
        let host = NSHostingController(rootView: ContentView(
            session: session, settings: settings, presentation: .popover,
            openTranscript: { [weak self] doc in
                self?.popover.performClose(nil)
                self?.showTranscript(doc)
            },
            openTranscriptFile: { [weak self] in
                self?.popover.performClose(nil)
                self?.openTranscriptAction(nil)
            },
            openSettings: { [weak self] tab in
                self?.popover.performClose(nil)
                self?.showSettings(tab)
            }))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            NSApp.activate()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let symbol: String
        var tint: NSColor?
        switch session.state {
        case .capturing:
            symbol = "record.circle.fill"
            tint = .systemRed
        case .finalizing:
            symbol = "hourglass"
        case .idle:
            symbol = session.detection.runningApps.isEmpty ? "video.slash" : "video"
        }
        var image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Tiro")
        if let tint {
            image = image?.withSymbolConfiguration(.init(paletteColors: [tint]))
            image?.isTemplate = false
        } else {
            image?.isTemplate = true
        }
        button.image = image
        button.toolTip = "Tiro – \(session.statusText)\n\(session.detectionText)"
    }

    /// Heuristik: Symbol nicht sichtbar, wenn sein Fenster verdeckt ist, außerhalb aller
    /// Bildschirme liegt oder hinter der Kamera-Notch sitzt.
    private func isStatusItemVisible() -> Bool {
        guard statusItem.isVisible, let w = statusItem.button?.window else { return false }
        guard w.occlusionState.contains(.visible) else { return false }
        let f = w.frame
        guard f.width > 0, let screen = NSScreen.screens.first(where: { $0.frame.intersects(f) }) else {
            return false
        }
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            let notchMinX = screen.frame.minX + left.width
            let notchMaxX = screen.frame.maxX - right.width
            if f.maxX > notchMinX && f.minX < notchMaxX { return false }
        }
        return true
    }

    // MARK: - Fenster

    func showWindow() {
        if window == nil {
            let host = NSHostingController(rootView: ContentView(
                session: session, settings: settings, presentation: .window,
                statusItemHidden: { [weak self] in !(self?.isStatusItemVisible() ?? true) },
                openTranscript: { [weak self] doc in self?.showTranscript(doc) },
                openTranscriptFile: { [weak self] in self?.openTranscriptAction(nil) },
                openSettings: { [weak self] tab in self?.showSettings(tab) }))
            host.sizingOptions = .preferredContentSize
            let w = NSWindow(contentViewController: host)
            w.title = "Tiro"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            window = w
        }
        // Solange das Fenster offen ist: Dock-Symbol + ⌘-Tab, damit es auffindbar bleibt.
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if let key = editorWindows.first(where: { $0.value === closing })?.key {
            editorWindows[key] = nil
        }
        // Dock-Symbol nur, solange noch ein Tiro-Fenster offen ist.
        let others = ([window, settingsWindow].compactMap { $0 } + Array(editorWindows.values))
            .filter { $0 !== closing && $0.isVisible }
        if others.isEmpty { NSApp.setActivationPolicy(.accessory) }
    }

    // MARK: - Sprecher-Fenster

    func showTranscript(_ doc: TranscriptDocument) {
        let w: NSWindow
        if let existing = editorWindows[doc.sessionName] {
            w = existing
        } else {
            let host = NSHostingController(rootView: TranscriptEditorView(doc: doc, settings: settings, session: session))
            w = NSWindow(contentViewController: host)
            w.title = String(localized: "Assign speakers – \(doc.title.isEmpty ? doc.sessionName : doc.title)")
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.setContentSize(NSSize(width: 780, height: 720))
            w.center()
            editorWindows[doc.sessionName] = w
        }
        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    // MARK: - Einstellungen

    /// Einstellungsfenster (Toolbar-Tabs wie in anderen Mac-Apps), optional direkt auf einem Tab.
    func showSettings(_ tab: SettingsTab? = nil) {
        if settingsWindow == nil {
            let tabs = NSTabViewController()
            tabs.tabStyle = .toolbar
            for t in SettingsTab.allCases {
                let host = NSHostingController(rootView: SettingsPane(tab: t, session: session, settings: settings))
                host.title = t.title
                let item = NSTabViewItem(viewController: host)
                item.label = t.title
                item.image = NSImage(systemSymbolName: t.symbol, accessibilityDescription: t.title)
                tabs.addTabViewItem(item)
            }
            let w = NSWindow(contentViewController: tabs)
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.toolbarStyle = .preference
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.setContentSize(SettingsPane.size)
            w.center()
            settingsTabs = tabs
            settingsWindow = w
        }
        if let tab { settingsTabs?.selectedTabViewItemIndex = tab.rawValue }
        NSApp.setActivationPolicy(.regular)
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Tiro-Hilfsdateien sind auch JSON, aber keine Transkripte – im Dateiwähler ausgrauen.
    nonisolated private static let nonTranscriptFiles: Set<String> = ["meta.json", "metadata.json", SpeakerEmbeddingsFile.fileName]

    nonisolated func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        !Self.nonTranscriptFiles.contains(url.lastPathComponent.lowercased())
    }

    /// „Transkript öffnen …“: beliebiges finales Transkript (.json) wählen.
    @objc private func openTranscriptAction(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a transcript: the .json with the same name as the .md (not meta.json)")
        panel.directoryURL = settings.transcriptsRoot ?? settings.recordingsRoot
        panel.delegate = self
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            showTranscript(try session.document(for: url))
        } catch {
            let alert = NSAlert()
            alert.messageText = error is TranscriptDocument.DocumentError ? String(localized: "Not a transcript") : String(localized: "Transcript not readable")
            alert.informativeText = "\(url.path)\n\n\(error.localizedDescription)"
            alert.runModal()
        }
    }

    // MARK: - Berechtigungen

    /// Mikrofon-Berechtigung früh anfragen, damit der Prompt nicht mitten im Meeting kommt.
    private func requestMicrophoneAccessIfNeeded() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Log.write(granted ? .info : .warning, .mic, "Mikrofon-Berechtigung: \(granted ? "erteilt" : "abgelehnt")")
        }
    }

    // MARK: - Menü & Icon

    /// Hauptmenü – auch als Accessory-App nötig, damit ⌘C/⌘V/⌘A in Textfeldern funktionieren.
    private static func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Tiro")
        appMenu.addItem(withTitle: String(localized: "Show Window"), action: #selector(AppDelegate.showWindowAction(_:)), keyEquivalent: "0")
        appMenu.addItem(withTitle: String(localized: "Open Transcript …"), action: #selector(AppDelegate.openTranscriptAction(_:)), keyEquivalent: "o")
        appMenu.addItem(withTitle: String(localized: "Settings …"), action: #selector(AppDelegate.showSettingsAction(_:)), keyEquivalent: ",")
        appMenu.addItem(withTitle: String(localized: "People …"), action: #selector(AppDelegate.showPeopleAction(_:)), keyEquivalent: "")
        if Updater.shared.isAvailable {
            appMenu.addItem(withTitle: String(localized: "Check for Updates …"), action: #selector(AppDelegate.checkForUpdatesAction(_:)), keyEquivalent: "")
        }
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Hide Tiro"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: String(localized: "Quit Tiro"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: String(localized: "Edit"))
        edit.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: String(localized: "Window"))
        windowMenu.addItem(withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        return main
    }

    @objc private func showWindowAction(_ sender: Any?) { showWindow() }
    @objc private func showSettingsAction(_ sender: Any?) { showSettings() }
    @objc private func showPeopleAction(_ sender: Any?) { showSettings(.people) }

    @objc private func checkForUpdatesAction(_ sender: Any?) {
        popover.performClose(nil)
        Updater.shared.checkForUpdates()
    }

    /// Einfaches App-Icon (Dock, solange das Fenster offen ist) – das Bundle hat keine .icns.
    private static func makeAppIcon() -> NSImage {
        let size = NSSize(width: 512, height: 512)
        return NSImage(size: size, flipped: false) { rect in
            let inset = rect.insetBy(dx: 40, dy: 40)
            let path = NSBezierPath(roundedRect: inset, xRadius: 96, yRadius: 96)
            NSGradient(starting: NSColor(calibratedRed: 0.20, green: 0.22, blue: 0.30, alpha: 1),
                       ending: NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.13, alpha: 1))?
                .draw(in: path, angle: -90)
            let config = NSImage.SymbolConfiguration(pointSize: 220, weight: .semibold)
                .applying(.init(paletteColors: [.systemRed]))
            if let symbol = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let s = symbol.size
                symbol.draw(in: NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2,
                                       width: s.width, height: s.height))
            }
            return true
        }
    }
}
