import AppKit
import SwiftUI

/// Inhalt von Menüleisten-Popover und Fenster – bewusst nur das Tägliche: Status, Aufnahme,
/// das letzte (oder ein gewähltes) Meeting zum schnellen Benennen. Alles, was man einmal
/// einstellt, steht im Einstellungsfenster (`SettingsView`).
struct ContentView: View {
    enum Presentation { case popover, window }

    @ObservedObject var session: SessionManager
    @ObservedObject var settings: Settings
    let presentation: Presentation
    /// Nur im Fenster: Ist das Menüleisten-Symbol gerade verdeckt?
    var statusItemHidden: (() -> Bool)?
    /// Sprecher-Fenster für ein Transkript öffnen.
    var openTranscript: ((TranscriptDocument) -> Void)?
    /// Älteres Transkript (.json) wählen und im Sprecher-Fenster öffnen.
    var openTranscriptFile: (() -> Void)?
    /// Einstellungsfenster öffnen (optional direkt auf einem Tab).
    var openSettings: ((SettingsTab?) -> Void)?

    @ObservedObject private var profiles = VoiceProfileStore.shared
    @State private var showMenuBarHint = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if presentation == .window && showMenuBarHint {
                menuBarHint
                Divider()
            }

            status

            // Meeting-Name: während der Aufnahme und bis das finale Transkript da ist.
            if let target = session.titleTarget {
                runningTitle(target)
            }

            if session.state == .capturing {
                LevelMeterView(levels: session.levels)
            }

            notices

            recordRow

            if let doc = session.displayedTranscript {
                Divider()
                MeetingRow(doc: doc, session: session, settings: settings, profiles: profiles,
                           open: { openTranscript?(doc) }, openFile: openTranscriptFile)
                    .id(doc.sessionName)
            }

