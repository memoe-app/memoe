import Foundation
import Testing
@testable import MoeBrain

/// The quiet clock's thresholds, as `HermesBrain` and the Conductor read them.
struct TurnProgressTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func freshIsFine() {
        let p = TurnProgress(start: t0)
        #expect(p.verdict(now: t0.addingTimeInterval(89), stepOpen: false) == .fine)
    }

    @Test func ninetySecondsIsQuiet() {
        let p = TurnProgress(start: t0)
        #expect(p.verdict(now: t0.addingTimeInterval(100), stepOpen: false) == .quiet(100))
    }

    @Test func fiveMinutesIsStalled() {
        let p = TurnProgress(start: t0)
        #expect(p.verdict(now: t0.addingTimeInterval(300), stepOpen: false) == .stalled(300))
    }

    /// A step still running is not silence: Hermes's own in-tool bound.
    @Test func anOpenStepGetsTwentyMinutes() {
        let p = TurnProgress(start: t0)
        #expect(p.verdict(now: t0.addingTimeInterval(400), stepOpen: true) == .quiet(400))
        #expect(p.verdict(now: t0.addingTimeInterval(1200), stepOpen: true) == .stalled(1200))
    }

    @Test func aRealEventResetsTheClock() {
        var p = TurnProgress(start: t0)
        p.heard(at: t0.addingTimeInterval(280))
        #expect(p.verdict(now: t0.addingTimeInterval(320), stepOpen: false) == .fine)
        // Never backwards.
        p.heard(at: t0)
        #expect(p.lastEvent == t0.addingTimeInterval(280))
    }

    @Test func theLabel() {
        #expect(TurnProgress.quietLabel(100) == "No progress for 1:40")
        #expect(TurnProgress.quietLabel(65, step: "Searching your mail") == "Searching your mail · no progress for 1:05")
        #expect(TurnProgress.quietLabel(65, step: "  ") == "No progress for 1:05")
    }
}
