import Foundation
import Testing
@testable import MoeMeeting

struct TimelineTests {

    // MARK: Tokens → segments

    @Test func sentencePieceTokensJoinIntoWords() {
        let tokens = [TimedToken("▁We", 0.0, 0.2), TimedToken("▁agreed", 0.25, 0.6),
                      TimedToken("▁to", 0.65, 0.7), TimedToken("▁ship", 0.75, 1.0), TimedToken(".", 1.0, 1.05)]
        let segs = Timeline.segments(from: tokens, speaker: .them(nil))
        #expect(segs.count == 1)
        #expect(segs[0].text == "We agreed to ship.")
        #expect(segs[0].start == 0.0)
        #expect(segs[0].end == 1.05)
        #expect(segs[0].speaker == .them(nil))
    }

    @Test func pauseSplitsSegmentsAndDropsStrayPunctuation() {
        let tokens = [TimedToken("▁Sounds", 0.0, 0.3), TimedToken("▁good", 0.35, 0.6),
                      TimedToken(".", 1.6, 1.65),                       // lands after the pause
                      TimedToken("▁I", 1.7, 1.8), TimedToken("▁will", 1.85, 2.0)]
        let segs = Timeline.segments(from: tokens, speaker: .you, gap: 0.8)
        #expect(segs.map(\.text) == ["Sounds good", "I will"])
        #expect(segs[1].start == 1.6)
    }

    @Test func offsetShiftsIntoTheMeetingClock() {
        let segs = Timeline.segments(from: [TimedToken("▁hi", 1.0, 1.4)], speaker: .you, offset: 60)
        #expect(segs[0].start == 61.0)
        #expect(segs[0].end == 61.4)
        #expect(segs[0].line == "[01:01] you: hi")
    }

    @Test func emptyAndPunctuationOnlyTokensGiveNothing() {
        #expect(Timeline.segments(from: [], speaker: .you).isEmpty)
        #expect(Timeline.segments(from: [TimedToken(".", 0, 0.1), TimedToken("▁", 0.2, 0.3)], speaker: .you).isEmpty)
    }

    // MARK: Merge

    @Test func mergeOrdersByStartAcrossStreams() {
        let you = [Segment(start: 6.0, end: 8.0, speaker: .you, text: "sounds good")]
        let them = [Segment(start: 0.0, end: 5.0, speaker: .them(nil), text: "ship on Tuesday"),
                    Segment(start: 9.0, end: 10.0, speaker: .them(nil), text: "thanks")]
        let merged = Timeline.merge(you, them)
        #expect(merged.map(\.text) == ["ship on Tuesday", "sounds good", "thanks"])
    }

    @Test func mergeIsStableForEqualStartsYouFirst() {
        let them = [Segment(start: 3.0, end: 4.0, speaker: .them(nil), text: "b")]
        let you = [Segment(start: 3.0, end: 4.0, speaker: .you, text: "a")]
        #expect(Timeline.merge(them, you).map(\.text) == ["a", "b"])
        #expect(Timeline.merge(you, them).map(\.text) == ["a", "b"])
    }

    // MARK: Diarization relabel

    @Test func relabelNumbersSpeakersByFirstAppearance() {
        let segs = [Segment(start: 0, end: 5, speaker: .them(nil), text: "one"),
                    Segment(start: 6, end: 8, speaker: .them(nil), text: "two"),
                    Segment(start: 6.5, end: 7, speaker: .you, text: "me")]
        // The diarizer called the first voice "S7" and the second "S2".
        let spans = [SpeakerSpan("S2", 5.8, 8.2), SpeakerSpan("S7", 0, 5.2)]
        let out = Timeline.relabel(segs, with: spans)
        #expect(out[0].speaker == .them(1))
        #expect(out[1].speaker == .them(2))
        #expect(out[2].speaker == .you)          // never touched
        #expect(out[0].line == "[00:00] them (speaker 1): one")
    }

