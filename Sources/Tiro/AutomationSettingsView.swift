import AppKit
import SwiftUI

// MARK: - Automation (Einstellungen)

/// Tab „Automation“: Agenten-Skill installieren, Befehl `tiro` einrichten und – als
/// fortgeschrittene Option – ein eigener Befehl nach jedem Transkript.
struct AutomationSettings: View {
    @ObservedObject var session: SessionManager
    @ObservedObject var settings: Settings
    @StateObject private var model = AgentIntegrationModel()

    var body: some View {
        Form {
            agentsSection
            commandLineSection
            hookSection
        }
        .formStyle(.grouped)
        .onAppear { model.refresh() }
    }

    // MARK: Agenten

    private var agentsSection: some View {
        Section {
            if model.detectedTools.isEmpty {
                Text(model.isProbing ? "Looking for agents …" : "No supported agent found.")
                    .foregroundColor(.secondary)
            }
            ForEach(model.detectedTools) { tool in
                AgentRow(tool: tool, model: model)
            }
            if let error = model.skillError {
                Text(error).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Agents")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("With the skill “\(AgentSkill.name)”, agents like Claude Code or Codex can read your transcripts – for example to answer “What did we decide in the last meeting?” or to work through your action items from a meeting with you. They only read, via the tiro command; Tiro doesn't send anything anywhere – what the agent does with the content depends on the agent.")
                    .agentFootnote()
                if !model.undetectedTools.isEmpty {
                    Text("Not found: \(model.undetectedTools.map(\.name).joined(separator: ", ")).")
                        .agentFootnote()
                }
                if let reason = model.blockedReason {
                    Text(reason).agentFootnote().foregroundColor(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Kommandozeile

    private var commandLineSection: some View {
        Section {
            LabeledContent {
                HStack(spacing: 8) { linkButtons }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("“tiro” command in Terminal")
                    Text(model.linkStatusText)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(model.link?.linkURL.path ?? "")
                }
            }
            if let hint = model.pathHint {
                VStack(alignment: .leading, spacing: 4) {
                    Text(hint.message)
                        .font(.system(size: 11))
                        .foregroundColor(hint.warning ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(hint.command)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            if let error = model.linkError {
                Text(error).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Command line")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("tiro list                # recent meetings (JSON)\ntiro show                # latest transcript\ntiro search budget       # full-text search\ntiro summary 2           # AI summary")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
                Text("Creates a link in ~/.local/bin that points to Tiro – without the link, the full path works too: \(model.executablePath) help")
                    .agentFootnote()
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var linkButtons: some View {
        switch model.linkState {
        case .absent:
            Button("Install") { model.installLink() }.disabled(model.blockedReason != nil)
        case .installed:
            Button("Remove") { model.removeLink() }
        case .otherTiro:
            Button("Update") { model.installLink() }.disabled(model.blockedReason != nil)
            Button("Remove") { model.removeLink() }
        case let .occupied(_, isDirectory):
            if !isDirectory {
                Button("Replace …") { model.confirmReplaceLink() }.disabled(model.blockedReason != nil)
            }
        case nil:
            EmptyView()
        }
    }

    // MARK: Eigener Befehl (unverändert aus dem bisherigen Tab)

    private var hookSection: some View {
        Section {
            LabeledContent("Command") {
                TextField("Command", text: $settings.postTranscriptCommand, prompt: Text("e.g. ~/bin/summarize.sh"))
                    .labelsHidden()
                    .font(.system(size: 12, design: .monospaced))
            }
            LabeledContent {
                Button("Test with the latest transcript") {
                    if let doc = session.lastTranscript { session.runPostTranscriptCommand(for: doc) }
                }
                .disabled(session.lastTranscript == nil
                          || settings.postTranscriptCommand.trimmingCharacters(in: .whitespaces).isEmpty)
            } label: {
                EmptyView()
            }
        } header: {
            Text("After the transcript: custom command")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Runs in zsh (as in Terminal) after every finished transcript. Tiro doesn't wait for it; output and errors go to the log.")
                    .agentFootnote()
                Text("$1  transcript as Markdown (.md)\n$2  transcript as JSON (words, speakers, times)\nTIRO_TITLE, TIRO_SESSION, TIRO_AUDIO,\nTIRO_TRANSCRIPT_MD, TIRO_TRANSCRIPT_JSON")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
                Text("If $1, $2 or $TIRO_… don't appear in the command, Tiro appends both paths. Example: cp \"$1\" ~/Notes/Meetings/")
                    .agentFootnote()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Eine Zeile pro Agent: Name, Status, Installieren/Aktualisieren/Entfernen.
private struct AgentRow: View {
    let tool: AgentTool
    @ObservedObject var model: AgentIntegrationModel

    var body: some View {
        let status = model.status(of: tool)
        LabeledContent {
            HStack(spacing: 8) {
                switch status {
                case .notInstalled:
                    Button("Install") { model.install(tool) }.disabled(model.blockedReason != nil)
                case let .installed(_, upToDate):
                    if !upToDate {
                        Button("Update") { model.install(tool) }.disabled(model.blockedReason != nil)
                    }
                    Button("Remove") { model.remove(tool) }
                case let .foreign(url):
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .help("Show in Finder")
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(tool.name)
                Text(model.statusText(status, for: tool))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private extension Text {
    /// Erklärtext unter einer Gruppe (wie `footnote()` in SettingsView.swift).
    func agentFootnote() -> some View {
        font(.system(size: 11))
            .foregroundColor(.secondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Modell

/// Zustand des Automation-Tabs: Skill-Status je Agent, Link `~/.local/bin/tiro`, PATH der
/// Login-Shell (einmal pro App-Lauf im Hintergrund ermittelt).
@MainActor
final class AgentIntegrationModel: ObservableObject {
    struct PathHint: Equatable {
        let message: String
        let command: String
        let warning: Bool
    }

    @Published private(set) var detectedTools: [AgentTool] = []
    @Published private(set) var undetectedTools: [AgentTool] = []
    @Published private(set) var statuses: [String: SkillInstaller.Status] = [:]
    @Published private(set) var linkState: CommandLinkInstaller.State?
    @Published private(set) var isProbing = false
    @Published var skillError: String?
    @Published var linkError: String?

    /// PATH der Login-Shell: nil = noch nicht ermittelt, [] = nicht ermittelbar.
    private static var shellPath: [String]?
    private let home: URL
    private let executable: URL?
    let installer: SkillInstaller
    let link: CommandLinkInstaller?

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let executable = CommandLinkInstaller.currentExecutable
        let version = Updater.shared.version
        self.home = home
        self.executable = executable
        installer = SkillInstaller(home: home, appVersion: version,
                                   skillText: AgentSkill.markdown(executable: executable?.path ?? "/Applications/Tiro.app/Contents/MacOS/Tiro",
                                                                  version: version))
        link = executable.map { CommandLinkInstaller(home: home, executable: $0) }
    }

    var executablePath: String { executable?.path ?? "Tiro.app/Contents/MacOS/Tiro" }

    /// Läuft die App von DMG/aus der Quarantäne-Kopie, zeigen Link und Skill-Pfad bald ins Leere.
    var blockedReason: String? {
        guard let executable else { return String(localized: "Path of the app unknown.") }
        return CommandLinkInstaller.isTransient(executable)
            ? String(localized: "Tiro isn't running from the Applications folder (e.g. directly from the DMG). Please move it to /Applications and restart first – otherwise the link and skill will point nowhere.")
            : nil
    }

    func refresh() {
        updateStates()
        guard Self.shellPath == nil, !isProbing else { return }
        isProbing = true
        Task.detached(priority: .utility) {
            let path = LoginShell.path() ?? []
            await MainActor.run {
                Self.shellPath = path
                self.isProbing = false
                self.updateStates()
            }
        }
    }

    private func updateStates() {
        let pathDirs = (Self.shellPath ?? []) + Self.fallbackBinDirs(home: home)
        var detected: [AgentTool] = []
        var missing: [AgentTool] = []
        var statuses: [String: SkillInstaller.Status] = [:]
        for tool in AgentTool.all {
            let status = installer.status(of: tool)
            statuses[tool.id] = status
            // Nicht gefunden, aber Tiros Skill liegt noch da → trotzdem zeigen (zum Entfernen).
            if installer.isDetected(tool, pathDirs: pathDirs) || status != .notInstalled {
                detected.append(tool)
            } else {
                missing.append(tool)
            }
        }
        self.statuses = statuses
        detectedTools = detected
        undetectedTools = missing
        linkState = link?.state()
    }

    /// Übliche Installationsorte, falls die Login-Shell nicht antwortet.
    static func fallbackBinDirs(home: URL) -> [String] {
        ["/opt/homebrew/bin", "/usr/local/bin"]
            + [".local/bin", ".npm-global/bin", ".bun/bin", ".opencode/bin", ".claude/local"].map { home.appendingPathComponent($0).path }
    }

    // MARK: Skill

    func status(of tool: AgentTool) -> SkillInstaller.Status { statuses[tool.id] ?? .notInstalled }

    func statusText(_ status: SkillInstaller.Status, for tool: AgentTool) -> String {
        var text: String
        switch status {
        case .notInstalled:
            text = String(localized: "not installed")
        case let .installed(url, upToDate):
            text = String(localized: "installed (Tiro) · \(installer.display(url.deletingLastPathComponent()))")
            if !upToDate { text += " · " + String(localized: "new version available") }
        case let .foreign(url):
            return String(localized: "own version present · \(installer.display(url)) – Tiro doesn't change it")
        }
        let shared = installer.sharing(tool, among: detectedTools).map(\.name).joined(separator: ", ")
        if !shared.isEmpty {
            text += " · " + (status == .notInstalled
                ? String(localized: "also installs for \(shared)")
                : String(localized: "also used by \(shared)"))
        }
        return text
    }

    func install(_ tool: AgentTool) {
        skillError = nil
        do { try installer.install(for: tool) } catch { skillError = error.localizedDescription }
        updateStates()
    }

    func remove(_ tool: AgentTool) {
        skillError = nil
        do { try installer.remove(for: tool) } catch { skillError = error.localizedDescription }
        updateStates()
    }

    // MARK: Link

    var linkStatusText: String {
        switch linkState {
        case .absent: return String(localized: "not installed")
        case .installed: return String(localized: "installed · ~/.local/bin/tiro")
        case let .otherTiro(target): return String(localized: "points to another copy of Tiro: \(target)")
        case let .occupied(description, _): return String(localized: "taken by \(description)")
        case nil: return "–"
        }
    }

    /// Hinweis, wenn ~/.local/bin nicht im PATH der Login-Shell ist (oder das unklar bleibt).
    var pathHint: PathHint? {
        guard let link else { return nil }
        switch linkState {
        case .installed?, .otherTiro?: break
        default: return nil
        }
        guard let path = Self.shellPath else { return nil }
        if path.isEmpty {
            return PathHint(message: String(localized: "Couldn't check your shell's PATH. If Terminal doesn't find tiro, run this line once:"),
                            command: LoginShell.exportHint(), warning: false)
        }
        guard !LoginShell.contains(path, directory: link.binDirectory, home: home) else { return nil }
        let shell = URL(fileURLWithPath: LoginShell.userShell).lastPathComponent
        return PathHint(message: String(localized: "~/.local/bin isn't in the PATH of your login shell (\(shell)). Run this once in Terminal, then open a new window:"),
                        command: LoginShell.exportHint(), warning: true)
    }

    func installLink() {
        linkError = nil
        do { try link?.install() } catch { linkError = error.localizedDescription }
        updateStates()
    }

    func removeLink() {
        linkError = nil
        do { try link?.remove() } catch { linkError = error.localizedDescription }
        updateStates()
    }

    /// Fremden Eintrag nur nach Rückfrage ersetzen, die das bisherige Ziel nennt.
    func confirmReplaceLink() {
        guard let link, case let .occupied(description, false) = link.state() else { return updateStates() }
        let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: link.linkURL.path)) != nil
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Replace ~/.local/bin/tiro?")
        alert.informativeText = String(localized: "Already there: \(description)") + "\n\n"
            + (isLink ? String(localized: "Tiro only replaces the link – the previous target stays unchanged.")
                      : String(localized: "The file is moved to the Trash."))
            + " " + String(localized: "After that, the tiro command in Terminal runs Tiro.")
        alert.addButton(withTitle: String(localized: "Replace"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        linkError = nil
        do { try link.replace() } catch { linkError = error.localizedDescription }
        updateStates()
    }
}
