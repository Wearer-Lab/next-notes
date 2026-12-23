import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation
import Observation

#if DEBUG || NEXTNOTES_SELFTEST
extension AgentCaptureController {
    enum NativeInputFixtureMode: String, CaseIterable {
        case cold
        case precommit
        case overlap
    }

    /// Start with coldOnly=true to retain the original one-WAV native red first.
    /// ColdOnly=false additionally requires the two genuine B-preservation cases.
    static func runNativeInputProducerFixtureSelfTest(first: URL, second: URL,
        coldOnly: Bool = true) async -> [String] {
        guard SelfTest.isRunning else { return ["input producer fixture requires isolated self-test mode"] }
        var failures: [String] = []
        let modes = coldOnly ? [NativeInputFixtureMode.cold] : NativeInputFixtureMode.allCases
        for mode in modes {
            if Task.isCancelled {
                failures.append("input producer conductor cancelled before \(mode.rawValue)")
                break
            }
            let result = await runNativeInputProducerCase(mode, first: first, second: second)
            failures += result.failures
            if !result.cleanupComplete { break }
        }
        return failures
    }

    static func runNativeInputProducerCase(_ mode: NativeInputFixtureMode,
        first: URL, second: URL) async -> (failures: [String], cleanupComplete: Bool) {
        let capture = AgentCaptureController.shared
        let previousHandler = capture.turnHandlerForTesting
        var failures: [String] = []
        var probe: VoiceInputProducerProbe?
        var secondFeed: Task<Void, Error>?
        var turns: [(text: String, source: EndpointSource)] = []
        let label = "input.\(mode.rawValue)"

        @MainActor func require(_ value: Bool, _ message: String) {
            if !value { failures.append("\(label): \(message)") }
        }
        @MainActor func wait(_ name: String, seconds: TimeInterval,
            until condition: @escaping @MainActor () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
            while !condition() {
                if Task.isCancelled {
                    failures.append("\(label): cancelled waiting for \(name)")
                    return false
                }
                if ContinuousClock.now >= deadline {
                    failures.append("\(label): bounded wait expired for \(name)")
                    return false
                }
                // Test conductor polling only; no production wait or endpoint change.
                do { try await Task.sleep(for: .milliseconds(5)) }
                catch {
                    failures.append("\(label): cancelled polling \(name)")
                    return false
                }
            }
            return true
        }
        @MainActor func events(_ kind: String) -> [VoiceInputProducerProbe.Event] {
            probe?.snapshot().filter { $0.kind == kind } ?? []
        }
        @MainActor func haveCompleteProcessCoverage() -> Bool {
            let captured = events("captured").compactMap(\.input)
            let processed = events("process.end").compactMap(\.input)
            let coveredSequences = Set(processed.map(\.sequence))
            return !captured.isEmpty && captured.allSatisfy { coveredSequences.contains($0.sequence) }
        }
        @MainActor func settled() -> Bool {
            haveCompleteProcessCoverage()
                && events("callback.eou").count == events("callback.eou.handled").count
                && capture.modelEOUAt == nil && capture.activeTurnTask == nil
        }

        // No async defer: release holders synchronously, then await all cleanup
        // below the do/catch, before restoring the previous handler.
        do {
            let newProbe = try await capture.beginInputProducerFixtureForTesting(
                wav: first, holdPrepare: mode != .overlap,
                holdFirstCommit: mode != .cold) { text in
                    turns.append((text, capture.lastEndpoint))
                }
            probe = newProbe
            guard let format = capture.fileCaptureFormat,
                format.commonFormat == .pcmFormatFloat32, format.sampleRate == 16_000,
                format.channelCount == 1, !format.isInterleaved else {
                throw NativeInputFixtureError.stage("actual capture format was not Float32/16000/mono")
            }
            let preparationEvent = mode == .overlap ? "prepare.ready" : "prepare.held"
            guard await wait(preparationEvent, seconds: 90,
                until: { !events(preparationEvent).isEmpty }) else {
                throw NativeInputFixtureError.stage("native preparation checkpoint unavailable")
            }
            capture.startInputProducerFixtureFeedForTesting()

            if mode == .cold {
                guard await wait("first actual VAD commit", seconds: 12,
                    until: { !turns.isEmpty }) else {
                    throw NativeInputFixtureError.stage("actual Apple/VAD initial commit absent")
                }
                require(turns.count == 1, "first input committed \(turns.count) times before decoder release")
                require(turns.first?.source == .vad, "initial endpoint was not actual VAD fallback")
                guard await wait("unchanged first WAV/tail completion", seconds: 8,
                    until: { capture.fileFeedCompletedAt != nil }) else {
                    throw NativeInputFixtureError.stage("first WAV did not finish")
                }
                if let feed = capture.fileSessionProgress.feed { await feed.value }
                require(!events("reset.requested").isEmpty,
                    "first commit did not queue an actual detector reset behind preparation")
                newProbe.releasePrepare()
            } else {
                guard await wait("first selected commit held", seconds: 12,
                    until: { !events("commit.selected").isEmpty }) else {
                    throw NativeInputFixtureError.stage("real endpoint did not select first commit")
                }
                require(events("commit.emitted").isEmpty, "first commit was not held")
                secondFeed = Task { @MainActor in
                    defer { newProbe.record("second.feed.completed") }
                    try await capture.feedInputProducerFixtureSecondForTesting(wav: second)
                }
                guard await wait("B captured before A commit", seconds: 5,
                    until: { events("captured").contains { $0.input?.second == true } }) else {
                    throw NativeInputFixtureError.stage("precommit B buffer absent")
                }
                if mode == .overlap {
                    guard await wait("first B frame inside actual decoder suffix", seconds: 8,
                        until: { nativeInputSuffixContainsFirstB(newProbe.snapshot()) }) else {
                        throw NativeInputFixtureError.stage("retained 80 ms overlap was not exercised")
                    }
                }
                newProbe.releaseCommit()
                newProbe.releasePrepare()
                guard await wait("unchanged second WAV/tail completion", seconds: 15,
                    until: { !events("second.feed.completed").isEmpty }) else {
                    throw NativeInputFixtureError.stage("second WAV did not finish")
                }
                if let secondFeed { try await secondFeed.value }
            }

            guard await wait("actual native EOU", seconds: 30,
                until: { !events("native.eou").isEmpty }) else {
                throw NativeInputFixtureError.stage("native EOU absent; no scripted substitute")
            }
            guard await wait("actual decoder/EOU/handler drain", seconds: 30,
                until: { settled() }) else {
                throw NativeInputFixtureError.stage("native input/callback delivery did not settle")
            }
            await capture.waitForActiveTurnForTesting()
            require(capture.fileFeedFailure == nil, "first file feed failed")
            require(capture.eouDroppedChunks == 0, "actual backlog dropped \(capture.eouDroppedChunks) chunks")
            require(events("capture.format.invalid").isEmpty, "delivered PCM broke canonical format")
            require(events("process.failed").isEmpty, "native processing failed; failed input cannot count as completed coverage")
            let trace = newProbe.snapshot()
            failures += validateNativeInputFrameTrace(trace, label: label)
            require(turns.first?.text.lowercased().contains("haiku") == true,
                "actual first transcript lost the fixture's haiku request")

            if mode == .cold {
                require(turns.count == 1, "original single WAV committed \(turns.count) turns")
                require(events("commit.emitted").count == 1,
                    "old decoded input reached the actual emit/reset producer again")
                if let firstCommit = events("commit.emitted").first {
                    require(events("native.eou").contains {
                        guard let input = $0.input else { return false }
                        return !input.second && input.frames.upperBound <= firstCommit.capturedEnd
                    }, "native endpoint did not cover an actual precommit input process interval")
                } else {
                    require(false, "first commit's captured boundary missing")
                }
            } else {
                require(turns.count == 2, "two input files committed \(turns.count) turns")
                let secondText = turns.dropFirst().first?.text.lowercased() ?? ""
                require(secondText.contains("wait") && secondText.contains("stop speaking"),
                    "native B did not retain its initial Wait and stop-speaking request")
                require(turns.dropFirst().first?.source == .localEOU,
                    "B endpoint was not native local EOU; Apple/VAD wording is not native preservation")
                let commitIndices = trace.indices.filter { trace[$0].kind == "commit.emitted" }
                if commitIndices.count >= 2 {
                    let secondCommit = commitIndices[1]
                    require(trace[..<secondCommit].contains {
                        $0.kind == "native.eou" && $0.input?.second == true
                    }, "no actual B-associated native endpoint preceded B commit")
                } else {
                    require(false, "second emitted commit missing for native B causality")
                }
                let firstB = events("captured").compactMap(\.input).first { $0.second }
                let selected = events("commit.selected").first
                let emitted = events("commit.emitted").first
                if let firstB, let selected, let emitted {
                    require(selected.capturedEnd <= firstB.frames.lowerBound
                        && firstB.frames.lowerBound < firstB.frames.upperBound
                        && firstB.frames.upperBound <= emitted.capturedEnd,
                        "frame trace did not prove B arrived after A selection but before A commit")
                } else {
                    require(false, "actual precommit B/selection/emission frame evidence missing")
                }
                if mode == .overlap {
                    failures += validateNativeInputResetSuffix(trace, label: label)
                }
            }
            SelfTest.diagnostic("NATIVE_INPUT_CASE=\(mode.rawValue) commits=\(turns.count) "
                + "nativeEOU=\(events("native.eou").count) captures=\(events("captured").count) "
                + "processed=\(events("process.end").count) resetGrants=\(events("reset.granted").count)")
            for event in trace where event.kind != "captured" && event.kind != "process.begin" {
                let interval = event.input.map { "\($0.frames.lowerBound)..<\($0.frames.upperBound)" } ?? "none"
                SelfTest.diagnostic("NATIVE_INPUT_EVENT=\(mode.rawValue):\(event.kind) "
                    + "processInput=\(interval) epoch=\(event.epoch.map(String.init) ?? "none") "
                    + "capturedEnd=\(event.capturedEnd)")
            }
        } catch {
            failures.append("\(label): \(error.localizedDescription)")
        }

        // Every exit, including cancellation/failed preparation, releases both
        // continuations before awaiting feed/decoder cleanup. No fire-and-forget defer.
        // The cleanup method snapshots task handles before releasing either
        // holder, ends the session, then bounds their actual completion joins.
        let cleanupFailures = await capture.endInputProducerFixtureForTesting(secondFeed: secondFeed)
        failures += cleanupFailures.map { "\(label): \($0)" }
        capture.turnHandlerForTesting = previousHandler
        return (failures, cleanupFailures.isEmpty)
    }

