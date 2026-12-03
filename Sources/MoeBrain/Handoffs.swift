import Foundation

/// One job Moe handed off to a helper (`delegate_task`) — what the island,
/// the chat and Settings › Activity show as "Running now".
///
/// The owner, on a fresh install signed in with ChatGPT: Moe said it was
/// working on something and nothing happened. On a brain that runs helpers
/// in the background the turn ends the moment the helper is handed the job,
/// and until now the helper was invisible from then on: a success arrived
/// as a new turn, and a failure or a helper that simply vanished arrived as
/// nothing at all. Hermes keeps every background helper in its own table
/// (`async_delegations` in `state.db`, with `running`, `completed`,
/// `error`, `stalled`, `unknown`…); Moe never read it.
///
/// A record is opened when the turn calls `delegate_task`, bound to
/// Hermes's own row when that appears (same session, dispatched after the
/// call), and closed by whichever comes first: Hermes's row reaching an end
/// state, the helper's result arriving in the inbox, or a deadline with no
/// result. Read-only on Hermes's side, always.
public struct Handoff: Codable, Equatable, Identifiable, Sendable {

    public enum State: String, Codable, Sendable {
        /// Handed the job; Hermes's row not seen yet.
        case starting
        case running
        case done
        case failed
        /// No result, and nothing left that could produce one.
        case lost

        public var isOver: Bool { self == .done || self == .failed || self == .lost }
    }

    /// The tool call that handed it off, or Hermes's delegation id for a
    /// helper found without one (a call that fanned out into several).
    public var id: String
    public var delegationID: String?
    /// What it was asked to do: Hermes's goal when known, else the call's
    /// preview.
    public var label: String
    /// The conversation it was handed off from (ledger thread id).
    public var thread: String
    /// The Hermes session (`X-Hermes-Session-Id`) — how its row is found.
    public var session: String
    /// The chat turn whose reply handed it off, as a UUID string; the live
    /// row is pinned under it.
    public var replyTurn: String
    public var startedAt: Date
    public var state: State
    public var endedAt: Date?
    /// The call came back (`toolFinished`). A call that came back with no
    /// row behind it ran inside the turn, and is not a background job.
    public var callReturned: Date?
    /// The helper's last sign of life — its live transcript written.
    public var lastUpdate: Date?
    /// What the helper is doing now, off its live transcript, when known.
    public var step: String?

    public init(id: String, delegationID: String? = nil, label: String, thread: String,
                session: String, replyTurn: String, startedAt: Date, state: State = .starting) {
        self.id = id; self.delegationID = delegationID; self.label = label
        self.thread = thread; self.session = session; self.replyTurn = replyTurn
        self.startedAt = startedAt; self.state = state
    }
}

/// One row of Hermes's `async_delegations`, as much of it as Moe reads.
public struct DelegationRow: Equatable, Sendable {
    public var id: String
    public var parentSession: String
    /// Hermes's word: running, stalling, finalizing, completed, error,
    /// failed, timeout, stalled, interrupted, unknown…
    public var state: String
    public var dispatchedAt: Date
    public var completedAt: Date?
    public var goal: String

    public init(id: String, parentSession: String, state: String, dispatchedAt: Date,
                completedAt: Date? = nil, goal: String = "") {
        self.id = id; self.parentSession = parentSession; self.state = state
        self.dispatchedAt = dispatchedAt; self.completedAt = completedAt; self.goal = goal
    }
}

/// Every handed-off job Moe knows about, and the rules that move them.
public struct HandoffBook: Codable, Equatable, Sendable {

    public var items: [Handoff] = []

    public init(items: [Handoff] = []) { self.items = items }

    /// A call that came back with no row behind it, past this, ran inside
    /// the turn (a brain that runs helpers in the foreground): dropped.
    public static let bindGrace: TimeInterval = 90
    /// A helper with no result this long after it started is lost. Hermes
    /// calls its own helpers stalled long before this (7.5 min idle, 20 min
    /// in one step); this is for the one whose owner went away entirely.
    public static let lostAfter: TimeInterval = 6 * 3600
    /// Finished ones are kept this long, for Activity and the pinned row.
    public static let keepEnded: TimeInterval = 7 * 86_400
    public static let keepAtMost = 60

