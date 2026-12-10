import Foundation
import Testing
import MoeBrain
import MoeIsland
@testable import Moe

/// A turn that goes quiet is shown, then ended — and Hermes's keepalives
/// never count as the turn getting anywhere.
///
/// The brain half puts real SSE bytes through HermesBrain's own URLSession
/// delegate and runs its real watchdog check at a chosen moment. The
/// Conductor half drives the real Conductor and reads the rows the island
/// and the chat draw.
@MainActor
@Suite(.serialized)
struct NoProgressTests {

    static let keepalive = Data(": keepalive\n\n".utf8)
    static func text(_ t: String) -> Data {
        Data("data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\(t)\"},\"finish_reason\":null}]}\n\n".utf8)
    }
    static func step(_ id: String, _ status: String) -> Data {
        Data("event: hermes.tool.progress\ndata: {\"tool\":\"terminal\",\"label\":\"make\",\"toolCallId\":\"\(id)\",\"status\":\"\(status)\"}\n\n".utf8)
    }

    private static func brain() throws -> (HermesBrain, () -> [BrainEvent]) {
        try StallGuardConductorTests.requireScratchHome()
        try? FileManager.default.removeItem(at: TurnStalls.storeURL)
        let brain = HermesBrain(config: Config())
        let box = EventBox()
        brain.onEvent = { box.events.append($0) }
        return (brain, { box.events })
    }
    final class EventBox { var events: [BrainEvent] = [] }

    private static func settle() async throws { try await Task.sleep(nanoseconds: 80_000_000) }

    static func errors(_ events: [BrainEvent]) -> [String] {
        events.compactMap { if case .error(let m) = $0 { return m } else { return nil } }
    }
    static func ends(_ events: [BrainEvent]) -> [TurnEnd] {
        events.compactMap { if case .turnFinished(_, let e) = $0 { return e } else { return nil } }
    }

    // MARK: - The brain

    /// Keepalives for six minutes and nothing else: ended as stalled. Before
    /// this, every keepalive reset URLSession's idle timer and the only
    /// bound was an hour.
    @Test func keepalivesAloneEndTheTurnAfterFiveMinutes() async throws {
        let (brain, events) = try Self.brain()
        let start = Date().addingTimeInterval(-360)
        // Already sent again once: a first try that hears nothing from the
        // model is re-sent at 90 s (`FirstAnswer`, FirstAnswerWiringTests),
        // and it is the second that the stall ends.
        brain.holdStreamForTesting(Self.keepalive, startedAt: start, retried: true)
        for _ in 0..<12 { brain.feedHeldStreamForTesting(Self.keepalive) }
        let stillGoing = brain.stallCheckForTesting(at: Date())
        try await Self.settle()
        #expect(!stillGoing, "the turn is still in flight on keepalives alone")
        #expect(Self.errors(events()) == [HermesBrain.stalledNote])
        #expect(Self.ends(events()) == [.failed])
        let kept = TurnStalls.read()
        #expect(kept.count == 1)
        #expect((kept.first?.quietSeconds ?? 0) >= 359)
        #expect(kept.first?.stepOpen == false)
    }