    @Test func relabelPicksTheLargestOverlapThenTheNearest() {
        let segs = [Segment(start: 4, end: 6, speaker: .them(nil), text: "straddles"),
                    Segment(start: 20, end: 21, speaker: .them(nil), text: "outside")]
        let spans = [SpeakerSpan("A", 0, 4.5), SpeakerSpan("B", 4.5, 10)]
        let out = Timeline.relabel(segs, with: spans)
        #expect(out[0].speaker == .them(2))       // 1.5 s with B beats 0.5 s with A
        #expect(out[1].speaker == .them(2))       // nothing overlaps; B's midpoint is nearer
    }

    @Test func relabelWithNoSpansLeavesThemUnnumbered() {
        let segs = [Segment(start: 0, end: 1, speaker: .them(nil), text: "x")]
        #expect(Timeline.relabel(segs, with: []) == segs)
        #expect(Timeline.speakerNumbers(segs) == [])
    }

    // MARK: Formatting and parsing

    @Test func clockGrowsPastAnHour() {
        #expect(Timeline.clock(0) == "00:00")
        #expect(Timeline.clock(65.9) == "01:05")
        #expect(Timeline.clock(3723) == "62:03")
        #expect(Timeline.clock(-4) == "00:00")
    }

    @Test func formatIsOneLinePerSegment() {
        let segs = [Segment(start: 0, end: 5, speaker: .them(1), text: "Testing 123"),
                    Segment(start: 6, end: 8, speaker: .you, text: "Sounds good")]
        #expect(Timeline.format(segs) == "[00:00] them (speaker 1): Testing 123\n[00:06] you: Sounds good")
        #expect(Timeline.format([]) == "")
    }

    @Test func parseRoundTripsWhatFormatWrote() {
        let text = """
        [00:00] them (speaker 1): Testing 123. This is the system audio
        [00:06] them (speaker 2): Sounds good: I will send the notes
        [00:07] you: thanks
        junk line
        [00:09] them: unnumbered
        """
        let segs = Timeline.parse(text)
        #expect(segs.count == 4)
        #expect(segs[0].speaker == .them(1))
        #expect(segs[1].text == "Sounds good: I will send the notes")
        #expect(segs[2].speaker == .you)
        #expect(segs[3].speaker == .them(nil))
        #expect(segs[0].end == 6)
        #expect(segs[3].end == 9)
        #expect(Timeline.speakerNumbers(segs) == [1, 2])
    }

    // MARK: Windows

    @Test func bestCutFindsTheQuietestPointNearTheEnd() {
        // 10 s of tone with 100 ms of silence at 8.5 s.
        let rate = 16_000
        var samples = (0..<(10 * rate)).map { Float(sin(Double($0) * 0.1)) * 0.5 }
        for i in (Int(8.5 * Double(rate)))..<(Int(8.6 * Double(rate))) { samples[i] = 0 }
        let cut = Windowing.bestCut(samples, searchSeconds: 3)
        #expect(cut > Int(8.4 * Double(rate)) && cut < Int(8.7 * Double(rate)))
    }

    @Test func bestCutOnAShortBufferIsTheEnd() {
        let samples = [Float](repeating: 0.1, count: 16_000)
        #expect(Windowing.bestCut(samples, searchSeconds: 3) == samples.count)
    }

    @Test func silenceDetection() {
        #expect(Windowing.isSilent([]))
        #expect(Windowing.isSilent([Float](repeating: 0, count: 1000)))
        #expect(Windowing.isSilent([Float](repeating: 0.0005, count: 1000)))   // -66 dBFS
        #expect(!Windowing.isSilent([Float](repeating: 0.01, count: 1000)))    // -40 dBFS
    }

    // MARK: Drift