    // MARK: - Moves

    /// The turn called `delegate_task`.
    public mutating func open(callID: String, label: String, thread: String, session: String,
                              replyTurn: String, at now: Date) {
        guard !items.contains(where: { $0.id == callID }) else { return }
        items.append(Handoff(id: callID, label: Self.clean(label), thread: thread,
                             session: session, replyTurn: replyTurn, startedAt: now))
    }

    /// The call came back.
    public mutating func callReturned(callID: String, at now: Date) {
        guard let i = items.firstIndex(where: { $0.id == callID }) else { return }
        if items[i].callReturned == nil { items[i].callReturned = now }
    }

    /// Hermes's rows for the sessions in the book, or nil when they could not
    /// be read — which is not the same as "there are none", and never drops
    /// or ends anything on its own.
    public mutating func reconcile(rows: [DelegationRow]?, now: Date) {
        if let rows {
            for row in rows.sorted(by: { $0.dispatchedAt < $1.dispatchedAt }) {
                if let i = items.firstIndex(where: { $0.delegationID == row.id }) {
                    apply(row, to: i, now: now)
                } else if let i = items.firstIndex(where: {
                    $0.delegationID == nil && $0.session == row.parentSession
                        && row.dispatchedAt >= $0.startedAt.addingTimeInterval(-10)
                }) {
                    items[i].delegationID = row.id
                    if !row.goal.isEmpty { items[i].label = Self.clean(row.goal) }
                    apply(row, to: i, now: now)
                } else if let sibling = items.last(where: {
                    $0.session == row.parentSession && row.dispatchedAt >= $0.startedAt.addingTimeInterval(-10)
                }) {
                    // One call that fanned out into several helpers: each is
                    // its own row, pinned under the same reply.
                    var h = Handoff(id: row.id, delegationID: row.id,
                                    label: Self.clean(row.goal.isEmpty ? sibling.label : row.goal),
                                    thread: sibling.thread, session: sibling.session,
                                    replyTurn: sibling.replyTurn, startedAt: row.dispatchedAt)
                    h.callReturned = sibling.callReturned
                    items.append(h)
                    apply(row, to: items.count - 1, now: now)
                }
            }
            // Bound, still running, and its row is gone: nothing can end it.
            for i in items.indices where !items[i].state.isOver {
                guard let id = items[i].delegationID,
                      !rows.contains(where: { $0.id == id }) else { continue }
                end(i, .lost, at: now)
            }
            // A call that came back with no row: it ran inside the turn.
            items.removeAll { h in
                h.state == .starting && h.delegationID == nil
                    && (h.callReturned.map { now.timeIntervalSince($0) >= Self.bindGrace } ?? false)
            }
        }
        for i in items.indices where !items[i].state.isOver
            && now.timeIntervalSince(items[i].startedAt) >= Self.lostAfter {
            end(i, .lost, at: now)
        }
        prune(now: now)
    }

    /// The helper's result reached the inbox (moe-screen `completions.py`).
    /// `status` is Hermes's word for how it ended, when the file carried it.
    /// Without an id, the oldest unfinished one from that session is closed.
    public mutating func resultArrived(delegationID: String?, session: String, status: String,
                                       at now: Date) {
        let state = Self.state(forHermes: status.isEmpty ? "completed" : status) ?? .done
        let ended: Handoff.State = state.isOver ? state : .done
        if let id = delegationID, !id.isEmpty,
           let i = items.firstIndex(where: { $0.delegationID == id || $0.id == id }) {
            if !items[i].state.isOver { end(i, ended, at: now) }
            return
        }
        if let i = items.firstIndex(where: { !$0.state.isOver && (session.isEmpty || $0.session == session) }) {
            end(i, ended, at: now)
        }
    }

