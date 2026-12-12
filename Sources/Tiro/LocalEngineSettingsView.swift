import AppKit
import SwiftUI

// Einstellungen → Transkription mit dem Anbieter „Auf diesem Mac“: Engine installieren/
// aktualisieren/entfernen, Modelle (Tabelle, Auswahl pro Aufgabe), erweiterte Orte.

// MARK: - Engine (erste Gruppe)

struct LocalEngineRows: View {
    @ObservedObject var pipeline: LocalPipeline
    @ObservedObject var settings: Settings

    var body: some View {
        LabeledContent("Engine") {
            HStack(spacing: 8) {
                Text(engineText)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(pipeline.binary?.path ?? "")
                buttons
            }
        }
        if let activity = pipeline.activity {
            VStack(alignment: .leading, spacing: 4) {
                if let fraction = activity.fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                Text(activity.text)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
        if let error = pipeline.installError ?? (pipeline.binary == nil || pipeline.managedByTiro ? pipeline.releaseError : nil) {
            Text(error)
                .font(.system(size: 11))
                .foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        if pipeline.foreignInstallation && !pipeline.usesOwnProgram {
            Text("This engine wasn't installed by Tiro – Tiro uses it, but doesn't update or remove it.")
                .footnote()
        }
    }

    private var engineText: String {
        if pipeline.usesOwnProgram {
            return String(localized: "Own program · \(pipeline.version ?? "?")")
        }
        if pipeline.binary != nil {
            return "NeMo-Speech.cpp \(pipeline.version ?? "?")"
        }
        if pipeline.isChecking && !pipeline.hasChecked { return String(localized: "checking …") }
        return String(localized: "not installed")
    }

    @ViewBuilder private var buttons: some View {
        if !pipeline.usesOwnProgram && !pipeline.foreignInstallation {
            if pipeline.binary == nil && !pipeline.managedByTiro {
                Button("Install") { Task { await pipeline.installLatest() } }
                    .disabled(pipeline.activity != nil)
                    .help(installHelp)
            } else if pipeline.managedByTiro {
                if pipeline.updateAvailable, let latest = pipeline.latest {
                    Button("Update to \(latest.version)") { Task { await pipeline.installLatest() } }
                        .disabled(pipeline.activity != nil)
                        .help(installHelp)
                }
                Button("Remove …") { confirmRemove() }
                    .disabled(pipeline.activity != nil)
            }
        }
    }

    private var installHelp: String {
        let size = pipeline.latest.map { ByteCountFormatter.string(fromByteCount: $0.assetSize, countStyle: .file) } ?? "?"
        return String(localized: "Downloads the engine (\(size)) from GitHub (\(settings.localRepo)), checks it and installs it to \(settings.localPipelineRoot.path). Models are downloaded separately.")
    }

    private func confirmRemove() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Remove the local engine?")
        let size = ByteCountFormatter.string(fromByteCount: pipeline.modelList?.downloadedBytes ?? 0, countStyle: .file)
        let dir = (pipeline.modelDirectory?.path as NSString?)?.abbreviatingWithTildeInPath ?? "–"
        alert.informativeText = String(localized: "Tiro removes the engine it installed in \(settings.localPipelineRoot.path). Downloaded models (\(size) in \(dir)) belong to the pipeline and are kept – other programs may use them too.")
        alert.addButton(withTitle: String(localized: "Remove engine"))
        let both = alert.addButton(withTitle: String(localized: "Remove engine and models"))
        both.hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn: Task { await pipeline.uninstall(deleteModels: false) }
        case .alertSecondButtonReturn: Task { await pipeline.uninstall(deleteModels: true) }
        default: break
        }
    }
}

/// Status der lokalen Engine (Punkt + Text) – Einstellungen.
struct LocalStatusBadge: View {
    @ObservedObject var pipeline: LocalPipeline

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(pipeline.status.color)
                .frame(width: 7, height: 7)
            Text(text)
                .foregroundColor(pipeline.status.isProblem ? .red : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var text: String {
        if case let .failed(message) = pipeline.status { return message }
        return pipeline.statusText
    }
}

extension LocalPipeline.Status {
    var color: Color {
        switch self {
        case .running, .ready: return .green
        case .modelsMissing: return .orange
        case .failed: return .red
        case .notInstalled, .checking, .starting: return .gray
        }
    }