    enum NativeInputFixtureError: Error, LocalizedError {
        case stage(String)
        var errorDescription: String? {
            switch self { case .stage(let message): return message }
        }
    }

    static func validateNativeInputFrameTrace(_ trace: [VoiceInputProducerProbe.Event],
        label: String) -> [String] {
        let captured = trace.filter { $0.kind == "captured" }.compactMap(\.input)
        let processed = trace.filter { $0.kind == "process.end" }.compactMap(\.input)
        guard !captured.isEmpty else { return ["\(label): no canonical captured intervals"] }
        var failures: [String] = []
        var nextFrame = 0
        var previousSequence: Int?
        for input in captured {
            if input.frames.lowerBound != nextFrame || input.frames.isEmpty {
                failures.append("\(label): noncontiguous/empty actual capture interval \(input.sequence)")
            }
            if let previousSequence, input.sequence != previousSequence + 1 {
                failures.append("\(label): actual capture sequence discontinuity")
            }
            nextFrame = input.frames.upperBound
            previousSequence = input.sequence
            if !processed.contains(where: { $0.sequence == input.sequence && $0.frames == input.frames }) {
                failures.append("\(label): captured interval \(input.sequence) never completed actual processing")
            }
        }
        if processed.contains(where: { item in !captured.contains { $0.sequence == item.sequence && $0.frames == item.frames } }) {
            failures.append("\(label): processing claimed an interval not captured by the real delivery closure")
        }
        return failures
    }

