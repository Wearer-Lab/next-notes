// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NextNotes",
    platforms: [.macOS(.v26)],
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
        // Core pure-Swift architecture contracts, diffing engines, and benchmark policies
        // extracted from the monolithic executable for fast modular compilation and testing.
        .target(
            name: "NextNotesCore",
            path: "Sources/NextNotesCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "NextNotesDictionary",
            path: "Sources/NextNotesDictionary",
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
        .executableTarget(
            name: "NextNotes",
            dependencies: [
                .product(name: "PhononCoreML", package: "PhononASR"),
                .product(name: "Voz", package: "desert-ant-core"),
                "NextNotesCore",
                "NextNotesDictionary",
                "SherpaOnnxKWS",
                "SpeexEcho",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "ptts", package: "xn-ptts"),
                "LlamaFramework",
            ],
            path: "Sources/NextNotes",
            // The upstream licence for the vendored orb geometry. It lives beside the code
            // it covers rather than in a licences folder nobody opens, which means SwiftPM
            // finds a file in a source directory that it has no rule for.
            exclude: ["UI/Components/ThinkingOrbs/LICENSE"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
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
