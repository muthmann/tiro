import AppKit
import AVFoundation
import SwiftUI

/// Spielt Ausschnitte aus `meeting.wav` (Hörproben, Klick in Zeitleiste/Transkript).
final class SegmentPlayer: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var position: Double = 0
    /// Sprecher, dessen Hörprobe gerade läuft (für den ▶/■-Knopf).
    @Published private(set) var sampleSpeaker: Int?

    private var player: AVAudioPlayer?
    private var url: URL?
    private var stopAt: Double?
    private var timer: Timer?

    func play(_ url: URL?, from start: Double, to end: Double? = nil, speaker: Int? = nil) {
        guard let url else { return }
        do {
            if player == nil || self.url != url {
                player = try AVAudioPlayer(contentsOf: url)
                self.url = url
            }
        } catch {
            Log.error(.ui, "Wiedergabe nicht möglich", error: error)
            return
        }
        guard let player else { return }
        player.currentTime = max(0, start - 0.2)
        player.play()
        stopAt = end
        sampleSpeaker = speaker
        isPlaying = true
        timer?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    func stop() {
        player?.stop()
        timer?.invalidate()
        timer = nil
        isPlaying = false
        sampleSpeaker = nil
    }

    private func tick() {
        guard let player else { return }
        position = player.currentTime
        if !player.isPlaying || (stopAt.map { player.currentTime >= $0 } ?? false) { stop() }
    }
}

/// Fenster „Sprecher zuordnen“: Titel, Zeitleiste pro Sprecher, Namen mit Hörprobe,
/// Transkript in Sprechblöcken. Änderungen werden automatisch gespeichert.
struct TranscriptEditorView: View {
    @ObservedObject var doc: TranscriptDocument
    @ObservedObject var settings: Settings
    @ObservedObject var session: SessionManager
    @ObservedObject var profiles = VoiceProfileStore.shared
    @StateObject private var player = SegmentPlayer()

    static let palette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .brown, .indigo, .mint, .red]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            SummaryPanel(doc: doc, ai: session.ai, settings: settings)
            if doc.segments.isEmpty {
                Text("No words recognized.")
                    .foregroundColor(.secondary)
            } else {
                TimelineLanes(doc: doc, player: player, color: color)
                    .frame(height: CGFloat(max(1, doc.speakerIDs.count)) * 16 + 4)
                Divider()
                speakerList
                Divider()
                transcriptList
            }
            footer
        }
        .padding(16)
        .frame(minWidth: 640, idealWidth: 760, minHeight: 520, idealHeight: 720)
        .onDisappear {
            player.stop()
            doc.saveNow()
        }
    }

    private func color(_ speaker: Int) -> Color { Self.color(speaker, in: doc) }

    static func color(_ speaker: Int, in doc: TranscriptDocument) -> Color {
        let index = doc.speakerIDs.firstIndex(of: speaker) ?? 0
        return palette[index % palette.count]
    }

    // MARK: Kopf

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                TextField("Meeting name", text: $doc.title, prompt: Text(verbatim: doc.sessionName))
                    .textFieldStyle(.plain)
                    .font(.system(size: 20, weight: .semibold))
                if settings.aiEnabled {
                    TitleSuggestButton(doc: doc, ai: session.ai)
                }
            }
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }

    private var subtitle: String {
        var parts = [doc.sessionName, "\(TranscriptMarkdown.mmss(doc.duration)) min",
                     String(localized: "\(doc.speakerIDs.count) speakers")]
        if !doc.attendees.isEmpty { parts.append(String(localized: "\(doc.attendees.count) invited")) }
        return parts.joined(separator: " · ")
    }

    // MARK: Sprecher

    private var speakerList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Speakers")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                voiceActions
            }
            .font(.system(size: 11))
            if doc.chunkCount > 1 && doc.embeddings.isEmpty {
                Text("Transcribed in \(doc.chunkCount) parts – without voice recognition, each part has its own speaker numbers. Please give the same people the same names.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(doc.speakerIDs, id: \.self) { speaker in
                SpeakerRow(doc: doc, speaker: speaker, color: color(speaker),
                           suggestions: suggestions, myName: settings.myName, player: player)
            }
        }
    }

    /// „Alle bestätigen“ (erkannte Namen) bzw. „Stimmen analysieren“ (ältere Transkripte ohne Embeddings).
    @ViewBuilder
    private var voiceActions: some View {
        if !doc.recognized.isEmpty {
            Text("\(doc.recognized.count) recognized by voice")
                .foregroundColor(.secondary)
            Button("Confirm all") { doc.confirmAll() }
                .help("Accept the recognized names – the voices are learned in the profiles")
        }
        if settings.voiceProfilesEnabled && doc.embeddings.isEmpty && settings.provider.sendsAudioToCloud {
            Text("Voice recognition not available with \(settings.provider.displayName)")
                .foregroundColor(.secondary)
                .help("\(settings.provider.displayName) provides no voice embeddings. Names via the microphone and by hand; with your own server (TitaNet), Tiro recognizes people by their voice.")
        } else if settings.voiceProfilesEnabled && doc.embeddings.isEmpty && doc.audioAvailable {
            if session.analyzingVoices.contains(doc.sessionName) {
                ProgressView().controlSize(.small)
                Text("Analyzing voices …").foregroundColor(.secondary)
            } else {
                Button("Analyze voices") { session.analyzeVoices(doc) }
                    .disabled(!session.serverSupportsVoiceProfiles)
                    .help(session.serverSupportsVoiceProfiles
                          ? "Compute voice profiles for this older transcript: learn named speakers, recognize unnamed ones"
                          : Settings.shared.provider.sendsAudioToCloud
                            ? "Voice recognition isn't available with \(Settings.shared.provider.displayName) (no voice embeddings)"
                            : "The server has no speaker model loaded (--spk-model)")
            }
        }
    }

    private var suggestions: NameSuggestions {
        NameSuggestions.make(doc: doc, knownNames: settings.knownNames, profiles: profiles.profiles)
    }

    // MARK: Transkript

    private var transcriptList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(doc.segments) { seg in
                    let playing = player.isPlaying && player.sampleSpeaker == nil
                        && player.position >= seg.start && player.position < seg.end + 0.5
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Button(TranscriptMarkdown.mmss(seg.start)) {
                            player.play(doc.audioURL, from: seg.start)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .help("Play from here")
                        Text(doc.displayName(seg.speaker))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(color(seg.speaker))
                            .frame(width: 120, alignment: .leading)
                            .lineLimit(1)
                        Text(seg.text)
                            .font(.system(size: 12))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 2)
                    .padding(.horizontal, 4)
                    .background(playing ? color(seg.speaker).opacity(0.12) : .clear)
                    .cornerRadius(4)
                }
            }
        }
    }

    // MARK: Fuß

    private var footer: some View {
        HStack(spacing: 8) {
            if let error = doc.saveError {
                Text(error).foregroundColor(.red)
            } else {
                Text("Saved automatically · \(doc.markdownURL.lastPathComponent)")
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if player.isPlaying {
                Button("Stop") { player.stop() }
            }
            Button("Show in Finder") {
                doc.saveNow()
                NSWorkspace.shared.activateFileViewerSelecting([doc.markdownURL])
            }
            Button("Open Markdown") {
                doc.saveNow()
                NSWorkspace.shared.open(doc.markdownURL)
            }
        }
        .font(.system(size: 11))
    }
}

