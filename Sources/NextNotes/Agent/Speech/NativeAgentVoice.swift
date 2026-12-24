import Foundation
import Observation
import PhononTTS

/// Default local neural voice (`Phonon31m`, xn-ptts 0.4.0). Downloads happen on demand;
/// if not yet downloaded, `AgentSpeechSynthesizer` falls back to PocketTTS or macOS speech.
@MainActor
@Observable
final class NativeAgentVoice {
    enum Engine: String, CaseIterable { case phonon }
    static let phonon = NativeAgentVoice(.phonon)
    let engine: Engine
    private(set) var isReady = false
    private(set) var isPreparing = false
    private(set) var progress: Double = 0
    private(set) var errorMessage: String?
    private var preparation: Task<Void, Never>?
    private var phononModel: Phonon?
    private var rendering = false

    init(_ engine: Engine) { self.engine = engine }
    var sampleRate: Double { Phonon.sampleRate }
    var voiceName: String { phononModel?.voice ?? "Default" }
    var installed: Bool { PhononModels.isInstalled(at: NativeVoiceAssets.phononDirectory) }

    func prepare(download: Bool = false) async {
        if isReady { return }
        if let preparation { await preparation.value; return }
        guard download || installed else { return }
        isPreparing = true
        errorMessage = nil
        let task = Task { @MainActor in
            defer { isPreparing = false; preparation = nil }
            do {
                let report: @Sendable (Double) -> Void = { [weak self = self] fraction in
                    Task { @MainActor in self?.progress = fraction }
                }
                if !installed { try await NativeVoiceAssets.downloadPhonon(progress: report) }
                phononModel = try await Phonon.load(models: NativeVoiceAssets.phononDirectory, language: .english)
                isReady = true
            } catch { errorMessage = error.localizedDescription }
        }
        preparation = task
        await task.value
    }

    func synthesize(_ text: String,
                    consume: @escaping @MainActor ([Float]) async throws -> Void) async throws {
        guard isReady else { throw NativeVoiceError.missing }
        guard !rendering else { throw NativeVoiceError.busy }
        rendering = true
        defer { rendering = false }
        guard let model = phononModel else { throw NativeVoiceError.missing }
        var produced = false
        for try await samples in model.stream(text) {
            try Task.checkCancellation()
            guard !samples.isEmpty else { continue }
            produced = true
            try await consume(samples)
        }
        guard produced else { throw NativeVoiceError.empty }
    }
}
