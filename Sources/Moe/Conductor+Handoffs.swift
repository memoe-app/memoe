import Foundation
import MoeBrain

/// "Running now": the jobs Moe handed to a helper, followed until they end.
///
/// The record is `HandoffBook` (MoeBrain); this is where it is fed. The turn
/// calling `delegate_task` opens one, Hermes's own `async_delegations` row
/// (read-only, `HermesDelegations`) moves it, the helper's result in the
/// inbox closes it, and a deadline closes one nothing can end any more.
///
/// **Never spoken.** The standing rule (`narrateStep`, 2026-09-16): nothing
/// deterministic and hard-coded is said to the person. A helper's outcome
/// is told by the model in its own words when the result arrives; these
/// states are only shown — on the island, in the chat, in Activity.
extension Conductor {

    nonisolated static var handoffsURL: URL { Paths.home.appendingPathComponent("handoffs.json") }
    /// How often Hermes is asked while something is running.
    static let handoffPoll: TimeInterval = 10

    func loadHandoffs() {
        if let data = try? Data(contentsOf: Self.handoffsURL) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            if let book = try? dec.decode(HandoffBook.self, from: data) { handoffBook = book }
        }
        handoffsChanged(save: false)
    }

    /// The turn handed a job to a helper.
    func handOffStarted(callID: String, label: String, thread: String, session: String,
                        replyTurn: String, at now: Date = Date()) {
        handoffBook.open(callID: callID, label: label, thread: thread, session: session,
                         replyTurn: replyTurn, at: now)
        Log.write("handoff: a job was handed to a helper — watching it under Running now")
        handoffsChanged()
    }

    /// The hand-off call came back. On a brain that runs helpers in the
    /// background that is the handle; on one that runs them in the
    /// foreground it is the whole job, and Hermes will have no row for it.
    func handOffCallReturned(callID: String, at now: Date = Date()) {
        guard handoffBook.items.contains(where: { $0.id == callID }) else { return }
        handoffBook.callReturned(callID: callID, at: now)
        handoffsChanged()
        refreshHandoffs()
    }

    /// Finished helpers' results waiting in the inbox: each closes its record
    /// once, as done or failed, before the turn that tells the person runs.
    func noteHelperResults(_ results: [ReminderChannels.Message], now: Date = Date()) {
        var changed = false
        for m in results where !handoffResultsSeen.contains(m.url) {
            handoffResultsSeen.insert(m.url)
            let before = handoffBook
            handoffBook.resultArrived(delegationID: m.delegationID.isEmpty ? nil : m.delegationID,
                                      session: m.sessionID, status: m.status, at: now)
            if handoffBook != before {
                Log.write("handoff: a helper's result arrived" + (m.status.isEmpty ? "" : " (\(m.status))"))
                changed = true
            }
        }
        if changed { handoffsChanged() }
    }

    /// Ask Hermes how the unfinished ones are doing, off the main thread.
    func refreshHandoffs() {
        let book = handoffBook
        let sessions = book.watchedSessions
        guard !sessions.isEmpty else { return }
        let since = (book.unfinished.map(\.startedAt).min() ?? Date()).addingTimeInterval(-60)
        let bound = book.unfinished.compactMap(\.delegationID)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let rows = HermesDelegations.rows(sessions: sessions, since: since)
            let live = bound.map { ($0, HermesDelegations.live($0)) }
            DispatchQueue.main.async {
                self?.applyHandoffReading(rows: rows, live: live, now: Date())
            }
        }
    }

    /// What `refreshHandoffs` read, applied. Internal for the tests.
    func applyHandoffReading(rows: [DelegationRow]?, live: [(String, (step: String?, updated: Date?))],
                             now: Date) {
        let before = handoffBook
        handoffBook.reconcile(rows: rows, now: now)
        for (id, l) in live { handoffBook.progress(delegationID: id, step: l.step, updated: l.updated) }
        for h in handoffBook.items where h.state.isOver {
            if let was = before.items.first(where: { $0.id == h.id }), !was.state.isOver {
                Log.write("handoff: a helper ended — \(h.state.rawValue)")
            }
        }
        if rows == nil, !handoffBook.unfinished.isEmpty {
            Log.write("handoff: Hermes's record of its helpers could not be read; showing elapsed time only")
        }
        if handoffBook != before { handoffsChanged() } else { handoffs = handoffBook.items }
    }

    func handoffsChanged(save: Bool = true) {
        handoffs = handoffBook.items
        if save {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            if let data = try? enc.encode(handoffBook) {
                try? FileManager.default.createDirectory(at: Self.handoffsURL.deletingLastPathComponent(),
                                                         withIntermediateDirectories: true)
                try? data.write(to: Self.handoffsURL, options: .atomic)
            }
        }
        // Poll while anything is unfinished, and not otherwise.
        if handoffBook.unfinished.isEmpty {
            handoffTimer?.invalidate(); handoffTimer = nil
        } else if handoffTimer == nil {
            let t = Timer(timeInterval: Self.handoffPoll, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshHandoffs() }
            }
            RunLoop.main.add(t, forMode: .common)
            handoffTimer = t
        }
    }

    /// Unfinished ones, oldest first.
    var runningHandoffs: [Handoff] {
        handoffs.filter { !$0.state.isOver }.sorted { $0.startedAt < $1.startedAt }
    }

    /// The island's marker at rest: "1 job running · 4m".
    func handoffSummary(now: Date = Date()) -> String? {
        HandoffBook.summary(runningHandoffs, now: now)
    }

    /// The live row's words for one record, pinned under its reply.
    static func handoffLine(_ h: Handoff, now: Date = Date()) -> String {
        let p = handoffParts(h, now: now)
        return p.detail.isEmpty ? "\(p.label) — \(p.status)" : "\(p.label) — \(p.status) · \(p.detail)"
    }

    /// The same, in three pieces, so a row can cut the label and the step
    /// and never the status: "Running · 4m" must survive a narrow card.
    static func handoffParts(_ h: Handoff, now: Date = Date()) -> (label: String, status: String, detail: String) {
        let label = h.label.isEmpty ? "A job" : h.label
        switch h.state {
        case .starting, .running:
            let status = "Running · \(HandoffBook.minutes(now.timeIntervalSince(h.startedAt)))"
            if let step = h.step, !step.isEmpty { return (label, status, step) }
            if let at = h.lastUpdate, now.timeIntervalSince(at) >= 120 {
                return (label, status, "no update since \(Activity.clock(at))")
            }
            return (label, status, "")
        case .done: return (label, "Done", "")
        case .failed: return (label, "Didn't finish", "")
        case .lost: return (label, "Lost: no result came back", "")
        }
    }
}