/// Eine Zeile pro Sprecher: Farbe, Namensfeld (+ Vorschläge), Erkennung, Anteil, Textprobe, Hörprobe.
private struct SpeakerRow: View {
    @ObservedObject var doc: TranscriptDocument
    let speaker: Int
    let color: Color
    let suggestions: NameSuggestions
    let myName: String
    @ObservedObject var player: SegmentPlayer

    var body: some View {
        let sample = doc.sample(for: speaker)
        let time = doc.speakingTime(speaker)
        let share = (doc.duration > 0 ? time / doc.duration : 0).formatted(.percent.precision(.fractionLength(0)))
        HStack(alignment: .center, spacing: 8) {
            Circle().fill(color).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 0) {
                Text("Speaker \(speaker)")
                    .font(.system(size: 11, weight: .medium))
                Text(verbatim: "\(TranscriptMarkdown.mmss(time)) · \(share)")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            .frame(width: 78, alignment: .leading)

            SpeakerNameField(doc: doc, speaker: speaker, suggestions: suggestions, myName: myName)
                .frame(width: 210)

            HStack(spacing: 4) {
                if doc.selfSpeaker == speaker {
                    Text("Mic")
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.2))
                        .cornerRadius(3)
                        .help("Detected automatically: mostly speaks while your microphone is loud")
                }
                RecognitionBadge(doc: doc, speaker: speaker)
            }
            .frame(minWidth: 40, alignment: .leading)

            Text(verbatim: sample.map { Self.quoted($0.text) } ?? "")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(sample?.text ?? "")

            SampleButton(doc: doc, speaker: speaker, player: player)
        }
    }

    /// Textprobe in den Anführungszeichen der Sprache („…“ bzw. “…”).
    private static func quoted(_ text: String) -> String {
        (Locale.current.quotationBeginDelimiter ?? "“") + text + (Locale.current.quotationEndDelimiter ?? "”")
    }
}

/// Zeitleiste: eine Spur pro Sprecher, Blöcke = Sprechzeiten. Klick spielt ab dieser Stelle.
private struct TimelineLanes: View {
    @ObservedObject var doc: TranscriptDocument
    @ObservedObject var player: SegmentPlayer
    let color: (Int) -> Color

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let total = max(doc.duration, 1)
            Canvas { ctx, size in
                for (lane, speaker) in doc.speakerIDs.enumerated() {
                    let y = CGFloat(lane) * 16 + 2
                    ctx.fill(Path(roundedRect: CGRect(x: 0, y: y, width: size.width, height: 12), cornerRadius: 3),
                             with: .color(.secondary.opacity(0.1)))
                    for seg in doc.segments where seg.speaker == speaker {
                        let x = CGFloat(seg.start / total) * size.width
                        let w = max(1.5, CGFloat((seg.end - seg.start) / total) * size.width)
                        ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: 12), cornerRadius: 2),
                                 with: .color(color(speaker)))
                    }
                }
                if player.isPlaying {
                    let x = CGFloat(player.position / total) * size.width
                    ctx.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: size.height)),
                             with: .color(.primary))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                let t = Double(location.x / max(width, 1)) * total
                player.play(doc.audioURL, from: t)
            }
            .help("Click: play from this point")
        }
    }
}
