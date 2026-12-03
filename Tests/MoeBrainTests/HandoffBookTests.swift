import Foundation
import Testing
@testable import MoeBrain

/// "Running now": how a handed-off job's record moves, against Hermes's own
/// words for its helpers (`tools/async_delegation.py`).
struct HandoffBookTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func opened() -> HandoffBook {
        var b = HandoffBook()
        b.open(callID: "call_1", label: "delegate_task: research meeting bots", thread: "th",
               session: "sess", replyTurn: "turn-1", at: t0)
        return b
    }

    func row(_ state: String, id: String = "deleg_1", at: TimeInterval = 1,
             goal: String = "Research which AI agents join a live video meeting\nCover Zoom, Meet") -> DelegationRow {
        DelegationRow(id: id, parentSession: "sess", state: state, dispatchedAt: t0.addingTimeInterval(at),
                      completedAt: state == "running" ? nil : t0.addingTimeInterval(200), goal: goal)
    }

    @Test func aRowBindsAndRuns() {
        var b = opened()
        #expect(b.items.first?.state == .starting)
        b.reconcile(rows: [row("running")], now: t0.addingTimeInterval(5))
        let h = try! #require(b.items.first)
        #expect(h.delegationID == "deleg_1")
        #expect(h.state == .running)
        #expect(h.label == "Research which AI agents join a live video meeting")
    }

    @Test func hermesWordsMapToOurs() {
        for (word, want) in [("completed", Handoff.State.done), ("error", .failed), ("stalled", .failed),
                             ("interrupted", .failed), ("unknown", .lost), ("finalizing", .running)] {
            var b = opened()
            b.reconcile(rows: [row(word)], now: t0.addingTimeInterval(300))
            #expect(b.items.first?.state == want, "\(word)")
        }
    }

    /// An unvalidated value never takes the healthy branch.
    @Test func anUnknownWordChangesNothing() {
        var b = opened()
        b.reconcile(rows: [row("running")], now: t0.addingTimeInterval(5))
        b.reconcile(rows: [row("frobnicated")], now: t0.addingTimeInterval(10))
        #expect(b.items.first?.state == .running)
    }

    /// Could not look is not "nothing is running".
    @Test func anUnreadableRecordEndsNothing() {
        var b = opened()
        b.reconcile(rows: [row("running")], now: t0.addingTimeInterval(5))
        b.reconcile(rows: nil, now: t0.addingTimeInterval(3600))
        #expect(b.items.first?.state == .running)
    }

    /// A bound helper whose row vanished can never be ended by anything.
    @Test func aVanishedRowIsLost() {
        var b = opened()
        b.reconcile(rows: [row("running")], now: t0.addingTimeInterval(5))
        b.reconcile(rows: [], now: t0.addingTimeInterval(60))
        #expect(b.items.first?.state == .lost)
    }

    /// A call that came back with no row ran inside the turn: not a job.
    @Test func aForegroundHelperIsDropped() {
        var b = opened()
        b.callReturned(callID: "call_1", at: t0.addingTimeInterval(120))
        b.reconcile(rows: [], now: t0.addingTimeInterval(150))
        #expect(b.items.count == 1, "dropped before the grace")
        b.reconcile(rows: [], now: t0.addingTimeInterval(120 + HandoffBook.bindGrace))
        #expect(b.items.isEmpty)
    }

    @Test func noResultForHoursIsLost() {
        var b = opened()
        b.reconcile(rows: nil, now: t0.addingTimeInterval(HandoffBook.lostAfter))
        #expect(b.items.first?.state == .lost)
    }

    @Test func theInboxResultClosesTheRightOne() {
        var b = opened()
        b.open(callID: "call_2", label: "second", thread: "th", session: "sess", replyTurn: "turn-2",
               at: t0.addingTimeInterval(30))
        b.reconcile(rows: [row("running"), row("running", id: "deleg_2", at: 31)], now: t0.addingTimeInterval(40))
        b.resultArrived(delegationID: "deleg_2", session: "sess", status: "error", at: t0.addingTimeInterval(90))
        #expect(b.items.first { $0.id == "call_1" }?.state == .running)
        #expect(b.items.first { $0.id == "call_2" }?.state == .failed)
        // An old plugin's file: no id, so the oldest unfinished in the session.
        b.resultArrived(delegationID: nil, session: "sess", status: "", at: t0.addingTimeInterval(95))
        #expect(b.items.first { $0.id == "call_1" }?.state == .done)
    }

    /// One call, two helpers: both shown, under the same reply.
    @Test func aFanOutIsTwoRecords() {
        var b = opened()
        b.reconcile(rows: [row("running"), row("running", id: "deleg_x", at: 2, goal: "Other part")],
                    now: t0.addingTimeInterval(5))
        #expect(b.items.count == 2)
        #expect(b.items.allSatisfy { $0.replyTurn == "turn-1" })
        #expect(b.items.last?.label == "Other part")
    }

    @Test func theSummary() {
        var b = opened()
        b.reconcile(rows: [row("running")], now: t0.addingTimeInterval(5))
        #expect(HandoffBook.summary(b.unfinished, now: t0.addingTimeInterval(250)) == "1 job running · 4m")
        #expect(HandoffBook.summary([], now: t0) == nil)
        #expect(HandoffBook.minutes(3 * 3600 + 120) == "3h 2m")
    }

    /// Lines as Hermes writes them (measured on this Mac, 2026-11-17).
    @Test func theTranscriptsLastStep() {
        let tail = """
        17:36:05 result   | web_search ok 0.9s: { "success": true }
        17:36:05 tool     | -> web_search(Microsoft Teams Facilitator agent Copilot speaks in meeting 2026)
        17:36:06 assistant| Using web_search directly in parallel.
        17:39:09 final    | end status=completed exit_reason=completed
        """
        #expect(HelperTranscript.lastStep(in: tail) == "web_search(Microsoft Teams Facilitator agent Copilot speaks in meeting 2026)")
        #expect(HelperTranscript.lastStep(in: "17:35:52 start    | Research") == nil)
    }
}
