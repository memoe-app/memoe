import Foundation
import Testing
@testable import MoeMeeting

// Nobody is named for words said before they joined (`LateJoiners`). A
// synthetic call: "Person A" and the owner "Person O" from the start,
// "Person B" first seen at 600 s. Each guard was reverted once and seen red;
// the revert is named on the test.

private enum Roster {
    static func log(bSeenAt: Double? = 600, aSeenAt: Double = 2, oSeenAt: Double = 1,
                    extra: [String] = []) -> SpeakerLightLog {
        var rows = [#"{"meta":{"v":1,"platform":"google_meet"}}"#,
                    #"{"participant":{"pid":"o","name":"Person O","self":true,"firstSeenMs":\#(Int(oSeenAt * 1000))}}"#,
                    #"{"participant":{"pid":"a","name":"Person A","firstSeenMs":\#(Int(aSeenAt * 1000))}}"#]
        if let b = bSeenAt {
            rows.append(#"{"participant":{"pid":"b","name":"Person B","firstSeenMs":\#(Int(b * 1000))}}"#)
        } else {
            rows.append(#"{"participant":{"pid":"b","name":"Person B"}}"#)
        }
        rows += extra
        rows.append(#"{"obs":{"tMs":0,"speaking":[]}}"#)
        rows.append(#"{"end":{"tMs":1200000}}"#)
        return SpeakerLightLog.parse(rows.joined(separator: "\n"))!
    }

    static func line(_ s: Double, _ e: Double, _ n: Int) -> Segment {
        Segment(start: s, end: e, speaker: .them(n), text: "words \(Int(s))")
    }

    static func book(_ n: Int, _ name: String, _ source: SpeakerNameSource) -> SpeakerNameBook {
        SpeakerNameBook(names: [SpeakerName(speaker: n, name: name, candidates: [name],
                                            confidence: .likely, source: source)])
    }
}

struct LateJoinersTests {

    @Test func theRosterSaysWhoWasLate() {
        let joins = LateJoiners.joins(Roster.log(), clockOffset: 0)
        #expect(joins.filter { $0.value.late }.keys.sorted() == ["person b"])
        #expect(joins.keys.sorted() == ["person a", "person b", "person o"])
        #expect(joins["person b"]?.at == 600)
        // On the meeting's clock.
        #expect(LateJoiners.joins(Roster.log(), clockOffset: -3)["person b"]?.at == 597)
        // Arriving in the first minute is not late; no sighting is not known.
        #expect(!LateJoiners.joins(Roster.log(bSeenAt: 40), clockOffset: 0).values.contains { $0.late })
        #expect(LateJoiners.joins(Roster.log(bSeenAt: nil), clockOffset: 0)["person b"] == nil)
    }

    /// A window that could not be read for five minutes shows everyone at
    /// minute five: none of them is late. Revert: measure from the log's
    /// first row (t = 0) → Person A and B are both "late". Red.
    @Test func aRosterReadLateMakesNobodyLate() {
        let joins = LateJoiners.joins(Roster.log(bSeenAt: 305, aSeenAt: 300, oSeenAt: 300), clockOffset: 0)
        #expect(!joins.values.contains { $0.late })
    }

    /// A rejoin is a new id with the same name: the first sighting counts.
    @Test func aRejoinKeepsTheFirstSighting() {
        let again = [#"{"participant":{"pid":"b2","name":"Person B Unverified","firstSeenMs":900000}}"#]
        #expect(LateJoiners.joins(Roster.log(extra: again), clockOffset: 0)["person b"]?.at == 600)
    }

    /// The voice book called voice 1 Person B, and it talked for ten minutes
    /// before B joined: that is somebody else. Revert: `guard before >=
    /// minBefore` to `guard before >= .infinity` → the name stays. Red.
    @Test func aVoiceMostlyBeforeTheJoinIsNotThem() {
        let segs = [Roster.line(100, 400, 1), Roster.line(700, 720, 1)]
        let out = LateJoiners.apply(segments: segs, names: Roster.book(1, "Person B", .voice),
                                    joins: LateJoiners.joins(Roster.log(), clockOffset: 0))
        #expect(out.names.name(for: 1) == nil)
        #expect(out.unnamed == [1])
        #expect(out.names.entry(for: 1)?.candidates.contains("Person B") == false)
        #expect(out.segments == segs)
    }

    /// Mostly after the join: the before-lines go to a new, unnamed voice and
    /// the name stays on the rest.
    @Test func theStretchBeforeTheJoinIsSplitOff() {
        let segs = [Roster.line(100, 120, 1), Roster.line(700, 900, 1), Roster.line(950, 1000, 2)]
        let out = LateJoiners.apply(segments: segs, names: Roster.book(1, "Person B", .calendar),
                                    joins: LateJoiners.joins(Roster.log(), clockOffset: 0))
        #expect(out.split == [1: 3])
        #expect(out.segments.map(\.speaker) == [.them(3), .them(1), .them(2)])
        #expect(out.names.name(for: 1) == "Person B")
        #expect(out.names.name(for: 3) == nil)
        #expect(out.line != nil)
    }

    /// A name from the light is never taken off a voice; only the stretch
    /// before the join is split away, however much of it there is.
    @Test func aLightNameIsSplitNotRemoved() {
        let segs = [Roster.line(100, 400, 1), Roster.line(700, 760, 1)]
        let out = LateJoiners.apply(segments: segs, names: Roster.book(1, "Person B", .platform),
                                    joins: LateJoiners.joins(Roster.log(), clockOffset: 0))
        #expect(out.names.name(for: 1) == "Person B")
        #expect(out.split[1] != nil)
        // After the notes are written nothing is split: the name goes.
        let late = LateJoiners.apply(segments: segs, names: Roster.book(1, "Person B", .transcript),
                                     joins: LateJoiners.joins(Roster.log(), clockOffset: 0), canSplit: false)
        #expect(late.names.name(for: 1) == nil)
        #expect(late.segments == segs)
    }

    /// What is left alone: the person at the keyboard's own naming, speech
    /// inside the slack before the join, a first name the roster spells in
    /// full, and anyone who was there from the start.
    @Test func whatIsLeftAlone() {
        let joins = LateJoiners.joins(Roster.log(), clockOffset: 0)
        let early = [Roster.line(100, 400, 1)]
        #expect(LateJoiners.apply(segments: early, names: Roster.book(1, "Person B", .user), joins: joins)
            .names.name(for: 1) == "Person B")
        // 592–600: inside the ten seconds of slack.
        let close = [Roster.line(592, 600, 1), Roster.line(600, 700, 1)]
        #expect(LateJoiners.apply(segments: close, names: Roster.book(1, "Person B", .voice), joins: joins).line == nil)
        // Three seconds before the slack: under `minBefore`, a clock's
        // worth of error, not a different person. Revert: `guard before >
        // 0` → the name goes. Red.
        let brief = [Roster.line(587, 590, 1), Roster.line(600, 700, 1)]
        #expect(LateJoiners.apply(segments: brief, names: Roster.book(1, "Person B", .voice), joins: joins).line == nil)
        #expect(LateJoiners.apply(segments: early, names: Roster.book(1, "Person A", .voice), joins: joins).line == nil)
        // "Person" alone could be A, B or O: no one in particular.
        #expect(LateJoiners.apply(segments: early, names: Roster.book(1, "Person", .voice), joins: joins).line == nil)
    }

    /// A voice book or invite name is often a first name the roster spells
    /// in full: it is the late joiner when only one person has it.
    @Test func aFirstNameFindsTheOneLateJoinerWhoHasIt() {
        let zed = [#"{"participant":{"pid":"z","name":"Zed Quill","firstSeenMs":800000}}"#]
        let joins = LateJoiners.joins(Roster.log(extra: zed), clockOffset: 0)
        let out = LateJoiners.apply(segments: [Roster.line(100, 400, 1)], names: Roster.book(1, "Zed", .voice), joins: joins)
        #expect(out.unnamed == [1])
    }
}
