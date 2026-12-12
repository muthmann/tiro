import Foundation
import Testing
@testable import Tiro

/// Anbieter „Auf diesem Mac“: Releases, Prüfsummen, Modellliste, Fortschritt, Installation
/// (nur in temporären Ordnern) und Lebenszyklus mit einer Fake-Engine.
@Suite struct LocalEngineTests {
    // MARK: Fixtures

    /// Gekürzte Antwort von `GET /repos/<repo>/releases`: neueste ist eine Linux-CUDA-
    /// Vorabversion ohne macOS-Paket, ein Entwurf mit macOS-Paket, dann Vorabversion und Release.
    static let releasesJSON = """
    [
      {"tag_name": "v0.5.0-cuda", "draft": false, "prerelease": true, "published_at": "2026-12-10T10:00:00Z",
       "assets": [{"name": "nemo-speech-0.5.0-cuda-linux-x86_64.tar.gz", "size": 1, "browser_download_url": "https://example.com/cuda.tar.gz"}]},
      {"tag_name": "v0.6.0", "draft": true, "prerelease": false, "published_at": null,
       "assets": [{"name": "nemo-speech-0.6.0-macos-arm64.tar.gz", "size": 1, "browser_download_url": "https://example.com/draft.tar.gz"}]},
      {"tag_name": "v0.4.0-rc1", "draft": false, "prerelease": true, "published_at": "2026-12-09T10:00:00Z",
       "assets": [
         {"name": "nemo-speech-0.4.0-rc1-macos-arm64.tar.gz.sha256", "size": 103, "browser_download_url": "https://example.com/rc1.tar.gz.sha256"},
         {"name": "nemo-speech-0.4.0-rc1-macos-arm64.tar.gz", "size": 2468811, "browser_download_url": "https://example.com/rc1.tar.gz"},
         {"name": "nemo-speech-0.4.0-rc1-linux-x86_64.tar.gz", "size": 5, "browser_download_url": "https://example.com/linux.tar.gz"}]},
      {"tag_name": "v0.3.0", "draft": false, "prerelease": false, "published_at": "2026-11-01T10:00:00Z",
       "assets": [
         {"name": "nemo-speech-0.3.0-macos-arm64.tar.gz", "size": 2000000, "browser_download_url": "https://example.com/030.tar.gz"},
         {"name": "nemo-speech-0.3.0-macos-arm64.tar.gz.sha256", "size": 103, "browser_download_url": "https://example.com/030.tar.gz.sha256"}]}
    ]
    """

    /// Auszug aus `nemo-speech model list --json` (0.3.0, mit Feldern, die Tiro nicht braucht).
    static let modelListJSON = """
    {
      "defaults": {"asr": "nvidia/nemotron-3.5-asr-streaming-0.6b", "speaker": "nvidia/speakerverification_en_titanet_large"},
      "model_dir": "/Users/me/Library/Caches/NeMoSpeech/models",
      "models": [
        {"aliases": ["nemotron-asr"], "default": true, "default_for": ["asr"], "description": "Nemotron 3.5 ASR",
         "downloaded": true, "license": "OpenMDW 1.1", "name": "nemotron-3.5",
         "path": "/Users/me/Library/Caches/NeMoSpeech/models/nemotron.gguf", "role": "asr", "roles": ["asr"],
         "size_bytes": 741548352, "source": "https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b"},
        {"default": false, "description": "Parakeet TDT v3", "downloaded": false, "name": "parakeet-tdt", "path": null,
         "role": "asr", "size_bytes": 713975456},
        {"default": true, "downloaded": true, "name": "nemotron-3-diarization", "path": "/m/diar.gguf",
         "role": "diarization", "size_bytes": 107012128},
        {"default": true, "downloaded": false, "name": "titanet-large", "path": null, "role": "speaker",
         "size_bytes": 88457024, "notice": "TitaNet-Large by NVIDIA"},
        {"default": true, "downloaded": true, "name": "magpie", "path": "/m/magpie.gguf", "role": "tts", "size_bytes": 678563296}
      ]
    }
    """

