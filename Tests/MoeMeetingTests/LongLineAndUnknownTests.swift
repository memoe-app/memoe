import Foundation
import Testing
@testable import MoeMeeting

/// Lines built from tokens: the recogniser's unknown mark never becomes a
/// word, and a fluent stretch with no pause is still cut into lines whose
/// stamps say where each sentence was said. Every word here is invented.
struct LongLineAndUnknownTests {

    /// One word a second, each "sentence" of five words ending in a full stop.
    static func fluent(seconds: Int, first: String = "▁") -> [TimedToken] {
        (0..<seconds).map { i in
            let word = (i % 5 == 4) ? "word\(i)." : "word\(i)"
            return TimedToken("▁" + word, Double(i), Double(i) + 0.9)
        }
    }

    @Test func unknownMarkIsDroppedAndItsNeighboursJoin() {
        let tokens = [TimedToken("▁the", 0, 0.3), TimedToken("▁Q", 0.4, 0.5), TimedToken("<unk>", 0.5, 0.6),
                      TimedToken("A", 0.6, 0.7), TimedToken("▁lane", 0.8, 1.0)]
        let plain = Timeline.segments(from: tokens, speaker: .you)
        #expect(plain.map(\.text) == ["the QA lane"])
        let split = Timeline.segments(from: tokens, speakerAt: { _ in .them(1) })
        #expect(split.map(\.text) == ["the QA lane"])
        #expect(Timeline.isUnknown("▁<unk>"))
        #expect(!Timeline.isUnknown("<"), "a lone bracket is punctuation, not a mark")
        #expect(!Timeline.isUnknown("▁less"))
    }

    @Test func rulesTakeTheMarkOutOfAnOldRecord() {
        #expect(TranscriptCleanup.rules("twelve of my Q<unk>A cards") == "Twelve of my QA cards")
    }

    @Test func aLongFluentStretchEndsAtASentenceAfterThirtySeconds() {
        let segs = Timeline.segments(from: Self.fluent(seconds: 150), speaker: .them(nil))
        #expect(segs.count > 1, "one 150-second line is the bug")
        for s in segs.dropLast() {
            #expect(s.end - s.start < Timeline.hardLongLine)
            #expect(s.text.hasSuffix("."), "cut at a sentence when there is one: \(s.text.suffix(12))")
        }
        // Every word kept, in order.
        let all = segs.map(\.text).joined(separator: " ").split(separator: " ").count
        #expect(all == 150)
        // The stamps move with the words.
        if segs.count > 1 { #expect(segs[1].start >= 30) }
    }

    @Test func theSpeakerSplitPassCutsTheSameWay() {
        let segs = Timeline.segments(from: Self.fluent(seconds: 150), speakerAt: { _ in .them(2) })
        #expect(segs.count > 1)
        for s in segs.dropLast() { #expect(s.text.hasSuffix(".")) }
        #expect(segs.map(\.text).joined(separator: " ").split(separator: " ").count == 150)
    }

    @Test func noSentenceEndStillCutsAtTheHardLimit() {
        let tokens = (0..<130).map { TimedToken("▁w\($0)", Double($0), Double($0) + 0.9) }
        let segs = Timeline.segments(from: tokens, speaker: .you)
        #expect(segs.count == 3)
        for s in segs { #expect(s.end - s.start < Timeline.hardLongLine + 1) }
    }

    @Test func anOrdinaryLineIsNotCut() {
        let segs = Timeline.segments(from: Self.fluent(seconds: 25), speaker: .you)
        #expect(segs.count == 1)
    }
}
