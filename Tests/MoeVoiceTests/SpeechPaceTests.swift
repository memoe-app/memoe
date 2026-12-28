import Foundation
import Testing
@testable import MoeVoice

struct SpeechPaceTests {
    let t0 = Date(timeIntervalSince1970: 1_000)
    func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    /// 80 ms frames, 24 ms apart: 3.3× real time, the bench on 2026-12-25.
    @Test func aFastEngineReadsFastEvenWhenTheLoopWaitsForThePlayer() throws {
        var pace = RenderPace(sampleRate: 24_000)
        for i in 0...30 { pace.frame(1_920, at: at(Double(i) * 0.024)) }
        pace.willWait()
        // The rest of an 11 s sentence, let through as the player empties.
        for i in 31...140 { pace.frame(1_920, at: at(0.72 + Double(i - 30) * 0.08)) }
        let speed = try #require(pace.speed)
        #expect(abs(speed - 3.33) < 0.05)
    }

    @Test func aSlowEngineStillReadsSlow() throws {
        var pace = RenderPace(sampleRate: 24_000)
        for i in 0...20 { pace.frame(1_920, at: at(Double(i) * 0.1)) }
        #expect(abs(try #require(pace.speed) - 0.8) < 0.01)
    }

    @Test func oneBufferOrAnImmediateWaitSaysNothing() {
        var whole = RenderPace(sampleRate: 24_000)
        whole.frame(96_000, at: at(0))
        #expect(whole.speed == nil)
        var full = RenderPace(sampleRate: 24_000)
        full.frame(1_920, at: at(0)); full.frame(1_920, at: at(0.02)); full.willWait()
        full.frame(1_920, at: at(5))
        #expect(full.speed == nil)
    }

    /// The speaker went quiet at 0, the brain's words came at 2.1 s, sound at 2.3.
    @Test func aSilenceIsSplitBetweenTheBrainAndTheVoice() throws {
        let s = try #require(ReplySilence(quietSince: at(0), renderBegan: at(2.1), soundAt: at(2.3)))
        #expect(s.wordsMs == 2_100 && s.voiceMs == 200)
    }

    /// Already rendering when the last sentence ran out: all the voice's.
    @Test func aLateRenderIsTheVoices() throws {
        let s = try #require(ReplySilence(quietSince: at(1), renderBegan: at(0), soundAt: at(1.8)))
        #expect(s.wordsMs == 0 && s.voiceMs == 800)
    }

    @Test func aBreathAndAPlayingSpeakerAreNotSilences() {
        #expect(ReplySilence(quietSince: at(0), renderBegan: at(0.1), soundAt: at(0.2)) == nil)
        #expect(ReplySilence(quietSince: nil, renderBegan: at(0), soundAt: at(9)) == nil)
    }

    @Test func aClauseIsEnoughOnlyWhenNothingIsPlaying() {
        #expect(ClauseBreak.allowed(nothingSaidYet: true, speakerQuiet: false))
        #expect(ClauseBreak.allowed(nothingSaidYet: false, speakerQuiet: true))
        #expect(!ClauseBreak.allowed(nothingSaidYet: false, speakerQuiet: false))
    }
}
