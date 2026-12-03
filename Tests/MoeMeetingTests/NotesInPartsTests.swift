import Foundation
import Testing
@testable import MoeMeeting

// Notes for a meeting too long for the model to read at once (2026-12-02;
// the idea is Meetily's). The brain here is a stand-in with a small
// context: it refuses anything long, as a small model does.

private struct TooLong: Error {}

/// Refuses a request over `context` characters; otherwise answers with
/// notes naming the first clock time it was shown.
private final class SmallContext: MeetingBrain, @unchecked Sendable {
    let context: Int
    private let lock = NSLock()
    private var _asked: [Int] = []
    var asked: [Int] { lock.withLock { _asked } }
    init(context: Int) { self.context = context }

    func complete(system: String, user: String) async throws -> String {
        lock.withLock { _asked.append(user.count) }
        if system.contains("consecutive parts") {
            return #"{"title": "Whole meeting", "summary": "You covered it all."}"#
        }
        guard user.count <= context else { throw TooLong() }
        // The transcript sits between fences; its first line opens "[mm:ss]".
        var mark = "?"
        if let r = user.range(of: #"\[\d\d:\d\d\]"#, options: .regularExpression) {
            mark = String(user[r].dropFirst().dropLast())
        }
        return """
        <think>{not json}</think>
        {"title": "Part at \(mark)", "summary": "Summary from \(mark).",
         "decisions": ["Decided at \(mark)", "Keep the price"],
         "action_items": [{"who": "you", "what": "Task from \(mark)", "when": ""}],
         "todos": [], "open_questions": ["Open at \(mark)"],
         "topics": [{"heading": "Topic \(mark)", "points": ["Point \(mark)"]}]}
        """
    }
}

private func longMeeting(lines: Int) -> [Segment] {
    (0..<lines).map { i in
        Segment(start: Double(i) * 12, end: Double(i) * 12 + 10, speaker: i % 2 == 0 ? .you : .them(1),
                text: "This is sentence number \(i) of an invented meeting about the spring pricing plan and the hiring schedule.")
    }
}

@Suite struct LongMeetingNotes {

    @Test func aTranscriptIsCutAtLineEndsWithALittleOverlap() {
        let transcript = (0..<100).map { "[00:\(String(format: "%02d", $0 % 60))] you: line \($0) " + String(repeating: "x", count: 80) }
            .joined(separator: "\n")
        let pieces = NotesInParts.pieces(transcript, limit: 2_000, overlap: 2)
        #expect(pieces.count > 3)
        #expect(pieces.allSatisfy { $0.count <= 2_000 })
        #expect(pieces.allSatisfy { $0.hasPrefix("[") })              // never mid-line
        // The last two lines of a piece open the next.
        let tail = pieces[0].split(separator: "\n").suffix(2)
        #expect(pieces[1].split(separator: "\n").prefix(2).elementsEqual(tail))
        // Every line is in some piece.
        #expect((0..<100).allSatisfy { n in pieces.contains { $0.contains("line \(n) ") } })
        // Short enough to read whole: one piece, and nothing to split.
        #expect(NotesInParts.pieces("[00:01] you: hello").count == 1)
        #expect(NotesInParts.pieces("").isEmpty)
    }

    @Test func thePartsAreJoinedInOrderAndRepeatsAreSaidOnce() throws {
        let a = #"{"title": "First", "summary": "One.", "decisions": ["Keep the price", "Ship Friday"], "topics": [{"heading": "A", "points": ["p"]}]}"#
        let b = #"{"title": "Second", "summary": "Two.", "decisions": ["keep the price", "Hire two"], "topics": [{"heading": "B", "points": ["q"]}]}"#
        let merged = try #require(NotesInParts.merged([a, "not notes", b]))
        #expect(merged["title"] as? String == "First")
        #expect(merged["summary"] as? String == "One. Two.")
        #expect(merged["decisions"] as? [String] == ["Keep the price", "Ship Friday", "Hire two"])
        #expect((merged["topics"] as? [[String: Any]])?.compactMap { $0["heading"] as? String } == ["A", "B"])
        #expect(NotesInParts.merged(["nothing", ""]) == nil)
    }

    @Test func aThinkingBlockIsNotTheNotes() {
        let reply = "<think>maybe {this}</think>\n{\"title\": \"T\", \"summary\": \"S\"}"
        #expect(MeetingNotes.parse(reply)?.title == "T")
    }

    /// The whole of it: a model that cannot read the meeting at once still
    /// writes its notes.
    @Test func aMeetingTooLongToReadAtOnceStillGetsNotes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-parts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let segments = longMeeting(lines: 400)
        let brain = SmallContext(context: 24_000)

        let out = await MeetingSummary.write(
            folder: dir, segments: segments, startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            duration: 4_800, drift: DriftReport(systemSeconds: 4_800, micSeconds: 4_800, wallSeconds: 4_800),
            brain: brain, summarise: true)

        let notes = try #require(out.record.notes)
        #expect(out.record.summarised)
        #expect(notes.title == "Whole meeting")
        #expect(notes.summary == "You covered it all.")
        #expect(notes.topics.count >= 3)                       // one per part, in order
        #expect(notes.topics.map(\.heading) == notes.topics.map(\.heading).sorted())
        #expect(notes.decisions.filter { $0 == "Keep the price" }.count == 1)
        let md = try String(contentsOf: dir.appendingPathComponent("summary.md"), encoding: .utf8)
        #expect(md.contains("too long for your AI to read at once"))
        // The whole transcript was tried first (twice), then the pieces.
        #expect(brain.asked.prefix(2).allSatisfy { $0 > 24_000 })
    }

    /// A setup that works is asked exactly once, as before.
    @Test func aMeetingThatFitsIsAskedOnce() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-parts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let brain = SmallContext(context: 1_000_000)
        let out = await MeetingSummary.write(
            folder: dir, segments: longMeeting(lines: 400), startedAt: Date(), duration: 4_800,
            drift: DriftReport(systemSeconds: 4_800, micSeconds: 4_800, wallSeconds: 4_800),
            brain: brain, summarise: true)
        #expect(out.record.summarised)
        #expect(brain.asked.count == 1)
    }

    /// A short meeting that fails is not split: length was not the reason.
    @Test func aShortFailureIsNotSplit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-parts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let brain = SmallContext(context: 10)
        let out = await MeetingSummary.write(
            folder: dir, segments: longMeeting(lines: 6), startedAt: Date(), duration: 60,
            drift: DriftReport(systemSeconds: 60, micSeconds: 60, wallSeconds: 60),
            brain: brain, summarise: true)
        #expect(!out.record.summarised)
        #expect(brain.asked.count == 2)                        // the usual two attempts
    }
}