    var isProblem: Bool {
        if case .failed = self { return true }
        return false
    }
}

// MARK: - Modelle

struct LocalModelsSection: View {
    @ObservedObject var pipeline: LocalPipeline
    @ObservedObject var settings: Settings
    @ObservedObject var profiles: VoiceProfileStore

    var body: some View {
        Section {
            if pipeline.binary == nil {
                Text("Install the engine to see and download models.")
                    .foregroundColor(.secondary)
            } else if pipeline.modelList == nil {
                Text(pipeline.isChecking ? "Reading the model list …" : "The engine reports no models.")
                    .foregroundColor(.secondary)
            } else {
                ForEach(EngineTask.allCases) { task in
                    LocalModelPicker(task: task, pipeline: pipeline, settings: settings)
                }
                ForEach(pipeline.modelList?.relevant ?? []) { model in
                    LocalModelRow(model: model, pipeline: pipeline)
                }
            }
            if let error = pipeline.modelError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Models")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let dir = pipeline.modelDirectory {
                    HStack(spacing: 4) {
                        Text("\(ByteCountFormatter.string(fromByteCount: pipeline.modelList?.downloadedBytes ?? 0, countStyle: .file)) in \((dir.path as NSString).abbreviatingWithTildeInPath)")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Button {
                            NSWorkspace.shared.open(dir)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.borderless)
                        .help("Show the model folder in Finder")
                        .disabled(!FileManager.default.fileExists(atPath: dir.path))
                    }
                }
                Text("The models belong to the pipeline and keep their own licenses. Before the first transcription, Tiro downloads missing models of your selection automatically (the voice fingerprint only with voice recognition on).")
                    .footnote()
                if speakerModelMismatch {
                    Text("Your voice profiles were learned with a different voice fingerprint model. They only match recordings transcribed with the same model – people are recognized again once you confirm their names in new transcripts.")
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Stimmprofile vorhanden, aber keins aus der Modellfamilie des gewählten Sprechermodells.
    private var speakerModelMismatch: Bool {
        guard settings.voiceProfilesEnabled, let tag = pipeline.speakerTag() else { return false }
        let families = Set(profiles.profiles.flatMap(\.samples).map { SpeakerEmbeddingModel.family($0.model) })
        return !families.isEmpty && !families.contains(SpeakerEmbeddingModel.family(tag))
    }
}

/// Auswahl des Modells für eine Aufgabe (Standard der Pipeline, Modell der Liste, eigene GGUF-Datei).
private struct LocalModelPicker: View {
    let task: EngineTask
    @ObservedObject var pipeline: LocalPipeline
    @ObservedObject var settings: Settings

    private static let chooseTag = "\u{1}choose"

    var body: some View {
        Picker(task.title, selection: selection) {
            Text(defaultLabel).tag("")
            ForEach(pipeline.modelList?.models(for: task) ?? []) { m in
                Text(m.downloaded ? m.name : String(localized: "\(m.name) (not downloaded)")).tag(m.name)
            }
            if let current = settings.localModel(for: task), pipeline.modelList?.model(named: current) == nil {
                Text(LocalPipeline.isPath(current) ? (current as NSString).lastPathComponent
                     : String(localized: "\(current) (unknown)"))
                    .tag(current)
            }
            Divider()
            Text("Own GGUF file …").tag(Self.chooseTag)
        }
        .help(help)
    }

    private var defaultLabel: String {
        if let name = pipeline.modelList?.defaultModel(for: task)?.name {
            return String(localized: "Default (\(name))")
        }
        return String(localized: "None")
    }

    private var help: String {
        let current = settings.localModel(for: task)
        if let current, LocalPipeline.isPath(current) { return LocalPipeline.expand(current) }
        return pipeline.selection(for: task).flatMap { pipeline.modelList?.model(named: $0)?.description } ?? ""
    }

    private var selection: Binding<String> {
        Binding(
            get: { settings.localModel(for: task) ?? "" },
            set: { value in
                if value == Self.chooseTag { chooseFile() } else { settings.setLocalModel(value, for: task) }
            })
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose a GGUF model file for \(task.title)")
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.setLocalModel(url.path, for: task)
    }
}

/// Eine Zeile der Modelltabelle: Name, Aufgabe, Größe, Status, Ort, Laden/Löschen.
private struct LocalModelRow: View {
    let model: EngineModel
    @ObservedObject var pipeline: LocalPipeline

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(details)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            .help(help)
            Spacer(minLength: 4)
            if let progress = pipeline.pulls[model.name] {
                if let fraction = progress {
                    ProgressView(value: fraction).frame(width: 80)
                } else {
                    ProgressView().controlSize(.small)
                }
            } else if pipeline.removing.contains(model.name) {
                ProgressView().controlSize(.small)
            } else if model.downloaded {
                if let path = model.path {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .help("Show in Finder\n\(path)")
                }
                Button("Remove") { confirmRemove() }
            } else {
                Button("Download") { Task { try? await pipeline.pull(model.name) } }
            }
        }
    }

