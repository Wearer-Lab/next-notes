import Foundation
import PhononTTS

/// Pinned public artifacts; downloads use the app's existing size/hash/disk checks.
enum NativeVoiceAssets {
    static let phononArchive = ModelSpec(
        displayName: "Phonon", fileName: "phonon-31m-en-coreml-v0.4.0.zip",
        url: URL(string: "https://github.com/gradium-ai/xn-ptts/releases/download/v0.4.0/phonon-31m-en-coreml.zip")!,
        expectedBytes: 137096081,
        expectedSHA256: "10f3a99fd39256db44f826267ef21d78cca959b16c0554926344c09fde27b436")

    // Only the headless benchmark can substitute an owned temporary model root.
    @MainActor static var benchmarkRoot: URL?
    @MainActor static var root: URL { benchmarkRoot ?? ModelSpec.directory }
    // The headless runner owns and removes one model, and independently monitors
    // actual free disk. Ordinary downloads retain the existing 4 GiB reserve.
    @MainActor static var downloadReserve: Int64 {
        benchmarkRoot != nil && AppRuntimeEnvironment.requestedSelfTestFlag == "--selftest-tts-benchmark"
            ? 2 * 1_024 * 1_024 * 1_024 : ModelDownloader.minimumFreeBytesAfterDownload
    }
    @MainActor static func isPresent(_ spec: ModelSpec) -> Bool {
        let size = (try? root.appendingPathComponent(spec.fileName).resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        return size.map(Int64.init) == spec.expectedBytes
    }
    @MainActor static var phononDirectory: URL { root.appendingPathComponent("Phonon31m") }

    @MainActor static func downloadPhonon(progress: @escaping @Sendable (Double) -> Void) async throws {
        if benchmarkRoot != nil {
            let existing = AppIdentity.applicationSupportDirectoryURL.appendingPathComponent("Models/Phonon31m")
            try await cloneCachedDirectory(from: existing, to: phononDirectory)
            if PhononModels.isInstalled(at: phononDirectory) { return }
        }
        // Pinned v0.4.0 observed compiled benchmark roots are 323.7 MB;
        // the 137.1 MB archive is removed after extraction. A 1 GB diagnostic
        // budget retains >539 MB above both together. Production stays 1.5 GB.
        let transient: Int64 = benchmarkRoot == nil ? 1_500_000_000 : 1_000_000_000
        guard ModelDownloader.availableDiskBytes(at: root) >= downloadReserve + transient else {
            throw NativeVoiceError.space
        }
        try await ModelDownloader.download(phononArchive, directory: root, reserveBytes: downloadReserve, progress: progress)
        let archive = root.appendingPathComponent(phononArchive.fileName)
        let destination = phononDirectory
        try await Task.detached(priority: .utility) {
            let scratch = destination.deletingLastPathComponent().appendingPathComponent(".phonon-unpack-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-x", "-k", archive.path, scratch.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw NativeVoiceError.unpack }
            // Find the manifest rather than relying on an archive's outer directory name.
            let entries = FileManager.default.enumerator(at: scratch, includingPropertiesForKeys: nil)
            var bundle: URL?
            while let entry = entries?.nextObject() as? URL {
                if entry.lastPathComponent == "bundle.json" { bundle = entry.deletingLastPathComponent(); break }
            }
            guard let bundle else { throw NativeVoiceError.unpack }
            // This download is already writable. Move the verified bundle on the
            // same volume instead of making the extra full copy needed for app resources.
            guard PhononModels.isInstalled(at: bundle) else { throw NativeVoiceError.unpack }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: bundle, to: destination)
            try? FileManager.default.removeItem(at: archive)
        }.value
    }

    /// APFS copy-on-write snapshot: reuses physical model blocks while insulating
    /// owner files from SDK cache repair/deletion. Only the benchmark owns this copy.
    static func cloneCachedDirectory(from source: URL, to destination: URL) async throws {
        guard FileManager.default.fileExists(atPath: source.path),
              !FileManager.default.fileExists(atPath: destination.path) else { return }
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/cp")
            process.arguments = ["-cRL", source.path, destination.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw NativeVoiceError.unpack }
        }.value
    }
}

enum NativeVoiceError: LocalizedError {
    case space, missing, unpack, empty, busy
    var errorDescription: String? {
        switch self {
        case .space: "There isn’t enough free space to prepare this voice. Free some space, then try again."
        case .missing: "Download this voice in Settings before using it."
        case .unpack: "The voice download could not be opened. Please try again."
        case .empty: "The voice did not produce any audio."
        case .busy: "This voice is already speaking. Try again when it finishes."
        }
    }
}
