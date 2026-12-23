import Foundation

extension RealtimeAgent {
    // MARK: - The planner shortcut

    /// Facts the prompt builders read without the main actor, refreshed here because this
    /// runs on it and always before a prompt is assembled.
    ///
    /// The roster published is the manifest's own, so the grounding sentence can never name a
    /// capability the planner has not been given, and the two cannot disagree about which.
    static func publishGrounding() {
        if VoiceCapabilitySnapshot.publishContextForTestingIfInstalled() { return }
        let folders = IndexedFoldersStore.shared.folders.map(\.lastPathComponent)
        let stats = FileIndexer.shared.stats
        let manifest = AgentCapabilityManifest.current()
        AgentCapabilityManifestRuntime.publish(manifest)
        AgentGroundingCache.shared.publish(
            folders: folders,
            indexedItems: stats.files + stats.folders,
            manifest: manifest)
        // P4-01: the same call publishes the clock. This runs before every typed turn, every
        // planner run and every voice turn, which is why the block is right rather than
        // approximately right — the alternative was a second publish list to keep in step
        // with this one.
        AgentNowPublisher.refresh()
    }

    /// Run a parsed direct intent, or return nil to fall through to the planner.
    ///
    /// Nil on any doubt: a tool the planner is not allowed, an app that would not open, a
    /// name with no good match. The point is to skip a model round that had nothing to
    /// decide, never to answer a request this parser only half understood.
    func runDirectIntent(
        _ intent: AgentDirectIntent, manifest: AgentCapabilityManifest,
        speech: AgentToolSpeechTracker?,
        onStopped: (@MainActor (String) -> Void)? = nil,
        onCompleted: (@MainActor (String, [String: String], String) -> Void)? = nil
    ) async -> String? {
        let allowed = manifest.allowedIDs
        let directOwner = currentGeneration
        let directWork = voiceWork
        let directRevision = directWork?.revision ?? 0
        guard intent.requiredToolIDs.allSatisfy(allowed.contains) else { return nil }
        speech?.cancel()
        beginWork(title: intent.progressTitle)
        AgentAuditLog.shared.record(kind: .tool, title: intent.progressTitle,
                                    detail: "direct intent; planner skipped")
        switch intent {
        case .openApp(let name):
            switch await directCall("computer.open_app", ["name": name], onCompleted: onCompleted) {
            case .done(let result):
                speech?.recordVerifiedResult(toolID: "computer.open_app", output: result)
                return "Opened \(name)."
            case .denied(let reason): onStopped?(reason); return reason
            case .standDown: return nil
            }
        case .openURL(let url, let app):
            if let app {
                switch await directCall("computer.open_app", ["name": app], onCompleted: onCompleted) {
                case .done: break
                case .denied(let reason): onStopped?(reason); return reason
                case .standDown: return nil
                }
            }
            guard isCurrent(directOwner), directRevision == (directWork?.revision ?? 0) else { return nil }
            switch await directCall("browser.navigate", ["url": url], onCompleted: onCompleted) {
            case .done(let result):
                speech?.recordVerifiedResult(toolID: "browser.navigate", output: result)
                let page = url.replacingOccurrences(of: "https://", with: "")
                    .replacingOccurrences(of: "www.", with: "")
                return app.map { "Opened \(page) in \($0)." } ?? "Opened \(page)."
            case .denied(let reason): onStopped?(reason); return reason
            case .standDown: return nil
            }
        case .locate(let query, let wantsFolder):
            return await runLocate(query: query, wantsFolder: wantsFolder, speech: speech, onStopped: onStopped, onCompleted: onCompleted)
        }
    }

    /// Find what the user named and reveal it, ask which of the near matches they meant, or
    /// say exactly where it was looked for. Never "I cannot open that folder".
    func runLocate(
        query: String, wantsFolder: Bool, speech: AgentToolSpeechTracker?,
        onStopped: (@MainActor (String) -> Void)?,
        onCompleted: (@MainActor (String, [String: String], String) -> Void)?
    ) async -> String? {
        let files: any FileRetrieving = fileRetrievalForTesting ?? LiveFileRetrieval()
        guard files.isAvailable else { return nil }
        let matches = AgentEntityResolver.resolve(spoken: query, wantsFolder: wantsFolder, files: files)
        let searched = ListFormatter.localizedString(
            byJoining: files.folders.map { URL(fileURLWithPath: $0).lastPathComponent })
        guard let best = matches.first else {
            return "I searched \(searched) for “\(query)” and found nothing with that name. "
                + "What is it near, or what is it called on screen?"
        }
        if matches.count > 1, best.score < AgentEntityResolver.confidentThreshold {
            let names = matches.map(\.hit.name)
            return "I found \(ListFormatter.localizedString(byJoining: names)). Which one?"
        }
        switch await directCall("filesystem.reveal", ["path": best.hit.path], onCompleted: onCompleted) {
        case .done(let result):
            speech?.recordVerifiedResult(toolID: "filesystem.reveal", output: result)
            let parent = URL(fileURLWithPath: best.hit.path).deletingLastPathComponent().lastPathComponent
            return "Opened \(best.hit.name) in \(parent)."
        case .denied(let reason): onStopped?(reason); return reason
        case .standDown: return nil
        }
    }

    /// What one direct call can do to the turn.
    enum DirectCallOutcome {
        case done(String)
        /// The user said no, or a policy did. The turn ends here: handing it to the planner
        /// would put the same card in front of them a second time.
        case denied(String)
        /// Something else went wrong. The shortcut withdraws and the planner, which can
        /// inspect and re-plan, gets the request it would have had anyway.
        case standDown
    }

    struct CompletedDirectStep: Sendable {
        let tool: String
        let arguments: [String: String]
        let output: String
    }

    func directCall(
        _ name: String, _ arguments: [String: String],
        onCompleted: (@MainActor (String, [String: String], String) -> Void)? = nil
    ) async -> DirectCallOutcome {
        let owner = currentGeneration
        let work = voiceWork
        let revision = work?.revision ?? 0
        let risk = AgentToolRegistry.shared.tool(named: name)?.risk ?? .privileged
        do {
            let result = try await AgentToolExecutor.run(
                name, arguments: arguments, policy: .fromSettings(),
                taskID: voiceWork?.id.uuidString,
                // P1-17: the direct-intent path asked the same question and hard-coded the
                // answer, so a shortcut read was the one read a person could not be asked about.
                autoApproveReads: readsRunWithoutAsking,
                promptIfNeeded: !denyUnattendedApprovalsForTesting,
                isStillValid: { [self, work] in
                    guard isCurrent(owner), revision == (work?.revision ?? 0) else { return false }
                    guard await mayCommitEffect(risk: risk) else { return false }
                    return isCurrent(owner) && revision == (work?.revision ?? 0)
                }
            )
            onCompleted?(name, arguments, result.summary)
            return .done(result.summary)
        } catch AgentError.permissionDenied(let reason) {
            return .denied(reason)
        } catch AgentError.cancelled {
            return .denied("I stopped that.")
        } catch {
            Log.agent.info("direct intent stood down on \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .standDown
        }
    }
}

/// The deterministic computer planner that once closed `runComputerLoop` was removed:
/// nothing produced `AgentTurnIntent.computer` for it, and the mail that sat in
/// "Thinking…" behind its second model round was the symptom, not the plan. The
/// `.computer` case survives for its progress title and — were a producer ever to
/// exist — is served by the `.toolLoop` path through `perform`, whose planner
/// inspects, clicks and verifies over the same computer tools.
