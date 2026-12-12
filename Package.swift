// swift-tools-version: 6.0
// Tiro – Menubar-App: Meeting-Audio erfassen, chunkweise + final transkribieren.
import PackageDescription

let package = Package(
    name: "Tiro",
    platforms: [
        // Sequoia+. bundleIDs/processRestoreEnabled (macOS 26) nur hinter #available, s. SystemTapCapture.
        .macOS("15.0")
    ],
    dependencies: [
        // Auto-Updates (Appcast + EdDSA-signierte Archive), s. README „Updates & Releases“.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0")
    ],
    targets: [
        .executableTarget(
            name: "Tiro",
            dependencies: [.product(name: "Sparkle", package: "Sparkle"), "TiroObjC"],
            path: "Sources/Tiro"
        ),
        // Objective-C-Exceptions von AVAudioEngine abfangen (s. TiroObjC.h).
        .target(name: "TiroObjC", path: "Sources/TiroObjC"),
        // Reine Logik (Antworten parsen, Teile planen/zusammenführen): `swift test`.
        .testTarget(name: "TiroTests", dependencies: ["Tiro"], path: "Tests/TiroTests")
    ],
    // v5-Modus: kein Strict-Concurrency-Enforcement (Audio-Callback-Threads)
    swiftLanguageModes: [.v5]
)
