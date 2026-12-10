import Foundation
import Testing
@testable import Moe

/// The first Yes to "Let Moe learn from Gmail…", seconds after connecting
/// it: `consent.sh` refuses the name ("is not a connector", exit 2) until
/// Hermes's list of readable connections includes it. The grant waits for
/// that quietly instead of failing the first press. Nothing here launches a
/// process: the write and the clock are injected.
///
/// **To watch it go red:** make `setPatiently` return false on
/// `.notAConnectorYet` (the old single try).
struct LearnGrantPatienceTests {

    /// A clock the pauses move, so the test takes no time.
    final class Clock: @unchecked Sendable {
        var t = Date(timeIntervalSince1970: 0)
        var pauses: [TimeInterval] = []
        func pause(_ s: TimeInterval) { pauses.append(s); t += s }
    }

    @Test func aSourceThatBecomesValidAfterADelayIsGrantedOnTheFirstPress() {
        let clock = Clock()
        var tries = 0
        // Listed only from the sixth second on.
        let ok = BackgroundLearning.setPatiently("gmail", on: true, attempt: { _, _ in
            tries += 1
            return clock.t.timeIntervalSince1970 >= 6 ? .recorded : .notAConnectorYet
        }, pause: clock.pause, now: { clock.t })
        #expect(ok)
        #expect(tries == 4 && clock.pauses == [1, 2, 3])
    }

    @Test func itGivesUpAfterTheWindowAndAnyOtherFailureIsFinalAtOnce() {
        let clock = Clock()
        var tries = 0
        #expect(!BackgroundLearning.setPatiently("gmail", on: true, attempt: { _, _ in
            tries += 1; return .notAConnectorYet
        }, pause: clock.pause, now: { clock.t }))
        #expect(clock.t.timeIntervalSince1970 <= BackgroundLearning.patience + 0.001)
        #expect(tries >= 5)

        let other = Clock()
        var once = 0
        #expect(!BackgroundLearning.setPatiently("gmail", on: true, attempt: { _, _ in
            once += 1; return .failed
        }, pause: other.pause, now: { other.t }))
        #expect(once == 1 && other.pauses.isEmpty)
    }

    /// The connect question's Yes writes every answer patiently, in order.
    @Test func recordWritesEachAnswerThroughTheWriterItIsGiven() {
        var written: [String] = []
        #expect(BackgroundLearning.record([("gmail", true), ("watch:gmail", true)], write: { name, _ in
            written.append(name); return true
        }))
        #expect(written == ["gmail", "watch:gmail"])
    }
}
