// swift-tools-version: 6.2
import Foundation
import PackageDescription

// Manifest-level release trimming: when NEXTNOTES_RELEASE_TRIM=1 (set by
// `make release`), exclude the exact checked-in list of zero-stub
// `#if DEBUG || NEXTNOTES_SELFTEST` files so Release builds never parse them.
// All 17 counted `#else`-stub files remain included; Debug, CI, and Xcode GUI are untouched.
private func loadReleaseTrimExcludes() -> [String] {
    guard ProcessInfo.processInfo.environment["NEXTNOTES_RELEASE_TRIM"] == "1" else {
        return []
    }
    let listURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("config/release-trim-excludes.txt")
    guard let raw = try? String(contentsOf: listURL, encoding: .utf8) else {
        fatalError("NEXTNOTES_RELEASE_TRIM=1 set, but missing \(listURL.path)")
    }
    return raw
        .split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && !$0.hasPrefix("#") }
}

let package = Package(
    name: "NextNotes",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "NextNotes", targets: ["NextNotesMain"]),
    ],
    dependencies: [
        .package(path: "Vendor/PhononASR"),
        .package(url: "https://github.com/Desert-Ant-Labs/desert-ant-core.git", revision: "86b9b55fe8c61ec1c27c5b6383f545c6df1d6ceb"),
        // FluidAudio provides Parakeet v3 ASR fallback, speaker diarization, and PocketTTS
        // fallback. Phonon-2 (EN) and Voz (Multi) are the default ASR engines; Phonon31m is
        // the default TTS engine; Apple Speech/AVSpeech remain zero-download fallbacks.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.15.6"),
        .package(url: "https://github.com/gradium-ai/xn-ptts.git", exact: "0.4.0"),
    ],
    targets: [
        // Official llama.cpp XCFramework. MiniCPM5-2B, S1-mini, and embeddings run in-process
        // on Metal GPU with automatic CPU fallback under memory pressure; no local server.
        .binaryTarget(
            name: "LlamaFramework",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b10621/llama-b10621-xcframework.zip",
            checksum: "ea50671b3dfe86136be16448763f94642c53443df96964777b4e1c3d51f06e20"
        ),
        // The dictionary is its own target so it can be tested directly, and because its
        // behaviour is a cross-platform contract: the Windows app reimplements this logic in
        // C#, and both sides run the same vectors in shared/dictionary-test-vectors.json.
        // Layered pure-Swift domain core modules extracted from the monolithic executable
        // so each subsystem builds, evolves, and tests independently.
        .target(
            name: "NextNotesVoiceCore",
            path: "Sources/NextNotesVoiceCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesSafetyCore",
            path: "Sources/NextNotesSafetyCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesAgentCore",
            path: "Sources/NextNotesAgentCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesUXCore",
            path: "Sources/NextNotesUXCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesLicensingCore",
            path: "Sources/NextNotesLicensingCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesCore",
            dependencies: [
                "NextNotesVoiceCore",
                "NextNotesSafetyCore",
                "NextNotesAgentCore",
                "NextNotesUXCore",
                "NextNotesLicensingCore",
            ],
            path: "Sources/NextNotesCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesDictionary",
            path: "Sources/NextNotesDictionary",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesIMessageDB",
            path: "Sources/NextNotesIMessageDB",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesIMessageClassify",
            dependencies: ["NextNotesIMessageDB"],
            path: "Sources/NextNotesIMessageClassify",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesAmbient",
            dependencies: ["NextNotesCore"],
            path: "Sources/NextNotesAmbient",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesContextCore",
            dependencies: ["NextNotesDictionary"],
            path: "Sources/NextNotesContextCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesComputeCore",
            path: "Sources/NextNotesComputeCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesOrbGeometry",
            path: "Sources/NextNotesOrbGeometry",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesGrammar",
            path: "Sources/NextNotesGrammar",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Thin C bridge around sherpa-onnx's keyword-spotter C API. The dylib is
        // downloaded at runtime (same pattern as the wake model); this target only
        // knows the ABI and dlopen.
        .target(
            name: "SherpaOnnxKWS",
            path: "Sources/SherpaOnnxKWS",
            publicHeadersPath: "include"
        ),
        // BSD-licensed Xiph SpeexDSP acoustic echo canceller, vendored from
        // xiph/speexdsp. No Homebrew or runtime network dependency.
        .target(
            name: "SpeexEcho",
            path: "Sources/SpeexEcho",
            exclude: ["LICENSE"],
            sources: ["mdf.c", "fftwrap.c", "kiss_fft.c", "kiss_fftr.c",
                      "preprocess.c", "filterbank.c"],
            publicHeadersPath: "include",
            cSettings: [.headerSearchPath("."), .define("HAVE_CONFIG_H")]
        ),
        .target(
            name: "NextNotes",
            dependencies: [
                .product(name: "PhononCoreML", package: "PhononASR"),
                .product(name: "Voz", package: "desert-ant-core"),
                "NextNotesCore",
                "NextNotesVoiceCore",
                "NextNotesSafetyCore",
                "NextNotesAgentCore",
                "NextNotesUXCore",
                "NextNotesLicensingCore",
                "NextNotesDictionary",
                "NextNotesIMessageDB",
                "NextNotesIMessageClassify",
                "NextNotesAmbient",
                "NextNotesContextCore",
                "NextNotesComputeCore",
                "NextNotesOrbGeometry",
                "NextNotesGrammar",
                "SherpaOnnxKWS",
                "SpeexEcho",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "ptts", package: "xn-ptts"),
                "LlamaFramework",
            ],
            path: "Sources/NextNotes",
            // The upstream licence for the vendored orb geometry and internal protocol notes.
            exclude: [
                "UI/Components/ThinkingOrbs/LICENSE",
                "IMessage/Database/TYPEDSTREAM-NOTES.md",
            ] + loadReleaseTrimExcludes(),
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "NextNotesMain",
            dependencies: ["NextNotes"],
            path: "Sources/NextNotesMain",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "NextNotesCoreTests",
            dependencies: ["NextNotesCore"],
            path: "Tests/NextNotesCoreTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "NextNotesDictionaryTests",
            dependencies: ["NextNotesDictionary"],
            path: "Tests/NextNotesDictionaryTests",
            // Both shared contracts, copied rather than processed: they are read verbatim
            // and diffed against shared/ in CI, so any transformation would make the two
            // sides differ for a reason nobody could see.
            resources: [
                .copy("dictionary-test-vectors.json"),
                .copy("spoken-forms-test-vectors.json"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