    @Test func driftReportMathAndNote() {
        // 60 minutes, mic 180 ms longer: 50 ppm.
        let d = DriftReport(systemSeconds: 3600, micSeconds: 3600.18, wallSeconds: 3600)
        #expect(abs(d.differenceSeconds - 0.18) < 1e-9)
        #expect(abs(d.partsPerMillion - 50) < 0.01)
        #expect(d.isNoteworthy)
        #expect(d.note.contains("mic ran ahead"))
        #expect(d.note.contains("180 ms"))
        #expect(d.note.contains("60:00"))
        #expect(d.note.contains("50 ppm"))
    }

    /// The owner's report, 2026-12-08: a one-minute meeting whose notes
    /// carried a "Clock drift" line and whose transcript stopped at 0:17.
    /// Over 100 ms in 64 s is at least 1,560 ppm — not a clock.
    @Test func aShortStreamIsADropoutNotDrift() {
        let callShort = DriftReport(systemSeconds: 47, micSeconds: 64, wallSeconds: 64)
        #expect(callShort.isGap)
        #expect(callShort.note.contains("The call audio was missing about 17 s over 01:04"))
        #expect(callShort.note.contains("not clock drift"))
        #expect(!callShort.note.contains("ppm"))
        let micShort = DriftReport(systemSeconds: 64, micSeconds: 63.85, wallSeconds: 64)
        #expect(micShort.isGap)
        #expect(micShort.note.contains("The microphone was missing about 150 ms"))
        // The longest real call on this Mac: 855 ms over 106:53, 133 ppm —
        // drift, and still said as drift.
        let long = DriftReport(systemSeconds: 6412.24, micSeconds: 6413.095, wallSeconds: 6413)
        #expect(!long.isGap)
        #expect(long.note.contains("Clock drift"))
    }

    @Test func driftBelowThresholdHasNoNote() {
        let d = DriftReport(systemFrames: 16_000 * 600, micFrames: 16_000 * 600 + 800, wallSeconds: 600)
        #expect(abs(d.differenceSeconds - 0.05) < 1e-9)
        #expect(!d.isNoteworthy)
        #expect(d.note == "")
        let other = DriftReport(systemSeconds: 3600.2, micSeconds: 3600, wallSeconds: 3600)
        #expect(other.note.contains("call audio ran ahead"))
        #expect(DriftReport(systemSeconds: 1, micSeconds: 2, wallSeconds: 0).partsPerMillion == 0)
    }
}

@Suite struct EchoSuppressionTests {
    private func you(_ t: String, _ a: Double, _ b: Double) -> Segment {
        Segment(start: a, end: b, speaker: .you, text: t)
    }
    private func them(_ t: String, _ a: Double, _ b: Double) -> Segment {
        Segment(start: a, end: b, speaker: .them(nil), text: t)
    }

    @Test func theRealCaseFromTheFirstControlledTest() {
        // Verbatim from ~/.moe/meetings/2026-08-30-1646: the user was only
        // playing a recording and said nothing, yet the opening of the far
        // end's sentence was written under `you`.
        let far = "By the way, I was thinking that just going forward, we should try to ask more abstract questions"
        let out = Timeline.withoutEcho([you("By the way, I was thinking that just", 12, 14),
                                        them(far, 12, 29)])
        #expect(out.count == 1)
        #expect(!out.contains { $0.speaker.isYou })
    }

