// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "FluentSpeech",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "FluentSpeechCore", targets: ["FluentSpeechCore"]),
        .executable(name: "FluentSpeechApp", targets: ["FluentSpeechApp"]),
        .executable(name: "ASRABHarness", targets: ["ASRABHarness"]),
        .executable(name: "WhisperSmokeTest", targets: ["WhisperSmokeTest"]),
        .executable(name: "ASRABGenerate", targets: ["ASRABGenerate"]),
    ],
    // Sparkle 2 auto-update is added with ONE line when you're ready (see Distribution/SPARKLE.md):
    //   dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0")]
    // and `.product(name: "Sparkle", package: "Sparkle")` on the FluentSpeechApp target. The wiring in
    // UpdaterController.swift is `#if canImport(Sparkle)` so it compiles today and activates the moment
    // the dep resolves. Kept out by default so the package builds offline (the Sparkle repo is large).
    targets: [
        .target(
            name: "FluentSpeechCore",
            dependencies: ["CWhisper"],
            path: "Sources/FluentSpeechCore",
            resources: [
                .copy("Lexicon/Resources/polarity_handcurated.json"),
            ],
            // GGML_METAL on → libwhisper.a references Metal/Accelerate symbols; resolved at app link.
            // libwhisper.a is C++ → must link libc++ at final executable link.
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedLibrary("c++"),
                .linkedFramework("Metal"),
                .linkedFramework("Accelerate"),
            ]
        ),
        .executableTarget(
            name: "FluentSpeechApp",
            dependencies: ["FluentSpeechCore"],
            path: "Sources/FluentSpeechApp"
        ),
        .executableTarget(
            name: "ASRABHarness",
            dependencies: ["FluentSpeechCore"],
            path: "Sources/ASRABHarness"
        ),
        // End-to-end whisper.cpp verification: WAV → CWhisperBackend.transcribe → text. Run manually
        // (depends on the 465 MB model being present; not an automated unit test).
        .executableTarget(
            name: "WhisperSmokeTest",
            dependencies: ["FluentSpeechCore"],
            path: "Sources/WhisperSmokeTest"
        ),
        // Drive the real whisper engine as the ASR under test for the A/B gate: TTS-synthesize a set of
        // clips, transcribe, score filler recall/precision per accent, write manifest+predictions.
        .executableTarget(
            name: "ASRABGenerate",
            dependencies: ["FluentSpeechCore"],
            path: "Sources/ASRABGenerate"
        ),
        .testTarget(
            name: "FluentSpeechCoreTests",
            dependencies: ["FluentSpeechCore"],
            path: "Tests/FluentSpeechCoreTests"
        ),

        // ── whisper.cpp bridge ───────────────────────────────────────────────────────────────
        // Static XCFramework (whisper.cpp v1.7.4, arm64, GGML_METAL on) produced by
        // scripts/build-whisper-xcframework.sh. Embedded module.modulemap exposes module `CWhisper`,
        // so `import CWhisper` / `canImport(CWhisper)` resolve and CWhisperBackend compiles live.
        .binaryTarget(name: "CWhisper", path: "Vendor/whisper.xcframework"),
    ]
)
