#if DEBUG || NEXTNOTES_SELFTEST
import Foundation

/// COMMON positive control only: two pause/resume cycles through the actual pure reducer.
/// No new status name, native receipt, singleton, physical backing or effect is invented.
enum VoicePlaybackRepeatResumeSelfTest {
    static func originalCases(check: (String, Bool) -> Void) {
        let session = UUID(uuidString: "00000000-0000-0000-0000-000000000020")!
        let output = OutputID(raw: 20)
        let first = TurnID(raw: 21), second = TurnID(raw: 22)
        let task = TaskID("repeat-resume-fixture")
        for initialHeard in [false, true] {
            var state = VoiceSessionState()
            func apply(_ event: VoiceEvent, at milliseconds: Int64) -> [VoiceCommand] {
                let next = VoiceSessionReducer.reduce(state, event,
                    at: .init(milliseconds: milliseconds))
                state = next.0
                return next.1
            }
            _ = apply(.sessionOpened(sessionID: session), at: 0)
            _ = apply(.outputQueued(output, .delivery([task])), at: 100)
            if initialHeard { _ = apply(.playback(output, .firstAudio), at: 110) }
            _ = apply(.task(.deliveryQueued(count: 1)), at: 120)
            check("repeat resume: initial output/history binding heard=\(initialHeard)",
                state.phase == .open && state.output?.id == output
                    && state.output?.heard == initialHeard && state.floor == .free && !state.effectsHeld)

            let pause1 = apply(.interruption(.provisional(first)), at: 200)
            check("repeat resume: first provisional pauses current output heard=\(initialHeard)",
                state.output?.status == .paused && state.output?.heard == initialHeard
                    && state.floor == .userProvisional(first) && state.effectsHeld
                    && state.island == .listening && pause1.filter { $0 == .pauseOutput(output) }.count == 1)
            let resume1 = apply(.inputDiscarded(first, .backchannel), at: 210)
            check("repeat resume: first discard releases floor and requests exactly same output heard=\(initialHeard)",
                state.output?.id == output && state.output?.status != .paused
                    && state.output?.heard == initialHeard && state.floor == .free && !state.effectsHeld
                    && resume1.filter { $0 == .resumeOutput(output) }.count == 1)

            // No fresh playback event occurs between the physical resume request and
            // the next provisional input. Current guard must pause any non-paused phase.
            let pause2 = apply(.interruption(.provisional(second)), at: 300)
            check("repeat resume: second provisional re-pauses current resumed output heard=\(initialHeard)",
                state.output?.id == output && state.output?.status == .paused
                    && state.output?.heard == initialHeard && state.floor == .userProvisional(second)
                    && state.effectsHeld && state.island == .listening
                    && pause2.filter { $0 == .pauseOutput(output) }.count == 1)
            let repeated = apply(.interruption(.provisional(second)), at: 310)
            check("repeat resume: repeated paused provisional does not duplicate pause heard=\(initialHeard)",
                state.output?.id == output && state.output?.status == .paused
                    && state.floor == .userProvisional(second) && state.effectsHeld
                    && repeated.isEmpty)
            let beforeStale = state
            let stale = apply(.inputDiscarded(first, .backchannel), at: 320)
            check("repeat resume: stale first discard cannot release second floor/hold heard=\(initialHeard)",
                state == beforeStale && stale.isEmpty)
            let resume2 = apply(.inputDiscarded(second, .backchannel), at: 330)
            check("repeat resume: second discard keeps history and requests same output heard=\(initialHeard)",
                state.output?.id == output && state.output?.status != .paused
                    && state.output?.heard == initialHeard && state.floor == .free && !state.effectsHeld
                    && resume2.filter { $0 == .resumeOutput(output) }.count == 1)

            let finish = apply(.playback(output, .finished), at: 400)
            check("repeat resume: actual reducer finish clears output and starts quiet window heard=\(initialHeard)",
                state.output == nil && state.floor == .free && !state.effectsHeld
                    && state.lastOutputEndAt == .init(milliseconds: 400)
                    && state.quietUntil == .init(milliseconds: 750)
                    && finish.contains(.scheduleTimer(.quietWindow, after: AgentDeliveryTiming.quietWindow)))
            let delivery = apply(.timer(.quietWindow), at: 751)
            check("repeat resume: existing delivery eligibility opens after cleared output heard=\(initialHeard)",
                state.deliveryWindowOpen(now: .init(milliseconds: 751))
                    && delivery.filter { $0 == .openDeliveryWindow }.count == 1)
            _ = apply(.sessionClosed(.done), at: 800)
            check("repeat resume: session close keeps output/floor/effects clear heard=\(initialHeard)",
                state.phase == .closed && state.output == nil && state.floor == .free && !state.effectsHeld)
        }
    }
}
#endif