    @Test func punctuationAndCasingDoNotSaveTheEcho() {
        #expect(Timeline.withoutEcho([you("so, Anyway -- we should ship it", 3, 5),
                                      them("So anyway we should ship it tomorrow", 3, 8)])
                    .allSatisfy { !$0.speaker.isYou })
    }

    @Test func aShortAgreementIsNotEcho() {
        // Two people really do both say this; below the word floor it stays.
        let out = Timeline.withoutEcho([you("Yeah exactly", 10, 11),
                                        them("Yeah exactly right", 10, 12)])
        #expect(out.count == 2)
    }

    @Test func theUserSayingSomethingElseIsKept() {
        let out = Timeline.withoutEcho([you("I think we should push the date instead", 4, 7),
                                        them("By the way I was thinking about the budget", 4, 9)])
        #expect(out.count == 2)
    }

    @Test func theSameWordsFarApartInTimeAreKept() {
        // Someone quoting the far end back, a minute later, is not echo.
        let out = Timeline.withoutEcho([you("we should try to ask more abstract questions", 300, 303),
                                        them("we should try to ask more abstract questions", 12, 20)])
        #expect(out.count == 2)
    }

    @Test func nothingFromThemMeansNothingToCompareAgainst() {
        let only = [you("a whole sentence of my own words here", 1, 4)]
        #expect(Timeline.withoutEcho(only).count == 1)
    }

    @Test func themLinesAreNeverDropped() {
        let out = Timeline.withoutEcho([them("one two three four five", 1, 3),
                                        them("one two three four five", 1, 3)])
        #expect(out.count == 2)
    }

    // MARK: The leak its words no longer give away

    /// A tone at one RMS, for a stretch of a recording at 16 kHz.
    private static func level(_ rms: Float, seconds: Double) -> [Float] {
        (0..<Int(seconds * 16_000)).map { rms * 1.41421356 * sin(Float($0) * 0.3) }
    }

    /// The two lines the fixture put under `you` on 2026-11-30, at the
    /// levels measured under them on 12-02, are the far end.
    @Test func whatTheCancellerLeftIsNotSomeoneSpeaking() {
        #expect(Timeline.isLeak(mic: 0.0053, far: 0.0428))
        #expect(Timeline.isLeak(mic: 0.0014, far: 0.0595))
    }

    /// Speech is kept whoever else is talking: the median real turn through
    /// voice processing (0.063), and the plain microphone's quieter one.
    @Test func speechOverTheFarEndIsKept() {
        #expect(!Timeline.isLeak(mic: 0.063, far: 0.06))
        #expect(!Timeline.isLeak(mic: 0.015, far: 0.09))
        #expect(!Timeline.isLeak(mic: 0.008, far: 0.09))
    }

    /// Quiet, and nobody else talking: someone speaking quietly.
    @Test func aQuietLineOverSilenceIsKept() {
        #expect(!Timeline.isLeak(mic: 0.002, far: 0.0))
        #expect(!Timeline.isLeak(mic: 0.002, far: 0.008))
        // Quiet beside a far end that is barely louder is not a leak of it.
        #expect(!Timeline.isLeak(mic: 0.006, far: 0.02))
    }

    /// A microphone that is quiet all meeting long (the owner's, with Chrome
    /// holding it: peaks of -47 to -33 dBFS on 2026-12-02) makes every line
    /// as quiet as a leak. What the person said over a quiet far end says how
    /// loud they are, and a line at that level is theirs whoever is talking.
    @Test func onAQuietMicrophoneTheirOwnLevelDecides() {
        #expect(Timeline.isLeak(mic: 0.002, far: 0.05))
        #expect(!Timeline.isLeak(mic: 0.002, far: 0.05, ownVoice: 0.002))
        #expect(!Timeline.isLeak(mic: 0.002, far: 0.05, ownVoice: 0.006))
        // Well under their own voice, with the far end over it, still goes.
        #expect(Timeline.isLeak(mic: 0.0005, far: 0.05, ownVoice: 0.004))
        let mic = Self.level(0.002, seconds: 4) + Self.level(0.002, seconds: 4)
        let far = Self.level(0.0, seconds: 4) + Self.level(0.05, seconds: 4)
        let lines = [you("can everyone hear me", 1, 3), them("yes we can go ahead", 4, 8),
                     you("great so about Tuesday", 5, 7)]
        #expect(Timeline.withoutLeak(lines, mic: mic, far: far).count == 3)
    }

    /// Through the recordings themselves: the level under each line is the
    /// one that decides, and only `you` lines are ever dropped.
    @Test func theLevelUnderEachLineDecides() {
        // 0–4 s: far end talking, microphone silent but for residue.
        // 4–8 s: far end silent, someone speaking quietly.
        // 8–12 s: both talking.
        let mic = Self.level(0.001, seconds: 4) + Self.level(0.006, seconds: 4) + Self.level(0.05, seconds: 4)
        let far = Self.level(0.05, seconds: 4) + Self.level(0.0, seconds: 4) + Self.level(0.05, seconds: 4)
        let lines = [them("we agreed to ship the meeting feature on Tuesday", 0, 4),
                     you("app and readership the meeting feature on Tuesday", 1, 3.5),
                     you("could you say that again", 5, 7),
                     you("no I think Wednesday", 9, 11)]
        let out = Timeline.withoutLeak(lines, mic: mic, far: far)
        #expect(out.map(\.text) == ["we agreed to ship the meeting feature on Tuesday",
                                    "could you say that again", "no I think Wednesday"])
        // With no recording to ask, nothing is dropped.
        #expect(Timeline.withoutLeak(lines, mic: [], far: far).count == 4)
        #expect(Timeline.withoutLeak(lines, mic: mic, far: []).count == 4)
    }
}