    private var details: String {
        var parts = [model.task?.title ?? model.role]
        if let size = model.sizeBytes, size > 0 { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        parts.append(model.downloaded ? String(localized: "downloaded") : String(localized: "not downloaded"))
        if let task = model.task, pipeline.selection(for: task) == model.name { parts.append(String(localized: "selected")) }
        return parts.joined(separator: " · ")
    }

    private var help: String {
        [model.description, model.license.map { String(localized: "License: \($0)") },
         model.source.map { String(localized: "Source: \($0)") }, model.path]
            .compactMap { $0 }.joined(separator: "\n")
    }

    private func confirmRemove() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete model \(model.name)?")
        alert.informativeText = String(localized: "The model file is deleted from the model folder. Tiro downloads it again when a transcription needs it.")
        let delete = alert.addButton(withTitle: String(localized: "Delete"))
        delete.hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await pipeline.removeModel(model.name) }
    }
}

// MARK: - Erweitert

struct LocalAdvancedSection: View {
    @ObservedObject var pipeline: LocalPipeline
    @ObservedObject var settings: Settings
    @State private var expanded = false

    var body: some View {
        Section {
            DisclosureGroup("Advanced", isExpanded: $expanded) {
                PathRow(label: String(localized: "Pipeline folder"), path: $settings.localPipelinePath,
                        defaultText: (Settings.defaultLocalPipelineRoot.path as NSString).abbreviatingWithTildeInPath,
                        defaultURL: Settings.defaultLocalPipelineRoot,
                        help: String(localized: "Engine versions installed by Tiro and the link “current”"))
                ProgramRow(path: $settings.localProgramPath)
                PathRow(label: String(localized: "Model folder"), path: $settings.localModelPath,
                        defaultText: pipeline.modelList.map { ($0.modelDir as NSString).abbreviatingWithTildeInPath }
                            ?? String(localized: "default of the pipeline"),
                        defaultURL: pipeline.modelList.map { URL(fileURLWithPath: $0.modelDir, isDirectory: true) }
                            ?? settings.localPipelineRoot,
                        help: String(localized: "Where the pipeline keeps its models (NEMO_SPEECH_MODEL_DIR)"))
                TextField("Release source", text: $settings.localReleaseRepo,
                          prompt: Text(verbatim: EngineReleases.defaultRepo))
                    .help("GitHub repository (owner/name) whose releases provide the engine for macOS")
            }
        } footer: {
            if expanded {
                Text("Own program: an existing nemo-speech, for example your own build – then Tiro downloads no engine. A different model folder is passed to the pipeline as NEMO_SPEECH_MODEL_DIR; models already downloaded stay in the old folder.")
                    .footnote()
            }
        }
    }
}

/// „Eigenes Programm verwenden …“: Pfad zu einem vorhandenen `nemo-speech`.
private struct ProgramRow: View {
    @Binding var path: String

    private var url: URL? {
        let p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? nil : URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
    }

    var body: some View {
        LabeledContent("Program") {
            HStack(spacing: 6) {
                if let url {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } label: {
                        Text((url.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    .help("\(url.path)\nClick: show in Finder")
                    Button {
                        path = ""
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .buttonStyle(.borderless)
                    .help("Use the engine downloaded by Tiro again")
                } else {
                    Text("downloaded engine")
                        .foregroundColor(.secondary)
                    Button("Use own program …") { choose() }
                        .help("Use an existing nemo-speech, for example a developer build – Tiro then downloads no engine")
                }
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the nemo-speech program")
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Not a program")
            alert.informativeText = url.path
            alert.runModal()
            return
        }
        path = url.path
    }
}
