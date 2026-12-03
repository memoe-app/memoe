import Foundation
import Testing
import SQLite3
import MoeBrain
import MoeIsland
@testable import Moe

/// "Running now", on the brain where it bit: one that runs helpers in the
/// background (the ChatGPT sign-in path), so the turn ends the moment the
/// helper is handed the job. Driven through the real Conductor with the
/// events HermesBrain emits, and Hermes's record read from a real SQLite
/// file in its real shape.
@MainActor
@Suite(.serialized)
struct HandoffConductorTests {

    static let handedOff = "On it — that's running in the background now, and I'll let you know when it's done."

    static func make() throws -> (Conductor, FakeBrain) {
        try StallGuardConductorTests.requireScratchHome()
        try? FileManager.default.removeItem(at: Conductor.handoffsURL)
        let (moe, brain) = try StallGuardConductorTests.make()
        brain.sessionID = "sess-codex"
        return (moe, brain)
    }

    /// The turn hands off and ends.
    static func handOff(_ moe: Conductor, _ brain: FakeBrain) async throws {
        moe.submit("research meeting bots in the background", origin: .typed, starter: .person)
        try await brain.waitForSends(1)
        brain.emit(.toolStarted(name: "delegate_task", id: "call_1", emoji: nil,
                                detail: "research meeting bots", spoken: nil))
        brain.emit(.toolFinished(id: "call_1"))
        brain.reply(Self.handedOff, end: .answered)
    }

    static func row(_ state: String, at: Date) -> DelegationRow {
        DelegationRow(id: "deleg_1", parentSession: "sess-codex", state: state,
                      dispatchedAt: at, completedAt: state == "running" ? nil : at.addingTimeInterval(60),
                      goal: "Research which AI agents join a live video meeting")
    }

    @Test func aHandOffIsShownUnderTheReplyAndOnTheIsland() async throws {
        let (moe, brain) = try Self.make()
        try await Self.handOff(moe, brain)
        #expect(brain.sent.count == 1, "a real hand-off was prodded")
        let h = try #require(moe.handoffs.first)
        #expect(h.state == .starting)
        #expect(h.session == "sess-codex")
        let reply = try #require(moe.turns.last { $0.role == .moe })
        #expect(h.replyTurn == reply.id.uuidString)

        moe.applyHandoffReading(rows: [Self.row("running", at: h.startedAt.addingTimeInterval(1))],
                                live: [("deleg_1", (step: "web_search(meeting agents)", updated: Date()))],
                                now: Date())
        #expect(moe.handoffs.first?.state == .running)

        // The chat: pinned right after the reply that handed it off.
        let rows = IslandView.chatRows(moe, statusOnce: false, openSteps: [])
        let moeAt = try #require(rows.firstIndex { if case .moe = $0 { return true } else { return false } })
        guard case .handoff(_, let label, let status, let detail, let over)? = rows.dropFirst(moeAt + 1).first(where: {
            if case .handoff = $0 { return true } else { return false } }) else {
            Issue.record("no live row under the reply: \(rows)"); return
        }
        #expect(!over)
        #expect(label == "Research which AI agents join a live video meeting")
        #expect(status.hasPrefix("Running · "))
        #expect(detail == "web_search(meeting agents)")

        // The island at rest.
        let ears = IslandEars.of(IslandView.earInputs(moe, open: false, waiting: false))
        guard case .jobs(let line)? = ears.right else {
            Issue.record("no marker on the idle island: \(String(describing: ears.right))"); return
        }
        #expect(line.hasPrefix("1 job running · "))
    }

    /// Hermes says the helper failed: the row says so, and Activity lists it
    /// as something that stopped.
    @Test func aFailedHelperIsShown() async throws {
        let (moe, brain) = try Self.make()
        try await Self.handOff(moe, brain)
        let start = try #require(moe.handoffs.first).startedAt
        moe.applyHandoffReading(rows: [Self.row("error", at: start.addingTimeInterval(1))], live: [], now: Date())
        let h = try #require(moe.handoffs.first)
        #expect(h.state == .failed)
        #expect(Conductor.handoffLine(h).hasSuffix("Didn't finish"))
        #expect(Activity.event(handoff: h).kind == .incident)
        let ears = IslandEars.of(IslandView.earInputs(moe, open: false, waiting: false))
        if case .jobs? = ears.right { Issue.record("a finished job still shows as running") }
        // …and the record outlives a relaunch, where Activity reads it.
        #expect(Activity.handoffs().first?.state == .failed)
    }

    /// The result arriving in the inbox closes it with Hermes's outcome.
    @Test func theInboxResultClosesIt() async throws {
        let (moe, brain) = try Self.make()
        try await Self.handOff(moe, brain)
        let start = try #require(moe.handoffs.first).startedAt
        moe.applyHandoffReading(rows: [Self.row("running", at: start.addingTimeInterval(1))], live: [], now: Date())
        var m = ReminderChannels.Message(url: URL(fileURLWithPath: "/tmp/helper-1.json"), text: "done",
                                         job: "", jobID: "", loops: [], said: "", at: Date())
        m.kind = "turn"; m.sessionID = "sess-codex"; m.delegationID = "deleg_1"; m.status = "completed"
        moe.noteHelperResults([m])
        #expect(moe.handoffs.first?.state == .done)
        // Counted once, however many passes see the file.
        moe.noteHelperResults([m])
        #expect(moe.handoffs.count == 1)
    }