/// A line that is half the far end's sentence heard through the speakers
/// and half the owner's own (2026-12-03, a call on loudspeakers).
struct EchoedRunTests {
    let far = Segment(start: 10, end: 16, speaker: .them(1),
                      text: "She was very nervous about this whole bot being involved")

    @Test func theEchoedRunGoesAndTheirWordsStay() throws {
        let mine = Segment(start: 12, end: 18, speaker: .you,
                           text: "Got it. She was very nervous about this whole bot being involved. Interesting.")
        let out = try #require(Timeline.withoutEchoedRuns(mine, far: Timeline.normalisedWords(far.text)))
        #expect(out.text == "Got it. Interesting.")
    }

    @Test func fourWordsInCommonAreChance() {
        let mine = Segment(start: 12, end: 18, speaker: .you, text: "Yes she was very nervous, I saw it")
        #expect(Timeline.withoutEchoedRuns(mine, far: Timeline.normalisedWords(far.text))?.text == mine.text)
    }

    @Test func aLineThatIsAllEchoGoes() {
        let mine = Segment(start: 12, end: 18, speaker: .you, text: "about this whole bot being involved.")
        #expect(Timeline.withoutEchoedRuns(mine, far: Timeline.normalisedWords(far.text)) == nil)
    }

    /// Only once the meeting is known to be bleeding: on headphones
    /// somebody may read a sentence back.
    @Test func notInAMeetingThatIsNotBleeding() {
        let mine = Segment(start: 12, end: 18, speaker: .you,
                           text: "Got it, she was very nervous about this whole bot being involved")
        #expect(Timeline.withoutEcho([far, mine]).map(\.text) == [far.text, mine.text])
    }

    /// Three lines each carrying eight words of the far end's: the
    /// microphone is hearing the speakers, whatever the whole-line rule said.
    @Test func threeLongRunsAreBleedingEnough() {
        var segs: [Segment] = []
        for k in 0..<3 {
            let t = Double(k * 30)
            segs.append(Segment(start: t, end: t + 6, speaker: .them(1),
                                text: "We moved the whole intake desk over to the new system last week number \(k)"))
            segs.append(Segment(start: t + 2, end: t + 8, speaker: .you,
                                text: "Right, I remember that from Monday. We moved the whole intake desk over to the new system last week. Okay, and how did the team take it afterwards?"))
        }
        let mine = Timeline.withoutEcho(segs).filter(\.speaker.isYou).map(\.text)
        #expect(mine == Array(repeating: "Right, I remember that from Monday. Okay, and how did the team take it afterwards?", count: 3))
    }
}
