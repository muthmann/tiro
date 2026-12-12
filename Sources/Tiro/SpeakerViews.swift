import AppKit
import SwiftUI

/// Namensvorschläge für Sprecher: Kalender-Teilnehmer, dann bekannte Personen
/// (zuletzt benutzt zuerst, danach Personen mit Stimmprofil). Der eigene Name steht separat.
struct NameSuggestions {
    var calendar: [String] = []
    var people: [String] = []

    static func make(doc: TranscriptDocument, knownNames: [String], profiles: [VoiceProfile],
                     myName: String = Settings.shared.myName) -> NameSuggestions {
        var seen: Set<String> = myName.isEmpty ? [] : [VoiceProfileStore.key(myName)]
        func fresh(_ names: [String]) -> [String] {
            names.filter { !$0.isEmpty && seen.insert(VoiceProfileStore.key($0)).inserted }
        }
        let calendar = fresh(doc.attendees)
        let withProfile = profiles.map(\.name).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let people = Array(fresh(knownNames + withProfile).prefix(30))
        return NameSuggestions(calendar: calendar, people: people)
    }
}

/// Bekannte Personen = eigener Name + zuletzt vergebene Namen + Namen mit Stimmprofil.
struct People {
    struct Person: Identifiable {
        var id: String { key }
        let key: String
        let name: String
        let profile: VoiceProfile?
        let isMe: Bool
    }

    static func list(settings: Settings, profiles: [VoiceProfile]) -> [Person] {
        var byKey: [String: VoiceProfile] = [:]
        for p in profiles { byKey[VoiceProfileStore.key(p.name)] = p }
        var seen = Set<String>()
        var result: [Person] = []
        let me = settings.myName.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !me.isEmpty {
            let key = VoiceProfileStore.key(me)
            seen.insert(key)
            result.append(Person(key: key, name: me, profile: byKey[key], isMe: true))
        }
        var others: [Person] = []
        for name in settings.knownNames + profiles.map(\.name) {
            let key = VoiceProfileStore.key(name)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            others.append(Person(key: key, name: byKey[key]?.name ?? name, profile: byKey[key], isMe: false))
        }
        others.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return result + others
    }
}

/// Namensfeld eines Sprechers mit Vorschlagsmenü. Tippen oder Wählen bestätigt den Namen.
struct SpeakerNameField: View {
    @ObservedObject var doc: TranscriptDocument
    let speaker: Int
    let suggestions: NameSuggestions
    let myName: String

    private var name: Binding<String> {
        Binding(get: { doc.speakers[speaker] ?? "" },
                set: { doc.setName($0, for: speaker) })
    }

    var body: some View {
        HStack(spacing: 2) {
            TextField("Name", text: name, prompt: Text("Speaker \(speaker)"))
                .textFieldStyle(.roundedBorder)
            Menu {
                if !myName.isEmpty {
                    Button("\(myName) (me)") { name.wrappedValue = myName }
                }
                section("From calendar", suggestions.calendar)
                section("People", suggestions.people)
                if !(doc.speakers[speaker] ?? "").isEmpty {
                    Divider()
                    Button("Remove name") { name.wrappedValue = "" }
                }
            } label: {
                Image(systemName: "person.crop.circle.badge.plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Name suggestions")
        }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, _ names: [String]) -> some View {
        if !names.isEmpty {
            Section(title) {
                ForEach(names, id: \.self) { n in
                    Button(n) { name.wrappedValue = n }
                }
            }
        }
    }
}

/// Zustand der Stimmerkennung eines Sprechers:
/// - an der Stimme erkannt, noch offen → „erkannt · 82 %“ + ✓ (bestätigen)
/// - Name bestätigt und Embedding vorhanden → Wellen-Symbol (im Stimmprofil)
struct RecognitionBadge: View {
    @ObservedObject var doc: TranscriptDocument
    let speaker: Int
    var compact = false

    var body: some View {
        if let score = doc.recognized[speaker] {
            HStack(spacing: 3) {
                (compact ? Text(verbatim: percent(score)) : Text("recognized · \(percent(score))"))
                    .font(.system(size: compact ? 9 : 10, weight: .medium))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.accentColor.opacity(0.18))
                    .cornerRadius(3)
                Button {
                    doc.confirm(speaker)
                } label: {
                    Image(systemName: "checkmark.circle")
                }
                .buttonStyle(.borderless)
                .help("Confirm the name – the voice is then learned in the profile")
            }
            .help("Recognized by voice: \(doc.speakers[speaker] ?? "") (similarity \(String(format: "%.2f", score))). Confirm or change the name.")
        } else if Settings.shared.voiceProfilesEnabled, doc.canLearn(speaker),
                  !(doc.speakers[speaker] ?? "").isEmpty {
            Image(systemName: "waveform")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .help("The voice is stored in the profile of \(doc.speakers[speaker] ?? "") and will be recognized in future meetings")
        }
    }