    /// Computes only the inspected manager's retained PCM suffix, never a
    /// spoken utterance end or token timestamp. Reset/format/discontinuity invalidate origin.
    static func nativeInputSuffix(_ trace: ArraySlice<VoiceInputProducerProbe.Event>) -> Range<Int>? {
        let lastReset = trace.lastIndex { $0.kind == "reset.completed" }
        let afterReset = lastReset.map { trace.index(after: $0) } ?? trace.startIndex
        let inputs = trace[afterReset...].filter { $0.kind == "process.end" }.compactMap(\.input)
        guard let first = inputs.first, let last = inputs.last else { return nil }
        var next = first.frames.lowerBound
        for input in inputs {
            guard input.frames.lowerBound == next else { return nil }
            next = input.frames.upperBound
        }
        let count = last.frames.upperBound - first.frames.lowerBound
        let shifts = count < 2_560 ? 0 : 1_280 * (1 + (count - 2_560) / 1_280)
        return (first.frames.lowerBound + shifts)..<last.frames.upperBound
    }

    static func nativeInputSuffixContainsFirstB(_ trace: [VoiceInputProducerProbe.Event]) -> Bool {
        guard let firstB = trace.first(where: { $0.kind == "captured" && $0.input?.second == true })?.input,
            let suffix = nativeInputSuffix(trace[...]) else { return false }
        return suffix.contains(firstB.frames.lowerBound)
            && trace.contains { $0.kind == "process.end" && $0.input?.sequence == firstB.sequence }
    }

    static func validateNativeInputResetSuffix(_ trace: [VoiceInputProducerProbe.Event],
        label: String) -> [String] {
        let secondInputs = trace.filter { $0.kind == "captured" }.compactMap(\.input).filter(\.second)
        var exercised = false
        var failures: [String] = []
        for index in trace.indices where trace[index].kind == "reset.granted" {
            guard let suffix = nativeInputSuffix(trace[..<index]) else { continue }
            for input in secondInputs {
                let low = max(input.frames.lowerBound, suffix.lowerBound)
                let high = min(input.frames.upperBound, suffix.upperBound)
                guard low < high else { continue }
                exercised = true
                // The original reset clears this real buffered PCM. A correct
                // implementation must avoid clearing it or truthfully replay it.
                // Future reset-preserves-buffer implementations need their real
                // producer observation here; no unverified preservation marker passes.
                let later = trace[(index + 1)...].filter { $0.kind == "process.end" }.compactMap(\.input)
                var cursor = low
                for replay in later.sorted(by: { $0.frames.lowerBound < $1.frames.lowerBound }) {
                    if replay.frames.lowerBound <= cursor && replay.frames.upperBound > cursor {
                        cursor = min(high, replay.frames.upperBound)
                    }
                }
                if cursor < high {
                    failures.append("\(label): actual reset cleared B suffix \(low)..<\(high) without input resubmission")
                }
            }
        }
        if !exercised {
            failures.append("\(label): no reset of B's actual 80 ms suffix observed; preservation mechanism remains unverified")
        }
        return failures
    }
}

#endif
