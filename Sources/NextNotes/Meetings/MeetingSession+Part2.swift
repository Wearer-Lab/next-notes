import AVFoundation
import Darwin
import Foundation
import Observation

extension MeetingSession {
    /// A failed recording with no live words cannot be marked finished as an empty
    /// meeting: there may have been speech on the capture path that neither copy kept.
    nonisolated static func hasUnrecoverableLoss(
        capturedDrop: Bool,
        skippedSeconds: Double,
        hasAudio: Bool,
        writerFailed: Bool,
        hasTranscript: Bool,
        audioProblem: Bool
    ) -> Bool {
        capturedDrop
            || (skippedSeconds > 0.01 && (!hasAudio || writerFailed))
            || (!hasTranscript && (writerFailed || audioProblem))
    }

    func beginSystemTapRetry(outputFormat: AVAudioFormat) {
        guard tapRetry == nil else { return }
        let interval = tapRetryIntervalForTesting ?? Self.tapRetryInterval
        let continuation = systemContinuation
        let startedAt = self.startedAt
        let startedHostTime = self.startedHostTime
        let captureDrops = self.captureDrops
        let systemFrameShape = self.systemFrameShape
        tapRetry = Task { [weak self] in
            defer { self?.tapRetry = nil }
            var attempts = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self else { return }
                // The same stop-race guard as the first start.
                guard !self.isStopping, self.meeting.status == .recording,
                      self.systemAudioProblem != nil else { return }
                attempts += 1
                guard attempts <= Self.maxTapRetries else {
                    Log.systemAudio.error("""
                        system-audio tap never joined; the meeting stays on the microphone \
                        alone after \(Self.maxTapRetries) attempts
                        """)
                    return
                }
                do {
                    try await self.systemCapture.start(
                        outputFormat: outputFormat,
                        onBuffer: { [weak self] chunk in
                            let packet = Self.audioPacket(
                                chunk, startedAt: startedAt, startedHostTime: startedHostTime)
                            captureDrops.observe(packet, from: .system, beganAt: startedAt)
                            systemFrameShape.recordDelivery(
                                hostTime: chunk.captureHostTime,
                                samples: packet.samples.count,
                                signature: MeetingFrameASBDSignature(
                                    chunk.buffer.format,
                                    numberBuffers: chunk.buffer.audioBufferList.pointee.mNumberBuffers))
                            if let result = continuation?.yield(packet) {
                                switch result {
                                case .dropped(let dropped):
                                    if captureDrops.addStreamFrames(dropped.samples.count) {
                                        Task { @MainActor in self?.reportCaptureGap() }
                                    }
                                case .terminated:
                                    // The lane was closed while the meeting was
                                    // still recording. The audit found this
                                    // invisible: the drop counters read zero on
                                    // a meeting that lost its system track.
                                    systemFrameShape.recordTerminatedYield()
                                    Task { @MainActor in self?.reportCaptureGap() }
                                case .enqueued:
                                    break
                                @unknown default:
                                    break
                                }
                            } else {
                                systemFrameShape.recordUnmatchedYield()
                            }
                        },
                        onLevel: { [weak self] level in
                            Task { @MainActor in self?.systemLevel = level }
                        }
                    )
                    guard !self.isStopping, self.meeting.status == .recording else {
                        self.systemCapture.stop()
                        return
                    }
                    self.systemAudioProblem = nil
                    let joinedAt = Date().timeIntervalSince(self.startedAt)
                    Log.systemAudio.info("system audio joined late at \(Self.recordingClock(joinedAt), privacy: .public)")
                    return
                } catch {
                    if self.isStopping || self.meeting.status != .recording {
                        self.systemCapture.stop()
                        return
                    }
                    self.systemAudioProblem = error.localizedDescription
                }
            }
        }
    }

    /// The `<mm:ss>` form the late-join log uses — the recording clock a person reads.
    static func recordingClock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Builds both transcribers, the ordered drain streams and the two drain tasks.
    /// Extracted from `start()` so the tap-retry self-test can drive the system track
    /// without the microphone, the hub or the audio writer. The transcriber model call
    /// goes through the shared lane unless `transcribeOverrideForTesting` is set.
    func wireTracks(outputFormat: AVAudioFormat) {
        let meetingID = meeting.id
        let transcribe = Self.transcribeOverrideForTesting
        micTranscriber = ChunkedTranscriber(
            source: .mic,
            meetingID: meetingID,
            onProvisional: { [weak self] event in
                await self?.setProvisional(event)
            },
            transcribe: transcribe ?? { try await TranscriptionQueue.shared.transcribeWithLaneWait($0) },
            onSegment: { [weak self] segment in
                await self?.add(segment)
            }
        )
        systemTranscriber = ChunkedTranscriber(
            source: .system,
            meetingID: meetingID,
            onProvisional: { [weak self] event in
                await self?.setProvisional(event)
            },
            transcribe: transcribe ?? { try await TranscriptionQueue.shared.transcribeWithLaneWait($0) },
            onSegment: { [weak self] segment in
                await self?.add(segment)
            }
        )

        // Ordered drains, for the same reason `DictationController` uses one: a task per
        // buffer has no ordering guarantee, and out-of-order audio transcribes as word salad.
        let (micStream, micContinuation) = AsyncStream<MeetingAudioPacket>.makeStream(
            bufferingPolicy: .bufferingNewest(1_024))
        let (systemStream, systemContinuation) = AsyncStream<MeetingAudioPacket>.makeStream(
            bufferingPolicy: .bufferingNewest(1_024))
        self.micContinuation = micContinuation
        self.systemContinuation = systemContinuation

        let micTranscriber = self.micTranscriber
        let systemTranscriber = self.systemTranscriber
        let writer = self.writer
        let captureDrops = self.captureDrops
        micDrain = Task.detached(priority: .userInitiated) {
            for await packet in micStream {
                // Audio on disk is the recovery path if the live model falls behind.
                let deferred = captureDrops.isLiveTranscriptionDeferred
                let saved = await writer?.append(packet.samples, from: .mic, startFrame: packet.startFrame, requireWritten: deferred)
                if deferred, saved == true {
                    await micTranscriber?.deferForRecovery(throughSample: packet.startFrame + packet.samples.count)
                } else {
                    await micTranscriber?.append(packet.samples)
                }
            }
        }
        systemDrain = Task.detached(priority: .userInitiated) {
            var placedOrigin = false
            for await packet in systemStream {
                // The first *captured* packet, not the time a retry began, is the
                // system track's origin. A slow tap start can deliver buffers before
                // its async start call returns, so placing the origin afterwards is
                // too late and placing it before the call stamps speech early.
                if !placedOrigin, !packet.samples.isEmpty {
                    await systemTranscriber?.advanceOrigin(toSample: packet.startFrame)
                    placedOrigin = true
                }
                let deferred = captureDrops.isLiveTranscriptionDeferred
                let saved = await writer?.append(packet.samples, from: .system, startFrame: packet.startFrame, requireWritten: deferred)
                if deferred, saved == true {
                    await systemTranscriber?.deferForRecovery(throughSample: packet.startFrame + packet.samples.count)
                } else {
                    await systemTranscriber?.append(packet.samples)
                }
            }
        }
    }

    /// Starts the system tap once. On failure the meeting continues on the microphone
    /// alone and the late-join retry is armed (M-09). Extracted from `start()` so the
    /// tap-retry self-test drives the same path with the capture injected through
    /// `SystemAudioCapture.startCallOverrideForTesting`.
    func startSystemTap(outputFormat: AVAudioFormat) async throws {
        let continuation = systemContinuation
        let startedAt = self.startedAt
        let startedHostTime = self.startedHostTime
        let captureDrops = self.captureDrops
        let systemFrameShape = self.systemFrameShape
        do {
            try await systemCapture.start(
                outputFormat: outputFormat,
                onBuffer: { [weak self] chunk in
                    let packet = Self.audioPacket(
                        chunk, startedAt: startedAt, startedHostTime: startedHostTime)
                    captureDrops.observe(packet, from: .system, beganAt: startedAt)
                    systemFrameShape.recordDelivery(
                        hostTime: chunk.captureHostTime,
                        samples: packet.samples.count,
                        signature: MeetingFrameASBDSignature(
                            chunk.buffer.format,
                            numberBuffers: chunk.buffer.audioBufferList.pointee.mNumberBuffers))
                    if let result = continuation?.yield(packet) {
                        switch result {
                        case .dropped(let dropped):
                            if captureDrops.addStreamFrames(dropped.samples.count) {
                                Task { @MainActor in self?.reportCaptureGap() }
                            }
                        case .terminated:
                            // The lane was closed while the meeting was still
                            // recording, and the loss used to be invisible.
                            systemFrameShape.recordTerminatedYield()
                            Task { @MainActor in self?.reportCaptureGap() }
                        case .enqueued:
                            break
                        @unknown default:
                            break
                        }
                    } else {
                        systemFrameShape.recordUnmatchedYield()
                    }
                },
                onLevel: { [weak self] level in
                    Task { @MainActor in self?.systemLevel = level }
                }
            )
            // `stop()` can run while the bounded system-audio startup is suspended. A late
            // successful HAL start belongs to that cancelled session and must be torn down
            // instead of resurrecting its clock/model work.
            guard !isStopping, meeting.status == .recording else {
                systemCapture.stop()
                throw MeetingError.startCancelled
            }
        } catch {
            if case MeetingError.startCancelled = error {
                throw error
            }
            if isStopping || meeting.status != .recording {
                systemCapture.stop()
                throw MeetingError.startCancelled
            }
            systemAudioProblem = error.localizedDescription
            reportHealthIssue(.systemUnavailable)
            Log.systemAudio.error("meeting continues on the microphone alone: \(error.localizedDescription, privacy: .public)")
            beginSystemTapRetry(outputFormat: outputFormat)
        }
    }

    /// The audio timestamp belongs to capture, not the arrival of a later drain task.
    /// The writer uses the first packet of each track to align a late system tap.
    nonisolated static func audioPacket(
        _ chunk: AudioChunk,
        startedAt: Date,
        startedHostTime: UInt64
    ) -> MeetingAudioPacket {
        let elapsed: TimeInterval
        if let hostTime = chunk.captureHostTime, startedHostTime > 0 {
            elapsed = AVAudioTime.seconds(forHostTime: hostTime)
                - AVAudioTime.seconds(forHostTime: startedHostTime)
        } else {
            elapsed = Date().timeIntervalSince(startedAt)
        }
        return MeetingAudioPacket(
            samples: AudioConversion.samples(of: chunk.buffer),
            startFrame: Int(max(0, elapsed) * ChunkedTranscriber.sampleRate)
        )
    }

    /// Every track's frame/clock facts as of now: the microphone as the hub's
    /// delivery worker saw it, the system track as the session received it, the
    /// tap's own conversion path, and the writer's counters. A health tick, Stop
    /// and Quit keep the last recording-time snapshot; without one this computes
    /// fresh, so the accessor answers honestly before the first tick too.
    func frameShapeSnapshot() -> MeetingFrameShapes {
        if let lastFrameShapeSnapshot { return lastFrameShapeSnapshot }
        return currentFrameShapeSnapshot()
    }

    func currentFrameShapeSnapshot() -> MeetingFrameShapes {
        let now = mach_absolute_time()
        return MeetingFrameShapes(
            mic: captureHub.micFrameShape.snapshot(nowHostTime: now),
            system: systemFrameShape.snapshot(nowHostTime: now),
            systemTap: systemCapture.frameShapeSnapshot(),
        )
    }

    /// Freezes the recording-time facts, so a finished meeting's frame shape is
    /// judged against the clock the captures actually ran on rather than one
    /// that kept running after they ended.
    func refreshFrameShapeSnapshot() {
        lastFrameShapeSnapshot = currentFrameShapeSnapshot()
    }

    func reportCaptureGap() {
        guard [.recording, .transcribing].contains(meeting.status) else { return }
        var integrity = meeting.captureIntegrity ?? .init()
        integrity.markGap()
        // This is a cumulative snapshot, not a count to add again on later checks.
        integrity.missingCaptureFrames = max(integrity.missingCaptureFrames, captureDrops.snapshot.streamFrames)
        meeting.captureIntegrity = integrity
        persistMeeting()
        reportHealthIssue(.captureGap, observedAt: captureDrops.snapshot.firstLossAt)
    }

    func scheduleResourceHealthCheck(now: Date) {
        guard resourceHealthTask == nil,
              lastResourceCheck.map({ now.timeIntervalSince($0) >= MeetingResourceHealth.interval }) ?? true
        else { return }
        lastResourceCheck = now
        resourceHealthTask = Task { [weak self] in
            guard let self else { return }
            await self.checkResourceHealth(now: now)
            self.resourceHealthTask = nil
        }
    }

    /// Called by the live tick and isolated fixtures. Capacity is queried off the
    /// MainActor; no capture callback waits on a filesystem or memory query.
    func checkResourceHealth(
        now: Date = Date(), capacityForTesting: MeetingDiskCapacity? = nil,
        criticalForTesting: Bool? = nil
    ) async {
        guard meeting.status == .recording else { return }
        let began = Date()
        let directory = store.directory(for: meeting.id)
        let injectedCapacity = AppRuntimeEnvironment.isSelfTestActive ? (capacityForTesting ?? diskCapacityForTesting) : nil
        let capacity = await Task.detached(priority: .utility) {
            injectedCapacity ?? MeetingDiskCapacity.current(at: directory)
        }.value
        let saved = writer?.resourceSnapshot()
        let mic = await micTranscriber?.resourceSnapshot()
        let system = await systemTranscriber?.resourceSnapshot()
        guard meeting.status == .recording, !Task.isCancelled else { return }
        if let saved {
            lastWriterSnapshot = saved
            recordSavedAudioCoverage(saved)
        }
        refreshFrameShapeSnapshot()
        let progress = captureDrops.snapshot
        if let saved, saved.writtenFrames > lastWrittenFrames {
            lastWrittenFrames = saved.writtenFrames
            lastWriteProgressAt = now
        }
        let pressure = ModelResidencyPolicy.pressureSnapshot
        let critical = criticalForTesting ?? (pressure.level == .critical)
        let healthyCapture = progress.lastMicAt.map { now.timeIntervalSince($0) < MeetingResourceHealth.interval * 2 } ?? false
        let free = capacity.immediateBytes
        let writerRecent = lastWriteProgressAt.map {
            now.timeIntervalSince($0) < MeetingResourceHealth.stallInterval
        } ?? false
        let canRecover = saved.map { !$0.writeFailed && $0.writtenFrames > 0 } ?? false
        let pause = critical && healthyCapture && canRecover
            && writerRecent
            && (free.map { $0 >= Self.minimumFreeBytesForAudio } ?? false)
        captureDrops.setLiveTranscriptionDeferred(pause)
        liveTranscriptPaused = pause
        let input = MeetingHealthInput(
            now: now, beganAt: startedAt, disk: capacity,
            memoryIsTight: !pressure.allowsOptionalWork || critical,
            lastMicAt: progress.lastMicAt, lastSystemAt: progress.lastSystemAt,
            expectsSystem: systemAudioProblem == nil, writerPresent: saved != nil,
            writerFailed: saved?.writeFailed ?? false, lastWriteProgressAt: lastWriteProgressAt)
        let issues = MeetingResourceHealth.issues(input)
        // Risk warnings clear when the condition does. Actual loss remains persisted.
        healthWarnings.removeAll { !$0.isCaptureFailure && $0 != .audioWriteFailure
            && $0 != .savedAudioGap
            && $0 != .coverageWarning
            && $0 != .transcriptWriteFailure && $0 != .metadataWriteFailure && !issues.contains($0) }
        for issue in issues { reportHealthIssue(issue) }
        var integrity = meeting.captureIntegrity ?? .init()
        if let saved, saved.writtenFrames > 0 {
            integrity.recordCaptured(until: startedAt.addingTimeInterval(Double(saved.writtenFrames) / ChunkedTranscriber.sampleRate))
        }
        if progress.streamFrames > 0 || progress.hubBuffers > 0 {
            integrity.markGap()
            integrity.missingCaptureFrames = max(integrity.missingCaptureFrames, progress.streamFrames)
        }
        meeting.captureIntegrity = integrity
        // After the facts are written, so the verdict reads this tick's own
        // evidence rather than the previous one.
        updateCoverageWarning(
            now: now,
            isRecording: true,
            expectsSystem: systemAudioProblem == nil,
            systemTrackRequired: systemTrackRequired,
            alreadyReported: issues)
        // Numeric counts only; model/provider attribution stays in usage.jsonl.
        let queued = (mic?.queuedBytes ?? 0) + (system?.queuedBytes ?? 0)
        let active = (mic?.activeBytes ?? 0) + (system?.activeBytes ?? 0)
        let swap = MeetingResourceHealth.swapBytes()
        // The frame/clock counts travel with the existing note, so a real
        // call's numbers are recoverable afterwards: they are the measurement
        // that names the producer, and without a writer they exist only in
        // memory.
        let shapes = frameShapeSnapshot()
        let micShape = shapes.mic
        let systemShape = shapes.system
        let tapShape = shapes.systemTap
        let tapFormat = tapShape.asbdSignature
        let tapHostSeconds: TimeInterval
        if let first = tapShape.firstHostTime, let last = tapShape.lastHostTime {
            tapHostSeconds = AVAudioTime.seconds(forHostTime: last)
                - AVAudioTime.seconds(forHostTime: first)
        } else {
            tapHostSeconds = 0
        }
        let writerFrames = lastWriterSnapshot ?? MeetingAudioWriter.ResourceSnapshot(
            queuedBytes: 0, queueCapacityBytes: 0, writtenFrames: 0,
            writeFailed: false, writeInFlight: false, writeStartedAt: nil,
            missingSavedMicFrames: 0, missingSavedSystemFrames: 0,
            micRealQueuedFrames: 0, systemRealQueuedFrames: 0,
            silenceFilledMicFrames: 0, silenceFilledSystemFrames: 0,
            leadFillMicFrames: 0, leadFillSystemFrames: 0,
            systemSilentAfterSample: nil, micSilentAfterSample: nil)
        let frameParts: [String] = [
            "micBuffers=\(micShape.bufferCount)",
            "micConverted=\(micShape.convertedSamples)",
            "micExpected=\(micShape.expectedSamplesFromElapsed)",
            "micDrift=\(micShape.clockDriftSamples)",
            "micVerdict=\(micShape.verdict().rawValue)",
            "systemBuffers=\(systemShape.bufferCount)",
            "systemConverted=\(systemShape.convertedSamples)",
            "systemExpected=\(systemShape.expectedSamplesFromElapsed)",
            "systemDrift=\(systemShape.clockDriftSamples)",
            "systemVerdict=\(systemShape.verdict().rawValue)",
            "systemDeliveredBuffers=\(systemShape.deliveredBuffers)",
            "systemDeliveredSamples=\(systemShape.deliveredSamples)",
            "systemTapBuffers=\(tapShape.bufferCount)",
            "systemTapInput=\(tapShape.inputSamples)",
            "systemTapConverted=\(tapShape.convertedSamples)",
            "systemTapHostSeconds=\(tapHostSeconds)",
            "systemTapRate=\(tapFormat?.sampleRate ?? 0)",
            "systemTapChannels=\(tapFormat?.channelsPerFrame ?? 0)",
            "systemTapBytesPerFrame=\(tapFormat?.bytesPerFrame ?? 0)",
            "systemTapBufferListCount=\(tapFormat?.numberBuffers ?? 0)",
            "systemTapFormatChanges=\(tapShape.signatureTransitions)",
            "systemTapConversionErrors=\(tapShape.converterStatusCounts.error)",
            "systemTapDrift=\(tapShape.clockDriftSamples)",
            "systemTapVerdict=\(tapShape.verdict().rawValue)",
            "terminatedYields=\(micShape.terminatedYields + systemShape.terminatedYields)",
            "underCounted=\(micShape.underCountedBuffers + systemShape.underCountedBuffers + tapShape.underCountedBuffers)",
            "converterStarvation=\(systemCapture.converterStarvation)",
            "writerFrames=\(writerFrames.writtenFrames)",
            "writerSystemReal=\(writerFrames.systemRealQueuedFrames)",
            "writerMicReal=\(writerFrames.micRealQueuedFrames)",
            "writerSystemSilence=\(writerFrames.silenceFilledSystemFrames)",
            "writerMicSilence=\(writerFrames.silenceFilledMicFrames)",
            "writerSystemLead=\(writerFrames.leadFillSystemFrames)",
            "writerMicLead=\(writerFrames.leadFillMicFrames)",
        ]
        let frameNote = frameParts.joined(separator: " ")
        let note = "queuedBytes=\(queued) activeBytes=\(active) writerBytes=\(saved.map { $0.writtenFrames * 4 } ?? 0) freeBytes=\(free ?? -1) swapUsed=\(swap.used.map(String.init) ?? "unknown") swapAvailable=\(swap.available.map(String.init) ?? "unknown") pressure=\(pressure.level.rawValue) missedFrames=\(progress.streamFrames) missedBuffers=\(progress.hubBuffers) paused=\(pause ? 1 : 0) "
            + frameNote

        let span = LatencyTrace.record(.meetingResources,
            seconds: Date().timeIntervalSince(began), note: note)
        // Reuse that exact sample and the existing metadata save; no second process
        // query, timer, sample history or capture-callback work is added.
        var summary = meeting.performanceSummary
            ?? MeetingPerformanceSummary(recordingStartedAt: meeting.start)
        summary.observe(at: span.endedAt, process: span.process, queuedBytes: queued,
                        activeBytes: active, paused: pause)
        meeting.performanceSummary = summary
        persistMeeting()
    }

    @discardableResult
    func persistMeeting() -> Bool {
        let saved = store.save(meeting)
        if !saved { reportHealthIssue(.metadataWriteFailure) }
        return saved
    }

    func recordSavedAudioCoverage(
        _ saved: MeetingAudioWriter.ResourceSnapshot,
        isFinal: Bool = false
    ) {
        let hasTrim = saved.missingSavedMicFrames > 0 || saved.missingSavedSystemFrames > 0
        let systemWentSilent = saved.systemSilentAfterSample != nil
        let micWentSilent = saved.micSilentAfterSample != nil
        var integrity = meeting.captureIntegrity ?? .init()
        let wasMeasured = integrity.savedCoverageMeasured == true
        // While the meeting is recording, the writer's silence boundary says
        // "this channel is silent right now" — which a late-joining tap makes
        // true for tens of seconds. Only a finished file's boundary is a fact
        // about the recording, so only then is it written.
        if isFinal {
            integrity.recordSavedCoverage(saved)
        } else {
            integrity.savedCoverageMeasured = true
            // Both counts every time, zero included: "measured, nothing lost"
            // and "never measured" are different answers.
            integrity.missingSavedMicFrames = max(
                integrity.missingSavedMicFrames ?? 0, Int64(saved.missingSavedMicFrames))
            integrity.missingSavedSystemFrames = max(
                integrity.missingSavedSystemFrames ?? 0, Int64(saved.missingSavedSystemFrames))
        }
        // How long the recording actually was. The calendar's span is not this,
        // and a fraction of a loss has to be a fraction of the thing that was
        // recorded.
        if saved.writtenFrames > 0 {
            integrity.recordedSeconds = Double(saved.writtenFrames) / ChunkedTranscriber.sampleRate
        }
        // The facts are current even when nothing new was lost: the recording's
        // length grows with every chunk, and a guard that returned before the
        // assignment would freeze it at the first tick. They are persisted
        // with it, because the caller does not save the meeting on every tick.
        meeting.captureIntegrity = integrity
        guard !wasMeasured || hasTrim || systemWentSilent || micWentSilent else {
            persistMeeting()
            return
        }
        persistMeeting()
        if hasTrim { reportHealthIssue(.savedAudioGap) }
    }

    /// Re-evaluates what the recording actually covers, and warns once per
    /// transition (MR-02 / MR-04).
    ///
    /// The rule the audit asked for: a finished notes pass does not prove a
    /// whole recording was saved, and a live frame stream that is healthy right
    /// now does not un-make a fact established earlier. The verdict is computed
    /// from the same facts the health tick already has, so this costs no new
    /// query, timer or capture-callback work, and the warning fires at most
    /// once per state rather than once per tick.
    func updateCoverageWarning(
        now: Date,
        isRecording: Bool,
        expectsSystem: Bool,
        systemTrackRequired: Bool,
        alreadyReported: [MeetingHealthIssue] = []
    ) {
        let evidence = MeetingCaptureCoverage.evidence(
            from: self,
            startedAt: startedAt,
            now: now,
            lastMicAt: captureDrops.snapshot.lastMicAt,
            lastSystemAt: captureDrops.snapshot.lastSystemAt,
            expectsSystem: expectsSystem,
            systemTrackRequired: systemTrackRequired,
            isRecording: isRecording,
            recordedSeconds: meeting.captureIntegrity?.recordedSeconds)
        let verdict = MeetingCaptureCoverage.verdict(for: evidence)
        defer { lastCoverageVerdict = verdict }
        if case .complete = verdict { coverageMessage = nil }
        if case .unknown = verdict, !isRecording { coverageMessage = nil }
        // A delivery fact is persisted whether or not anyone is watching: the
        // meeting's own record has to carry it, so a later reader — the notes
        // pass, the meeting list — can see it without being told.
        persistDeliveryFact(verdict: verdict)
        guard let alert = MeetingCaptureCoverage.shouldWarn(
            previous: lastCoverageVerdict, current: verdict, now: now)
        else { return }
        coverageMessage = alert.message
        // The health issues already carry this condition in their own words.
        // Two banners and two notifications for one stall is noise, and the
        // person reading them stops reading either.
        let alreadySaid = alreadyReported.contains(.systemStalled)
            || alreadyReported.contains(.microphoneStalled)
        guard !alreadySaid else { return }
        reportHealthIssue(.coverageWarning, observedAt: nil)
        // The specific sentence supersedes the generic body: the live pane
        // shows both, and the generic one says less.
        healthWarnings.removeAll { $0 == .coverageWarning }
    }

    /// Records a delivery stall as a durable fact, so "the other speakers
    /// stopped arriving" survives the process that saw it.
    func persistDeliveryFact(verdict: MeetingCaptureCoverage.Verdict) {
        // Only a stall is a delivery fact. A partial caused by a saved loss is
        // a different kind of fact, and recording it as a delivery stop would
        // tell the notes that the conversation's order is uncertain when what
        // happened is that some audio was not saved.
        guard case .stalled(let track) = verdict, let track else { return }
        // The position of the loss is where the track last delivered, which does
        // not move once the track has stopped. A boundary derived from the
        // writer's cursor would change on every tick, and the warning list with
        // it.
        let lastAt = track == .system
            ? captureDrops.snapshot.lastSystemAt
            : captureDrops.snapshot.lastMicAt
        let atSample = Int64(max(0, (lastAt ?? startedAt)
            .timeIntervalSince(startedAt) * Double(ChunkedTranscriber.sampleRate)))
        var integrity = meeting.captureIntegrity ?? .init()
        let kind: MeetingCoverageWarningKind = track == .system ? .systemStalled : .micStalled
        let warning = MeetingCaptureCoverageWarning(track: track, kind: kind, atSample: atSample)
        // Keyed on the track and the kind, not on the position: the position
        // moves while the track is alive, and keying on it would append a
        // warning on every tick.
        guard !(integrity.coverageWarnings ?? []).contains(where: {
            $0.track == track && $0.kind == kind
        }) else { return }
        integrity.addCoverageWarning(warning)
        meeting.captureIntegrity = integrity
        persistMeeting()
    }

    func reportHealthIssue(_ issue: MeetingHealthIssue, observedAt: Date? = nil) {
        if issue == .audioWriteFailure {
            var integrity = meeting.captureIntegrity ?? .init()
            integrity.markAudioWriteFailure()
            meeting.captureIntegrity = integrity
            persistMeeting()
        }
        if issue.isCaptureFailure {
            var integrity = meeting.captureIntegrity ?? .init()
            integrity.markGap()
            meeting.captureIntegrity = integrity
            persistMeeting()
        }
        guard !healthWarnings.contains(issue) else { return }
        healthWarnings.append(issue)
        if issue.isCaptureFailure || issue == .audioWriteFailure || issue == .transcriptWriteFailure {
            audioProblem = issue.message
        }
        Notifications.shared.postMeetingProblem(meeting: meeting, issue: issue)
        LatencyTrace.record(.meetingHealthWarning,
            seconds: observedAt.map { max(0, Date().timeIntervalSince($0)) } ?? 0,
            note: "kind=\(issue.rawValue) delayMeasured=\(observedAt == nil ? 0 : 1)")
    }

    /// Provisional window text for the live UI / `TranscriptBus`. Cleared when a final
    /// segment from the same track arrives.
    func setProvisional(_ event: TranscriptEvent) {
        provisionalText[event.source] = event.text
        if let id = event.provisionalID {
            openProvisionalIDs[event.source] = id
        }
        // Speech end (window `end` on the recording clock) → visible provisional.
        let lag = max(0, Date().timeIntervalSince(startedAt) - event.end)
        LatencyTrace.record(
            .meetingSpeechToPartial,
            seconds: lag,
            note: event.source.rawValue
        )
        Task { await TranscriptBus.shared.publish(event) }
    }

    /// Segments arrive from two transcribers, so they are inserted by time rather than
    /// appended: the system track can finish a window that started before one the mic track
    /// has already delivered.
    func add(_ segment: TranscriptSegment) {
        lastSpeechAt = Date()
        let incoming = ActivationController.shared.handleWake(in: segment)
        // M-16c: the ordered insert and the file write travel together, so the write
        // throttle cannot be exercised apart from the write it governs. `add` and
        // `--selftest-meeting-resume` come through this one method.
        insertSegment(incoming, now: transcriptNow)
        provisionalText[incoming.source] = nil
        let provisionalID = openProvisionalIDs.removeValue(forKey: incoming.source)

        let speechLag = max(0, Date().timeIntervalSince(startedAt) - incoming.end)
        LatencyTrace.record(
            .meetingSpeechToFinal,
            seconds: speechLag,
            note: incoming.source.rawValue
        )

        let candidatesBefore = MeetingContextStore.shared.current?.candidateActions.count ?? 0
        let contextTrace = LatencyTrace.start(.meetingTranscriptToContext)
        MeetingContextStore.shared.ingest([incoming], meeting: meeting)
        contextTrace.end(note: incoming.source.rawValue)
        let candidatesAfter = MeetingContextStore.shared.current?.candidateActions.count ?? 0
        if candidatesAfter > candidatesBefore {
            // Phrase → candidate is measured here. Candidate → card is measured at the
            // IslandState hand-off, after a card has actually been proposed.
            let phraseLag = max(0, Date().timeIntervalSince(startedAt) - incoming.end)
            LatencyTrace.record(
                .meetingActionPhraseToCandidate,
                seconds: phraseLag,
                note: incoming.source.rawValue
            )
        }

        Task {
            await TranscriptBus.shared.publish(
                TranscriptEvent(
                    meetingID: meeting.id,
                    source: incoming.source,
                    text: incoming.text,
                    start: incoming.start,
                    end: incoming.end,
                    isFinal: true,
                    provisionalID: provisionalID
                )
            )
        }
    }

    /// M-16c: one segment into the ordered transcript, and the decision about the file.
    ///
    /// The transcript is a crash record, so it is written on a throttle rather than on
    /// every segment — `TranscriptSaveThrottle` — and every exit path flushes it. The
    /// insert and the write are one call because a segment that is not in the file yet
    /// is exactly what the throttle is counting.
    func insertSegment(_ segment: TranscriptSegment, now: Date) {
        let index = segments.firstIndex { $0.start > segment.start } ?? segments.endIndex
        segments.insert(segment, at: index)
        let clock = now.timeIntervalSince1970
        transcriptThrottle.markPending()
        guard transcriptThrottle.shouldWrite(at: clock) else {
            armTrailingTranscriptWrite()
            return
        }
        writeTranscript(at: clock)
    }

    /// M-16c: the newest segment is on disk within one interval, even when nothing else
    /// is said. Without it a meeting that went quiet after a throttled segment would keep
    /// that segment in memory only, and a crash an hour later would lose it.
    func armTrailingTranscriptWrite() {
        guard transcriptTrailingWrite == nil else { return }
        let wait = TranscriptSaveThrottle.secondsUntilDue(
            now: transcriptNow.timeIntervalSince1970,
            lastWrite: transcriptThrottle.lastWrite
        )
        transcriptTrailingWrite = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled else { return }
            self.transcriptTrailingWrite = nil
            guard self.transcriptThrottle.pending else { return }
            self.writeTranscript(at: self.transcriptNow.timeIntervalSince1970)
        }
    }

    /// M-16c: the only place a live meeting writes `transcript.json`.
    ///
    /// A trailing write armed for an earlier segment must not outlive this one: the M-01
    /// final pass overwrites `transcript.json` with long-window finals, and a late write
    /// of the live tier would put the shorter one back.
    func writeTranscript(at clock: TimeInterval) {
        transcriptTrailingWrite?.cancel()
        transcriptTrailingWrite = nil
        let trace = LatencyTrace.start(.meetingTranscriptWrite)
        let saved = store.saveTranscript(segments, for: meeting.id)
        trace.end(note: "segments=\(segments.count)")
        transcriptThrottle.recordWrite(at: clock)
        if saved, let end = segments.map(\.end).max() {
            var integrity = meeting.captureIntegrity ?? .init()
            integrity.recordCaptured(until: startedAt.addingTimeInterval(end))
            meeting.captureIntegrity = integrity
            persistMeeting()
        }
        if !saved {
            transcriptThrottle.markPending()
            armTrailingTranscriptWrite()
            reportHealthIssue(.transcriptWriteFailure)
        }
    }

    /// M-16c: every exit path — `stop`, `endAbruptly` and `abort` — writes the file
    /// whatever the throttle thought. A meeting that is over must be on disk: the
    /// pipeline reads it next, and the next launch resumes from it.
    func flushTranscript() {
        transcriptThrottle.markPending()
        writeTranscript(at: transcriptNow.timeIntervalSince1970)
    }

    /// Test-only (`--selftest-meeting-resume`, M-16c): one segment through the ordered
    /// insert and the throttled write, with no capture, no bus, no context store and no
    /// model — the two things M-16c governs, driven directly. `add` calls the same pair.
    func insertSegmentForTesting(_ segment: TranscriptSegment) {
        insertSegment(segment, now: transcriptNow)
    }

    func abort(reason: String) async {
        tapRetry?.cancel()
        tapRetry = nil
        resourceHealthTask?.cancel()
        resourceHealthTask = nil
        captureHub.unsubscribe(.meeting)
        systemCapture.stop()
        clock?.cancel()
        clock = nil
        captureDrops.markClosing()
        micContinuation?.finish()
        systemContinuation?.finish()
        micDrain?.cancel()
        systemDrain?.cancel()
        await micTranscriber?.cancel()
        await systemTranscriber?.cancel()
        micTranscriber = nil
        systemTranscriber = nil
        writer = nil
        meeting.status = .failed(reason)
        meeting.end = Date()
        // M-16c: the third exit path. A start that failed still has a folder, and a
        // segment that reached `add` before the failure is still a crash record.
        flushTranscript()
        persistMeeting()
    }
}
