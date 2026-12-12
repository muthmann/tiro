import AppKit
import SwiftUI

/// KI-Zusammenfassung im großen Fenster: einklappbar, mit „Zusammenfassen“/„Neu erzeugen“ und Kopieren.
struct SummaryPanel: View {
    @ObservedObject var doc: TranscriptDocument
    @ObservedObject var ai: AIAssistant
    @ObservedObject var settings: Settings
    @State private var expanded = true
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        if doc.summary != nil || settings.aiEnabled {
            DisclosureGroup(isExpanded: $expanded) {
                content
                    .padding(.top, 4)
            } label: {
                header
            }
        }
    }

    private var busy: String? {
        ai.busyTask[doc.sessionName] == .summary ? ai.busy[doc.sessionName] : nil
    }

    private var header: some View {
        HStack(spacing: 8) {
            Label("Summary", systemImage: "sparkles")
                .font(.system(size: 12, weight: .semibold))
            Text("AI-generated")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            Spacer()
            if let busy {
                ProgressView().controlSize(.small)
                Text(busy).foregroundColor(.secondary).lineLimit(1)
            } else if let summary = doc.summary {
                if doc.summaryIsStale {
                    Label("Names changed", systemImage: "exclamationmark.triangle")
                        .foregroundColor(.orange)
                        .help("Speaker names were changed after the summary was created – “Regenerate” applies them")
                }
                if settings.aiEnabled {
                    Button("Regenerate") { ai.summarize(doc) }
                        .help("Create the summary again with the current names (replaces the existing one)")
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(summary.text, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help("Copy summary (Markdown)")
            } else if settings.aiEnabled {
                Button("Summarize") { ai.summarize(doc) }
                    .disabled(doc.segments.isEmpty)
                    .help(doc.openSpeakers.isEmpty ? "Create a summary with action items"
                          : "Create a summary – tip: name all speakers first so the action items have names")
            }
        }
        .font(.system(size: 11))
    }

    @ViewBuilder
    private var content: some View {
        if let summary = doc.summary {
            VStack(alignment: .leading, spacing: 6) {
                // So hoch wie der Text, höchstens 240 pt – darüber scrollen.
                ScrollView {
                    SummaryMarkdownView(text: summary.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, 8)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .frame(height: min(max(contentHeight, 20), 240))
                Text(origin(summary))
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
        } else if let error = ai.errors[doc.sessionName] {
            Text(error).font(.system(size: 11)).foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        } else if busy == nil {
            Text(doc.openSpeakers.isEmpty || !settings.aiAutoSummary
                 ? "No summary yet."
                 : "No summary yet – it's created automatically as soon as all speakers are named.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }

    private func origin(_ s: AISummary) -> String {
        var parts = [String(localized: "Created automatically")]
        if !s.model.isEmpty { parts.append(String(localized: "with \(s.model)")) }
        if s.createdAt > .distantPast {
            parts.append(String(localized: "on \(s.createdAt.formatted(date: .numeric, time: .shortened))"))
        }
        return parts.joined(separator: " ") + " – "
            + String(localized: "may contain errors. Also at the top of the Markdown file.")
    }
}

/// Schlichte Markdown-Darstellung der Zusammenfassung: Überschriften, Listen, Checkboxen,
/// Inline-Formatierung (fett, kursiv, Code).
struct SummaryMarkdownView: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                row(line)
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func row(_ raw: String) -> some View {
        let line = raw.trimmingCharacters(in: .whitespaces)
        let indent = CGFloat(raw.prefix { $0 == " " }.count / 2) * 12
        if line.isEmpty {
            Spacer().frame(height: 2)
        } else if line.hasPrefix("#") {
            Text(Self.inline(String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
                .font(.system(size: 12, weight: .semibold))
                .padding(.top, 4)
        } else if let item = Self.listItem(line) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.marker).foregroundColor(.secondary)
                Text(Self.inline(item.text))
            }
            .font(.system(size: 12))
            .padding(.leading, indent)
        } else {
            Text(Self.inline(line)).font(.system(size: 12))
        }
    }

    static func listItem(_ line: String) -> (marker: String, text: String)? {
        for (prefix, marker) in [("- [ ] ", "☐"), ("- [x] ", "☑"), ("- [X] ", "☑"), ("* [ ] ", "☐"),
                                 ("- ", "•"), ("* ", "•"), ("• ", "•")] where line.hasPrefix(prefix) {
            return (marker, String(line.dropFirst(prefix.count)))
        }
        if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
           line[line.index(after: dot)...].hasPrefix(" ") {
            return (String(line[...dot]), String(line[line.index(dot, offsetBy: 2)...]))
        }
        return nil
    }

    static func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}

/// Titel von der KI vorschlagen lassen (großes Fenster). Ersetzt den aktuellen Titel.
struct TitleSuggestButton: View {
    @ObservedObject var doc: TranscriptDocument
    @ObservedObject var ai: AIAssistant

    var body: some View {
        let busy = ai.busyTask[doc.sessionName] == .title
        Button {
            ai.suggestTitle(doc)
        } label: {
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: doc.titleIsAI ? "sparkles.rectangle.stack" : "sparkles")
            }
        }
        .buttonStyle(.borderless)
        .disabled(busy || doc.segments.isEmpty)
        .help(doc.titleIsAI ? "The title comes from the AI – click: get a new suggestion" : "Let the AI suggest a title (replaces the current one)")
    }
}

/// Popover: kleines Symbol für die Zusammenfassung (öffnet das große Fenster).
struct SummaryBadgeButton: View {
    @ObservedObject var doc: TranscriptDocument
    @ObservedObject var ai: AIAssistant
    @ObservedObject var settings: Settings
    let open: () -> Void

    var body: some View {
        if doc.summary != nil || settings.aiEnabled {
            Button(action: open) {
                if ai.busy[doc.sessionName] != nil {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: doc.summary != nil ? "text.badge.star" : "sparkles")
                        .foregroundColor(doc.summaryIsStale ? .orange : nil)
                }
            }
            .help(help)
        }
    }

    private var help: String {
        if let busy = ai.busy[doc.sessionName] { return busy }
        if doc.summary != nil {
            return doc.summaryIsStale ? String(localized: "Summary (names changed since) – regenerate it in the large window")
                                      : String(localized: "View the summary in the large window")
        }
        return String(localized: "No summary yet – create it in the large window")
    }
}

/// Popover: eine Zeile, solange die KI an diesem Meeting arbeitet.
struct AIStatusLine: View {
    @ObservedObject var doc: TranscriptDocument
    @ObservedObject var ai: AIAssistant

    var body: some View {
        if let busy = ai.busy[doc.sessionName] {
            Label(busy, systemImage: "sparkles")
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }
}
