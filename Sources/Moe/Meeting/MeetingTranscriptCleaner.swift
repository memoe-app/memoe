import Foundation
import MoeDictation
import MoeMeeting

/// Runs `TranscriptCleanup` for one meeting: the rules on every line as it
/// arrives, then the cheapest model on what is worth it, a batch at a time,
/// a few seconds behind the live view; and after the meeting, on the
/// record's own final lines, then one spelling per name.
///
/// The model answers with edits (`TranscriptEdit`), each checked on its own
/// (`TranscriptEdits.check`). Nothing here is in the way of the meeting: a
/// request that fails or times out is asked again once, halved, and then
/// leaves its lines rule-cleaned. The book is saved beside the recording
/// after every batch, so a crash keeps what was cleaned.
///
/// **Live and after.** The after-call pass re-recognises each stream whole
/// and replaces the live words, so the live view's cleaned lines are not
/// the record's. The pass at the end therefore cleans the final
/// `transcript.txt` (written before this runs — `MeetingSession.finish`),
/// and what the live pass learned is not thrown away: every name and
/// sound-alike fix it made goes with each later request as "fixed earlier",
/// and is evidence for the consistency pass.
actor MeetingTranscriptCleaner {

    /// A line waits at most this long for others to go with it: the live
    /// view should be cleaned a few seconds behind, not a batch behind.
    /// (2026-12-03: a minute-long test never filled a batch, and nothing
    /// was cleaned until the meeting ended.)
    ///
    /// Twenty, not the eight it was: on 2026-12-08 a 107-minute meeting
    /// sent about three lines a request live — some six hundred requests,
    /// each a fresh session costing about five seconds of start-up before
    /// the model read a word, and on an API key each one billed. Twenty
    /// seconds behind is still a few lines behind, and about half the
    /// requests.
    static let maxWait: Double = 20
    static let deadline: Double = 45
    /// After the meeting nobody is watching it happen; a slower answer is
    /// still an answer.
    static let finishDeadline: Double = 90
    /// Requests at once after the meeting. Each is its own short session
    /// (`MeetingBrainPurpose.cleanup` is not continuous). Four: at two, a
    /// 107-minute meeting's readable copy waited on fifty requests of about
    /// fifteen seconds each, in pairs.
    static let parallel = 4
    /// After the meeting a request carries more lines than live: each one
    /// is a session of its own whose start-up costs the same however much
    /// it carries, and the reply is edits, which stay short whatever the
    /// lines are. Live keeps `TranscriptCleanupRun.maxLines`, because there
    /// a batch is what the view waits for.
    static let finishMaxLines = 30
    static let finishMaxWords = 1_200

    struct Stats {
        var requests = 0, retries = 0, lines = 0, unanswered = 0
        var proposed = 0, accepted = 0, malformed = 0, strays = 0, unified = 0
        var refused: [String: Int] = [:]
        var acceptedByKind: [String: Int] = [:]

        mutating func add(_ o: TranscriptCleanupRun.Outcome, lines n: Int) {
            requests += o.requests; retries += o.retries; lines += n
            unanswered += o.unanswered.count
            proposed += o.proposed; malformed += o.malformed; strays += o.strays
            for e in o.accepted { accepted += 1; acceptedByKind[e.kind.rawValue, default: 0] += 1 }
            for r in o.refused { refused[r.rawValue, default: 0] += 1 }
        }
    }

    private let folder: URL
    private let context: @Sendable () -> CleanupContext
    private let contextAtEnd: @Sendable () -> CleanupContext
    private let makeBrain: @Sendable () -> MeetingBrain?
    private let isCommonWord: @Sendable (String) -> Bool
    private let onChange: @Sendable (CleanBook) -> Void

    private var book: CleanBook
    private var queue: [Segment] = []
    private var queued = Set<String>()
    private var running = false
    private var oldestQueued: Date?
    private var brain: MeetingBrain?
    private var brainMade = false
    private var recent: String?
    private var pieces = 0
    /// The meeting has stopped: what arrives now is the after-call pass's
    /// final lines, which `finish` cleans in parallel. Cleaning them here
    /// too, one request at a time, is what kept a 107-minute meeting's
    /// readable copy waiting twelve minutes before `finish` could start.
    private var liveEnded = false
    /// Name and sound-alike fixes accepted so far, live and after.
    private var earlier: [TranscriptEdit] = []
    private(set) var stats = Stats()

    init(folder: URL,
         context: @escaping @Sendable () -> CleanupContext,
         contextAtEnd: @escaping @Sendable () -> CleanupContext,
         brain: @escaping @Sendable () -> MeetingBrain?,
         isCommonWord: @escaping @Sendable (String) -> Bool = { CommonWords.system.containsInflected($0) },
         onChange: @escaping @Sendable (CleanBook) -> Void) {
        self.folder = folder
        self.context = context
        self.contextAtEnd = contextAtEnd
        self.makeBrain = brain
        self.isCommonWord = isCommonWord
        self.onChange = onChange
        self.book = CleanBook.load(folder)
    }

    var current: CleanBook { book }

    private func theBrain() -> MeetingBrain? {
        if !brainMade { brain = makeBrain(); brainMade = true }
        return brain
    }

    // MARK: - Live

    /// New lines of the transcript. Each is rule-cleaned at once; the ones
    /// worth a model are queued for it.
    func offer(_ segments: [Segment]) {
        guard !liveEnded else { return }
        var changed = false
        for s in book.missing(segments) where !queued.contains(s.text) {
            let ruled = TranscriptCleanup.rules(s.text)
            if TranscriptCleanup.worthAModel(ruled) {
                queued.insert(s.text)
                queue.append(s)
            }
            if ruled != s.text || !TranscriptCleanup.worthAModel(ruled) {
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

    private func kick() {
        guard !running, !queue.isEmpty else { return }
        let waited = oldestQueued.map { Date().timeIntervalSince($0) >= Self.maxWait } ?? false
        guard queue.count >= TranscriptCleanupRun.maxLines || waited else { return }
        running = true
        oldestQueued = nil
        Task { await self.drainLive() }
    }

    /// The meeting has stopped. Lines still waiting are left to `finish`,
    /// and a request already out is the last one.
    func endLive() {
        liveEnded = true
        queue.removeAll(); queued.removeAll(); oldestQueued = nil
    }

    private func drainLive() async {
        defer { running = false }
        while !queue.isEmpty, !liveEnded {
            // Lines that arrive while a request is out wait for the next
            // kick, so the live view moves a batch at a time.
            let units = queue.prefix(TranscriptCleanupRun.maxLines).enumerated().map {
                TranscriptCleanup.Unit(id: "p\(pieces + $0.offset + 1)", text: TranscriptCleanup.rules($0.element.text))
            }
            guard let first = TranscriptCleanupRun.batches(units).first else { return }
            pieces += first.count
            let sent = Array(queue.prefix(first.count))
            queue.removeFirst(first.count)
            guard let brain = theBrain() else {
                for s in sent { queued.remove(s.text); book.set(TranscriptCleanup.rules(s.text), for: s.text) }
                continue
            }
            let o = await TranscriptCleanupRun.clean(first, before: recent, after: nil, context: context(),
                                                     earlier: earlier, brain: brain, deadline: Self.deadline)
            stats.add(o, lines: first.count)
            for (s, u) in zip(sent, first) {
                queued.remove(s.text)
                if let a = o.cleaned[u.id] { book.set(a.text, for: s.text, edits: a.edits) }
                else { book.set(u.text, for: s.text) }
            }
            book.count(o.refused)
            learn(o.accepted)
            recent = sent.last.flatMap { book.clean($0.text) }
            book.save(folder)
            publish()
        }
    }

    private func learn(_ edits: [TranscriptEdit]) {
        earlier += edits.filter { $0.kind == .name || $0.kind == .soundAlike }
        if earlier.count > 40 { earlier.removeFirst(earlier.count - 40) }
    }

    // MARK: - After the meeting

    /// The meeting has ended and `transcript.txt` is final: clean the
    /// record's own lines, spell each name one way, then write the readable
    /// copy beside it.
    func finish() async {
        endLive()
        while running { try? await Task.sleep(nanoseconds: 200_000_000) }
        running = true
        defer { running = false }
        queue.removeAll(); queued.removeAll(); oldestQueued = nil
        let record = folder.appendingPathComponent("transcript.txt")
        guard let raw = try? String(contentsOf: record, encoding: .utf8) else { return }
        let raws = CleanBook.recordLines(raw)
        let ruled = raws.map(TranscriptCleanup.rules)
        let ctx = contextAtEnd()

        // One unit per distinct line worth a model; its neighbours in the
        // record are the context either side of its batch.
        var units: [TranscriptCleanup.Unit] = []
        var position: [String: Int] = [:]
        for (i, r) in raws.enumerated() {
            guard TranscriptCleanup.worthAModel(ruled[i]) else { book.set(ruled[i], for: r); continue }
            guard position[r] == nil else { continue }
            position[r] = i
            units.append(TranscriptCleanup.Unit(id: "L\(i + 1)", text: ruled[i]))
        }
        let batches = TranscriptCleanupRun.batches(units, maxLines: Self.finishMaxLines,
                                                   maxWords: Self.finishMaxWords)
        let brain = theBrain()
        let earlier = self.earlier
        var outcomes: [Int: TranscriptCleanupRun.Outcome] = [:]
        if let brain, !batches.isEmpty {
            await withTaskGroup(of: (Int, TranscriptCleanupRun.Outcome).self) { group in
                var next = 0
                func around(_ b: [TranscriptCleanup.Unit]) -> (String?, String?) {
                    let lo = b.first.map(Self.index) ?? 0, hi = b.last.map(Self.index) ?? 0
                    return (lo > 0 ? ruled[lo - 1] : nil, hi + 1 < ruled.count ? ruled[hi + 1] : nil)
                }
                while next < min(Self.parallel, batches.count) {
                    let i = next, b = batches[i], (before, after) = around(b)
                    group.addTask {
                        (i, await TranscriptCleanupRun.clean(b, before: before, after: after, context: ctx,
                                                             earlier: earlier, brain: brain,
                                                             deadline: Self.finishDeadline))
                    }
                    next += 1
                }
                while let (i, o) = await group.next() {
                    outcomes[i] = o
                    if next < batches.count {
                        let j = next, b = batches[j], (before, after) = around(b)
                        group.addTask {
                            (j, await TranscriptCleanupRun.clean(b, before: before, after: after, context: ctx,
                                                                 earlier: earlier, brain: brain,
                                                                 deadline: Self.finishDeadline))
                        }
                        next += 1
                    }
                }
            }
        }
        var accepted: [TranscriptEdit] = []
        for (i, b) in batches.enumerated() {
            let o = outcomes[i] ?? TranscriptCleanupRun.Outcome()
            stats.add(o, lines: b.count)
            book.count(o.refused)
            accepted += o.accepted
            for u in b {
                let r = raws[Self.index(u)]
                if let a = o.cleaned[u.id] { book.set(a.text, for: r, edits: a.edits) }
                else { book.set(u.text, for: r) }
                if outcomes[i] == nil { stats.unanswered += 1 }
            }
        }

        // One spelling per name, across the whole record.
        let cleanedLines = raws.map { book.clean($0) ?? $0 }
        let changes = TranscriptConsistency.changes(lines: cleanedLines, context: ctx,
                                                    evidence: earlier + accepted, isCommonWord: isCommonWord)
        if !changes.isEmpty {
            for r in Set(raws) {
                let current = book.clean(r) ?? r
                let (text, edits) = TranscriptConsistency.apply(changes, to: current)
                guard !edits.isEmpty else { continue }
                book.set(text, for: r, edits: (book.edits[r] ?? []) + edits)
                stats.unified += edits.count
            }
        }
        book.keep(only: Set(raws))
        book.save(folder)
        publish()
        let text = raw.split(separator: "\n", omittingEmptySubsequences: false)
            .map { CleanBook.readableLine(String($0), book: book) }.joined(separator: "\n")
        try? text.write(to: folder.appendingPathComponent(CleanBook.readable), atomically: true, encoding: .utf8)
        Log.write("meeting: readable transcript written — " + summary)
    }

    /// The record line a unit of the after-meeting pass stands for ("L3" → 2).
    static func index(_ u: TranscriptCleanup.Unit) -> Int { (Int(u.id.dropFirst()) ?? 1) - 1 }

    /// Counts only, never the words: they are other people's.
    var summary: String {
        let kinds = stats.acceptedByKind.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        let why = stats.refused.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        return "\(stats.lines) line(s) to the model in \(stats.requests) request(s)"
            + (stats.retries > 0 ? " (\(stats.retries) halved and asked again)" : "")
            + "; \(stats.proposed) edit(s) proposed, \(stats.accepted) taken"
            + (kinds.isEmpty ? "" : " (\(kinds.joined(separator: ", ")))")
            + ", \(stats.refused.values.reduce(0, +)) refused"
            + (why.isEmpty ? "" : " (\(why.joined(separator: ", ")))")
            + (stats.malformed + stats.strays > 0 ? ", \(stats.malformed + stats.strays) unusable" : "")
            + "; \(stats.unanswered) line(s) unanswered; \(stats.unified) name spelling(s) unified"
    }

    private func publish() {
        let snapshot = book
        onChange(snapshot)
    }
}