    /// Echte Zeilen von `nemo-speech model pull titanet-large --progress-json`.
    static let pullLines = [
        #"{"downloaded_bytes":0,"event":"progress","name":"titanet-large","total_bytes":88457024}"#,
        #"{"downloaded_bytes":9998336,"event":"progress","name":"titanet-large","total_bytes":88457024}"#,
        #"{"cached":false,"event":"done","name":"titanet-large","path":"/tmp/models/titanet-large.f32.gguf"}"#,
        #"{"event":"error","message":"HTTP 404 for https://example.com/x"}"#,
        "not json",
    ]

    // MARK: Releases

    @Test func newestReleaseWithMacAsset() throws {
        let releases = try EngineReleases.parse(data: Data(Self.releasesJSON.utf8))
        #expect(releases.map(\.version) == ["0.4.0-rc1", "0.3.0"])
        let newest = try #require(releases.first)
        #expect(newest.prerelease)
        #expect(newest.tag == "v0.4.0-rc1")
        #expect(newest.assetName == "nemo-speech-0.4.0-rc1-macos-arm64.tar.gz")
        #expect(newest.assetURL.absoluteString == "https://example.com/rc1.tar.gz")
        #expect(newest.checksumURL?.absoluteString == "https://example.com/rc1.tar.gz.sha256")
        #expect(newest.assetSize == 2468811)
        #expect(try EngineReleases.parse(data: Data("[]".utf8)).isEmpty)
        #expect(throws: EngineError.self) { try EngineReleases.parse(data: Data("{\"message\":\"x\"}".utf8)) }
    }

