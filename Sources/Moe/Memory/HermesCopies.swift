import Foundation
import MoeLedger

/// Hermes's own copy of a deleted chat, and the facts learned in it
/// (docs/FORGET.md).
///
/// Deleting a chat through the ledger destroys its words everywhere the
/// ledger reaches — but Hermes keeps every session it served in `state.db`,
/// the Claude Code child keeps a transcript of each, and Moe's
/// `session_search` reads them all. So a chat you deleted stayed findable by
/// Moe. Now the sessions that served a deleted thread are deleted too, by
/// claimstore's `cli.py forget-sessions`, which also forgets the facts
/// learned in them.
///
/// Queued in `ledger/hermes-forget.json` and drained off the main thread, so
/// a delete never waits on Hermes and a crash forgets nothing it promised.
/// The session the brain is using is never touched: it waits for the turn to
/// end (`drain(busy:)` is called again then).
enum HermesCopies {
    struct State: Codable, Equatable {
        var pending: [String] = []
        /// Sessions already forgotten, so the launch sweep asks Hermes once.
        var done: [String] = []
        /// Pending sessions whose facts stay: a chat rewritten without some
        /// of its messages (`Conductor.forget`) loses those messages, not
        /// what the rest taught. The facts the card listed go separately.
        var keepFacts: [String] = []

        init(pending: [String] = [], done: [String] = [], keepFacts: [String] = []) {
            self.pending = pending; self.done = done; self.keepFacts = keepFacts
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            pending = try c.decodeIfPresent([String].self, forKey: .pending) ?? []
            done = try c.decodeIfPresent([String].self, forKey: .done) ?? []
            keepFacts = try c.decodeIfPresent([String].self, forKey: .keepFacts) ?? []
        }
    }

    static var url: URL { Paths.ledger.appendingPathComponent("hermes-forget.json") }
    private static let queue = DispatchQueue(label: "moe.hermes-forget")
    /// Replaced in tests: runs `cli.py forget-sessions <ids>` and says
    /// which ids it finished.
    static var run: (_ sessions: [String], _ keepFacts: Bool) -> [String] = runCLI
    static var log: (String) -> Void = { Log.write($0) }

    /// The sessions that served `thread`, from the app's own note of them
    /// (`Chats.sessionsByThread`). Turn records outlive a delete, so this
    /// answers for a deleted thread too.
    static func sessions(of thread: String, ledger: ConversationLedger) -> [String] {
        Chats.sessionsByThread(ledger).filter { $0.value == thread }.map(\.key).sorted()
    }

    static func load(_ at: URL = url) -> State {
        guard let data = try? Data(contentsOf: at),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return state
    }

    static func save(_ state: State, _ at: URL = url) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: at.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: at, options: .atomic)
    }

    /// At most this many sessions to one `forget-sessions`: each is a
    /// `hermes sessions delete`, about a second, and the run has a timeout.
    static let batch = 40
    private static var drainScheduled = false

    /// Queue `sessions` and drain what can go now. Deleting many chats at
    /// once queues them all before the one drain runs.
    static func forget(_ sessions: [String], busy: String?, keepFacts: Bool = false,
                       at: URL = url, wait: Bool = false) {
        guard !sessions.isEmpty else { return }
        let work = {
            var state = load(at)
            for s in sessions where !state.pending.contains(s) { state.pending.append(s) }
            // Asked for again: a chat revived and deleted a second time.
            state.done.removeAll { sessions.contains($0) }
            if keepFacts {
                for s in sessions where !state.keepFacts.contains(s) { state.keepFacts.append(s) }
            } else {
                state.keepFacts.removeAll { sessions.contains($0) }
            }
            save(state, at)
        }
        if wait {
            queue.sync(execute: work)
            queue.sync { drainLocked(busy: busy, at: at) }
        } else {
            queue.async(execute: work)
            drain(busy: busy, at: at)
        }
    }

    /// What is queued, less the brain's session in use.
    static func drain(busy: String?, at: URL = url, wait: Bool = false) {
        if wait { queue.sync { drainLocked(busy: busy, at: at) }; return }
        queue.async {
            guard !drainScheduled else { return }
            drainScheduled = true
            queue.asyncAfter(deadline: .now() + 0.5) {
                drainScheduled = false
                drainLocked(busy: busy, at: at)
            }
        }
    }

    /// Every thread the ledger says is deleted: its sessions, once. For the
    /// chats deleted before Hermes's copy went with them.
    static func sweep(ledger: ConversationLedger, busy: String?, at: URL = url, wait: Bool = false) {
        let byThread = Chats.sessionsByThread(ledger)
        let gone = Set(byThread.values.filter { ledger.projector.isDeleted(thread: $0) })
        let sessions = byThread.filter { gone.contains($0.value) }.map(\.key).sorted()
        let done = Set(load(at).done)
        let left = sessions.filter { !done.contains($0) }
        if !left.isEmpty { log("forget: \(left.count) session(s) of \(gone.count) deleted chat(s) still in Hermes") }
        forget(left, busy: busy, at: at, wait: wait)
    }

    private static func drainLocked(busy: String?, at: URL) {
        let first = load(at)
        let all = first.pending.filter { $0 != busy }
        guard !all.isEmpty else { return }
        var total = 0
        let keeping = Set(first.keepFacts)
        let groups = [all.filter { !keeping.contains($0) }, all.filter { keeping.contains($0) }]
        for (g, group) in groups.enumerated() {
        for start in stride(from: 0, to: group.count, by: batch) {
            let now = Array(group[start..<min(start + batch, group.count)])
            let finished = Set(run(now, g == 1))
            var state = load(at)
            state.pending.removeAll { finished.contains($0) }
            state.keepFacts.removeAll { finished.contains($0) }
            state.done.append(contentsOf: now.filter { finished.contains($0) && !state.done.contains($0) })
            // A bounded memory of what was done: enough for the sweep,
            // never a growing file.
            if state.done.count > 5000 { state.done.removeFirst(state.done.count - 5000) }
            save(state, at)
            total += finished.count
        }
        }
        log("forget: Hermes's copy of \(total) of \(all.count) session(s) deleted")
    }

    /// The real runner: Hermes's interpreter and claimstore's cli.py, the
    /// pair the Memory page uses.
    static func runCLI(_ sessions: [String], keepFacts: Bool) -> [String] {
        guard let python = MemoryReader.hermesPython(), let cli = MemoryReader.claimstoreCLI() else {
            Log.write("forget: no Hermes or claimstore to forget sessions with; they stay queued")
            return []
        }
        let r = ScriptRunner.run(python, [cli, "forget-sessions"] + sessions + (keepFacts ? ["--keep-facts"] : []) + ["--json"], timeout: 300)
        guard let line = r.output.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            Log.write("forget: forget-sessions said nothing readable (status \(r.status))")
            return []
        }
        let failed = Set(obj["failed"] as? [String] ?? [])
        return sessions.filter { !failed.contains($0) }
    }
}
