#if DEBUG || NEXTNOTES_SELFTEST
import Foundation

extension CleanupRouter {
    static func incrementalFailures() async -> [String] {
        var failures: [String] = []
        let rules: @Sendable (String) -> String = { RuleBasedFormatter().apply($0) }
        // A pre-clean is a task the hold hands over rather than a value it already has, so
        // a case that asserts *which* calls were made has to let them land first. The
        // key-up pass does exactly this, under its own grace; the cases are doing the same
        // thing deliberately, so that "the hold tidied this and nothing else" is a fact
        // about the calls rather than about how fast a fake is.
        let settle: (CleanupHead) async -> Void = { head in
            for task in head.cleaned { _ = await task.value }
        }

        let alpha = "A one."
        let bravo = "B two."
        let charlie = "C three."
        let delta = "D four"

        // a. Four partials, one group closed during the hold, and a key-up pass that
        //    reaches the model for the tail alone. `minClose: 3` on two-word sentences is
        //    the same shape as production's fifteen on a thirty-seven word dictation.
        do {
            let log = CallLogBox()
            let fake = UppercasingFormatter(log: log)
            let session = IncrementalCleanupSession(
                semantic: fake, rules: rules, maxWords: 120, minClose: 3
            )
            let final = "\(alpha) \(bravo) \(charlie) \(delta)"
            for partial in [alpha, "\(alpha) \(bravo)", "\(alpha) \(bravo) \(charlie)", final] {
                await session.notePartial(partial)
            }
            let head = await session.head()
            await settle(head)
            if head.stageA != ["\(alpha) \(bravo)"] {
                failures.append(
                    "  incremental: the closed group was \(quoted(head.stageA)), expected "
                        + "[\"\(alpha) \(bravo)\"]"
                )
            }
            if head.rawPrefix != "\(alpha) \(bravo)" {
                failures.append(
                    "  incremental: the head's prefix was \(quoted(head.rawPrefix)), expected "
                        + "\"\(alpha) \(bravo)\""
                )
            }
            let duringHold = await log.calls
            if duringHold != ["\(alpha) \(bravo)"] {
                failures.append(
                    "  incremental: the hold tidied \(quoted(duringHold)), expected the closed "
                        + "group and nothing else"
                )
            }

            let trace = CleanupTrace()
            let output = await CleanupRouter(semantic: fake, engine: .apple, trace: trace)
                .format(final, head: head)
            let atKeyUp = await log.calls
            if atKeyUp.count != duringHold.count + 1 {
                failures.append(
                    "  incremental: the key-up pass made \(atKeyUp.count - duringHold.count) "
                        + "model call(s), expected 1"
                )
            }
            if atKeyUp.last != "\(charlie) \(delta)." {
                failures.append(
                    "  incremental: the key-up pass tidied \(quoted(atKeyUp.last)), expected "
                        + "the tail only"
                )
            }
            let control = await CleanupRouter(semantic: fake, engine: .apple).format(final)
            if output != control {
                failures.append(
                    "  incremental: the tidied text was \(quoted(output)), not what one pass "
                        + "produced (\(quoted(control))"
                )
            }
            if trace.snapshot.precleanedGroups != 1 {
                failures.append(
                    "  incremental: the record says \(String(describing: trace.snapshot.precleanedGroups)) "
                        + "group(s) were pre-cleaned, expected 1"
                )
            }
            if trace.snapshot.precleanFallback != nil {
                failures.append(
                    "  incremental: a hold whose prefix matched recorded a fallback "
                        + "(\(trace.snapshot.precleanFallback ?? "nil"))"
                )
            }
        }

        // b. A later partial revised a sentence that had been tidied already. The group is
        //    stale, so the whole transcript is cleaned as one pass and the record says why.
        do {
            let log = CallLogBox()
            let fake = UppercasingFormatter(log: log)
            let session = IncrementalCleanupSession(
                semantic: fake, rules: rules, maxWords: 120, minClose: 3
            )
            for partial in [alpha, "\(alpha) \(bravo)", "\(alpha) \(bravo) \(charlie)"] {
                await session.notePartial(partial)
            }
            let head = await session.head()
            await settle(head)
            let revised = "\(alpha) B too. \(charlie)"
            let trace = CleanupTrace()
            let output = await CleanupRouter(semantic: fake, engine: .apple, trace: trace)
                .format(revised, head: head)
            let control = await CleanupRouter(semantic: fake, engine: .apple).format(revised)
            if output != control {
                failures.append(
                    "  incremental: a revised sentence changed the tidied text — \(quoted(output)) "
                        + "against the one-pass \(quoted(control))"
                )
            }
            if trace.snapshot.precleanFallback == nil {
                failures.append("  incremental: a revised sentence recorded no precleanFallback")
            }
            if trace.snapshot.precleanedGroups != nil {
                failures.append(
                    "  incremental: a revised sentence still reported "
                        + "\(String(describing: trace.snapshot.precleanedGroups)) pre-cleaned group(s)"
                )
            }
        }

        // c. The grouping, including the rule the chunker's does not have: a group also
        //    closes when the next stable sentence would overflow it, *below* the minimum.
        //    `minClose: 8` with two-word sentences and `maxWords: 5` is the only way to tell
        //    the two apart, and the first group closes at four words because of it.
        do {
            let log = CallLogBox()
            let fake = UppercasingFormatter(log: log)
            let session = IncrementalCleanupSession(
                semantic: fake, rules: rules, maxWords: 5, minClose: 8
            )
            let one = "A one."
            let two = "B two."
            let three = "C three."
            let four = "D four."
            let five = "E five."
            let partials = [
                "\(one) \(two)",
                "\(one) \(two) \(three) \(four)",
                "\(one) \(two) \(three) \(four) \(five)",
                "\(one) \(two) \(three) \(four) \(five) F six."
            ]
            for partial in partials { await session.notePartial(partial) }
            let head = await session.head()
            await settle(head)
            if head.stageA != ["\(one) \(two)", "\(three) \(four)"] {
                failures.append(
                    "  incremental: the greedy groups were \(quoted(head.stageA)), expected "
                        + "[\"\(one) \(two)\", \"\(three) \(four)\"]"
                )
            }
            let final = partials[2]
            let trace = CleanupTrace()
            _ = await CleanupRouter(semantic: fake, engine: .apple, trace: trace)
                .format(final, head: head)
            let calls = await log.calls
            if calls.last != five {
                failures.append(
                    "  incremental: the key-up pass tidied \(quoted(calls.last)), expected "
                        + "\"\(five)\" after the two pre-cleaned groups"
                )
            }
            if trace.snapshot.precleanedGroups != 2 {
                failures.append(
                    "  incremental: the record says \(String(describing: trace.snapshot.precleanedGroups)) "
                        + "group(s) were pre-cleaned, expected 2"
                )
            }
        }

        // d. A hold whose every finished sentence was already tidied: the remainder is
        //    empty, the key-up pass never reaches the model, and the text is unchanged.
        do {
            let log = CallLogBox()
            let fake = UppercasingFormatter(log: log)
            let session = IncrementalCleanupSession(
                semantic: fake, rules: rules, maxWords: 120, minClose: 3
            )
            let first = "Alpha beta gamma."
            let second = "Delta epsilon zeta."
            for partial in [first, "\(first) \(second)"] {
                await session.notePartial(partial)
            }
            let head = await session.head()
            await settle(head)
            let beforeKeyUp = await log.calls.count
            let trace = CleanupTrace()
            let output = await CleanupRouter(semantic: fake, engine: .apple, trace: trace)
                .format(first, head: head)
            if await log.calls.count != beforeKeyUp {
                failures.append(
                    "  incremental: the key-up pass reached the model with nothing left to tidy"
                )
            }
            if output != first.uppercased() {
                failures.append(
                    "  incremental: a fully pre-cleaned hold produced \(quoted(output)), "
                        + "expected \(quoted(first.uppercased()))"
                )
            }
        }

        // e. A hold that closed no group is not eligible and records nothing, rather than a
        //    zero that would read as "the sentences were tidied and thrown away".
        do {
            let log = CallLogBox()
            let fake = UppercasingFormatter(log: log)
            let session = IncrementalCleanupSession(
                semantic: fake, rules: rules, maxWords: 120, minClose: 3
            )
            await session.notePartial(alpha)
            let head = await session.head()
            let trace = CleanupTrace()
            let output = await CleanupRouter(semantic: fake, engine: .apple, trace: trace)
                .format("\(alpha) \(bravo)", head: head)
            if !head.stageA.isEmpty {
                failures.append("  incremental: one partial closed a group")
            }
            if trace.snapshot.precleanedGroups != nil || trace.snapshot.precleanFallback != nil {
                failures.append("  incremental: a hold with no closed group wrote a record")
            }
            let control = await CleanupRouter(semantic: fake, engine: .apple)
                .format("\(alpha) \(bravo)")
            if output != control {
                failures.append("  incremental: a hold with no closed group tidied differently")
            }
        }

        // f. A pre-clean that has not landed when the key comes up. The wait is bounded, a
        //    group that misses it is typed as the rules left it — which is what the same
        //    call returns on its own timeout — and the tail is still tidied.
        do {
            let log = CallLogBox()
            let fake = UppercasingFormatter(
                log: log, delay: .seconds(5), slowFirstCallOnly: true
            )
            let session = IncrementalCleanupSession(
                semantic: fake, rules: rules, maxWords: 120, minClose: 3
            )
            let first = "Alpha beta gamma."
            let second = "Delta epsilon zeta."
            for partial in [first, "\(first) \(second)"] {
                await session.notePartial(partial)
            }
            let head = await session.head()
            let trace = CleanupTrace()
            let began = ContinuousClock.now
            let output = await CleanupRouter(
                semantic: fake, engine: .apple, trace: trace, precleanGrace: .milliseconds(100)
            ).format("\(first) \(second)", head: head)
            let elapsed = ContinuousClock.now - began
            if output != "\(first) \(second.uppercased())" {
                failures.append(
                    "  incremental: a pre-clean that missed its grace produced \(quoted(output)), "
                        + "expected the group as spoken and the tail tidied"
                )
            }
            if elapsed > .seconds(1) {
                failures.append(
                    "  incremental: the key-up pass waited \(elapsed) for a pre-clean with a "
                        + "100 ms grace"
                )
            }
            if trace.snapshot.precleanedGroups != 1 {
                failures.append(
                    "  incremental: a pre-clean used as spoken recorded "
                        + "\(String(describing: trace.snapshot.precleanedGroups)) group(s), expected 1"
                )
            }
        }

        return failures
    }

    /// Stage D: the model-led layout.
    ///
    /// Everything here is model-free. The claim under test is not "the model lays out this
    /// passage well" — that is a matter for the eval — it is that a plan, once given, is
    /// checked before it is trusted, rendered from the user's own sentences, and cleanly
    /// abandoned for the rules when it is nonsense. A scripted planner stands in for the
    /// model so those three things are testable on any Mac.
}
#endif