            Divider()
            footer
        }
        .padding(12)
        .frame(width: 340)
        .onAppear {
            showMenuBarHint = statusItemHidden?() ?? false
            session.refreshRecentTranscripts()
        }
    }

    // MARK: Status

    private var status: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: iconName)
                    .foregroundColor(iconColor)
                Group {
                    if session.showsTranscriptReady, session.state == .idle, let doc = session.lastTranscript {
                        TranscriptReadyText(doc: doc)
                    } else {
                        Text(session.statusText)
                    }
                }
                .font(.system(size: 12, weight: .medium))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            Label(session.detectionText, systemImage: "dot.radiowaves.left.and.right")
                .font(.system(size: 11))
                .foregroundColor(session.detection.activeMeeting != nil ? .primary : .secondary)
                .lineLimit(2)
        }
    }

    private func runningTitle(_ target: SessionPaths) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(session.isCapturing && session.sessionName == target.name
                 ? "Meeting in progress · since \(Self.sessionTime(target.name, timeOnlyToday: true))"
                 : "Transcribing · \(Self.sessionTime(target.name, timeOnlyToday: true))")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
                .help("Session folder: \(target.name)")
            TextField("Meeting name (optional)", text: Binding(
                get: { session.draftTitle },
                set: { session.setDraftTitle($0) }))
                .textFieldStyle(.roundedBorder)
            if !session.draftAttendees.isEmpty {
                Text("From calendar: \(session.draftAttendees.count) attendees as name suggestions")
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .help(session.draftAttendees.joined(separator: "\n"))
            }
        }
        .font(.system(size: 11))
    }

    /// Hinweise, Warnungen, Fehler – nur wenn es etwas zu sagen gibt.
    @ViewBuilder
    private var notices: some View {
        if session.pendingFinals > 0 && session.state == .capturing {
            Text("Previous session is still being transcribed …")
                .font(.system(size: 11))
                .foregroundColor(.orange)
        }
        if let warning = session.warning {
            Text(warning)
                .font(.system(size: 11))
                .foregroundColor(.orange)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !session.unfinished.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Label(unfinishedText, systemImage: "clock.arrow.circlepath")
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(session.unfinished.map(\.name).joined(separator: "\n"))
                Spacer(minLength: 4)
                Button("Retry now") { session.retryUnfinished() }
                    .buttonStyle(.link)
            }
            .font(.system(size: 11))
            .foregroundColor(.orange)
        }
        if let error = session.lastError {
            Text(error)
                .font(.system(size: 11))
                .foregroundColor(.red)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Aufnahme

    /// Eine Zeile: Aufnahme-Knopf (benennt, was er aufnimmt) + Schalter für die Auto-Aufnahme.
    private var recordRow: some View {
        HStack(spacing: 8) {
            if session.isCapturing {
                Button { session.stopManually() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                        Text("Stop recording")
                    }
                }
            } else {
                let meeting = session.detection.activeMeeting
                Button { session.startManually() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "record.circle").foregroundStyle(.red)
                        Text(meeting != nil ? "Record meeting" : "Record conversation")
                    }
                }
                .help(meeting != nil
                      ? "Records the meeting in \(meeting!.displayName) (the app's audio and your microphone) until you stop."
                      : "For in-person conversations or meetings Tiro doesn't detect: records your microphone (and the audio of open meeting apps) until you stop.")
            }
            Spacer(minLength: 4)
            Toggle("Auto-record", isOn: $settings.autoRecord)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help("On: as soon as a meeting is running in Webex, Teams or Zoom (microphone and app audio active), recording starts by itself and ends with the meeting. Browser meetings only if turned on in Settings.\nOff: only via the record button.")
        }
        .font(.system(size: 11))
    }

    // MARK: Fuß

    private var footer: some View {
        HStack(spacing: 12) {
            Button { openSettings?(nil) } label: { Image(systemName: "gearshape") }
                .help("Settings … (⌘,)")
            Button {
                let url = settings.transcriptsRoot ?? settings.recordingsRoot
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                NSWorkspace.shared.open(url)
            } label: {
                Image(systemName: "folder")
            }
            .help("Open transcript folder in Finder\n\((settings.transcriptsRoot ?? settings.recordingsRoot).path)")
            Spacer()
            ServerIndicator(session: session) { openSettings?(.transcription) }
            Button { quit() } label: { Image(systemName: "power") }
                .help("Quit Tiro")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 11))
    }

    // MARK: Hilfen

    private static let sessionNameFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm"
        return f
    }()

    /// "2026-11-23_13-52_webex" → "heute 13:52", "gestern 13:52" oder "21.11. 13:52" (je nach Sprache)
    /// (`timeOnlyToday`: heute nur "13:52").
    static func sessionTime(_ name: String, timeOnlyToday: Bool = false, now: Date = .now) -> String {
        guard let date = sessionNameFormat.date(from: String(name.prefix(16))) else { return name }
        let cal = Calendar.current
        let time = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        if cal.isDate(date, inSameDayAs: now) { return timeOnlyToday ? time : String(localized: "today \(time)") }
        if let yesterday = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(date, inSameDayAs: yesterday) {
            return String(localized: "yesterday \(time)")
        }
        let day = date.formatted(.dateTime.day(.twoDigits).month(.twoDigits))
        return cal.isDate(date, equalTo: now, toGranularity: .year)
            ? "\(day) \(time)" : "\(date.formatted(.dateTime.day(.twoDigits).month(.twoDigits).year())) \(time)"
    }

    /// "2026-11-23_13-52_webex" → "Webex"; ohne Meeting-App → "Gespräch".
    static func sessionSource(_ name: String) -> String {
        let id = name.dropFirst(17).split(separator: "-").first.map(String.init) ?? ""
        return AppConstants.meetingApps.first { $0.id == id }?.displayName ?? String(localized: "Conversation")
    }

    private var menuBarHint: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Menu bar icon not visible", systemImage: "menubar.arrow.up.rectangle")
                .font(.system(size: 11, weight: .semibold))
            Text("Probably hidden (camera notch or too many icons). Hold down ⌘ to drag it to the right in the menu bar; if needed, allow it in System Settings → Menu Bar. This window opens whenever you launch Tiro again (Spotlight/Finder).")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var unfinishedText: String {
        let minutes = Int(SessionManager.unfinishedRetryInterval / 60)
        let list = session.unfinished
        let what = list.count == 1 ? String(localized: "No transcript: \(list[0].name)")
            : String(localized: "\(list.count) sessions without transcript")
        return String(localized: "\(what) – retrying every \(minutes) min")
    }

    private var iconName: String {
        switch session.state {
        case .idle: return session.detection.runningApps.isEmpty ? "video.slash" : "video"
        case .capturing: return "record.circle.fill"
        case .finalizing: return "hourglass"
        }
    }

    private var iconColor: Color {
        switch session.state {
        case .idle: return .secondary
        case .capturing: return .red
        case .finalizing: return .orange
        }
    }

    /// Während Aufnahme/Finalisierung nachfragen – Audio bleibt erhalten, die Transkription
    /// wird beim nächsten Start nachgeholt.
    private func quit() {
        if session.state != .idle {
            let alert = NSAlert()
            alert.messageText = session.isCapturing ? String(localized: "Recording in progress")
                : String(localized: "Final transcription in progress")
            alert.informativeText = session.isCapturing
                ? String(localized: "The recording ends here. meeting.wav is saved and will be transcribed the next time Tiro starts. Quit anyway?")
                : String(localized: "meeting.wav is saved; transcription will continue the next time Tiro starts. Quit anyway?")
            alert.addButton(withTitle: String(localized: "Quit"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        NSApp.terminate(nil)
    }
}

/// „Transkript fertig“ – mit Hinweis, solange Sprecher offen sind (live aus dem Dokument).
private struct TranscriptReadyText: View {
    @ObservedObject var doc: TranscriptDocument

    var body: some View {
        let open = doc.openSpeakers.count
        Text(open == 0 ? "Transcript ready" : "Transcript ready – \(open) speakers still open")
    }
}

/// Zwei Pegelbalken: Teilnehmer (Systemaudio) und eigenes Mic (inkl. Gain), wie im Mix.
struct LevelMeterView: View {
    @ObservedObject var levels: LevelMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            bar("Participants", value: LevelMonitor.meterValue(levels.system), color: .blue)
            bar("Me (mic)", value: LevelMonitor.meterValue(levels.mic), color: .green)
        }
        .font(.system(size: 10))
        .help("Levels in the mix: if both are about equally loud, the mic gain is right.")
    }

    private func bar(_ label: LocalizedStringKey, value: Double, color: Color) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .foregroundColor(.secondary)
                .frame(width: 62, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.secondary.opacity(0.15))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(value > 0.92 ? Color.red : color)
                        .frame(width: geo.size.width * value)
                }
            }
            .frame(height: 6)
        }
    }
}

