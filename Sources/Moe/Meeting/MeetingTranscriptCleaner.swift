import Foundation
import MoeMeeting

/// Runs `TranscriptCleanup` for one meeting: the rules on every line as it
/// arrives, then the cheapest model on what is worth it, a chunk at a time
/// and one request at a time, a few seconds behind the live view.
///
/// Nothing here is in the way of the meeting. A request that fails, times
/// out or comes back wrong leaves its lines rule-cleaned, and the next chunk
/// goes on. The book is saved beside the recording after every chunk, so a
/// crash keeps what was cleaned.
actor MeetingTranscriptCleaner {

    /// At most this many lines a request.
    static let chunkLines = 12
    /// A line waits at most this long for others to go with it: the live
    /// view should be cleaned a few seconds behind, not twelve lines behind.
    /// (2026-12-03: a minute-long test never reached twelve, and nothing
    /// was cleaned until the meeting ended.)
    static let maxWait: Double = 8
    /// A fresh model session every this many chunks: warm enough to answer
    /// quickly, short enough that an hour's meeting is never re-sent whole
    /// on an API key that is billed per token.
    static let chunksPerSession = 10
    static let deadline: Double = 45

    private let folder: URL
    private let terms: @Sendable () -> [String]
    private let brainFor: @Sendable (Int) -> MeetingBrain?
    private let onChange: @Sendable (CleanBook) -> Void

    private var book: CleanBook
    private var queue: [Segment] = []
    private var queued = Set<String>()
    private var running = false
    private var oldestQueued: Date?
    private var chunks = 0
    private var brain: MeetingBrain?
    private var recent: [String] = []
    private(set) var stats = (sent: 0, taken: 0, refused: 0, failed: 0)

    init(folder: URL, terms: @escaping @Sendable () -> [String],
         brainFor: @escaping @Sendable (Int) -> MeetingBrain?,
         onChange: @escaping @Sendable (CleanBook) -> Void) {
        self.folder = folder
        self.terms = terms
        self.brainFor = brainFor
        self.onChange = onChange
        self.book = CleanBook.load(folder)
    }

    var current: CleanBook { book }

    /// New lines of the transcript. Each is rule-cleaned at once; the ones
    /// worth a model are queued for it.
    func offer(_ segments: [Segment]) {
        var changed = false
        for s in book.missing(segments) where !queued.contains(s.text) {
            let ruled = TranscriptCleanup.rules(s.text)
            if TranscriptCleanup.worthAModel(ruled) {
                queued.insert(s.text)
                queue.append(s)
                if ruled != s.text { book.set(ruled, for: s.text); changed = true }
            } else {
                book.set(ruled, for: s.text); changed = true
            }
        }
        if changed { publish() }
        if !queue.isEmpty, oldestQueued == nil {
            oldestQueued = Date()
            Task {
                try? await Task.sleep(nanoseconds: UInt64(Self.maxWait * 1_000_000_000))
                await self.kick()
            }
        }
        kick()
    }

    /// Send what is queued when there is a full request's worth, or when
    /// the oldest line has waited long enough.
    private func kick() {
        guard !running, !queue.isEmpty else { return }
        let waited = oldestQueued.map { Date().timeIntervalSince($0) >= Self.maxWait } ?? false
        guard queue.count >= Self.chunkLines || waited else { return }
        running = true
        oldestQueued = nil
        Task { await self.drain(all: true) }
    }

    /// The meeting has ended: clean what is left of `segments` (the final,
    /// re-diarised transcript), then write the readable copy.
    /// The meeting has ended: clean the record's own lines, then write the
    /// readable copy beside it.
    ///
    /// The record's lines, not the live pieces: `transcript.txt` joins a
    /// speaker's consecutive pieces into one line, so a book of pieces
    /// matched none of its lines and the page showed the original
    /// (2026-12-03). A whole line is also what lets the model read "a
    /// Mandel that's going to" as "a model". The pieces cleaned live still
    /// show in the live view; these are what the page shows.
    func finish() async {
        while running { try? await Task.sleep(nanoseconds: 200_000_000) }
        let record = folder.appendingPathComponent("transcript.txt")
        guard let raw = try? String(contentsOf: record, encoding: .utf8) else { return }
        let units = CleanBook.recordLines(raw).enumerated().map {
            Segment(start: Double($0.offset), end: Double($0.offset) + 1, speaker: .you, text: $0.element)
        }
        queue.removeAll()
        queued.removeAll()
        oldestQueued = nil
        recent = []
        offer(units)
        while running { try? await Task.sleep(nanoseconds: 200_000_000) }
        running = true
        await drain(all: true)
        book.save(folder)
        publish()
        let text = raw.split(separator: "\n", omittingEmptySubsequences: false)
            .map { CleanBook.readableLine(String($0), book: book) }.joined(separator: "\n")
        try? text.write(to: folder.appendingPathComponent(CleanBook.readable), atomically: true, encoding: .utf8)
        Log.write("meeting: readable transcript written — \(stats.sent) line(s) to the model, "
                  + "\(stats.taken) taken, \(stats.refused) refused, \(stats.failed) left as said")
    }

    private func drain(all: Bool) async {
        defer { running = false }
        while queue.count >= (all ? 1 : Self.chunkLines) {
            // Lines that arrive while a request is out wait for the next
            // kick, not this loop, so the live view moves a chunk at a time.
            let chunk = Array(queue.prefix(Self.chunkLines))
            queue.removeFirst(chunk.count)
            await clean(chunk)
            for s in chunk { queued.remove(s.text) }
        }
    }

    private func clean(_ chunk: [Segment]) async {
        if chunks % Self.chunksPerSession == 0 { brain = brainFor(chunks / Self.chunksPerSession) }
        chunks += 1
        guard let brain else { return }
        let raw = chunk.map(\.text)
        let ruled = raw.map { book.clean($0) ?? TranscriptCleanup.rules($0) }
        let vocabulary = terms()
        let user = TranscriptCleanup.request(lines: ruled, before: recent, terms: vocabulary)
        stats.sent += chunk.count
        let reply: String
        do {
            reply = try await withDeadline(Self.deadline) {
                try await brain.complete(system: TranscriptCleanup.system, user: user)
            }
        } catch {
            stats.failed += chunk.count
            Log.write("meeting: cleanup chunk left as said (\(error.localizedDescription))")
            return
        }
        guard let lines = TranscriptCleanup.parse(reply, count: chunk.count) else {
            stats.failed += chunk.count
            Log.write("meeting: cleanup reply was not \(chunk.count) line(s); chunk left as said")
            return
        }
        var refusals: [String] = []
        for (i, line) in lines.enumerated() {
            let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let why = TranscriptCleanup.accept(clean, raw: raw[i], terms: vocabulary) {
                stats.refused += 1
                refusals.append(why.rawValue)
                book.set(ruled[i], for: raw[i])
            } else {
                stats.taken += 1
                book.set(clean, for: raw[i])
            }
        }
        if !refusals.isEmpty {
            // Which check, never the words: they are other people's.
            Log.write("meeting: cleanup kept \(refusals.count) line(s) as said (\(refusals.joined(separator: ", ")))")
        }
        recent = Array((recent + raw.map { book.clean($0) ?? $0 }).suffix(4))
        book.save(folder)
        publish()
    }

    private func publish() {
        let snapshot = book
        onChange(snapshot)
    }

    private struct TimedOut: Error, LocalizedError {
        var errorDescription: String? { "no answer in time" }
    }

    private func withDeadline<T: Sendable>(_ seconds: Double,
                                           _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TimedOut()
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }
}
