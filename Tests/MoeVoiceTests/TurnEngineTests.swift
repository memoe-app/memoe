import Foundation
import Testing
@testable import MoeVoice

/// Which engine a spoken turn was read by, and the island's quiet line while
/// it can only be the endpointer. The reasoning is in `TurnEngine`.
struct TurnEngineTests {

    /// The raw values are what `moe.log` prints and what a person greps for;
    /// they name roles, never a vendor's model.
    @Test func everyEngineHasItsLogName() {
        #expect(TurnEngine.allCases.map(\.rawValue)
                == ["cloud", "accurate", "universal", "endpointer-fallback"])
    }

    @Test func theLineNamesTheEngineTheAudioAndTheTime() {
        #expect(TurnEngine.logLine(.accurate, audioSeconds: 2.44, ms: 312)
                == "turn: read by accurate — 2.4 s of audio in 312 ms")
        #expect(TurnEngine.logLine(.cloud, audioSeconds: 1.0, ms: 547)
                == "turn: read by cloud — 1.0 s of audio in 547 ms")
    }

    /// The fallback is not a read: no time, and always a reason.
    @Test func theFallbackSaysWhyAndHasNoTime() {
        #expect(TurnEngine.logLine(.endpointerFallback, audioSeconds: 3.0, ms: nil,
                                   why: "the accurate model is still loading")
                == "turn: read by endpointer-fallback — 3.0 s of audio (the accurate model is still loading)")
    }

    /// The gate a turn passes to be read accurately. Before 2026-11-25 it was
    /// `accurateReady` alone, so a paid Mac's first turns after launch stood
    /// on the endpointer's words though the cloud had heard them live.
    @Test func theCloudReadsATurnBeforeTheLocalModelHasLoaded() {
        #expect(TurnEngine.mayReadAccurately(accurateReady: false, cloudReads: true))
        #expect(TurnEngine.mayReadAccurately(accurateReady: true, cloudReads: false))
        #expect(!TurnEngine.mayReadAccurately(accurateReady: false, cloudReads: false))
    }

    /// An empty endpointer is not proof of silence: with a voice in the audio
    /// the turn waits for the accurate read instead of being dropped unread.
    /// Words in hand still stand, and an empty room still costs no wait.
    @Test func aTurnWithNoLiveWordsWaitsForTheAccurateModel() {
        #expect(TurnEngine.shouldWaitForAccurate(live: "", level: 0.05))
        #expect(TurnEngine.shouldWaitForAccurate(live: " \n", level: 0.05))
        #expect(!TurnEngine.shouldWaitForAccurate(live: "what time is it", level: 0.05))
        #expect(!TurnEngine.shouldWaitForAccurate(live: "", level: 0.001))
    }

    @Test func theNoteShowsOnlyWhileListeningOnTheFallback() {
        #expect(HearingNote.line(listening: true, accurateReady: false, cloudReads: false)
                == "Getting the accurate model ready…")
        #expect(HearingNote.line(listening: false, accurateReady: false, cloudReads: false) == nil)
        #expect(HearingNote.line(listening: true, accurateReady: true, cloudReads: false) == nil)
        #expect(HearingNote.line(listening: true, accurateReady: false, cloudReads: true) == nil)
    }
}