/// Ein Meeting im Menü: Auswahl der letzten Meetings, Name (benennt die Dateien um),
/// Mini-Zeitleiste zum Reinhören und die Sprecher zum Benennen bzw. Bestätigen.
/// Die große Ansicht bleibt im Sprecher-Fenster.
private struct MeetingRow: View {
    @ObservedObject var doc: TranscriptDocument
    @ObservedObject var session: SessionManager
    @ObservedObject var settings: Settings
    @ObservedObject var profiles: VoiceProfileStore
    let open: () -> Void
    let openFile: (() -> Void)?
    @StateObject private var player = SegmentPlayer()

    private static let maxSpeakers = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                meetingMenu
                Spacer()
                if !doc.recognized.isEmpty {
                    Button("Confirm all") { doc.confirmAll() }
                        .buttonStyle(.borderless)
                        .fixedSize()
                        .help("Accept the names recognized by voice")
                }
            }
            HStack(spacing: 6) {
                TextField("Meeting name", text: $doc.title, prompt: Text(ContentView.sessionSource(doc.sessionName)))
                    .textFieldStyle(.roundedBorder)
                Button {
                    doc.saveNow()
                    NSWorkspace.shared.activateFileViewerSelecting([doc.markdownURL])
                } label: {
                    Image(systemName: "folder")
                }
                .help("Show in Finder\n\(doc.markdownURL.path)")
                SummaryBadgeButton(doc: doc, ai: session.ai, settings: settings, open: open)
                Button(action: open) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .help("Transcript & timeline in the large window")
            }
            .buttonStyle(.borderless)
            AIStatusLine(doc: doc, ai: session.ai)

            if !doc.segments.isEmpty {
                HStack(spacing: 6) {
                    MiniTimeline(doc: doc, player: player, open: open)
                    Button {
                        if player.isPlaying { player.stop() } else { player.play(doc.audioURL, from: player.position) }
                    } label: {
                        Image(systemName: player.isPlaying ? "stop.fill" : "play.fill")
                            .frame(width: 16)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!doc.audioAvailable)
                    .help(doc.audioAvailable ? (player.isPlaying ? "Stop playback" : "Play") : "meeting.wav no longer exists")
                }
            }

            if doc.speakerIDs.isEmpty {
                Text("No speakers detected").foregroundColor(.secondary)
            } else {
                let suggestions = NameSuggestions.make(doc: doc, knownNames: settings.knownNames,
                                                       profiles: profiles.profiles)
                ForEach(doc.speakerIDs.prefix(Self.maxSpeakers), id: \.self) { speaker in
                    HStack(spacing: 4) {
                        Circle().fill(TranscriptEditorView.color(speaker, in: doc)).frame(width: 7, height: 7)
                        SpeakerNameField(doc: doc, speaker: speaker, suggestions: suggestions,
                                         myName: settings.myName)
                        RecognitionBadge(doc: doc, speaker: speaker, compact: true)
                        SampleButton(doc: doc, speaker: speaker, player: player)
                    }
                }
                if doc.speakerIDs.count > Self.maxSpeakers {
                    Button("+ \(doc.speakerIDs.count - Self.maxSpeakers) more in the large window", action: open)
                        .buttonStyle(.link)
                }
            }
            if let error = doc.saveError {
                Text(error).foregroundColor(.red)
            }
        }
        .font(.system(size: 11))
        .onDisappear { player.stop() }
    }

    /// Kopfzeile als Menü: die letzten Meetings (mit offenen Sprechern) zum schnellen Wechseln.
    private var meetingMenu: some View {
        let isLast = doc === session.lastTranscript
        let items = session.recentTranscripts
        return Menu {
            if !items.isEmpty {
                Picker("Meeting", selection: Binding(
                    get: { doc.sessionName },
                    set: { name in
                        if let item = items.first(where: { $0.sessionName == name }) { session.showInMenu(item) }
                    })) {
                    ForEach(items) { item in
                        Text(label(item)).tag(item.sessionName)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Divider()
            }
            if let openFile {
                Button("Open older transcript …", action: openFile)
            }
        } label: {
            let time = ContentView.sessionTime(doc.sessionName)
            let duration = TranscriptMarkdown.mmss(doc.duration)
            Text(isLast ? "Last meeting · \(time) · \(duration) min" : "Meeting · \(time) · \(duration) min")
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
        .font(.system(size: 10, weight: .semibold))
        .foregroundColor(.secondary)
        .help("Choose another meeting – e.g. to name speakers after a follow-up meeting")
    }

    /// "heute 13:52 · Jour fixe · 2 offen" – Titel/offene Sprecher live, wenn das Meeting offen ist.
    private func label(_ item: TranscriptSummary) -> String {
        let live = [doc, session.lastTranscript].compactMap { $0 }.first { $0.sessionName == item.sessionName }
        let title = (live?.title ?? item.title).trimmingCharacters(in: .whitespaces)
        let open = live?.openSpeakers.count ?? item.openSpeakers
        var parts = [ContentView.sessionTime(item.sessionName),
                     title.isEmpty ? ContentView.sessionSource(item.sessionName) : title]
        if open > 0 { parts.append(String(localized: "\(open) open")) }
        return parts.joined(separator: " · ")
    }
}

/// Das ganze Meeting als ein Streifen: wer wann gesprochen hat (Farben wie die Sprecherpunkte).
/// Klick hört ab dieser Stelle rein; ohne Audio öffnet er das große Fenster.
private struct MiniTimeline: View {
    @ObservedObject var doc: TranscriptDocument
    @ObservedObject var player: SegmentPlayer
    let open: () -> Void

    var body: some View {
        GeometryReader { geo in
            let total = max(doc.duration, 1)
            Canvas { ctx, size in
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.secondary.opacity(0.12)))
                for seg in doc.segments {
                    let x = CGFloat(seg.start / total) * size.width
                    let w = max(1, CGFloat((seg.end - seg.start) / total) * size.width)
                    ctx.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)),
                             with: .color(TranscriptEditorView.color(seg.speaker, in: doc)))
                }
                if player.isPlaying || player.position > 0 {
                    let x = CGFloat(player.position / total) * size.width
                    ctx.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: size.height)), with: .color(.primary))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .contentShape(Rectangle())
            .onTapGesture { location in
                guard doc.audioAvailable else { open(); return }
                player.play(doc.audioURL, from: Double(location.x / max(geo.size.width, 1)) * total)
            }
        }
        .frame(height: 10)
        .help(doc.audioAvailable
              ? "Who spoke when – click: listen from here"
              : "Who spoke when – click: open the large window")
    }
}

