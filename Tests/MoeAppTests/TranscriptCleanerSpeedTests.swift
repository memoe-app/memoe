import Foundation
import Testing
import MoeMeeting
@testable import Moe

/// The readable copy after a meeting: the live pass stops when the meeting
/// does, so the final lines are cleaned once, in parallel batches, and not
/// first one request at a time. Every line here is invented.
struct TranscriptCleanerSpeedTests {

    final class CountingBrain: MeetingBrain, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls = 0, _inFlight = 0, _maxInFlight = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        var maxInFlight: Int { lock.lock(); defer { lock.unlock() }; return _maxInFlight }
        func complete(system: String, user: String) async throws -> String {
            lock.lock(); _calls += 1; _inFlight += 1; _maxInFlight = max(_maxInFlight, _inFlight); lock.unlock()
            try await Task.sleep(nanoseconds: 50_000_000)
            lock.lock(); _inFlight -= 1; lock.unlock()
            return #"{"edits": []}"#
        }
    }

    static func folder(lines: Int) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clean-speed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = (0..<lines).map { i in
            "[\(String(format: "%02d", i / 60)):\(String(format: "%02d", i % 60))] them (speaker 1): "
                + "line number \(i) says a few ordinary words about the plan"
        }.joined(separator: "\n")
        try text.write(to: dir.appendingPathComponent("transcript.txt"), atomically: true, encoding: .utf8)
        return dir
    }

    static func cleaner(_ dir: URL, brain: CountingBrain) -> MeetingTranscriptCleaner {
        let ctx = CleanupContext(people: [], terms: [], glossary: [], title: nil)
        return MeetingTranscriptCleaner(folder: dir, context: { ctx }, contextAtEnd: { ctx },
                                        brain: { brain }, isCommonWord: { _ in true }, onChange: { _ in })
    }

    @Test func linesOfferedAfterTheMeetingStopsAreLeftToFinish() async throws {
        let dir = try Self.folder(lines: 0)
        defer { try? FileManager.default.removeItem(at: dir) }
        let brain = CountingBrain()
        let c = Self.cleaner(dir, brain: brain)
        await c.endLive()
        let segs = (0..<40).map { Segment(start: Double($0), end: Double($0) + 1, speaker: .them(1),
                                          text: "final line \($0) with some words in it") }
        await c.offer(segs)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(brain.calls == 0, "the after-call pass's lines must not be cleaned live as well")
    }

    @Test func finishSendsFewWideBatchesSeveralAtATime() async throws {
        let dir = try Self.folder(lines: 300)
        defer { try? FileManager.default.removeItem(at: dir) }
        let brain = CountingBrain()
        let c = Self.cleaner(dir, brain: brain)
        await c.finish()
        // 300 lines of 12 words: the old 12-line / 400-word batches were 25.
        #expect(brain.calls <= 12, "requests: \(brain.calls)")
        #expect(brain.maxInFlight > 2, "at once: \(brain.maxInFlight)")
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(CleanBook.readable).path))
    }
}