    @Test func releaseResponses() throws {
        let url = URL(string: "https://api.github.com/repos/a/b/releases")!
        func response(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        }
        let ok = try EngineReleases.latest(from: Data(Self.releasesJSON.utf8), response: response(200), repo: "a/b")
        #expect(ok.version == "0.4.0-rc1")
        #expect(throws: EngineError.rateLimited(resetAt: Date(timeIntervalSince1970: 1_800_000_000))) {
            try EngineReleases.latest(from: Data(), response: response(403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1800000000"]), repo: "a/b")
        }
        #expect(throws: EngineError.rateLimited(resetAt: nil)) {
            try EngineReleases.latest(from: Data(), response: response(429), repo: "a/b")
        }
        #expect(throws: EngineError.releaseRequest("HTTP 403")) {
            try EngineReleases.latest(from: Data(), response: response(403, ["X-RateLimit-Remaining": "12"]), repo: "a/b")
        }
        #expect(throws: EngineError.noMacRelease(repo: "a/b")) {
            try EngineReleases.latest(from: Data(), response: response(404), repo: "a/b")
        }
        #expect(throws: EngineError.noMacRelease(repo: "a/b")) {
            try EngineReleases.latest(from: Data("[]".utf8), response: response(200), repo: "a/b")
        }
        // Fehlermeldung nennt die Uhrzeit des Resets.
        #expect(EngineError.rateLimited(resetAt: Date()).localizedDescription.contains("GitHub"))
    }

    @Test func repoValidation() {
        #expect(EngineReleases.isValidRepo("muthmann/NeMo-Speech.cpp"))
        #expect(!EngineReleases.isValidRepo("muthmann"))
        #expect(!EngineReleases.isValidRepo("a/b/c"))
        #expect(!EngineReleases.isValidRepo("../x"))
        #expect(!EngineReleases.isValidRepo("a b/c"))
    }

    @Test func versions() {
        #expect(EngineReleases.version(fromAsset: "nemo-speech-0.3.0-macos-arm64.tar.gz") == "0.3.0")
        #expect(EngineReleases.version(fromAsset: "nemo-speech-0.4.0-rc1-macos-arm64.tar.gz") == "0.4.0-rc1")
        #expect(EngineReleases.version(fromAsset: "nemo-speech-0.3.0-macos-arm64.tar.gz.sha256") == nil)
        #expect(EngineReleases.version(fromAsset: "nemo-speech-0.3.0-linux-x86_64.tar.gz") == nil)
        #expect(EngineVersion.compare("0.4.0", "0.3.9") == .orderedDescending)
        #expect(EngineVersion.compare("v0.4.0", "0.4.0") == .orderedSame)
        #expect(EngineVersion.compare("0.4.0-rc1", "0.4.0") == .orderedAscending)
        #expect(EngineVersion.compare("0.4.0-rc10", "0.4.0-rc9") == .orderedDescending)
        #expect(EngineVersion.compare("0.10.0", "0.9.1") == .orderedDescending)
        #expect(EngineVersion.compare("1.0", "1.0.0") == .orderedSame)
        #expect(EngineVersion.compare("0.3.0-titanet2", "0.3.0") == .orderedAscending)
        #expect(EngineVersion.parse(versionOutput: "nemo-speech 0.3.0\n") == "0.3.0")
        #expect(EngineVersion.parse(versionOutput: "nemo-speech v0.4.0-rc1 (abc123)") == "0.4.0-rc1")
        #expect(EngineVersion.parse(versionOutput: "0.3.0") == "0.3.0")
        #expect(EngineVersion.parse(versionOutput: "unknown") == nil)
    }

    // MARK: Prüfsumme

    @Test func checksumFiles() throws {
        let hex = "e6cda65322a281ffca53a98971d5e3d41db66c21cd7042493034b534c5fdc1ff"
        let file = "nemo-speech-0.3.0-macos-arm64.tar.gz"
        #expect(Checksum.parse("\(hex)  \(file)\n", file: file) == hex)
        #expect(Checksum.parse("\(hex.uppercased()) *\(file)", file: file) == hex)
        #expect(Checksum.parse(hex) == hex)
        #expect(Checksum.parse("\(hex)  other.tar.gz", file: file) == nil)
        #expect(Checksum.parse("abc  \(file)", file: file) == nil)
        #expect(Checksum.parse("0000000000000000000000000000000000000000000000000000000000000000  other.tar.gz\n\(hex)  ./\(file)", file: file) == hex)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-sha-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data("abc".utf8).write(to: tmp)
        #expect(try Checksum.sha256(of: tmp) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    // MARK: Modelle

    @Test func modelList() throws {
        let list = try EngineModelList.parse(Data(Self.modelListJSON.utf8))
        #expect(list.modelDir == "/Users/me/Library/Caches/NeMoSpeech/models")
        #expect(list.models.count == 5)
        #expect(list.relevant.map(\.name) == ["nemotron-3.5", "parakeet-tdt", "nemotron-3-diarization", "titanet-large"])
        #expect(list.defaultModel(for: .asr)?.name == "nemotron-3.5")
        #expect(list.defaultModel(for: .diarization)?.name == "nemotron-3-diarization")
        #expect(list.defaultModel(for: .speaker)?.name == "titanet-large")
        let asr = try #require(list.model(named: "nemotron-3.5"))
        #expect(asr.downloaded && asr.isDefault && asr.sizeBytes == 741548352 && asr.task == .asr)
        #expect(asr.license == "OpenMDW 1.1")
        #expect(list.model(named: "parakeet-tdt")?.path == nil)
        // Nur heruntergeladene Modelle für Tiros Aufgaben (ohne TTS).
        #expect(list.downloadedBytes == 741548352 + 107012128)
        #expect(throws: EngineError.self) { try EngineModelList.parse(Data("{\"models\": 3}".utf8)) }
    }

    @Test func pullProgressLines() {
        let events = Self.pullLines.map(EnginePullEvent.parse(line:))
        #expect(events[0] == .progress(name: "titanet-large", downloaded: 0, total: 88457024))
        #expect(events[1] == .progress(name: "titanet-large", downloaded: 9998336, total: 88457024))
        #expect(events[2] == .done(name: "titanet-large", path: "/tmp/models/titanet-large.f32.gguf"))
        #expect(events[3] == .error("HTTP 404 for https://example.com/x"))
        #expect(events[4] == nil)
        #expect(EnginePullEvent.parse(line: #"{"event":"progress","name":"x","downloaded_bytes":5}"#)
                == .progress(name: "x", downloaded: 5, total: nil))
    }

    @Test func serveArguments() {
        let config = LocalEngine.Config(binary: URL(fileURLWithPath: "/x/bin/nemo-speech"), modelDir: URL(fileURLWithPath: "/m"),
                                        asrModel: "nemotron-3.5", diarizationModel: "/d.gguf", speakerModel: "titanet-large")
        #expect(config.arguments(port: 4711, apiKey: "k") == [
            "serve", "--host", "127.0.0.1", "--port", "4711", "--no-ui",
            "--asr-model", "nemotron-3.5", "--diar-model", "/d.gguf", "--spk-model", "titanet-large", "--api-key", "k"])
        #expect(config.environment["NEMO_SPEECH_MODEL_DIR"] == "/m")
        var noSpeaker = config
        noSpeaker.speakerModel = nil
        noSpeaker.modelDir = nil
        #expect(!noSpeaker.arguments(port: 1).contains("--spk-model"))
        #expect(noSpeaker.environment["NEMO_SPEECH_MODEL_DIR"] == nil)
    }

    /// Eigene GGUF-Datei als Sprechermodell: eigene Familie, auch mit „titanet“ im Namen.
    @Test func speakerModelTags() {
        let custom = SpeakerEmbeddingModel.customTag(path: "/Users/me/models/titanet-finetuned.gguf")
        #expect(custom == "file:titanet-finetuned.gguf")
        #expect(SpeakerEmbeddingModel.family("titanet-large") == "titanet")
        #expect(SpeakerEmbeddingModel.compatible("titanet-large", nil))
        #expect(SpeakerEmbeddingModel.compatible("titanet-large", "speakerverification_en_titanet_large"))
        #expect(!SpeakerEmbeddingModel.compatible(custom, "titanet-large"))
        #expect(!SpeakerEmbeddingModel.compatible(custom, nil))
        #expect(SpeakerEmbeddingModel.compatible(custom, "file:titanet-finetuned.gguf"))
        #expect(!SpeakerEmbeddingModel.compatible(custom, "file:other.gguf"))
    }

    @Test func localCapabilities() {
        let caps = ProviderCapabilities.local(speakerModel: true, limits: nil)
        #expect(caps.diarization && caps.wordTimestamps && caps.speakerEmbeddings && !caps.sendsAudioToCloud)
        #expect(caps.effectiveMaxSeconds == 3600)
        #expect(ProviderCapabilities.local(speakerModel: false, limits: ServerLimits(maxAudioSeconds: 1800)).effectiveMaxSeconds == 1800)
        #expect(!TranscriptionProvider.local.sendsAudioToCloud)
        #expect(TranscriptionProvider.local.usesNeMoServer)
    }

    // MARK: Installation (Temp-Ordner)

    final class TempDir {
        let url: URL
        init() throws {
            url = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-engine-test-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(at: url) }
        func path(_ rel: String) -> URL { url.appendingPathComponent(rel) }
    }

    static func writeScript(_ url: URL, _ text: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// Synthetisches Paket wie ein Release (`nemo-speech-<v>-macos-arm64/bin/nemo-speech`).
    static func makeTarball(version: String, in dir: TempDir, versionExit: Int = 0) async throws -> (url: URL, sha: String) {
        let name = "nemo-speech-\(version)-macos-arm64"
        let src = dir.path("src-\(version)")
        try writeScript(src.appendingPathComponent("\(name)/bin/nemo-speech"),
                        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo \"nemo-speech \(version)\"; exit \(versionExit); fi\nexit 0\n")
        try "license".write(to: src.appendingPathComponent("\(name)/LICENSE"), atomically: true, encoding: .utf8)
        let tarball = dir.path("\(name).tar.gz")
        let out = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/tar"), ["-czf", tarball.path, "-C", src.path, name])
        #expect(out.status == 0)
        return (tarball, try Checksum.sha256(of: tarball))
    }

    @Test func installUpdateRemove() async throws {
        let tmp = try TempDir()
        let root = tmp.path("NeMoSpeech")
        let installer = EngineInstaller(root: root)
        #expect(installer.installed() == nil)

        // Echtes Paket, falls angegeben (sonst synthetisch).
        let real = ProcessInfo.processInfo.environment["TIRO_E2E_ENGINE_TARBALL"].map { URL(fileURLWithPath: $0) }
        let first: (url: URL, sha: String, version: String)
        if let real, let v = EngineReleases.version(fromAsset: real.lastPathComponent) {
            first = (real, try Checksum.sha256(of: real), v)
        } else {
            let t = try await Self.makeTarball(version: "0.3.0", in: tmp)
            first = (t.url, t.sha, "0.3.0")
        }
        let installed = try await installer.install(archive: first.url, version: first.version, expectedSHA256: first.sha)
        #expect(installed.managedByTiro)
        #expect(installer.installed()?.version == first.version)
        #expect(installer.installed()?.managedByTiro == true)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: installer.currentLink.path) == first.version)
        #expect(FileManager.default.isExecutableFile(atPath: installer.currentBinary.path))
        #expect(EngineInstaller.marker(in: root.appendingPathComponent(first.version))?.version == first.version)
        let reported = try await EngineCLI(binary: installer.currentBinary, modelDir: nil).version()
        #expect(reported == first.version)

        // Falsche Prüfsumme: nichts ändert sich.
        let next = try await Self.makeTarball(version: "0.4.0", in: tmp)
        await #expect(throws: EngineError.checksumMismatch) {
            try await installer.install(archive: next.url, version: "0.4.0", expectedSHA256: String(repeating: "0", count: 64))
        }
        #expect(installer.installed()?.version == first.version)

        // Update: neue Version aktiv, alte Tiro-Version weg, fremder Ordner bleibt.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("my-build"), withIntermediateDirectories: true)
        try await installer.install(archive: next.url, version: "0.4.0", expectedSHA256: next.sha)
        #expect(installer.installed()?.version == "0.4.0")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(first.version).path))
        #expect(installer.managedVersionDirs().map(\.lastPathComponent) == ["0.4.0"])

        // Paket, dessen Programm nicht läuft: wird nicht aktiv.
        let broken = try await Self.makeTarball(version: "0.5.0", in: tmp, versionExit: 3)
        await #expect(throws: EngineError.self) {
            try await installer.install(archive: broken.url, version: "0.5.0", expectedSHA256: broken.sha)
        }
        #expect(installer.installed()?.version == "0.4.0")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("0.5.0").path))

        // Entfernen: nur Tiros Versionen + Link; fremder Ordner bleibt, damit auch der Pipeline-Ordner.
        try installer.remove()
        #expect(installer.installed() == nil)
        #expect(installer.managedVersionDirs().isEmpty)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("my-build").path))
        try FileManager.default.removeItem(at: root.appendingPathComponent("my-build"))
        try await installer.install(archive: next.url, version: "0.4.0", expectedSHA256: next.sha)
        try installer.remove()
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    /// `current` zeigt auf eine selbst installierte Version (ohne Markierung): Tiro fasst nichts an.
    @Test func foreignInstallationIsLeftAlone() async throws {
        let tmp = try TempDir()
        let root = tmp.path("NeMoSpeech")
        try Self.writeScript(root.appendingPathComponent("dev/bin/nemo-speech"), "#!/bin/sh\necho nemo-speech 9.9.9\n")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("current").path, withDestinationPath: "dev")
        let installer = EngineInstaller(root: root)
        let current = try #require(installer.installed())
        #expect(!current.managedByTiro)
        #expect(current.binary.path.hasSuffix("dev/bin/nemo-speech"))
        let pkg = try await Self.makeTarball(version: "0.4.0", in: tmp)
        await #expect(throws: EngineError.self) {
            try await installer.install(archive: pkg.url, version: "0.4.0", expectedSHA256: pkg.sha)
        }
        #expect(throws: EngineError.self) { try installer.remove() }
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("dev/bin/nemo-speech").path))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent("current").path) == "dev")
    }

    // MARK: Kommandozeile (Fake-Programm)

    static let fakeCLI = """
    #!/bin/sh
    case "$1 $2" in
      "--version ") echo "nemo-speech 0.3.0"; exit 0;;
      "model list") cat <<'JSON'
    {"model_dir": "$DIR", "models": [{"name": "nemotron-3.5", "role": "asr", "downloaded": true, "default": true, "size_bytes": 10, "path": "/m/a.gguf"}]}
    JSON
        exit 0;;
      "model pull")
        if [ "$3" = broken ]; then echo '{"event":"error","message":"no such model"}'; exit 2; fi
        echo '{"event":"progress","name":"'$3'","downloaded_bytes":0,"total_bytes":100}'
        echo '{"event":"progress","name":"'$3'","downloaded_bytes":50,"total_bytes":100}'
        echo '{"event":"progress","name":"'$3'","downloaded_bytes":100,"total_bytes":100}'
        echo '{"event":"done","name":"'$3'","path":"'"$NEMO_SPEECH_MODEL_DIR"'/'$3'.gguf"}'
        exit 0;;
      "model rm") echo "removed $3" >&2; [ "$3" = missing ] && exit 1; exit 0;;
    esac
    echo "unknown: $*" >&2; exit 64
    """

    final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [EnginePullEvent] = []
        func append(_ e: EnginePullEvent) { lock.withLock { items.append(e) } }
        var all: [EnginePullEvent] { lock.withLock { items } }
    }

    @Test func cliCommands() async throws {
        let tmp = try TempDir()
        let bin = tmp.path("bin/nemo-speech")
        try Self.writeScript(bin, Self.fakeCLI)
        let cli = EngineCLI(binary: bin, modelDir: tmp.path("models"))
        #expect(try await cli.version() == "0.3.0")
        let list = try await cli.listModels()
        #expect(list.models.first?.name == "nemotron-3.5")
        let events = EventLog()
        let path = try await cli.pull("titanet-large") { events.append($0) }
        #expect(path == tmp.path("models").path + "/titanet-large.gguf")
        #expect(events.all.count == 4)
        #expect(events.all.last == .done(name: "titanet-large", path: path))
        await #expect(throws: EngineError.modelPullFailed(name: "broken", message: "no such model")) {
            try await cli.pull("broken") { _ in }
        }
        try await cli.removeModel("titanet-large")
        await #expect(throws: EngineError.self) { try await cli.removeModel("missing") }
    }

    // MARK: Lebenszyklus (Fake-Engine)

    /// `serve` als kleiner Python-HTTP-Server (`/health` → 200, prüft den Bearer-Schlüssel);
    /// mit `CRASH=1` beendet er sich sofort mit Status 3.
    static let fakeServe = """
    #!/bin/sh
    if [ "$1" = --version ]; then echo "nemo-speech 0.3.0"; exit 0; fi
    [ -n "$FAKE_CRASH" ] && { echo "error: model file is corrupt" >&2; exit 3; }
    exec /usr/bin/python3 -I -c '
    import sys, http.server
    args = sys.argv[1:]
    port = int(args[args.index("--port") + 1]); key = args[args.index("--api-key") + 1]
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            ok = self.headers.get("Authorization") == "Bearer " + key
            self.send_response(200 if ok else 401); self.end_headers()
            self.wfile.write(b"{\\"status\\":\\"ok\\"}" if ok else b"{}")
        def log_message(self, *a): pass
    print("fake serve on", port, flush=True)
    http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
    ' "$@"
    """

    @MainActor
    @Test func engineLifecycle() async throws {
        let tmp = try TempDir()
        let bin = tmp.path("bin/nemo-speech")
        try Self.writeScript(bin, Self.fakeServe)
        let engine = LocalEngine(logURL: tmp.path("engine.log"), pidURL: tmp.path("engine.pid"))
        engine.idleTimeout = 0.5
        engine.gracePeriod = 1
        let config = LocalEngine.Config(binary: bin, modelDir: nil, asrModel: "a", diarizationModel: "d", speakerModel: nil)

        let url = try await engine.acquire(config)
        #expect(url.hasPrefix("http://127.0.0.1:"))
        #expect(engine.isRunning && engine.inUse)
        #expect(FileManager.default.fileExists(atPath: tmp.path("engine.pid").path))
        // Zweiter Benutzer bekommt dieselbe Instanz.
        #expect(try await engine.acquire(config) == url)
        engine.release()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(engine.isRunning)          // noch ein Benutzer
        engine.release()
        for _ in 0..<40 where engine.state != .stopped { try await Task.sleep(nanoseconds: 100_000_000) }
        #expect(engine.state == .stopped)   // Leerlauf-Stopp
        #expect(!engine.isRunning)
        #expect(!FileManager.default.fileExists(atPath: tmp.path("engine.pid").path))
        let log = try String(contentsOf: tmp.path("engine.log"), encoding: .utf8)
        #expect(log.contains("fake serve on"))
        #expect(log.contains("--api-key ***") && !log.contains(engine.apiKey))

        // Neustart mit anderer Konfiguration, dann Beenden wie beim App-Ende.
        _ = try await engine.acquire(config)
        var other = config
        other.asrModel = "b"
        engine.release()
        let url2 = try await engine.acquire(other)
        #expect(engine.config == other)
        #expect(await LocalEngine.probe(url2, apiKey: engine.apiKey))
        engine.stopNow()
        #expect(engine.state == .stopped && !engine.isRunning)
    }

    @MainActor
    @Test func engineCrashOnStart() async throws {
        let tmp = try TempDir()
        let bin = tmp.path("bin/nemo-speech")
        try Self.writeScript(bin, "#!/bin/sh\necho 'error: model file is corrupt' >&2\nexit 3\n")
        let engine = LocalEngine(logURL: tmp.path("engine.log"), pidURL: nil)
        let config = LocalEngine.Config(binary: bin, modelDir: nil, asrModel: "a", diarizationModel: "d", speakerModel: nil)
        do {
            _ = try await engine.acquire(config)
            Issue.record("Start hätte fehlschlagen müssen")
        } catch let EngineError.exited(code, detail) {
            #expect(code == 3)
            #expect(detail.contains("model file is corrupt"))
        }
        guard case let .failed(message) = engine.state else {
            Issue.record("Zustand \(engine.state)")
            return
        }
        #expect(message.contains("3"))
        #expect(!engine.inUse)
        engine.clearFailure()
        #expect(engine.state == .stopped)
        await #expect(throws: EngineError.notInstalled) {
            _ = try await engine.acquire(LocalEngine.Config(binary: tmp.path("nope"), modelDir: nil, asrModel: "a",
                                                            diarizationModel: "d", speakerModel: nil))
        }
    }

    @Test func logTrimming() throws {
        let tmp = try TempDir()
        let log = tmp.path("engine.log")
        let line = String(repeating: "x", count: 99) + "\n"
        try Data(String(repeating: line, count: 2000).utf8).write(to: log)   // 200 KB
        LocalEngine.trimLog(log, maxBytes: 100_000, keepBytes: 10_000)
        let size = try #require(try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? NSNumber).intValue
        #expect(size <= 10_100)
        let text = try String(contentsOf: log, encoding: .utf8)
        #expect(text.hasPrefix("…(gekürzt)\n"))
        #expect(text.components(separatedBy: "\n").dropFirst().dropLast().allSatisfy { $0.count == 99 })
        LocalEngine.trimLog(log, maxBytes: 100_000)   // klein genug: unverändert
        #expect(try String(contentsOf: log, encoding: .utf8) == text)
        try "a\n==== start\n\nerror: one\nerror: two\n".write(to: log, atomically: true, encoding: .utf8)
        #expect(LocalEngine.logTail(log, lines: 2) == "error: one · error: two")
    }
}