/// Kleiner Server-Status im Fuß: Punkt + „Server“; Klick öffnet die Einstellungen.
private struct ServerIndicator: View {
    @ObservedObject var session: SessionManager
    @ObservedObject var pipeline: LocalPipeline = .shared
    let action: () -> Void

    private var isLocal: Bool { Settings.shared.provider == .local }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Circle().fill(isLocal ? pipeline.status.color : session.serverStatus.color).frame(width: 7, height: 7)
                Text(label)
                    .foregroundColor(isLocal ? (pipeline.status.isProblem ? .red : .secondary)
                                     : session.serverStatus == .offline || session.serverStatus == .unauthorized
                                     ? .red : .secondary)
                if session.serverSupportsVoiceProfiles {
                    Image(systemName: "waveform")
                        .foregroundColor(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .help(String(localized: "\(session.serverHelpText)\n\nClick: transcription settings"))
    }

    /// „Server“ bzw. Name des Cloud-Anbieters; bei Problemen mit Grund.
    private var label: String {
        let name = Settings.shared.provider.shortName
        if isLocal {
            // „Dieser Mac“ bzw. „Dieser Mac: läuft“, „… nicht installiert“, „… Fehler“.
            return pipeline.status == .ready ? name : "\(name): \(pipeline.statusText)"
        }
        switch session.serverStatus {
        case .offline: return String(localized: "\(name) unreachable")
        case .unauthorized: return String(localized: "\(name): invalid API key")
        default: return name
        }
    }
}
