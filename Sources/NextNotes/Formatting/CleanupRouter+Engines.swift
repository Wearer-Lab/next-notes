import Foundation
import NextNotesContextCore
import NextNotesCore

extension CleanupRouter {
    static func production(
        choice: CleanupEngineChoice,
        preferences: CleanupPreferences,
        fixesGrammar: Bool,
        target: OutputProfile,
        context: ScreenContext,
        skipsModelWhenBusy: Bool,
        trace: CleanupTrace? = nil,
        layoutPass: LayoutPass = .automatic,
        head: CleanupHead? = nil
    ) -> CleanupRouter {
        let engine = preferredEngine(choice: choice, fixesGrammar: fixesGrammar)
        // Long utterances go to the model in sentence groups rather than in one call that
        // misses its deadline and hands back the raw transcript. Below the threshold this
        // wrapper is one word count and one passthrough.
        //
        // Apple answers one call at a time, so its groups are queued rather than overlapped
        // (`serialisesCalls`), timed as the wave they are, and each group after the first
        // gets a session of its own staged before its wave starts. The group text is not
        // used: Apple's prewarm is keyed on the prompt, and every group in a pass shares it.
        // (D-08.)
        let stageNext: (@Sendable (String) async -> Void)?
        if engine == .apple {
            stageNext = { _ in
                await CleanupSessionWarmer.shared.stage(
                    instructions: CleanupInstructions.system(
                        for: preferences,
                        fixesGrammar: fixesGrammar,
                        target: target,
                        context: context
                    )
                )
            }
        } else {
            stageNext = nil
        }
        let semantic = ChunkedFormatter(
            inner: makeSemantic(
                engine,
                preferences: preferences,
                fixesGrammar: fixesGrammar,
                target: target,
                context: context,
                trace: trace
            ),
            trace: trace,
            perCallTimeout: Self.perCallTimeout(for: engine),
            perCallTimeoutAfterFirstWave: Self.perCallTimeoutAfterFirstWave(for: engine),
            width: Self.chunkWidth(for: engine),
            serialisesCalls: engine == .apple,
            stageNext: stageNext
        )
        let targetRendersLists = target.capabilities.contains(.bullets)
            || target.capabilities.contains(.numbered)
        trace?.noteSettings(
            engine: engine.rawValue,
            fixesGrammar: fixesGrammar,
            formatsStructure: preferences.formatsLists,
            targetName: target.displayName.isEmpty ? "the focused app" : target.displayName,
            targetRenders: target.sortedCapabilities.map(\.rawValue)
        )
        // Stage D only where there is a model that takes instructions and a switch that
        // asked for formatting. Apple's is the one that is already resident and already
        // warm; the on-device model can do this too (`LLMStructurePlanner`) but loading it costs
        // gigabytes and seconds inside a dictation somebody is waiting on, so it is a seam
        // rather than a default.
        let planner: (any StructurePlanning)? =
            layoutPass == .automatic && preferences.formatsLists
                && FoundationModelFormatter.isAvailable
                ? AppleStructurePlanner()
                : nil
        return CleanupRouter(
            semantic: semantic,
            engine: engine,
            formatsLists: preferences.formatsLists,
            targetRendersLists: targetRendersLists,
            mentionsScreenName: context.mentionCount > 0,
            skipsModelWhenBusy: skipsModelWhenBusy,
            target: target,
            trace: trace,
            structurePlanner: planner,
            head: head
        )
    }

    /// Pure policy. `afterRules` is what would be injected if Stage B is skipped.
    ///
    /// Stage B runs on anything with text left in it, unless `skipsModelWhenBusy` is on and
    /// `pressure` is up: then short and soft-only ("borderline") transcripts stay on rules,
    /// while long transcripts that still need a hard repair, and any transcript that names
    /// something on screen, keep the caller's Stage B engine — never the on-device engine, never a forced
    /// upgrade.
    static func decide(
        raw: String,
        afterRules: String,
        engine: CleanupSemanticEngine,
        formatsLists: Bool = false,
        targetRendersLists: Bool = false,
        mentionsScreenName: Bool = false,
        skipsModelWhenBusy: Bool = false,
        pressure: CleanupComputePressure = .idle
    ) -> CleanupDecision {
        let cleaned = afterRules.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            return CleanupDecision(
                stage: .rules,
                engine: engine,
                reasons: [.empty],
                wordCount: 0,
                pressure: pressure
            )
        }

