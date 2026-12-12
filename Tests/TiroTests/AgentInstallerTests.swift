import Foundation
import Testing
@testable import Tiro

/// Skill-Installer und `~/.local/bin/tiro` – nur in einem temporären Home.
@Suite struct AgentInstallerTests {
    final class FakeHome {
        let url: URL
        init() throws {
            url = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-home-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: url) }

        func mkdir(_ rel: String) throws {
            try FileManager.default.createDirectory(at: url.appendingPathComponent(rel), withIntermediateDirectories: true)
        }
        func write(_ rel: String, _ text: String) throws {
            let f = url.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: f, atomically: true, encoding: .utf8)
        }
        func read(_ rel: String) -> String? { try? String(contentsOf: url.appendingPathComponent(rel), encoding: .utf8) }
        func exists(_ rel: String) -> Bool { FileManager.default.fileExists(atPath: url.appendingPathComponent(rel).path) }
    }

    func installer(_ home: FakeHome, text: String = "skill v1") -> SkillInstaller {
        SkillInstaller(home: home.url, appVersion: "9.9", skillText: text, applicationDirs: [home.url.appendingPathComponent("Applications")])
    }

    // MARK: Skill

    @Test func detection() throws {
        let home = try FakeHome()
        let inst = installer(home)
        #expect(!AgentTool.all.contains { inst.isDetected($0, pathDirs: []) })
        try home.mkdir(".claude")
        try home.mkdir(".gemini/antigravity")  // Antigravity, nicht Gemini CLI
        try home.write("bin/codex", "#!/bin/sh\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.url.appendingPathComponent("bin/codex").path)
        try home.mkdir("Applications/OpenCode.app")
        let pathDirs = [home.url.appendingPathComponent("bin").path]
        let detected = AgentTool.all.filter { inst.isDetected($0, pathDirs: pathDirs) }.map(\.id)
        #expect(detected == ["claude", "codex", "opencode", "antigravity"])
    }

    @Test func installUpdateRemove() throws {
        let home = try FakeHome()
        let v1 = installer(home)
        #expect(v1.status(of: .claudeCode) == .notInstalled)
        let folder = try v1.install(for: .claudeCode)
        #expect(folder.path.hasSuffix(".claude/skills/tiro-meetings"))
        #expect(home.read(".claude/skills/tiro-meetings/SKILL.md") == "skill v1")
        #expect(home.read(".claude/skills/tiro-meetings/.installed-by-tiro")?.contains("Tiro 9.9") == true)
        #expect(v1.status(of: .claudeCode) == .installed(folder, upToDate: true))

        // Neue Version → nicht aktuell → Aktualisieren überschreibt nur Tiros Ordner.
        let v2 = installer(home, text: "skill v2")
        #expect(v2.status(of: .claudeCode) == .installed(folder, upToDate: false))
        try v2.install(for: .claudeCode)
        #expect(home.read(".claude/skills/tiro-meetings/SKILL.md") == "skill v2")

        // OpenCode liest ~/.claude/skills mit → gilt als installiert, keine zweite Kopie.
        #expect(v2.status(of: .openCode) == .installed(folder, upToDate: true))
        try v2.install(for: .openCode)
        #expect(!home.exists(".agents/skills/tiro-meetings"))

        // Eigene Datei im Ordner bleibt beim Entfernen erhalten.
        try home.write(".claude/skills/tiro-meetings/notes.txt", "meins")
        try v2.remove(for: .claudeCode)
        #expect(!home.exists(".claude/skills/tiro-meetings/SKILL.md"))
        #expect(home.read(".claude/skills/tiro-meetings/notes.txt") == "meins")
        #expect(v2.status(of: .claudeCode) == .foreign(folder))

        try FileManager.default.removeItem(at: folder)
        try v2.install(for: .claudeCode)
        try v2.remove(for: .claudeCode)
        #expect(!home.exists(".claude/skills/tiro-meetings"))
        #expect(v2.status(of: .claudeCode) == .notInstalled)
    }

    @Test func foreignVersionsAreNeverTouched() throws {
        let home = try FakeHome()
        let inst = installer(home)
        try home.write(".claude/skills/tiro-meetings/SKILL.md", "eigene Version")
        let folder = home.url.appendingPathComponent(".claude/skills/tiro-meetings")
        #expect(inst.status(of: .claudeCode) == .foreign(folder))
        #expect(throws: SkillInstaller.InstallError.self) { try inst.install(for: .claudeCode) }
        #expect(throws: SkillInstaller.InstallError.notInstalledByTiro) { try inst.remove(for: .claudeCode) }
        #expect(home.read(".claude/skills/tiro-meetings/SKILL.md") == "eigene Version")

        // Symlink auf einen eigenen Skill-Ordner (auch mit Marker darin) gehört dem Nutzer.
        try home.write("repo/tiro-meetings/SKILL.md", "aus dem Repo")
        try home.write("repo/tiro-meetings/.installed-by-tiro", "x")
        try home.mkdir(".agents/skills")
        try FileManager.default.createSymbolicLink(at: home.url.appendingPathComponent(".agents/skills/tiro-meetings"),
                                                   withDestinationURL: home.url.appendingPathComponent("repo/tiro-meetings"))
        #expect(throws: SkillInstaller.InstallError.self) { try inst.install(for: .codex) }
        #expect(throws: SkillInstaller.InstallError.self) { try inst.remove(for: .codex) }
        #expect(home.read("repo/tiro-meetings/SKILL.md") == "aus dem Repo")
    }

    @Test func sharedDirectoryInstalledOnce() throws {
        let home = try FakeHome()
        let inst = installer(home)
        try inst.install(for: .codex)
        let shared = home.url.appendingPathComponent(".agents/skills/tiro-meetings")
        #expect(inst.status(of: .geminiCLI) == .installed(shared, upToDate: true))
        #expect(inst.status(of: .openCode) == .installed(shared, upToDate: true))
        #expect(inst.status(of: .antigravity) == .notInstalled)
        #expect(inst.sharing(.codex, among: AgentTool.all).map(\.id) == ["opencode", "gemini"])
        #expect(inst.sharing(.antigravity, among: AgentTool.all).isEmpty)
        try inst.install(for: .antigravity)
        #expect(home.exists(".gemini/config/skills/tiro-meetings/SKILL.md"))
    }

    /// OpenCode findet die Claude-Code-Kopie: „geteilt“ richtet sich nach dem echten Ordner.
    @Test func sharingFollowsActualFolder() throws {
        let home = try FakeHome()
        let inst = installer(home)
        try inst.install(for: .claudeCode)
        #expect(inst.status(of: .openCode)
            == .installed(home.url.appendingPathComponent(".claude/skills/tiro-meetings"), upToDate: true))
        #expect(inst.sharing(.claudeCode, among: AgentTool.all).map(\.id) == ["opencode"])
        #expect(inst.sharing(.openCode, among: AgentTool.all).map(\.id) == ["claude"])
        // Codex würde nach ~/.agents/skills installieren: erreicht zusätzlich nur Gemini CLI.
        #expect(inst.sharing(.codex, among: AgentTool.all).map(\.id) == ["gemini"])
    }

    @Test func skillFrontmatterFollowsSpec() throws {
        let text = AgentSkill.markdown(executable: "/Applications/Tiro.app/Contents/MacOS/Tiro", version: "1.0")
        let lines = text.components(separatedBy: "\n")
        #expect(lines.first == "---")
        let end = try #require(lines.dropFirst().firstIndex(of: "---"))
        let front = lines[1..<end]
        #expect(front.contains("name: \(AgentSkill.name)"))
        let name = AgentSkill.name
        #expect(name.wholeMatch(of: #/[a-z0-9]+(-[a-z0-9]+)*/#) != nil && name.count <= 64)
        let description = try #require(front.first { $0.hasPrefix("description: ") }).dropFirst("description: ".count)
        #expect(!description.isEmpty && description.count <= 1024)
        #expect(!description.contains(": "))  // ohne Anführungszeichen gültiges YAML
        #expect(text.contains("\"/Applications/Tiro.app/Contents/MacOS/Tiro\" list"))
        #expect(text.contains("version: \"1.0\""))
    }

    // MARK: ~/.local/bin/tiro

    func fakeExecutable(_ home: FakeHome, _ app: String = "Apps/Tiro.app") throws -> URL {
        try home.write("\(app)/Contents/MacOS/Tiro", "bin")
        return home.url.appendingPathComponent("\(app)/Contents/MacOS/Tiro")
    }

    @Test func commandLinkInstallAndRemove() throws {
        let home = try FakeHome()
        let link = CommandLinkInstaller(home: home.url, executable: try fakeExecutable(home))
        #expect(link.state() == .absent)
        try link.install()
        #expect(link.state() == .installed)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.linkURL.path) == link.executable.path)
        try link.remove()
        #expect(link.state() == .absent)
        #expect(FileManager.default.fileExists(atPath: link.executable.path))
    }

    @Test func commandLinkNeverReplacesForeignSilently() throws {
        let home = try FakeHome()
        let link = CommandLinkInstaller(home: home.url, executable: try fakeExecutable(home))
        try home.write("skills/tiro/scripts/tiro.py", "#!/usr/bin/env python3\n")
        let script = home.url.appendingPathComponent("skills/tiro/scripts/tiro.py")
        try home.mkdir(".local/bin")
        try FileManager.default.createSymbolicLink(atPath: link.linkURL.path, withDestinationPath: script.path)

        #expect(link.state() == .occupied(description: script.path, isDirectory: false))
        #expect(throws: CommandLinkInstaller.LinkError.occupied(script.path)) { try link.install() }
        #expect(throws: CommandLinkInstaller.LinkError.notOwnLink) { try link.remove() }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.linkURL.path) == script.path)

        // Erst nach ausdrücklichem Ersetzen: Link umgebogen, Skript selbst bleibt.
        try link.replace()
        #expect(link.state() == .installed)
        #expect(home.read("skills/tiro/scripts/tiro.py") == "#!/usr/bin/env python3\n")
    }

    @Test func commandLinkUpdatesOtherTiroCopy() throws {
        let home = try FakeHome()
        let link = CommandLinkInstaller(home: home.url, executable: try fakeExecutable(home))
        try home.mkdir(".local/bin")
        let old = "/Applications/Alt/Tiro.app/Contents/MacOS/Tiro"  // existiert nicht (mehr)
        try FileManager.default.createSymbolicLink(atPath: link.linkURL.path, withDestinationPath: old)
        #expect(link.state() == .otherTiro(target: old))
        try link.install()
        #expect(link.state() == .installed)

        // Ordner an der Stelle: nicht ersetzbar.
        try FileManager.default.removeItem(at: link.linkURL)
        try home.mkdir(".local/bin/tiro")
        #expect(throws: CommandLinkInstaller.LinkError.isDirectory) { try link.replace() }
        #expect(home.exists(".local/bin/tiro"))
    }

    @Test func loginShellPathParsing() {
        let out = "Last login\n\u{1B}[1mprompt junk\n__TIRO_PATH__=/opt/homebrew/bin:/Users/t/.local/bin:/usr/bin\n"
        let path = LoginShell.parse(out)
        #expect(path == ["/opt/homebrew/bin", "/Users/t/.local/bin", "/usr/bin"])
        #expect(LoginShell.parse("nothing") == nil)
        let home = URL(fileURLWithPath: "/Users/t")
        let bin = home.appendingPathComponent(".local/bin")
        #expect(LoginShell.contains(path!, directory: bin, home: home))
        #expect(LoginShell.contains(["~/.local/bin/"], directory: bin, home: home))
        #expect(LoginShell.contains(["$HOME/.local/bin"], directory: bin, home: home))
        #expect(!LoginShell.contains(["/usr/bin"], directory: bin, home: home))
        #expect(LoginShell.exportHint(shell: "/opt/homebrew/bin/fish") == "fish_add_path ~/.local/bin")
    }
}
