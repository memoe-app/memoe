import Foundation
import Testing
@testable import MoeBrain

/// The bounds in front of a person's first answer (`FirstAnswer`).
struct FirstAnswerTests {

    // MARK: A warm-up in the way

    @Test func aWarmUpYieldsAfterTwentySeconds() {
        #expect(FirstAnswer.queueVerdict(aheadIsWarmUp: true, waitedBehind: 19.9) == .wait)
        #expect(FirstAnswer.queueVerdict(aheadIsWarmUp: true, waitedBehind: 20) == .cut)
    }

    /// The yield is above what a healthy warm-up takes where it is useful:
    /// 8–13 s measured for the Claude child on the owner's Mac.
    @Test func theYieldOutlastsAHealthyWarmUp() {
        #expect(FirstAnswer.warmUpYield > 13)
    }

    /// A thread's priming is the conversation the person's turn needs.
    @Test func primingNeverYields() {
        #expect(FirstAnswer.queueVerdict(aheadIsWarmUp: false, waitedBehind: 3600) == .wait)
    }

    // MARK: A first answer that never starts

    @Test func nothingFromTheModelForNinetySecondsIsSentAgain() {
        #expect(!FirstAnswer.shouldRetry(sinceStart: 89, heardModel: false, stepOpen: false,
                                         consequential: false, alreadyRetried: false, silent: false))
        #expect(FirstAnswer.shouldRetry(sinceStart: 90, heardModel: false, stepOpen: false,
                                        consequential: false, alreadyRetried: false, silent: false))
    }

    /// The same moment the working row turns amber, so the two tell one story.
    @Test func theRetryIsWhenTheRowTurnsAmber() {
        #expect(FirstAnswer.retryAfter == TurnProgress.warnAfter)
        #expect(FirstAnswer.retryAfter < TurnProgress.endAfter)
    }

    @Test func neverTwice() {
        #expect(!FirstAnswer.shouldRetry(sinceStart: 600, heardModel: false, stepOpen: false,
                                         consequential: false, alreadyRetried: true, silent: false))
    }

    /// An answer that has started is never thrown away; a step is the model
    /// working; something sent or paid is never done twice; and a silent
    /// turn is nobody's to retry.
    @Test func onlyATurnThatHasHeardNothing() {
        let base = (since: 600.0, heard: false, step: false, cons: false, again: false, silent: false)
        #expect(!FirstAnswer.shouldRetry(sinceStart: base.since, heardModel: true, stepOpen: base.step,
                                         consequential: base.cons, alreadyRetried: base.again, silent: base.silent))
        #expect(!FirstAnswer.shouldRetry(sinceStart: base.since, heardModel: base.heard, stepOpen: true,
                                         consequential: base.cons, alreadyRetried: base.again, silent: base.silent))
        #expect(!FirstAnswer.shouldRetry(sinceStart: base.since, heardModel: base.heard, stepOpen: base.step,
                                         consequential: true, alreadyRetried: base.again, silent: base.silent))
        #expect(!FirstAnswer.shouldRetry(sinceStart: base.since, heardModel: base.heard, stepOpen: base.step,
                                         consequential: base.cons, alreadyRetried: base.again, silent: true))
    }

    /// The stuck-turn report carries timings and a provider slug, nothing a
    /// person said.
    @Test func theReportLineIsContentFree() {
        let line = FirstAnswer.reportLine(provider: "openai-codex", wait: "first-answer",
                                          seconds: 90.4, outcome: "sent again")
        #expect(line == "turn-wait: provider=openai-codex wait=first-answer seconds=90 outcome=sent again")
    }
}
