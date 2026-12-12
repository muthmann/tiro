import AppKit
import SwiftUI

/// Tabs des Einstellungsfensters (Reihenfolge = Toolbar).
enum SettingsTab: Int, CaseIterable {
    case general, recording, transcription, people, ai, automation

    var title: String {
        switch self {
        case .general: return String(localized: "General")
        case .recording: return String(localized: "Recording")
        case .transcription: return String(localized: "Transcription")
        case .people: return String(localized: "People")
        case .ai: return String(localized: "AI")
        case .automation: return String(localized: "Automation")
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .recording: return "mic"
        case .transcription: return "text.bubble"
        case .people: return "person.2"
        case .ai: return "sparkles"
        case .automation: return "bolt"
        }
    }
}

/// Inhalt eines Tabs. Alle Tabs gleich groß – das Fenster springt beim Wechseln nicht.
struct SettingsPane: View {
    let tab: SettingsTab
    @ObservedObject var session: SessionManager
    @ObservedObject var settings: Settings

    static let size = CGSize(width: 560, height: 480)

    var body: some View {
        Group {
            switch tab {
            case .general: GeneralSettings(settings: settings)
            case .recording: RecordingSettings(session: session, settings: settings)
            case .transcription: TranscriptionSettings(session: session, settings: settings)
            case .people: PeopleView(store: .shared, settings: settings)
            case .ai: AISettings(ai: session.ai, settings: settings)
            case .automation: AutomationSettings(session: session, settings: settings)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }
}

extension Text {
    /// Erklärtext unter einer Gruppe.
    func footnote() -> some View {
        font(.system(size: 11))
            .foregroundColor(.secondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Allgemein

private struct GeneralSettings: View {
    @ObservedObject var settings: Settings

    var body: some View {
        Form {
            Section {
                TextField("My name", text: $settings.myName, prompt: Text("e.g. Jane Doe"))
            } footer: {
                Text("Given to the speaker who talks most while your microphone is louder than the others' audio – reliable with headphones. In in-person conversations, Tiro recognizes you by your voice (People).")
                    .footnote()
            }

            Section {
                Toggle("Record meetings automatically", isOn: $settings.autoRecord)
                Toggle("Also record browser meetings automatically", isOn: $settings.autoRecordBrowsers)
                    .disabled(!settings.autoRecord)
                    .help("Tiro detects Google Meet, Jitsi and Webex/Teams/Zoom in the browser as soon as the browser uses the microphone. That can also be dictation – so it's off by default. All audio of that browser is recorded, including other tabs.")
                Toggle("Meeting name & attendees from calendar", isOn: $settings.useCalendar)
                if settings.useCalendar && CalendarLookup.isDenied {
                    Text("Calendar access denied – System Settings → Privacy & Security → Calendars.")
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Meetings")
            } footer: {
                Text("Automatic: as soon as the microphone and the app's audio are running in Webex, Teams or Zoom, recording starts and ends with the meeting. Start in-person conversations from the menu with “Record conversation”. The calendar provides the title and the invitees as name suggestions.")
                    .footnote()
            }

            Section("Tiro") {
                LabeledContent("Version", value: Updater.shared.version)
                HStack {
                    Button("Show logs") {
                        Log.flush()
                        NSWorkspace.shared.activateFileViewerSelecting([Log.fileURL])
                    }
                    .help("Show the log file in Finder (each recording also has its own session.log)")
                    if Updater.shared.isAvailable {
                        Button("Check for updates …") { Updater.shared.checkForUpdates() }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Aufnahme

private struct RecordingSettings: View {
    @ObservedObject var session: SessionManager
    @ObservedObject var settings: Settings

    var body: some View {
        Form {
            Section {
                LabeledContent("Mic gain") {
                    HStack {
                        Slider(value: $settings.micGain, in: 0...3, step: 0.1)
                        Text(String(format: "%.1f", settings.micGain))
                            .monospacedDigit()
                            .frame(width: 26, alignment: .trailing)
                    }
                }
                Toggle("Filter speaker echo (beta)", isOn: $settings.cancelEcho)
                if session.state == .capturing {
                    LevelMeterView(levels: session.levels)
                }
            } header: {
                Text("Microphone")
            } footer: {
                Text(session.state == .capturing
                     ? "Mic gain: volume of your voice in the mix (1.0 = unchanged). Filter echo: for meetings without headphones – removes the others' voices from your microphone. Both apply from the next recording."
                     : "Mic gain: volume of your voice in the mix (1.0 = unchanged). Filter echo: for meetings without headphones – removes the others' voices from your microphone. Both apply from the next recording. You can see the levels during a recording.")
                    .footnote()
            }

            Section {
                PathRow(label: String(localized: "Recordings"), path: $settings.recordingsPath,
                        defaultText: (AppConstants.defaultRecordingsRoot.path as NSString).abbreviatingWithTildeInPath,
                        defaultURL: AppConstants.defaultRecordingsRoot,
                        help: String(localized: "Session folders with meeting.wav"))
                PathRow(label: String(localized: "Transcripts"), path: $settings.transcriptsPath,
                        defaultText: String(localized: "in the session folder"),
                        defaultURL: settings.recordingsRoot,
                        help: String(localized: "Final transcripts as <session>.md/.json"))
                Picker("Delete recordings", selection: $settings.recordingRetentionDays) {
                    ForEach(Settings.retentionChoices, id: \.self) { days in
                        Text(days == 0 ? "never" : "after \(days) days").tag(days)
                    }
                }
            } header: {
                Text("Storage locations")
            } footer: {
                Text("Applies from the next recording. Only the meeting.wav of fully transcribed meetings is deleted (moved to the Trash) – transcripts and voice profiles stay, but audio samples no longer play afterwards.")
                    .footnote()
            }
        }
        .formStyle(.grouped)
    }
}

/// Eine Zeile „Speicherort“: Pfad (Klick → Finder), Ordner wählen, auf Standard zurücksetzen.
struct PathRow: View {
    let label: String
    @Binding var path: String
    /// Anzeige, wenn kein eigener Ordner gesetzt ist.
    let defaultText: String
    /// Ordner, der beim Klick auf den Standard-Eintrag geöffnet wird.
    let defaultURL: URL
    let help: String

    private var customURL: URL? { Settings.directoryURL(path) }

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
                Button {
                    let url = customURL ?? defaultURL
                    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(url)
                } label: {
                    Text(customURL.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? defaultText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundColor(customURL == nil ? .secondary : .primary)
                }
                .buttonStyle(.plain)
                .help("\(help)\n\((customURL ?? defaultURL).path)\nClick: open in Finder")
                Button {
                    chooseFolder()
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Choose folder …")
                Button {
                    path = ""
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.borderless)
                .help("Reset to default")
                .opacity(customURL == nil ? 0 : 1)
                .disabled(customURL == nil)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose a location for \(label)")
        panel.directoryURL = customURL ?? defaultURL
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard FileManager.default.isWritableFile(atPath: url.path) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Folder not writable")
            alert.informativeText = url.path
            alert.runModal()
            return
        }
        path = url.path
    }
}

// MARK: - Transkription

private struct TranscriptionSettings: View {
    @ObservedObject var session: SessionManager
    @ObservedObject var settings: Settings
    @ObservedObject var pipeline: LocalPipeline = .shared

    private var provider: TranscriptionProvider { settings.provider }

    var body: some View {
        Form {
            Section {
                Picker("Provider", selection: $settings.provider) {
                    ForEach(TranscriptionProvider.allCases) { p in
                        Text(p.displayName + (p.sendsAudioToCloud ? " (Cloud)" : "")).tag(p)
                    }
                }
                switch provider {
                case .server:
                    TextField("Server URL", text: $settings.serverURL, prompt: Text(verbatim: "http://127.0.0.1:8100"))
                    SecureField("API key", text: $settings.serverAPIKey, prompt: Text("optional"))
                case .local:
                    LocalEngineRows(pipeline: pipeline, settings: settings)
                case .elevenLabs:
                    SecureField("API key", text: $settings.elevenLabsAPIKey, prompt: Text(verbatim: "xi-api-key"))
                    TextField("Model", text: $settings.elevenLabsModel, prompt: Text(verbatim: ElevenLabsAPI.defaultModel))
                    TextField("Language", text: $settings.cloudLanguage, prompt: Text("automatic (or e.g. en)"))
                case .deepgram:
                    SecureField("API key", text: $settings.deepgramAPIKey, prompt: Text("Deepgram API key"))
                    TextField("Model", text: $settings.deepgramModel, prompt: Text(verbatim: DeepgramAPI.defaultModel))
                    TextField("Language", text: $settings.cloudLanguage, prompt: Text("automatic (or e.g. en)"))
                }
                LabeledContent("Status") {
                    HStack(spacing: 8) {
                        if provider == .local {
                            LocalStatusBadge(pipeline: pipeline)
                                .help(session.serverHelpText)
                        } else {
                            ServerStatusBadge(status: session.serverStatus, detail: session.serverStatusDetail)
                                .help(session.serverHelpText)
                        }
                        Button("Check") {
                            session.refreshHealth()
                            if provider == .local, !pipeline.usesOwnProgram { Task { await pipeline.checkForUpdate() } }
                        }
                        .disabled(provider == .local ? pipeline.isChecking : session.serverStatus == .checking)
                    }
                }
            } header: {
                Text("Transcription")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if provider.sendsAudioToCloud {
                        Label("The recording is sent to \(provider.displayName) for transcription.",
                              systemImage: "icloud.and.arrow.up")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("The audio thus leaves your computer and your organization – only use this if it's allowed for your meetings and the participants agree. The API key is stored in the keychain. If the service is unreachable, recordings are kept and transcribed later.")
                            .footnote()
                    } else if provider == .local {
                        Text("Tiro installs the NeMo-Speech.cpp engine on this Mac and starts it only to transcribe; it stops after 2 minutes without work. The recording never leaves your Mac – only the engine and its models are downloaded (from GitHub and the models' sources).")
                            .footnote()
                    } else {
                        Text("After the meeting, Tiro sends the recording to a NeMo-Speech.cpp server (OpenAI-compatible API, with speaker diarization). If it runs on your computer or in your own network, no audio leaves your infrastructure. If it's unreachable, recordings are kept and transcribed later. The API key is stored in the keychain.")
                            .footnote()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                let caps = session.capabilities
                CapabilityRow(label: "Word timestamps", available: caps.wordTimestamps)
                CapabilityRow(label: "Speaker diarization", available: caps.diarization)
                CapabilityRow(label: "Voice recognition", available: caps.speakerEmbeddings)
                LabeledContent("Max. length", value: Self.maxLengthText(caps, provider: provider))
            } header: {
                Text("Capabilities")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Tiro splits longer recordings at quiet spots and puts the transcript back together. Without voice recognition, the speakers of each part get their own numbers – then assign names by hand.")
                        .footnote()
                    if settings.voiceProfilesEnabled && !session.capabilities.speakerEmbeddings {
                        switch provider {
                        case .server:
                            Text("Without a speaker model (--spk-model), Tiro can't recognize people by their voice – names only via the microphone and by hand.")
                                .footnote()
                        case .local where pipeline.binary == nil:
                            EmptyView()   // erst nach der Installation bekannt
                        case .local:
                            Text("The pipeline offers no voice fingerprint model – Tiro can't recognize people by their voice, names only via the microphone and by hand.")
                                .footnote()
                        case .elevenLabs, .deepgram:
                            Text("\(provider.displayName) provides no voice embeddings: voice recognition isn't available with this provider – names only via the microphone and by hand.")
                                .footnote()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if provider == .local {
                LocalModelsSection(pipeline: pipeline, settings: settings, profiles: .shared)
                LocalAdvancedSection(pipeline: pipeline, settings: settings)
            }

            if provider == .server, session.serverStatus == .online, let caps = session.serverCapabilities, !caps.isEmpty {
                Section("Loaded models") {
                    ForEach(caps.sorted(by: { $0.key < $1.key }), id: \.key) { item in
                        LabeledContent(SessionManager.capabilityNames[item.key] ?? item.key) {
                            Text(item.value).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            guard provider == .local else { return }
            if !pipeline.hasChecked { session.refreshHealth() }
            if pipeline.latest == nil, !pipeline.usesOwnProgram { Task { await pipeline.checkForUpdate() } }
        }
        .onChange(of: settings.provider) { _, new in
            if new == .local, pipeline.latest == nil, !pipeline.usesOwnProgram { Task { await pipeline.checkForUpdate() } }
        }
    }

    /// „60 min“, „15 h“, „2 GB (≈ 17 h)“ oder „unbekannt“.
    static func maxLengthText(_ caps: ProviderCapabilities, provider: TranscriptionProvider) -> String {
        if let s = caps.maxAudioSeconds { return duration(s) }
        if let bytes = caps.maxBytes {
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            return "\(size) (≈ \(duration(ProviderCapabilities.seconds(forBytes: bytes))))"
        }
        return provider.usesNeMoServer ? String(localized: "not reported by the server") : String(localized: "not documented")
    }

    static func duration(_ seconds: Double) -> String {
        if seconds >= 2 * 3600 { return "\(Int(seconds / 3600)) h" }
        return TranscriptionError.minutes(seconds)
    }
}

/// Fähigkeit mit ✓ / ✗.
private struct CapabilityRow: View {
    let label: LocalizedStringKey
    let available: Bool

    var body: some View {
        LabeledContent(label) {
            Image(systemName: available ? "checkmark" : "xmark")
                .foregroundColor(available ? .green : .secondary)
                .accessibilityLabel(available ? "yes" : "no")
        }
    }
}

private struct ServerStatusBadge: View {
    let status: SessionManager.ServerStatus
    var detail: String?

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(status.color)
                .frame(width: 7, height: 7)
            Text(text)
                .foregroundColor(status == .offline || status == .unauthorized ? .red : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var text: String {
        switch status {
        case .online: return String(localized: "connected")
        case .offline: return detail ?? String(localized: "unreachable")
        case .unauthorized: return String(localized: "invalid API key")
        case .checking: return String(localized: "checking …")
        case .unknown: return "–"
        }
    }
}

extension SessionManager.ServerStatus {
    var color: Color {
        switch self {
        case .online: return .green
        case .offline, .unauthorized: return .red
        case .checking, .unknown: return .gray
        }
    }
}

extension SessionManager {
    static var capabilityNames: [String: String] {
        ["transcription": String(localized: "Transcription"), "diarization": String(localized: "Speaker diarization"),
         TranscriptionClient.speakerEmbeddingCapability: String(localized: "Voice recognition")]
    }

    /// Tooltip zum Status: woher er kommt, welche Modelle laufen.
    var serverHelpText: String {
        let provider = Settings.shared.provider
        var lines: [String]
        if provider.sendsAudioToCloud {
            switch serverStatus {
            case .online: lines = [String(localized: "\(provider.displayName): API key valid.")]
            case .unauthorized: lines = [String(localized: "\(provider.displayName) rejects the API key.")]
            case .offline:
                let detail = serverStatusDetail ?? String(localized: "unreachable")
                lines = [String(localized: "\(provider.displayName): \(detail). Recordings are kept and transcribed later.")]
            case .checking: lines = [String(localized: "Checking API key.")]
            case .unknown: lines = [String(localized: "API key not checked yet.")]
            }
            lines.append(String(localized: "Model: \(Settings.shared.model(for: provider) ?? "–")"))
            lines.append(String(localized: "The recording is sent to \(provider.displayName) for transcription."))
            return lines.joined(separator: "\n")
        }
        if provider == .local { return MainActor.assumeIsolated { localHelpText } }
        switch serverStatus {
        case .online: lines = [String(localized: "Server responds (GET /health).")]
        case .offline: lines = [String(localized: "Server doesn't respond. Recordings are kept and transcribed later.")]
        case .unauthorized: lines = [String(localized: "Server rejects the API key.")]
        case .checking: lines = [String(localized: "Checking server.")]
        case .unknown: lines = [String(localized: "Server not checked yet.")]
        }
        lines.append(String(localized: "Tiro checks automatically every minute."))
        if let max = serverLimits?.maxAudioSeconds {
            lines.append(String(localized: "Max. length per upload: \(TranscriptionError.minutes(max))"))
        }
        if let caps = serverCapabilities, !caps.isEmpty {
            lines.append("")
            for (cap, model) in caps.sorted(by: { $0.key < $1.key }) {
                lines.append("\(Self.capabilityNames[cap] ?? cap): \(model)")
            }
            if caps[TranscriptionClient.speakerEmbeddingCapability] == nil {
                lines.append(String(localized: "Voice recognition: no speaker model loaded"))
            }
        }
        return lines.joined(separator: "\n")
    }
}

extension SessionManager {
    /// Tooltip für den Anbieter „Auf diesem Mac“.
    @MainActor
    fileprivate var localHelpText: String {
        let pipeline = LocalPipeline.shared
        var lines: [String]
        switch pipeline.status {
        case .checking: lines = [String(localized: "Checking the local engine.")]
        case .notInstalled: lines = [String(localized: "The local engine isn't installed yet (Settings → Transcription → Install).")]
        case let .modelsMissing(names):
            lines = [String(localized: "Models missing: \(names.joined(separator: ", ")). Tiro downloads them before the first transcription.")]
        case .ready: lines = [String(localized: "Ready – the engine starts when a recording is transcribed.")]
        case .starting: lines = [String(localized: "The engine is starting (loading models).")]
        case .running: lines = [String(localized: "The engine is running (\(pipeline.engine.baseURL ?? "")) and stops after 2 minutes without work.")]
        case let .failed(message): lines = [message, String(localized: "Recordings are kept and transcribed later.")]
        }
        if let binary = pipeline.binary {
            lines.append(String(localized: "Program: \(binary.path) (\(pipeline.version ?? "?"))"))
        }
        if let dir = pipeline.modelDirectory { lines.append(String(localized: "Models: \(dir.path)")) }
        for task in EngineTask.allCases {
            if let sel = pipeline.selection(for: task) { lines.append("\(task.title): \(sel)") }
        }
        lines.append(String(localized: "The recording never leaves this Mac."))
        return lines.joined(separator: "\n")
    }
}

// MARK: - Automation

// `AutomationSettings` (Agenten, Kommandozeile, eigener Befehl): AutomationSettingsView.swift