        let wordCount = words(in: cleaned).count
        var issues: [CleanupReason] = []

        if wordCount > shortWordLimit { issues.append(.long) }
        if isDisfluent(raw) || isDisfluent(cleaned) { issues.append(.disfluent) }
        if hasSelfCorrection(raw) || hasSelfCorrection(cleaned) { issues.append(.selfCorrection) }
        if hasStutter(cleaned) { issues.append(.stutter) }
        if hasGrammarMarker(cleaned) { issues.append(.grammar) }
        if needsTerminalPunctuation(cleaned) { issues.append(.unpunctuated) }
        // No longer gated on the target rendering Markdown or on the engine taking
        // instructions. Stage C renders spoken structure in code, for every engine and for a
        // plain target too, so "this transcript contains a spoken list" is now simply true or
        // false rather than true-only-where-something-could-have-acted-on-it.
        if formatsLists, looksLikeSpokenList(cleaned) {
            issues.append(.spokenList)
        }
        // Only for an engine that can be told the names. S1-mini has no prompt to put them in,
        // so for it a mentioned name is not a reason for anything.
        if mentionsScreenName, engine.acceptsInstructions {
            issues.append(.namesScreenItem)
        }
        // Nothing the rules pass could see. Not a reason to skip the model any more — see the
        // type's doc — but still the true description of the transcript for the log line.
        if issues.isEmpty {
            issues = [.shortAndClean]
        }

        if skipsModelWhenBusy,
           pressure.isUnderPressure,
           !issues.contains(.namesScreenItem),
           shouldDeferUnderPressure(issues: issues, wordCount: wordCount) {
            var deferred = issues
            deferred.append(.deferredUnderPressure)
            return CleanupDecision(
                stage: .rules,
                engine: engine,
                reasons: deferred,
                wordCount: wordCount,
                pressure: pressure
            )
        }

        return CleanupDecision(
            stage: .semantic(engine),
            engine: engine,
            reasons: issues,
            wordCount: wordCount,
            pressure: pressure
        )
    }

    /// Soft / borderline under load, or any short transcript that would have taken a
    /// model, stays on rules. Long + hard still reaches Stage B.
    static func shouldDeferUnderPressure(
        issues: [CleanupReason],
        wordCount: Int
    ) -> Bool {
        if wordCount <= shortWordLimit { return true }
        let hasHard = issues.contains { hardReasons.contains($0) }
        return !hasHard
    }

    /// Seconds in a `Duration`, for comparisons with a tolerance.
    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    static func words(in text: String) -> [String] {
        text.split { $0.isWhitespace || $0.isNewline }.map(String.init)
    }

    static func folded(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased()
    }

    static let leftoverFillers: Set<String> = [
        "um", "uh", "erm", "uhm", "hmm", "mhm", "heu", "euh"
    ]

    static func isDisfluent(_ text: String) -> Bool {
        let haystack = folded(text)
        if haystack.contains("i mean") || haystack.contains("you know") { return true }
        let tokens = haystack.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return tokens.filter { leftoverFillers.contains($0) }.count >= 2
    }

    static func hasSelfCorrection(_ text: String) -> Bool {
        let haystack = folded(text)
        return haystack.contains("no wait")
            || haystack.contains("make that")
            || haystack.contains("actually,")
    }

    static func hasStutter(_ text: String) -> Bool {
        let tokens = words(in: folded(text)).map {
            $0.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        }.filter { !$0.isEmpty }
        guard tokens.count >= 2 else { return false }
        for index in 1..<tokens.count where tokens[index] == tokens[index - 1] {
            return true
        }
        return false
    }

    static let grammarMarkers = [
        "tests is", "they was", "we was", "they is", "we is",
        "i were", "he were", "she were", "it are",
        "gotta fixes", "need for me", "yesterday i go",
    ]

    static func hasGrammarMarker(_ text: String) -> Bool {
        let haystack = folded(text)
        return grammarMarkers.contains { haystack.contains($0) }
    }

    static func needsTerminalPunctuation(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return last.isLetter || last.isNumber
    }

    static func looksLikeSpokenList(_ text: String) -> Bool {
        let haystack = folded(text)
        let markers = ["first", "second", "third", "number one", "number two"]
        return markers.filter { haystack.contains($0) }.count >= 2
    }
}