// MARK: - End-to-End (nur mit Umgebungsvariablen)

/// Echte Engine, echte Modelle (nur lesend), echte Aufnahme:
/// `TIRO_E2E_ENGINE_BIN=…/bin/nemo-speech TIRO_E2E_ENGINE_MODELS=<Modellordner> TIRO_E2E_WAV=<wav>
///  swift test --filter LocalEngineEndToEnd`
/// Installation gegen einen Fake-Release-Server: `TIRO_E2E_RELEASES_API=http://127.0.0.1:<port>`
/// (+ `TIRO_E2E_RELEASE_REPO=owner/name`).
@Suite struct LocalEngineEndToEndTests {
    static let env = ProcessInfo.processInfo.environment

    @MainActor
    @Test(.enabled(if: env["TIRO_E2E_ENGINE_BIN"] != nil && env["TIRO_E2E_WAV"] != nil))
    func transcribeWithLocalEngine() async throws {
        let bin = URL(fileURLWithPath: Self.env["TIRO_E2E_ENGINE_BIN"]!)
        let modelDir = Self.env["TIRO_E2E_ENGINE_MODELS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let wav = URL(fileURLWithPath: Self.env["TIRO_E2E_WAV"]!)
        let cli = EngineCLI(binary: bin, modelDir: modelDir)
        let list = try await cli.listModels()
        // Nur heruntergeladene Modelle – der Test lädt nichts.
        let asr = try #require(list.models(for: .asr).first { $0.downloaded })
        let diar = try #require(list.models(for: .diarization).first { $0.downloaded })
        let spk = list.models(for: .speaker).first { $0.downloaded }
        print("E2E lokal: \(try await cli.version()), Modelle \(asr.name), \(diar.name), \(spk?.name ?? "–") in \(list.modelDir)")

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-local-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let engine = LocalEngine(logURL: tmp.appendingPathComponent("engine.log"), pidURL: tmp.appendingPathComponent("engine.pid"))
        engine.idleTimeout = 3
        let config = LocalEngine.Config(binary: bin, modelDir: modelDir, asrModel: asr.name,
                                        diarizationModel: diar.name, speakerModel: spk?.name)
        let started = Date()
        let base = try await engine.acquire(config)
        print("E2E lokal: Engine bereit nach \(String(format: "%.1f", Date().timeIntervalSince(started))) s: \(base)")
        let client = TranscriptionClient()
        let models = await client.models(serverURL: base, apiKey: engine.apiKey)
        print("E2E lokal: /v1/models \(models?.capabilities ?? [:]), Grenzen \(String(describing: models?.limits))")
        #expect(models?.capabilities["diarization"] != nil)
        #expect(models?.limits?.maxAudioSeconds != nil)
        let backend = ServerBackend(client: client, serverURL: base, apiKey: engine.apiKey,
                                    speakerEmbeddings: spk != nil, embeddingModel: spk?.name, provider: .local)
        let transcriber = LongAudioTranscriber(
            backend: backend,
            knownLimit: ProviderCapabilities.server(models: models?.capabilities, limits: models?.limits).effectiveMaxSeconds,
            levelsURL: nil)
        let t0 = Date()
        let result = try await transcriber.transcribe(wav: wav)
        let speakers = Set(result.words.map(\.speaker)).sorted()
        print("E2E lokal: \(Int(Date().timeIntervalSince(t0))) s, \(result.words.count) Wörter, Sprecher \(speakers), Embeddings \(result.speakerEmbeddings.keys.sorted()), Sprache \(result.language ?? "?")")
        print("E2E lokal: „\(result.text.prefix(200))…“")
        #expect(!result.words.isEmpty)
        if spk != nil { #expect(!result.speakerEmbeddings.isEmpty) }
        engine.release()
        #expect(engine.isRunning)
        for _ in 0..<100 where engine.state != .stopped { try await Task.sleep(nanoseconds: 100_000_000) }
        #expect(engine.state == .stopped)
        #expect(!engine.isRunning)
        print("E2E lokal: Leerlauf-Stopp nach \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
    }

    @Test(.enabled(if: env["TIRO_E2E_RELEASES_API"] != nil))
    func installFromReleaseServer() async throws {
        let api = URL(string: Self.env["TIRO_E2E_RELEASES_API"]!)!
        let repo = Self.env["TIRO_E2E_RELEASE_REPO"] ?? EngineReleases.defaultRepo
        let release = try await EngineReleases.fetchLatest(repo: repo, apiBase: api)
        print("E2E Installation: \(release.tag) (\(release.assetName), \(release.assetSize) Bytes, Vorab \(release.prerelease))")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tiro-install-e2e-\(UUID().uuidString)/NeMoSpeech")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let installer = EngineInstaller(root: root)
        final class Last: @unchecked Sendable { var bytes: Int64 = 0 }
        let last = Last()
        let installed = try await installer.install(release: release, progress: { done, _ in last.bytes = done })
        #expect(last.bytes == release.assetSize)
        #expect(installed.version == release.version)
        let version = try await EngineCLI(binary: installer.currentBinary, modelDir: nil).version()
        print("E2E Installation: \(installer.currentBinary.path) meldet \(version)")
        #expect(EngineVersion.compare(version, release.version) == .orderedSame)
        try installer.remove()
        #expect(!FileManager.default.fileExists(atPath: root.path))
        await #expect(throws: EngineError.noMacRelease(repo: "nobody/none")) {
            try await EngineReleases.fetchLatest(repo: "nobody/none", apiBase: api)
        }
    }
}
