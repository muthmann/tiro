import SwiftUI

/// Einstellungen → KI: Titel und Zusammenfassung über ein Sprachmodell (Default aus).
struct AISettings: View {
    @ObservedObject var ai: AIAssistant
    @ObservedObject var settings: Settings
    @State private var promptsExpanded = false

    private var service: AIService { settings.aiService }

    var body: some View {
        Form {
            Section {
                Toggle("Title & summary with AI", isOn: $settings.aiEnabled)
            } footer: {
                Text("Tiro sends the finished transcript to a language model and gets back a short title and a summary with decisions and action items. Transcription never depends on it – errors only show up in the menu.")
                    .footnote()
            }

            Section {
                Picker("API", selection: Binding(
                    get: { service.connector },
                    set: { settings.aiService = $0 == .anthropic ? .anthropic : .ollama })) {
                    ForEach(LLMConnector.allCases) { Text($0.displayName).tag($0) }
                }
                if service.connector == .openAICompatible {
                    Picker("Preset", selection: $settings.aiService) {
                        ForEach(AIService.openAIPresets) { Text($0.pickerName).tag($0) }
                    }
                }
                TextField("Base URL", text: baseURL,
                          prompt: Text(verbatim: service.defaultBaseURL.isEmpty ? "https://…/v1" : service.defaultBaseURL))
                SecureField("API key", text: $settings.aiAPIKey,
                            prompt: Text(service.requiresKey ? "required" : "optional"))
                LabeledContent("Model") {
                    HStack(spacing: 4) {
                        TextField("Model", text: model, prompt: Text(ai.models.isEmpty ? "Check loads the list" : "choose from the list"))
                            .labelsHidden()
                        Menu {
                            ForEach(ai.models) { m in
                                Button(menuLabel(m)) { ai.choose(m) }
                            }
                        } label: {
                            Image(systemName: "list.bullet")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .disabled(ai.models.isEmpty)
                        .help(ai.models.isEmpty ? "Click “Check” first – then the provider's models appear here" : "Choose model")
                    }
                }
                LabeledContent("Context") {
                    HStack(spacing: 4) {
                        TextField("Context", value: context, format: .number.grouping(.never))
                            .labelsHidden()
                            .frame(width: 90)
                        Text("tokens").foregroundColor(.secondary)
                        Spacer()
                    }
                }
                .help(contextHelp)
                LabeledContent("Status") {
                    HStack(spacing: 8) {
                        checkText
                        Button("Check") { ai.refreshModels() }
                            .disabled(ai.check == .checking)
                    }
                }
            } header: {
                Text("Language model")
            } footer: {
                privacyNote
            }
            .disabled(!settings.aiEnabled)

            Section {
                Toggle("Suggest title automatically", isOn: $settings.aiAutoTitle)
                Toggle("Create summary automatically", isOn: $settings.aiAutoSummary)
            } header: {
                Text("Automatic")
            } footer: {
                Text("Title: right after the transcript, only if the meeting has no name yet (calendar or typed). Summary: right after the transcript if all speakers are named – otherwise as soon as the last speaker has a name. If names change later, the large window offers “Regenerate”.")
                    .footnote()
            }
            .disabled(!settings.aiEnabled)

            Section {
                DisclosureGroup("Edit prompts", isExpanded: $promptsExpanded) {
                    promptEditor("Title", text: $settings.aiTitlePrompt, standard: AIPrompts.defaultTitle)
                    promptEditor("Summary", text: $settings.aiSummaryPrompt, standard: AIPrompts.defaultSummary)
                    Text("Placeholders: \(AIPrompts.placeholderHelp)")
                        .footnote()
                        .textSelection(.enabled)
                }
            } footer: {
                Text("Long meetings that don't fit into the context window are summarized in parts; Tiro then merges the notes with the summary prompt.")
                    .footnote()
            }
            .disabled(!settings.aiEnabled)
        }
        .formStyle(.grouped)
        .onAppear { refreshIfUseful() }
        .onChange(of: settings.aiService) { refreshIfUseful() }
        .onChange(of: settings.aiEnabled) { refreshIfUseful() }
    }

    private func refreshIfUseful() {
        guard settings.aiEnabled, ai.models.isEmpty, ai.check != .checking else { return }
        guard !service.requiresKey || !settings.aiAPIKey.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        ai.refreshModels()
    }

    // MARK: Bindings

    private var baseURL: Binding<String> {
        Binding(get: { settings.aiBaseURLs[service.rawValue] ?? "" },
                set: { settings.aiBaseURLs[service.rawValue] = $0.isEmpty ? nil : $0 })
    }

    private var model: Binding<String> {
        Binding(get: { settings.aiModels[service.rawValue] ?? "" },
                set: { settings.aiModels[service.rawValue] = $0.isEmpty ? nil : $0 })
    }

    private var context: Binding<Int> {
        Binding(get: { settings.aiContextTokens(for: service) },
                set: { settings.aiContexts[service.rawValue] = max(1024, $0) })
    }

    private var contextHelp: String {
        switch service {
        case .ollama:
            return String(localized: "Sent to Ollama as num_ctx. More context needs more memory; a 1–2 hour meeting has about 15,000–30,000 tokens. If the transcript doesn't fit, Tiro summarizes in parts.")
        case .lmStudio:
            return String(localized: "Must match the context length the model is loaded with in LM Studio. If the transcript doesn't fit, Tiro summarizes in parts.")
        default:
            return String(localized: "The model's context window (taken over when choosing from the list, if the provider reports it). Tiro summarizes longer transcripts in parts.")
        }
    }

    private func menuLabel(_ m: LLMModelInfo) -> String {
        var label = m.id
        if let ctx = m.contextTokens { label += "  ·  \(ctx >= 1000 ? "\(ctx / 1000)k" : "\(ctx)")" }
        return label
    }

    // MARK: Teile

    @ViewBuilder
    private var checkText: some View {
        switch ai.check {
        case .idle:
            Text(verbatim: "–").foregroundColor(.secondary)
        case .checking:
            HStack(spacing: 4) {
                ProgressView().controlSize(.small)
                Text("checking …").foregroundColor(.secondary)
            }
        case let .ok(text):
            Label(text, systemImage: "checkmark.circle.fill").foregroundColor(.green).lineLimit(1)
        case let .warning(text):
            Label(text, systemImage: "exclamationmark.triangle.fill").foregroundColor(.orange)
                .lineLimit(2).help(text)
        case let .failed(text):
            Label(text, systemImage: "xmark.octagon.fill").foregroundColor(.red)
                .lineLimit(2).help(text)
        }
    }

    @ViewBuilder
    private var privacyNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            if settings.aiSendsToCloud(service) {
                let host = Settings.aiURL(settings.aiBaseURL(for: service))?.host ?? service.displayName
                Label("The transcript is sent to \(service == .custom ? host : service.displayName).",
                      systemImage: "icloud.and.arrow.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Content and names from the meeting thus leave your computer – only use this if it's allowed for your meetings. The API key is stored in the keychain.")
                    .footnote()
            } else {
                Label("Runs on your Mac – the transcript stays on your computer.", systemImage: "lock.laptopcomputer")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.green)
                Text("Ollama and LM Studio run locally; the model must be installed there. For whole meetings, models with about 7–8 billion parameters or more work well.")
                    .footnote()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func promptEditor(_ title: LocalizedStringKey, text: Binding<String>, standard: String) -> some View {
        let shown = Binding(
            get: { text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? standard : text.wrappedValue },
            set: { text.wrappedValue = $0 == standard ? "" : $0 })
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.system(size: 11, weight: .semibold))
                Spacer()
                Button("Restore default") { text.wrappedValue = "" }
                    .controlSize(.small)
                    .disabled(text.wrappedValue.isEmpty)
            }
            TextEditor(text: shown)
                .font(.system(size: 11, design: .monospaced))
                .frame(height: 120)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
        }
        .padding(.vertical, 4)
    }
}