    /// The helper's live transcript: its latest step and when it last wrote.
    public mutating func progress(delegationID: String, step: String?, updated: Date?) {
        guard let i = items.firstIndex(where: { $0.delegationID == delegationID }) else { return }
        if let step, !step.isEmpty { items[i].step = step }
        if let updated { items[i].lastUpdate = max(updated, items[i].lastUpdate ?? updated) }
    }

    // MARK: - Reading

    public var unfinished: [Handoff] { items.filter { !$0.state.isOver } }

    /// The sessions worth asking Hermes about: those with a helper still
    /// unfinished.
    public var watchedSessions: [String] {
        Array(Set(unfinished.map(\.session).filter { !$0.isEmpty })).sorted()
    }

    /// "1 job running · 4m", "2 jobs running · 12m" (the oldest), or nil.
    public static func summary(_ running: [Handoff], now: Date) -> String? {
        guard let oldest = running.map(\.startedAt).min() else { return nil }
        let n = running.count
        return "\(n) job\(n == 1 ? "" : "s") running · \(minutes(now.timeIntervalSince(oldest)))"
    }

    /// "4m", "1h 12m", "<1m".
    public static func minutes(_ seconds: TimeInterval) -> String {
        let m = Int(max(0, seconds) / 60)
        if m < 1 { return "<1m" }
        if m < 60 { return "\(m)m" }
        return "\(m / 60)h \(m % 60)m"
    }

    /// Hermes's state word as one of ours; nil for a word it has never used.
    public static func state(forHermes word: String) -> Handoff.State? {
        switch word.lowercased() {
        case "running", "stalling", "finalizing", "dispatched": return .running
        case "completed", "done", "success", "ok": return .done
        case "error", "failed", "failure", "timeout", "stalled", "interrupted", "cancelled",
             "rejected": return .failed
        case "unknown", "dropped", "lost": return .lost
        default: return nil
        }
    }

    // MARK: - Inside

    private mutating func apply(_ row: DelegationRow, to i: Int, now: Date) {
        // An unrecognised word is not health: it leaves the record as it was.
        guard let state = Self.state(forHermes: row.state) else { return }
        if state.isOver {
            if !items[i].state.isOver { end(i, state, at: row.completedAt ?? now) }
        } else if items[i].state == .starting {
            items[i].state = .running
        }
    }

    private mutating func end(_ i: Int, _ state: Handoff.State, at when: Date) {
        items[i].state = state
        items[i].endedAt = when
    }

    private mutating func prune(now: Date) {
        items.removeAll { h in
            h.state.isOver && now.timeIntervalSince(h.endedAt ?? h.startedAt) > Self.keepEnded
        }
        if items.count > Self.keepAtMost {
            let over = items.count - Self.keepAtMost
            var dropped = 0
            items.removeAll { h in
                guard dropped < over, h.state.isOver else { return false }
                dropped += 1
                return true
            }
        }
    }

    /// One line: the first line of a goal, whitespace folded, cut near 120.
    static func clean(_ s: String) -> String {
        let first = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? s
        let folded = first.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard folded.count > 120 else { return folded }
        let head = folded.prefix(120)
        let cut = head.lastIndex(of: " ").map { head[..<$0] } ?? head
        return cut + "…"
    }
}

/// A helper's live transcript (`cache/delegation/live/<id>/task-N.log`,
/// "append-only; streams while the subagent runs"): the last step it began.
public enum HelperTranscript {
    /// The newest `tool | -> name(args)` line in `tail`, as "name(args)"
    /// cut to a line; nil when there is none.
    public static func lastStep(in tail: String) -> String? {
        for line in tail.split(whereSeparator: \.isNewline).reversed() {
            guard let bar = line.firstIndex(of: "|") else { continue }
            let head = line[..<bar].split(whereSeparator: \.isWhitespace)
            guard head.count >= 2, head[1] == "tool" else { continue }
            var body = line[line.index(after: bar)...].trimmingCharacters(in: .whitespaces)
            if body.hasPrefix("->") { body = String(body.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            guard !body.isEmpty else { continue }
            return HandoffBook.clean(body.count > 80 ? String(body.prefix(80)) + "…" : body)
        }
        return nil
    }
}
