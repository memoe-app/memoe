import Foundation

extension CleanupContext {

    /// What the cleanup knows about a finished meeting, from its folder: the
    /// invite (names, and names from bare addresses), the title, the voices
    /// named in it, the people the call window listed, the owner, and the
    /// remembered voices the invite backs up (`MeetingVocabulary.terms`).
    public static func forMeeting(folder: URL, owner: String?, known: [String] = [],
                                  glossary: [String] = []) -> CleanupContext {
        let record = try? MeetingRecord.load(folder.appendingPathComponent("meeting.json"))
        let roster = SpeakerLightLog.load(folder: folder).map(rosterNames) ?? []
        return build(attendees: record?.attendees ?? [], title: record?.eventTitle,
                     named: record?.speakerNames.compactMap(\.name) ?? [], roster: roster,
                     owner: owner, known: known, glossary: glossary)
    }

    /// The same, from its parts; what the live view uses before the meeting
    /// has a record.
    public static func build(attendees: [MeetingAttendee], title: String?, named: [String] = [],
                             roster: [String] = [], owner: String?, known: [String] = [],
                             glossary: [String] = []) -> CleanupContext {
        var people: [String] = []
        var seen = Set<String>()
        func add(_ n: String?) {
            guard let n = n?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty, !n.contains("@"),
                  !SpeakerNameBook.reserved.contains(n.lowercased()),
                  seen.insert(n.lowercased()).inserted else { return }
            people.append(n)
        }
        attendees.compactMap(\.displayName).forEach(add)
        roster.forEach(add)
        named.forEach(add)
        add(owner)
        var terms = MeetingVocabulary.terms(attendees: attendees, eventTitle: title, known: known, owner: owner)
        for p in people where !terms.contains(where: { $0.lowercased() == p.lowercased() }) { terms.append(p) }
        return CleanupContext(people: people, terms: terms, glossary: glossary, title: title)
    }

    /// The people the call window listed, badges off, the owner's tile too.
    public static func rosterNames(_ log: SpeakerLightLog) -> [String] {
        var seen = Set<String>()
        return SpeakerLightMatch.people(log, invited: []).values.filter { !$0.anonymous }.map(\.name).sorted()
            .filter { seen.insert($0.lowercased()).inserted }
    }
}

/// Sends lines to the model and applies what comes back: the part of the
/// cleanup that is the same live and after the meeting, kept here so it can
/// be driven by a stub brain in tests.
public enum TranscriptCleanupRun {

    /// At most this many lines, and this many words, a request. Edits are
    /// short whatever the lines are, so a long line no longer has to be
    /// copied back — but a reply still has to be read in one go.
    public static let maxLines = 12
    public static let maxWords = 400

    public struct Outcome: Sendable {
        /// Each answered line: its text with the accepted edits applied.
        public var cleaned: [String: TranscriptEdits.Applied] = [:]
        /// Lines whose request never came back usable, after one retry.
        public var unanswered: Set<String> = []
        public var proposed = 0
        public var malformed = 0
        /// Edits whose id was not one of the lines sent.
        public var strays = 0
        public var requests = 0
        public var retries = 0
        public var refused: [EditRefusal] = []

        public var accepted: [TranscriptEdit] { cleaned.values.flatMap(\.edits) }

        public init() {}

        mutating func merge(_ o: Outcome) {
            cleaned.merge(o.cleaned) { $1 }
            unanswered.formUnion(o.unanswered)
            proposed += o.proposed; malformed += o.malformed; strays += o.strays
            requests += o.requests; retries += o.retries
            refused += o.refused
        }
    }

    /// Lines in request-sized groups, in order.
    public static func batches(_ units: [TranscriptCleanup.Unit], maxLines: Int = maxLines,
                               maxWords: Int = maxWords) -> [[TranscriptCleanup.Unit]] {
        var out: [[TranscriptCleanup.Unit]] = [], cur: [TranscriptCleanup.Unit] = []
        var words = 0
        for u in units {
            let n = u.text.split(separator: " ").count
            if !cur.isEmpty, cur.count >= maxLines || words + n > maxWords {
                out.append(cur); cur = []; words = 0
            }
            cur.append(u); words += n
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// One batch: ask, apply each line's edits on their own, and when the
    /// reply is unreadable or late, ask again once with the batch halved.
    /// A line the reply simply has no edit for is answered — "nothing to
    /// change" is an answer — never a failure.
    public static func clean(_ units: [TranscriptCleanup.Unit], before: String?, after: String?,
                             context: CleanupContext, earlier: [TranscriptEdit] = [],
                             brain: MeetingBrain, deadline: Double, retry: Bool = true) async -> Outcome {
        var out = Outcome()
        guard !units.isEmpty else { return out }
        out.requests = 1
        let user = TranscriptCleanup.request(units: units, before: before, after: after,
                                             context: context, earlier: earlier)
        let reply = try? await withDeadline(deadline) {
            try await brain.complete(system: TranscriptCleanup.system, user: user)
        }
        guard let reply, let parsed = TranscriptCleanup.parse(reply) else {
            guard retry, units.count > 1 else {
                out.unanswered = Set(units.map(\.id))
                return out
            }
            let half = units.count / 2
            let a = Array(units[..<half]), b = Array(units[half...])
            let first = await clean(a, before: before, after: b.first?.text, context: context, earlier: earlier,
                                    brain: brain, deadline: deadline, retry: false)
            let second = await clean(b, before: a.last?.text, after: after, context: context, earlier: earlier,
                                     brain: brain, deadline: deadline, retry: false)
            out.merge(first); out.merge(second)
            out.retries += 1
            return out
        }
        out.proposed = parsed.edits.count
        out.malformed = parsed.malformed
        var byID: [String: [TranscriptEdit]] = [:]
        let ids = Set(units.map(\.id))
        for p in parsed.edits {
            guard ids.contains(p.id) else { out.strays += 1; continue }
            byID[p.id, default: []].append(p.edit)
        }
        for u in units {
            let applied = TranscriptEdits.apply(byID[u.id] ?? [], to: u.text, context: context)
            out.cleaned[u.id] = applied
            out.refused += applied.refused
        }
        return out
    }

    struct TimedOut: Error {}

    static func withDeadline<T: Sendable>(_ seconds: Double,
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

/// The live cleanup's context, set before the calendar is read and again
/// once it has been. Read from the cleaner's own queue.
public final class CleanupContextBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CleanupContext
    public init(_ value: CleanupContext) { self.value = value }
    public func set(_ new: CleanupContext) { lock.lock(); value = new; lock.unlock() }
    public func current() -> CleanupContext { lock.lock(); defer { lock.unlock() }; return value }
}