    /// A real frame is progress; the same span of keepalives after it is not.
    @Test func aRealFrameResetsTheClockAndKeepalivesDoNot() async throws {
        let (brain, events) = try Self.brain()
        brain.holdStreamForTesting(Self.keepalive, startedAt: Date().addingTimeInterval(-280))
        brain.feedHeldStreamForTesting(Self.text("Here"))
        for _ in 0..<12 { brain.feedHeldStreamForTesting(Self.keepalive) }
        #expect(brain.stallCheckForTesting(at: Date().addingTimeInterval(60)), "a fresh word was ignored")
        #expect(!brain.stallCheckForTesting(at: Date().addingTimeInterval(301)),
                "keepalives after the word kept the turn alive")
        try await Self.settle()
        #expect(Self.errors(events()) == [HermesBrain.stalledNote])
    }

    /// A step Hermes says is running gets the longer, in-step bound.
    @Test func anOpenStepIsGivenTwentyMinutes() async throws {
        let (brain, events) = try Self.brain()
        brain.holdStreamForTesting(Self.step("t1", "running"), startedAt: Date())
        #expect(brain.stallCheckForTesting(at: Date().addingTimeInterval(600)))
        #expect(!brain.stallCheckForTesting(at: Date().addingTimeInterval(1201)))
        try await Self.settle()
        #expect(Self.ends(events()) == [.failed])
        #expect(TurnStalls.read().first?.stepOpen == true)
    }

    /// …and once it says the step is done, the ordinary bound again.
    @Test func aFinishedStepIsNoLongerOpen() async throws {
        let (brain, _) = try Self.brain()
        brain.holdStreamForTesting(Self.step("t1", "running"), startedAt: Date())
        brain.feedHeldStreamForTesting(Self.step("t1", "completed"))
        #expect(!brain.stallCheckForTesting(at: Date().addingTimeInterval(301)))
    }

    /// Kept where Settings › Activity reads it.
    @Test func aStalledTurnIsAnActivityRow() throws {
        let e = Activity.event(stall: .init(at: Date(), quietSeconds: 320, stepOpen: false,
                                            provider: "openai-codex", partial: false, thread: "t-1"))
        #expect(e.kind == .incident)
        #expect(e.title == "Moe stopped mid-answer")
        #expect(e.detail == "Nothing came back for 5 minutes, so Moe gave up on that attempt.")
        #expect(e.thread == "t-1")
        #expect(!e.detail.contains("openai"), "a provider slug reached the screen")
    }

    // MARK: - The Conductor

    @Test func quietForNinetySecondsTurnsTheWorkingRowAmber() async throws {
        let (moe, brain) = try StallGuardConductorTests.make()
        moe.submit("book me a table", origin: .typed, starter: .person)
        try await brain.waitForSends(1)
        let start = Date().addingTimeInterval(-100)
        moe.startQuietWatchForTests(at: start)
        moe.checkQuiet(now: Date())
        let quiet = try #require(moe.noProgressFor)
        #expect(quiet >= 99)
        #expect(moe.noProgressLabel?.hasPrefix("No progress for 1:4") == true)
        let rows = IslandView.chatRows(moe, statusOnce: false, openSteps: [])
        guard case .stalled(let label)? = rows.last else {
            Issue.record("the island's newest row is not the stalled one: \(rows.last.map { "\($0)" } ?? "none")")
            return
        }
        #expect(label.hasPrefix("No progress for"))

        // A word arrives: it is getting somewhere again.
        brain.emit(.textDelta("Found one at 8pm"))
        #expect(moe.noProgressFor == nil)
        moe.checkQuiet(now: Date())
        #expect(moe.noProgressFor == nil)
    }

    /// Before ninety seconds: the ordinary working row.
    @Test func notYetQuietIsTheOrdinaryRow() async throws {
        let (moe, brain) = try StallGuardConductorTests.make()
        moe.submit("book me a table", origin: .typed, starter: .person)
        try await brain.waitForSends(1)
        moe.startQuietWatchForTests(at: Date().addingTimeInterval(-30))
        moe.checkQuiet(now: Date())
        #expect(moe.noProgressFor == nil)
        let rows = IslandView.chatRows(moe, statusOnce: false, openSteps: [])
        if case .working? = rows.last {} else { Issue.record("expected the working row") }
    }

    /// Try again drops the quiet attempt and asks the same question again.
    @Test func tryAgainAsksTheSameThingAgain() async throws {
        let (moe, brain) = try StallGuardConductorTests.make()
        moe.submit("book me a table", origin: .typed, starter: .person)
        try await brain.waitForSends(1)
        moe.startQuietWatchForTests(at: Date().addingTimeInterval(-120))
        moe.checkQuiet(now: Date())
        moe.tryAgainAfterNoProgress()
        try await brain.waitForSends(2)
        #expect(brain.sent.last?.text.contains("book me a table") == true)
        #expect(moe.turns.filter { $0.role == .you }.count == 1)
        #expect(moe.noProgressFor == nil)
    }

    /// The turn ending clears it.
    @Test func theTurnEndingClearsIt() async throws {
        let (moe, brain) = try StallGuardConductorTests.make()
        moe.submit("book me a table", origin: .typed, starter: .person)
        try await brain.waitForSends(1)
        moe.startQuietWatchForTests(at: Date().addingTimeInterval(-120))
        moe.checkQuiet(now: Date())
        brain.emit(.error(HermesBrain.stalledNote))
        brain.emit(.turnFinished("", .failed))
        #expect(moe.noProgressFor == nil)
        #expect(moe.turns.last?.failed == true, "the stall is not a failed turn with Retry")
    }
}
