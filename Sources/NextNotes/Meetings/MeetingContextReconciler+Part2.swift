import Foundation

extension MeetingContextReconciler {
    /// Fake completer merges topics; inventions and system-audio authority stay out.
    /// Prints `MEETING_RECONCILE_LLM_OK` / `FAILED` — distinct from
    /// `MeetingActionReconciler`'s `MEETING_RECONCILE_OK`. Not wired to `NextNotesApp`.
    @discardableResult
    static func runSelfTest(reportVerdict: Bool = true) -> Bool {
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        check(
            "speech threshold left the 45–90 s window",
            speechSecondsThreshold >= 45 && speechSecondsThreshold <= 90
        )
        check(
            "pass interval left the 30–60 s window",
            passIntervalSeconds >= 30 && passIntervalSeconds <= 60
        )
        check(
            "window left the 2–5 minute window",
            windowMinutes >= 2 && windowMinutes <= 5
        )
        check(
            "the evidence buffer could not hold the window",
            evidenceBufferSegments >= Int(windowMinutes * 60)
        )
        check(
            "debounce left the 1–5 s window",
            debounceMilliseconds >= 1_000 && debounceMilliseconds <= 5_000
        )
        check(
            "60 s of speech with no earlier pass did not schedule",
            shouldSchedule(speechSecondsSincePass: 60, secondsSinceLastPass: .infinity)
        )
        check(
            "59 s of speech scheduled early",
            !shouldSchedule(speechSecondsSincePass: 59, secondsSinceLastPass: .infinity)
        )
        check(
            "a minute of speech 20 s after the last pass scheduled early",
            !shouldSchedule(speechSecondsSincePass: 60, secondsSinceLastPass: 20)
        )
        check(
            "a minute of speech 45 s after the last pass did not schedule",
            shouldSchedule(speechSecondsSincePass: 60, secondsSinceLastPass: 45)
        )
        // The window, as the value the prompt and the store both take.
        let windowed = window(
            [
                TranscriptSegment(start: 140, end: 142, text: "Older than three minutes.", source: .system),
                TranscriptSegment(start: 200, end: 202, text: "Two and a half minutes ago.", source: .mic),
                TranscriptSegment(start: 300, end: 302, text: "Thirty seconds ago.", source: .mic),
                TranscriptSegment(start: 302, end: 304, text: "Hey Will, email Sam", source: .mic, kind: .agentCommand),
            ],
            endingAt: 330
        )
        check(
            "the window kept a segment older than three minutes, or dropped a recent one",
            windowed.count == 2 && windowed.first?.text == "Two and a half minutes ago."
        )
        check(
            "the window included an agent command",
            !windowed.contains { $0.kind == .agentCommand }
        )

        let meetingID = UUID()
        var context = MeetingContext.empty(
            meetingID: meetingID,
            title: "Launch",
            participants: ["Sam"]
        )
        context.topics = [
            MeetingContextItem(text: "Let's talk about the launch timeline.", source: .mic),
            MeetingContextItem(text: "Regarding the pricing for launch.", source: .mic),
        ]
        let systemAsk = MeetingCandidateAction(
            recipient: "Sarah",
            action: "send",
            object: "deck",
            speaker: "Sarah",
            source: .system,
            confidence: "high"
        )
        context.candidateActions = [systemAsk]

        let merged = apply(
            Suggestion(
                topics: [
                    MeetingContextItem(
                        text: "Launch timeline and pricing",
                        source: .system,
                        confidence: inferredConfidence
                    ),
                ]
            ),
            to: context
        )
        check(
            "model enrichment erased retained topics or lost its inferred line",
            Array(merged.topics.prefix(context.topics.count)) == context.topics
                && merged.topics.count == context.topics.count + 1
                && merged.topics.last?.text == "Launch timeline and pricing"
                && merged.topics.last?.source == .system
                && merged.topics.last?.confidence == inferredConfidence
        )

        // Completer invents a create_doc-shaped candidate and a source flip — both must die.
        let invented = MeetingCandidateAction(
            action: "create",
            object: "doc",
            source: .system,
            confidence: "high"
        )
        let poisoned = apply(
            Suggestion(
                candidateWording: [
                    CandidateWording(id: systemAsk.id, action: "email", object: "deck"),
                ],
                proposedCandidates: [invented]
            ),
            to: context
        )
        check(
            "an invented candidate landed in live context",
            !poisoned.candidateActions.contains { $0.object == "doc" && $0.action == "create" }
        )
        check(
            "candidate count grew from an invention",
            poisoned.candidateActions.count == context.candidateActions.count
        )
        check(
            "wording rewrite dropped the live candidate",
            poisoned.candidateActions.contains { $0.id == systemAsk.id && $0.action == "email" }
        )
        check(
            "a system-audio candidate reported as executable after reconcile",
            poisoned.candidateActions.allSatisfy {
                !MeetingIntentDetector.mayAuthorizeExecute($0) || $0.source == .mic
            }
        )
        check(
            "reconcile flipped system audio to mic",
            poisoned.candidateActions.contains { $0.id == systemAsk.id && $0.source == .system }
        )

        // Discussion-only Doc mention must not become a candidate via this path either.
        let discussion = apply(
            Suggestion(
                proposedCandidates: [
                    MeetingCandidateAction(action: "create", object: "notes doc", source: .mic),
                ]
            ),
            to: context
        )
        check(
            "a discussion became a candidate via reconcile",
            discussion.candidateActions == context.candidateActions
        )

        let implicitRequest = TranscriptSegment(
            start: 12, end: 15,
            text: "Morgan owns getting the revised budget to Finance by Tuesday.",
            source: .system, speaker: "Morgan"
        )
        let proposed = MeetingCandidateAction(
            action: "deliver", object: "revised budget", source: .mic,
            evidence: implicitRequest.text
        )
        let grounded = apply(
            Suggestion(proposedCandidates: [proposed]),
            to: context, recentSegments: [implicitRequest]
        )
        check(
            "model missed an evidenced action without a canned ask phrase",
            grounded.candidateActions.contains {
                $0.action == "deliver" && $0.evidence == implicitRequest.text
            }
        )
        check(
            "model source claim overrode the transcript source",
            grounded.candidateActions.last?.source == .system
        )
        check(
            "same model action was duplicated on the next pass",
            apply(Suggestion(proposedCandidates: [proposed]),
                  to: grounded, recentSegments: [implicitRequest]).candidateActions.count
                == grounded.candidateActions.count
        )
        let modelOutput = """
            {"actions":[{"segment":0,"action":"deliver","object":"revised budget","evidence":"Morgan owns getting the revised budget to Finance by Tuesday."},{"segment":0,"action":"delete","evidence":"Nobody said this"}]}
            """
        let parsed = ModelCompleter.parse(
            modelOutput, existing: context, segments: [implicitRequest]
        )
        check(
            "model JSON accepted an invented action or lost a grounded one",
            parsed?.proposedCandidates.count == 1
                && parsed?.proposedCandidates.first?.action == "deliver"
        )

        // Citation/provenance is a separate contract from the model's action meaning.
        check("a model action claimed measured confidence",
              parsed?.proposedCandidates.first?.confidence == inferredConfidence)
        check("application promoted model inference to measured confidence",
              grounded.candidateActions.last?.confidence == inferredConfidence
                  && grounded.actionItems.last?.confidence == inferredConfidence)
        let repeatedQuote = "Send the revised budget to Finance by Tuesday."
        let repeated = [
            TranscriptSegment(start: 20, end: 22, text: repeatedQuote, source: .mic),
            TranscriptSegment(start: 23, end: 25, text: repeatedQuote, source: .system),
        ]
        for citation in ["", "\"segment\":99,"] {
            let uncitedOutput = "{\"actions\":[{\(citation)\"action\":\"send\",\"evidence\":\"\(repeatedQuote)\"}]}"
            let uncited = ModelCompleter.parse(uncitedOutput, existing: context, segments: repeated)
            check("missing/invalid segment borrowed the first matching source",
                  uncited?.proposedCandidates.isEmpty != false)
        }
        let citedFar = ModelCompleter.parse(
            "{\"actions\":[{\"segment\":1,\"action\":\"send\",\"evidence\":\"\(repeatedQuote)\"}]}",
            existing: context, segments: repeated)
        check("valid far-track citation lost its exact source",
              citedFar?.proposedCandidates.first?.source == .system)
        let ambiguous = apply(Suggestion(proposedCandidates: [
            MeetingCandidateAction(action: "send", source: .mic, confidence: "high", evidence: repeatedQuote)
        ]), to: context, recentSegments: repeated)
        check("ambiguous quote without a clock borrowed mic authority",
              ambiguous.candidateActions == context.candidateActions)
        let longQuote = "Send Morgan the revised detailed annual project budget and manufacturing forecast for Finance review by Tuesday."
        let changedQuote = longQuote.replacingOccurrences(of: "manufacturing", with: "sales")
        let speech = TranscriptSegment(start: 40, end: 46, text: longQuote, source: .system)
        check("exact-citation producer used fuzzy content matching",
              exactEvidence(changedQuote, in: speech.text) == nil)
        check("paired quotation notation changed the original speech",
              exactEvidence("\"\(longQuote)\"", in: speech.text) == longQuote)
        let command = TranscriptSegment(start: 50, end: 52, text: repeatedQuote, source: .mic, kind: .agentCommand)
        let commandAction = ModelCompleter.parse(
            "{\"actions\":[{\"segment\":0,\"action\":\"send\",\"evidence\":\"\(repeatedQuote)\"}]}",
            existing: context, segments: [command])
        check("an excluded command entered the live meeting action parser",
              commandAction?.proposedCandidates.isEmpty != false)
        let quoted = MeetingCandidateAction(action: "deliver", object: "revised budget", source: .mic,
                                            evidence: "\"\(implicitRequest.text)\"")
        let quotedOnce = apply(Suggestion(proposedCandidates: [quoted]), to: context, recentSegments: [implicitRequest])
        check("the candidate and item disagreed about the actual spoken evidence",
              quotedOnce.candidateActions.last?.evidence == implicitRequest.text
                  && quotedOnce.actionItems.last?.text == implicitRequest.text)
        check("rewritten model wording retained unmeasured confidence",
              poisoned.candidateActions.first(where: { $0.id == systemAsk.id })?.confidence == inferredConfidence)
        check("quote notation escaped duplicate suppression",
              apply(Suggestion(proposedCandidates: [quoted]), to: quotedOnce,
                    recentSegments: [implicitRequest]).candidateActions.count == quotedOnce.candidateActions.count)

        // Async fake completer (same contract the store calls).
        let fake = FakeMergeCompleter()
        let box = FakeResultBox()
        Task {
            let suggestion = await fake.refine(
                Snapshot(context: context, recentTranscript: "Let's talk about launch.")
            )
            let after = apply(suggestion, to: context)
            box.value = after.topics.contains {
                $0.text.localizedCaseInsensitiveContains("launch")
                    && $0.text.localizedCaseInsensitiveContains("pricing")
            }
            box.gate.signal()
        }
        let waited = box.gate.wait(timeout: .now() + 2)
        check("fake completer hung", waited == .success)
        check("fake completer did not merge topics", box.value)

        writeLine(failures, reportVerdict: reportVerdict)
        return failures.isEmpty
    }