    /// …through the real inbox pass, from the file moe-screen writes.
    @Test func theInboxPassClosesItFromTheFile() async throws {
        let (moe, brain) = try Self.make()
        try await Self.handOff(moe, brain)
        let start = try #require(moe.handoffs.first).startedAt
        moe.applyHandoffReading(rows: [Self.row("running", at: start.addingTimeInterval(1))], live: [], now: Date())
        let dir = ReminderChannels.inbox
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(Int(Date().timeIntervalSince1970 * 1000))-hand.json")
        let body: [String: Any] = ["text": "[1 background subagent delegation completed] it failed",
                                   "at": Date().timeIntervalSince1970, "source": "helper", "kind": "turn",
                                   "session_id": "sess-codex", "delegation_id": "deleg_1", "status": "stalled"]
        try JSONSerialization.data(withJSONObject: body).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        moe.drainInbox()
        #expect(moe.handoffs.first?.state == .failed)
    }

    /// No result and nothing left that could produce one.
    @Test func aHelperThatNeverReportsIsLost() async throws {
        let (moe, brain) = try Self.make()
        try await Self.handOff(moe, brain)
        let start = try #require(moe.handoffs.first).startedAt
        moe.applyHandoffReading(rows: nil, live: [], now: start.addingTimeInterval(HandoffBook.lostAfter + 1))
        let h = try #require(moe.handoffs.first)
        #expect(h.state == .lost)
        #expect(Conductor.handoffLine(h).contains("Lost"))
    }

    /// A brain that runs helpers in the foreground: the call is the job,
    /// Hermes keeps no row, and nothing is left on screen.
    @Test func aForegroundHelperLeavesNothing() async throws {
        let (moe, brain) = try Self.make()
        try await Self.handOff(moe, brain)
        let returned = try #require(moe.handoffs.first?.callReturned)
        moe.applyHandoffReading(rows: [], live: [], now: returned.addingTimeInterval(HandoffBook.bindGrace + 1))
        #expect(moe.handoffs.isEmpty)
    }

    // MARK: - Hermes's record, read for real

    @Test func theDelegationsTableIsReadReadOnly() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(HermesDelegations.rows(sessions: ["s"], since: .distantPast, home: home) == nil,
                "no database is 'could not look', never 'nothing running'")
        var db: OpaquePointer?
        #expect(sqlite3_open(home.appendingPathComponent("state.db").path, &db) == SQLITE_OK)
        // The columns Hermes's schema has (hermes_state_schema, measured 2026-11-25).
        let ddl = """
            CREATE TABLE async_delegations (delegation_id TEXT PRIMARY KEY, origin_session TEXT NOT NULL,
              origin_ui_session_id TEXT NOT NULL DEFAULT '', parent_session_id TEXT, state TEXT NOT NULL,
              dispatched_at REAL NOT NULL, completed_at REAL, updated_at REAL NOT NULL, event_json TEXT,
              result_json TEXT, delivery_state TEXT NOT NULL DEFAULT 'pending', task_json TEXT);
            INSERT INTO async_delegations VALUES ('deleg_a','agent:main:api_server:dm:s1','', 's1','running',
              1800000000.5,NULL,1800000000.5,NULL,NULL,'pending','{"goal": "Find the cheapest flight"}');
            INSERT INTO async_delegations VALUES ('deleg_b','x','', 's2','completed',
              1800000001,1800000100,1800000100,NULL,NULL,'delivered','{"goals": ["Batch goal"]}');
            INSERT INTO async_delegations VALUES ('deleg_old','x','', 's1','completed',
              1700000000,1700000100,1700000100,NULL,NULL,'delivered','{}');
            """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let rows = try #require(HermesDelegations.rows(sessions: ["s1", "s2"],
                                                        since: Date(timeIntervalSince1970: 1_799_999_000), home: home))
        #expect(rows.map(\.id).sorted() == ["deleg_a", "deleg_b"])
        let a = try #require(rows.first { $0.id == "deleg_a" })
        #expect(a.state == "running" && a.goal == "Find the cheapest flight" && a.completedAt == nil)
        #expect(rows.first { $0.id == "deleg_b" }?.goal == "Batch goal")

        // The live transcript's last step and its age.
        let live = home.appendingPathComponent("cache/delegation/live/deleg_a")
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try "17:36:04 tool     | -> web_search(cheapest flight)\n".write(
            to: live.appendingPathComponent("task-0.log"), atomically: true, encoding: .utf8)
        let l = HermesDelegations.live("deleg_a", home: home)
        #expect(l.step == "web_search(cheapest flight)")
        #expect(l.updated != nil)
    }
}
