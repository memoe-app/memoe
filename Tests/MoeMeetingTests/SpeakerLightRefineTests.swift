import Foundation
import Testing
@testable import MoeMeeting

// The light used line by line (`SpeakerLightRefine`): a voice that is two
// people split into per-person pieces, and a line the light plainly gives
// to someone else moved there. Synthetic calls — "Person A/B/C", the owner
// "Person O" — where what each line was is known by construction. Each
// guard was reverted once and seen red; the revert is named on the test.

private enum Call {
    /// `lit`: (second, pids lit from then on). Ends at `end`.
    static func log(_ lit: [(Double, [String])], end: Double) -> SpeakerLightLog {
        var rows = [#"{"meta":{"v":1,"platform":"google_meet"}}"#,
                    #"{"participant":{"pid":"a","name":"Person A"}}"#,
                    #"{"participant":{"pid":"b","name":"Person B"}}"#,
                    #"{"participant":{"pid":"c","name":"Person C"}}"#,
                    #"{"participant":{"pid":"o","name":"Person O","self":true}}"#]
        for (t, pids) in lit {
            let list = pids.map { "\"\($0)\"" }.joined(separator: ",")
            rows.append(#"{"obs":{"tMs":\#(Int(t * 1000)),"speaking":[\#(list)]}}"#)
        }
        rows.append(#"{"end":{"tMs":\#(Int(end * 1000))}}"#)
        return SpeakerLightLog.parse(rows.joined(separator: "\n"))!
    }

    static func line(_ s: Double, _ e: Double, _ n: Int) -> Segment {
        Segment(start: s, end: e, speaker: .them(n), text: "words \(Int(s))")
    }

    static func refine(_ log: SpeakerLightLog, _ segments: [Segment]) -> SpeakerLightRefine.Outcome {
        SpeakerLightRefine.refine(log: log, clockOffset: 0, segments: segments)
    }

    static func name(of t: Double, in out: SpeakerLightRefine.Outcome) -> String? {
        guard let seg = out.segments.first(where: { $0.start == t }), case .them(let n?) = seg.speaker else { return nil }
        return out.result.voice(n)?.name
    }
}

struct SpeakerLightRefineTests {

    /// Voice 1 is A for 30 s and B for 30 s, in alternating ten-second
    /// lines: mixed, and unnamed by the whole-voice match.
    private let mixed: (SpeakerLightLog, [Segment]) = (
        Call.log([(0, ["a"]), (20, ["b"]), (40, ["a"]), (50, ["b"])], end: 60),
        [Call.line(0, 10, 1), Call.line(10, 20, 1), Call.line(20, 30, 1),
         Call.line(30, 40, 1), Call.line(40, 50, 1), Call.line(50, 60, 1)])

    @Test func theWholeVoiceMatchCallsItMixed() {
        let r = SpeakerLightMatch.match(log: mixed.0, clockOffset: 0, segments: mixed.1)
        guard case .mixed = r.voice(1)?.verdict else { Issue.record("not mixed: \(String(describing: r.voice(1)))"); return }
    }

    /// Revert: the `case .mixed:` branch to `continue` → nothing is split
    /// and every line stays unnamed. Red.
    @Test func aMixedVoiceIsSplitIntoNamedPieces() {
        let out = Call.refine(mixed.0, mixed.1)
        #expect(out.split[1]?.count == 2)
        for t in [0.0, 10, 40] { #expect(Call.name(of: t, in: out) == "Person A") }
        for t in [20.0, 30, 50] { #expect(Call.name(of: t, in: out) == "Person B") }
        #expect(out.line?.contains("speaker 1 split") == true)
    }

    /// Never buy coverage: a person holding too little of a mixed voice gets
    /// no piece, and with one piece there is no split at all. Revert: the
    /// `pieces.count >= 2` guard → A's lines leave and are named. Red.
    @Test func aSplitNeedsTwoRealPeople() {
        // A 30 s, B 10 s, then 15 s of nobody clearly lit (A and B together).
        let log = Call.log([(0, ["a"]), (30, ["b"]), (40, ["a", "b"])], end: 60)
        let segs = [Call.line(0, 10, 1), Call.line(10, 20, 1), Call.line(20, 30, 1),
                    Call.line(30, 40, 1), Call.line(40, 60, 1)]
        let first = SpeakerLightMatch.match(log: log, clockOffset: 0, segments: segs)
        guard case .mixed = first.voice(1)?.verdict else { return }   // only meaningful if mixed
        let out = Call.refine(log, segs)
        #expect(out.split.isEmpty)
        #expect(out.segments == segs)
    }

    /// The line pass: voice 1 is A, voice 2 is C; one line of voice 1 is
    /// plainly C's by its own light, and goes to voice 2. Revert: the
    /// `case .named` branch to `continue` → it stays under A. Red.
    @Test func aLineTheLightGivesToSomeoneElseMovesToThem() {
        let log = Call.log([(0, ["a"]), (50, ["c"]), (55, ["a"]), (60, ["c"])], end: 90)
        let segs = [Call.line(0, 10, 1), Call.line(10, 20, 1), Call.line(20, 30, 1), Call.line(30, 40, 1),
                    Call.line(40, 50, 1), Call.line(50, 55, 1), Call.line(55, 60, 1),
                    Call.line(60, 70, 2), Call.line(70, 80, 2), Call.line(80, 90, 2)]
        let out = Call.refine(log, segs)
        #expect(out.moved == 1)
        #expect(out.segments.first { $0.start == 50 }?.speaker == .them(2))
        #expect(Call.name(of: 50, in: out) == "Person C")
        #expect(Call.name(of: 0, in: out) == "Person A")
        #expect(Call.name(of: 55, in: out) == "Person A")
    }

    /// One person heard as two voices, each named on its own evidence: the
    /// smaller joins the larger, so both carry the name. Measured on the
    /// replayed stand-up, where the offline diarizer heard its longest
    /// talker as two voices and one of them went unnamed. Revert: the
    /// `if let t = target[key], t != v.speaker` block → red.
    @Test func twoVoicesTheLightNamesAsOnePersonAreJoined() {
        let log = Call.log([(0, ["a"]), (60, ["b"]), (90, ["a"])], end: 120)
        let segs = [Call.line(0, 20, 1), Call.line(20, 40, 1), Call.line(40, 60, 1),
                    Call.line(60, 75, 3), Call.line(75, 90, 3),
                    Call.line(90, 105, 2), Call.line(105, 120, 2)]
        let first = SpeakerLightMatch.match(log: log, clockOffset: 0, segments: segs)
        #expect(first.voice(1)?.name == "Person A")
        #expect(first.voice(2)?.name == "Person A")
        let out = Call.refine(log, segs)
        #expect(out.joined == [2: 1])
        for t in [0.0, 40, 90, 105] { #expect(Call.name(of: t, in: out) == "Person A") }
        for t in [60.0, 75] { #expect(Call.name(of: t, in: out) == "Person B") }
    }

    /// The owner's own tile never takes a system line (that line is the
    /// owner heard back through the call), and a glance at a tile — under
    /// `lineMinLit` — moves nothing. Revert: drop `top.key != owner` → red.
    @Test func theOwnersTileAndAGlanceMoveNothing() {
        let log = Call.log([(0, ["a"]), (40, ["o"]), (45, ["a"]), (59, ["c"]), (60, ["a"])], end: 70)
        let segs = [Call.line(0, 10, 1), Call.line(10, 20, 1), Call.line(20, 30, 1), Call.line(30, 40, 1),
                    Call.line(40, 45, 1), Call.line(45, 59, 1), Call.line(59, 60, 1), Call.line(60, 70, 1)]
        let out = Call.refine(log, segs)
        #expect(out.moved == 0)
        #expect(out.segments == segs)
    }

    /// A line lit by two people at once is nobody's: it stays.
    @Test func anUnclearLineStays() {
        let log = Call.log([(0, ["a"]), (40, ["a", "c"]), (50, ["a"])], end: 60)
        let segs = [Call.line(0, 10, 1), Call.line(10, 20, 1), Call.line(20, 30, 1), Call.line(30, 40, 1),
                    Call.line(40, 50, 1), Call.line(50, 60, 1)]
        let out = Call.refine(log, segs)
        #expect(out.moved == 0)
    }

    @Test func offChangesNothing() {
        // Through the parameter, not the switch: tests run in parallel, and
        // flipping the shared switch made the others race it.
        let out = SpeakerLightRefine.refine(log: mixed.0, clockOffset: 0, segments: mixed.1, enabled: false)
        #expect(out.segments == mixed.1)
        #expect(out.line == nil)
    }

    /// On the real (scrubbed) Teams timeline, every voice the refine names
    /// clears the matcher's own bar — it moves lines, it never lowers one.
    @Test func onTheTeamsFixtureEveryNameClearsTheMatchersBar() throws {
        let log = try LightFixture.log("teams")
        let segs = try LightFixture.segments("teams")
        let offset = log.clockOffset(meetingStartedAt: Date(timeIntervalSince1970: 0))
        let before = SpeakerLightMatch.match(log: log, clockOffset: offset, segments: segs)
        let out = SpeakerLightRefine.refine(log: log, clockOffset: offset, segments: segs)
        #expect(out.segments.count == segs.count)
        let namedBefore = before.voices.filter { $0.name != nil }.reduce(0.0) { $0 + $1.readable }
        let namedAfter = out.result.voices.filter { $0.name != nil }.reduce(0.0) { $0 + $1.readable }
        #expect(namedAfter >= namedBefore)
        for v in out.result.voices where v.name != nil {
            #expect(v.lit >= SpeakerLightMatch.minEvidenceSeconds)
            #expect((v.top?.share ?? 0) >= SpeakerLightMatch.minShare)
        }
    }
}

/// The refine inside `MeetingSummary.write`: the notes get the split, and a
/// split voice's fingerprint — two people's average — is never kept.
struct SpeakerLightRefineWriteTests {

    /// Revert: `voiceprints.removeAll { r.split[$0.speaker] != nil }` → the
    /// mixed fingerprint is kept in the record, to be learned under a name. Red.
    @Test func aSplitVoicesFingerprintIsDropped() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-lrw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rows = [#"{"meta":{"v":1,"platform":"google_meet"}}"#,
                    #"{"participant":{"pid":"a","name":"Person A"}}"#,
                    #"{"participant":{"pid":"b","name":"Person B"}}"#,
                    #"{"obs":{"tMs":0,"speaking":["a"]}}"#, #"{"obs":{"tMs":20000,"speaking":["b"]}}"#,
                    #"{"obs":{"tMs":40000,"speaking":["a"]}}"#, #"{"obs":{"tMs":50000,"speaking":["b"]}}"#,
                    #"{"obs":{"tMs":60000,"speaking":["a"]}}"#, #"{"obs":{"tMs":92000,"speaking":["a","b"]}}"#,
                    #"{"end":{"tMs":100000}}"#]
        try rows.joined(separator: "\n").write(to: dir.appendingPathComponent(SpeakerLightLog.fileName),
                                               atomically: true, encoding: .utf8)
        var segs = stride(from: 0.0, to: 60, by: 10).map { Segment(start: $0, end: $0 + 10, speaker: .them(1), text: "line \(Int($0))") }
        // …and one line of voice 1 that both lit at once: nobody's, so it
        // stays on voice 1, which keeps its (mixed) fingerprint's number.
        segs += [Segment(start: 60, end: 90, speaker: .them(2), text: "a long line"),
                 Segment(start: 92, end: 100, speaker: .them(1), text: "both at once"),
                 Segment(start: 101, end: 102, speaker: .you, text: "ok")]
        let prints = [VoicePrint(speaker: 1, vector: [1, 0]), VoicePrint(speaker: 2, vector: [0, 1])]
        let out = await MeetingSummary.write(
            folder: dir, segments: segs, startedAt: Date(timeIntervalSince1970: 0), duration: 102,
            drift: DriftReport(systemSeconds: 102, micSeconds: 102, wallSeconds: 102),
            voiceprints: prints, brain: nil, summarise: false)
        #expect(out.record.voiceprints?.contains { $0.speaker == 1 } == false)
        #expect(out.record.voiceprints?.contains { $0.speaker == 2 } == true)
        #expect(out.record.lightsLine?.contains("split") == true)
        let text = try String(contentsOf: dir.appendingPathComponent("transcript.txt"), encoding: .utf8)
        #expect(text.contains("Person B: line 20"))
    }
}