    /// Actual optional producer paths with private pressure state and scripted inference.
    @MainActor
    static func runResourceAdmissionSelfTest(log: (String) -> Void) async -> Bool {
        guard AppRuntimeEnvironment.isSelfTestActive, Settings.shared.usesHarnessPreferencesForTesting else {
            log("MEETING_RECONCILE_RESOURCE_WRONG: isolated preferences required")
            return false
        }
        var failures: [String] = []
        var checks = 0
        func check(_ label: String, _ value: Bool) {
            checks += 1
            if !value { failures.append(label) }
        }
        for stage in ["already-warning", "enabled-await", "provider-await", "completion-await", "normal", "setting-off"] {
            let guardian = ModelResidencyGuardian(releaseForTesting: {})
            let calls = ReconcileAdmissionCounter()
            let id = UUID()
            let snapshot = Snapshot(context: .empty(meetingID: id, title: "Fixture", participants: []),
                recentTranscript: "fixture", recentSegments: [
                    TranscriptSegment(start: 0, end: 60, text: "Discuss the launch timeline", source: .mic)
                ], now: 60)
            if stage == "already-warning" { guardian.receive(.warning) }
            let provider = ReconcileAdmissionProvider(calls: calls, after: {
                if stage == "completion-await" { guardian.receive(.critical) }
            })
            let completer = ModelCompleter(optionalAdmission: { guardian.snapshot.allowsOptionalWork },
                enabled: {
                    if stage == "enabled-await" { guardian.receive(.warning) }
                    return stage != "setting-off"
                }, resolveProvider: {
                    await calls.record("resolve")
                    if stage == "provider-await" { guardian.receive(.warning) }
                    return provider
                })
            let result = await completer.refine(snapshot)
            let events = await calls.events
            let rows = UsageLog.shared.load().filter { $0.meetingID == id }
            check("\(stage) completion/result admission",
                  result.hasRefinements == (stage == "normal"))
            let expectedResolve = ["provider-await", "completion-await", "normal"].contains(stage)
            let expectedComplete = ["completion-await", "normal"].contains(stage)
            check("\(stage) provider resolution admission", events.contains("resolve") == expectedResolve)
            check("\(stage) model completion admission", events.contains("complete") == expectedComplete)
            if stage == "normal" {
                check("normal actual refine retains model-only source and inferred confidence",
                      result.topics.first?.source == .system
                        && result.topics.first?.confidence == inferredConfidence)
                check("normal reconcile failed to record actual completion",
                      rows.count == 1 && rows.first?.finishReason == "stop")
            } else {
                check("\(stage) denied reconcile wrote success usage", !rows.contains { $0.finishReason == "stop" })
            }
        }

        // Exercise the real arm/run branches, not a duplicate cadence decision.
        let guardian = ModelResidencyGuardian(releaseForTesting: {})
        let calls = ReconcileAdmissionCounter()
        let completer = ModelCompleter(optionalAdmission: { guardian.snapshot.allowsOptionalWork },
            enabled: { true }, resolveProvider: { ReconcileAdmissionProvider(calls: calls) })
        let meeting = Meeting(title: "Store admission fixture", start: Date(), status: .recording)
        let meetingStore = MeetingStore.isolated()
        defer { try? FileManager.default.removeItem(at: meetingStore.directory(for: meeting.id).deletingLastPathComponent()) }
        check("store fixture did not persist its meeting before context ingestion", meetingStore.save(meeting))
        let contextStore = MeetingContextStore.isolatedForTesting(store: meetingStore, completer: completer,
            optionalAdmission: { guardian.snapshot.allowsOptionalWork })
        let first = TranscriptSegment(start: 0, end: 60, text: "Discuss the launch timeline", source: .mic)
        guardian.receive(.warning)
        contextStore.ingest([first], meeting: meeting)
        check("store armed optional reconcile under pressure", !contextStore.reconcileScheduledForTesting)
        await contextStore.runReconcileForTesting()
        check("store ran optional reconcile under pressure", await calls.events.isEmpty)
        guardian.receive(.normal)
        contextStore.ingest([first, TranscriptSegment(start: 60, end: 120,
            text: "Review next steps for launch", source: .mic)], meeting: meeting)
        check("normal pressure did not rearm actual store", contextStore.reconcileScheduledForTesting)
        await contextStore.runReconcileForTesting()
        check("normal store did not reach actual completer", await calls.events.contains("complete"))
        check("normal store did not persist refinement", contextStore.load(meetingID: meeting.id)?.topics.contains {
            $0.text == "Fixture launch refinement"
        } == true)
        contextStore.reset()

        guardian.receive(.normal)
        let lateMeeting = Meeting(title: "Late store admission fixture", start: Date(), status: .recording)
        let lateMeetingStore = MeetingStore.isolated()
        defer { try? FileManager.default.removeItem(at: lateMeetingStore.directory(for: lateMeeting.id).deletingLastPathComponent()) }
        check("late store fixture did not persist its meeting before context ingestion", lateMeetingStore.save(lateMeeting))
        let lateStore = MeetingContextStore.isolatedForTesting(
            store: lateMeetingStore,
            completer: ReconcilePressureCompleter(after: { guardian.receive(.warning) }),
            optionalAdmission: { guardian.snapshot.allowsOptionalWork })
        lateStore.ingest([first], meeting: lateMeeting)
        await lateStore.runReconcileForTesting()
        check("store applied refinement after pressure during completer await",
              lateStore.load(meetingID: lateMeeting.id)?.topics.contains {
                  $0.text == "Fixture denied refinement"
              } == false)
        lateStore.reset()

        for (label, value) in await NotesModelRuntime.optionalCompletionAdmissionChecksForTesting() {
            check(label, value)
        }
        for failure in failures { log("MEETING_RECONCILE_RESOURCE_WRONG: \(failure)") }
        log("MEETING_RECONCILE_RESOURCE_CHECKS: \(checks) checks; \(failures.count) wrong")
        return failures.isEmpty
    }

    static func writeLine(_ failures: [String], reportVerdict: Bool = true) {
        for failure in failures {
            emit("  MEETING_RECONCILE_LLM_WRONG: \(failure)")
        }
        guard reportVerdict else { return }
        emit(failures.isEmpty
             ? "MEETING_RECONCILE_LLM_OK: cadence, merge and the authority split hold"
             : "MEETING_RECONCILE_LLM_FAILED: \(failures.count) rule(s) wrong")
    }

    static func emit(_ line: String) {
        let text = "\(line)\n"
        FileHandle.standardOutput.write(Data(text.utf8))
        Log.app.info("selftest · \(line, privacy: .public)")
        guard let path = SelfTest.outputPath else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? text.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}
