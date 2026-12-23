import AVFoundation
import SwiftUI

extension ModelsSettingsTab {
    /// A runnable file whose own trial has not generated a token, and which is not already
    /// answering turns. Choosing a model is a promise it answers, and only a trial can
    /// make that promise.
    func needsCheck(_ model: InstalledLocalModel, answersTurns: Bool) -> Bool {
        guard !model.isBuiltIn, model.isRunnable, !answersTurns else { return false }
        return (model.lastTrial?.answeredTokens ?? 0) == 0
    }

    /// The "Check it works" affordance under an untried row, with the progress that keeps
    /// the multi-gigabyte load honest.
    func checkRow(_ model: InstalledLocalModel) -> some View {
        HStack(spacing: DS.Space.s) {
            if checkingModelID == model.id {
                ProgressView()
                    .controlSize(.small)
                Text("Checking \(model.displayName) works…")
                    .font(DS.Font.caption)
                    .foregroundStyle(DS.Color.textSecondary)
            } else {
                Button("Check it works") { check(model) }
                    .font(DS.Font.caption)
                Text("One real answer, before anything switches to it.")
                    .font(DS.Font.caption)
                    .foregroundStyle(DS.Color.textSecondary)
            }
        }
    }

    /// "Use this one" runs the trial first when the file has never answered, then makes it
    /// active and asks about the role only if it did.
    func use(_ model: InstalledLocalModel) {
        if canAnswer(model) {
            library.makeActive(model)
            rolePromptModel = model
            return
        }
        guard checkingModelID == nil else { return }
        checkingModelID = model.id
        Task {
            await library.checkModel(model)
            checkingModelID = nil
            if canAnswer(model) {
                library.makeActive(model)
                rolePromptModel = model
            }
        }
    }

    func check(_ model: InstalledLocalModel) {
        guard checkingModelID == nil else { return }
        checkingModelID = model.id
        Task {
            await library.checkModel(model)
            checkingModelID = nil
        }
    }

    /// Strips a file's own path down to the repository or release page it came from, for the
    /// "Model card" link in a technical-details disclosure. Works for both the Hugging Face
    /// `/resolve/<ref>/<path>` shape and GitHub's `/releases/download/<tag>/<file>` shape,
    /// which is every model this tab downloads.
    static func modelCardURL(for url: URL) -> URL {
        let text = url.absoluteString
        for marker in ["/resolve/", "/releases/"] {
            if let range = text.range(of: marker) {
                if let trimmed = URL(string: String(text[text.startIndex..<range.lowerBound])) {
                    return trimmed
                }
            }
        }
        return url
    }

    func browseRow(_ listing: ModelListing) -> some View {
        ModelBrowseRow(
            listing: listing,
            downloadState: library.state(for: listing.model.id),
            // "On this Mac" means a model from this repo is installed — a projector or a
            // draft head is not one, and must not hide the Download button.
            isInstalled: installed.usableModels.contains { $0.id.hasPrefix(listing.model.id + "/") },
            onDownload: { library.startDownload(listing.model) },
            onCancel: { library.cancelDownload(listing.model.id) }
        )
    }

    /// Plain names for the two real choices. `KnowledgeEmbedderChoice.title` stays technical
    /// (it names the model) for the disclosure and for places outside this tab.
    func plainEmbedderName(_ choice: KnowledgeEmbedderChoice) -> String {
        switch choice {
        case .none: "Off"
        case .potion: "Fast search by meaning"
        case .embeddinggemma: "Best search by meaning"
        }
    }

    func engineChoice(_ engine: VoiceEngine) -> some View {
        let selected = settings.agentVoiceEngine == engine.rawValue
        return Button {
            select(engine)
        } label: {
            HStack(spacing: DS.Space.m) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? DS.Color.accent : DS.Color.textSecondary)
                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    Text(engine.name).font(DS.Font.callout)
                    Text(engineStatus(engine)).font(DS.Font.caption)
                        .foregroundStyle(DS.Color.textSecondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: DS.Space.xxs) {
                    Text(generationComparison(engine)).font(DS.Font.caption)
                    Text(spaceComparison(engine)).font(DS.Font.caption)
                        .foregroundStyle(DS.Color.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DS.Space.s)
            .background(DS.Color.groupedFill, in: RoundedRectangle(cornerRadius: DS.Radius.card))
            .overlay {
                RoundedRectangle(cornerRadius: DS.Radius.card)
                    .strokeBorder(selected ? DS.Color.accent : DS.Color.separator,
                                  lineWidth: DS.Size.voiceChoiceBorder)
            }
        }
        .buttonStyle(.plain)
        .disabled(voicePreparationInProgress)
        .help("Use \(engine.name) for Agent speech")
    }

    func engineStatus(_ engine: VoiceEngine) -> String {
        switch engine {
        case .phonon: phononVoice.isReady ? "Ready" : "137 MB download"
        case .pocket: pocket.isReady ? "4 voices · ready" : "4 voices · download"
        case .apple: "Built in fallback"
        }
    }

    func generationComparison(_ engine: VoiceEngine) -> String {
        let wait: Double = switch engine {
        case .phonon: 7.8
        case .pocket: 59.0
        case .apple: 9.0
        }
        return String(format: "First audio: %.0f ms", wait)
    }

    func spaceComparison(_ engine: VoiceEngine) -> String {
        let bytes: Double = switch engine {
        case .phonon: 323_569_035
        case .pocket: 454_246_490
        case .apple: 0
        }
        if bytes == 0 { return "Built in" }
        return String(format: "≈%.0f MB", bytes / 1_000_000)
    }

    func select(_ engine: VoiceEngine) {
        guard !voicePreparationInProgress else { return }
        stopPreview()
        isSelectingVoice = true
        Task { @MainActor in
            defer { isSelectingVoice = false }
            switch engine {
            case .apple: settings.agentVoiceEngine = engine.rawValue
            case .pocket:
                await pocket.prepare()
                if pocket.isReady { settings.agentVoiceEngine = engine.rawValue }
            case .phonon:
                await phononVoice.prepare(download: true)
                if phononVoice.isReady { settings.agentVoiceEngine = engine.rawValue }
            }
        }
    }

    func startPreview() {
        guard canPreviewVoice else { return }
        let synthesizer = AgentSpeechSynthesizer.shared
        previewOutput = OutputScheduler.shared.speakSessionless("Hi, I'm Next. I can check your calendar and help with your notes.")
        isPreviewing = true
        previewTask?.cancel()
        previewTask = Task { @MainActor in
            while !Task.isCancelled && synthesizer.isSpeaking {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if !Task.isCancelled { isPreviewing = false }
        }
    }

    func stopPreview() {
        previewTask?.cancel()
        previewTask = nil
        if isPreviewing { previewOutput?.cancel() }
        previewOutput = nil
        isPreviewing = false
    }

    func qualityLabel(_ voice: AVSpeechSynthesisVoice) -> String {
        switch voice.quality {
        case .premium: " · Premium"
        case .enhanced: " · Enhanced"
        default: ""
        }
    }
}