    /// "82 %" bzw. "82%" (je nach Sprache).
    private func percent(_ score: Float) -> String {
        Double(max(0, score)).formatted(.percent.precision(.fractionLength(0)))
    }
}

/// Hörprobe-Knopf (▶/■) für einen Sprecher.
struct SampleButton: View {
    @ObservedObject var doc: TranscriptDocument
    let speaker: Int
    @ObservedObject var player: SegmentPlayer

    var body: some View {
        let sample = doc.sample(for: speaker)
        Button {
            if player.sampleSpeaker == speaker {
                player.stop()
            } else if let sample {
                player.play(doc.audioURL, from: sample.start, to: min(sample.end, sample.start + 12), speaker: speaker)
            }
        } label: {
            Image(systemName: player.sampleSpeaker == speaker ? "stop.fill" : "play.fill")
                .frame(width: 16)
        }
        .buttonStyle(.borderless)
        .disabled(sample == nil || !doc.audioAvailable)
        .help(doc.audioAvailable ? "Play audio sample" : "meeting.wav no longer exists")
    }
}

/// Fenster „Personen“: alle bekannten Namen (Vorschläge) mit ihrem Stimmprofil.
/// Löschen entfernt Namen und Stimme; der eigene Name steht oben und bleibt.
struct PeopleView: View {
    @ObservedObject var store: VoiceProfileStore
    @ObservedObject var settings: Settings
    @State private var filter = ""

    var body: some View {
        let all = People.list(settings: settings, profiles: store.profiles)
        let shown = filter.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(filter) }
        VStack(alignment: .leading, spacing: 10) {
            Text("Tiro suggests names you have given to speakers again later. With voice recognition on, Tiro also remembers the voice for each confirmed name and recognizes the person in later meetings.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Recognize speakers by their voice", isOn: $settings.voiceProfilesEnabled)
                .font(.system(size: 12))

            if all.count > 8 {
                TextField("Search", text: $filter)
                    .textFieldStyle(.roundedBorder)
            }

            if all.isEmpty {
                Text("No people yet. They appear as soon as you name speakers in a transcript.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
            } else {
                List(shown) { person in
                    PersonRow(person: person, voiceEnabled: settings.voiceProfilesEnabled) {
                        settings.forgetName(person.name)
                        if let profile = person.profile { store.delete(profile.id) }
                    }
                }
                .frame(minHeight: 180)
            }

            Text("Voice profiles are biometric data: they stay on this Mac and are never uploaded. Anyone who is recognized should agree to it.")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([VoiceProfileStore.defaultURL])
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Show the voice profile file in Finder\n\(Self.fileHint)")
                .disabled(!FileManager.default.fileExists(atPath: VoiceProfileStore.defaultURL.path))
                Spacer()
                Button("Delete all voice profiles …") { confirmDeleteAll() }
                    .disabled(store.profiles.isEmpty)
            }
            .font(.system(size: 11))
        }
        .padding(16)
        .frame(minWidth: 420, idealWidth: 460, minHeight: 400)
    }

    private static var fileHint: String {
        (VoiceProfileStore.defaultURL.path as NSString).abbreviatingWithTildeInPath
    }

    private func confirmDeleteAll() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete all voice profiles?")
        alert.informativeText = String(localized: "The saved voices of \(store.profiles.count) people will be deleted. Names, transcripts and suggestions stay; the voices are learned again as soon as you confirm names.")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.deleteAll()
    }
}

private struct PersonRow: View {
    let person: People.Person
    let voiceEnabled: Bool
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: person.profile != nil ? "person.wave.2" : "person")
                .foregroundColor(person.profile != nil ? .accentColor : .secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(person.name).font(.system(size: 12, weight: .medium))
                    if person.isMe {
                        Text("me")
                            .font(.system(size: 9, weight: .medium))
                            .padding(.horizontal, 4)
                            .background(Color.secondary.opacity(0.18))
                            .cornerRadius(3)
                    }
                }
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            Spacer()
            if person.isMe {
                Image(systemName: "lock")
                    .foregroundColor(.secondary)
                    .help("Your name – change it in Settings → General")
            } else {
                Button(action: delete) {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help(person.profile != nil
                      ? "Delete the name and voice profile. Transcripts stay unchanged."
                      : "Remove the name from the suggestions. Transcripts stay unchanged.")
            }
        }
        .padding(.vertical, 2)
    }

    private var detail: String {
        guard let p = person.profile else {
            return voiceEnabled ? String(localized: "No voice saved yet") : String(localized: "Name")
        }
        let meetings = Set(p.samples.map(\.session)).count
        var parts = [String(localized: "Voice from \(meetings) meetings")]
        if let d = p.lastUpdated {
            parts.append(String(localized: "last updated \(d.formatted(date: .abbreviated, time: .omitted))"))
        }
        return parts.joined(separator: " · ")
    }
}
