import Foundation
import Testing
import MoeBrain
@testable import Moe

/// The first "hi" on a ChatGPT plan that never got an answer (2026-12-08):
/// the person's turn queued behind a silent warm-up, and nothing bounded a
/// first answer that never started short of five minutes. These go through
/// HermesBrain's real queue, its real SSE delegate and its real watchdog
/// check, on a brain that was never started — so nothing is sent anywhere
/// and what was queued, dropped or re-sent can be read back.
@MainActor
@Suite(.serialized)
struct FirstAnswerWiringTests {

    static let keepalive = Data(": keepalive\n\n".utf8)
    /// What Hermes writes the moment the stream opens.
    static let roleChunk = Data("data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\"},\"finish_reason\":null}]}\n\n".utf8)
    /// Hermes's own status line at the start of a turn — the engine, not the model.
    static let status = Data("event: hermes.status\ndata: {\"kind\":\"lifecycle\",\"text\":\"recalled 3 memories\"}\n\n".utf8)
    static func word(_ t: String) -> Data {
        Data("data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\(t)\"},\"finish_reason\":null}]}\n\n".utf8)
    }
    static let thinking = Data("data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"hm\"},\"finish_reason\":null}]}\n\n".utf8)

    final class EventBox { var events: [BrainEvent] = [] }

    private static func brain(_ provider: BrainProviderKind = .codex) throws -> (HermesBrain, () -> [BrainEvent]) {
        try StallGuardConductorTests.requireScratchHome()
        // TurnStalls' file is shared with NoProgressTests, which runs beside
        // this suite: read only what this test wrote, never delete it.
        let brain = HermesBrain(config: Config())
        brain.apply(brain: BrainSelection(provider: provider, model: "m"))
        let box = EventBox()
        brain.onEvent = { box.events.append($0) }
        return (brain, { box.events })
    }

    private static func settle() async throws { try await Task.sleep(nanoseconds: 80_000_000) }

    static func statuses(_ events: [BrainEvent]) -> [String] {
        events.compactMap { if case .status(let s) = $0 { return s } else { return nil } }
    }
    static func errors(_ events: [BrainEvent]) -> [String] {
        events.compactMap { if case .error(let m) = $0 { return m } else { return nil } }
    }

    // MARK: - No warm-up where there is nothing to warm

    /// On a brain Hermes answers in its own process, a warm-up is a full
    /// model call that starts nothing. It is not sent: on a stopped brain a
    /// warm-up that got as far as sending would say "Moe isn't connected".
    @Test func noWarmUpOnABrainWithNoChild() async throws {
        for provider in BrainProviderKind.allCases where !provider.hasChildToWarm {
            let (brain, events) = try Self.brain(provider)
            brain.warmUp()
            try await Self.settle()
            #expect(Self.errors(events()).isEmpty, "\(provider.rawValue) still sent a warm-up turn")
        }
    }

    /// The Claude plan keeps its warm-up: that one starts the child.
    @Test func theClaudeChildIsStillWarmed() async throws {
        #expect(BrainProviderKind.claudeCode.hasChildToWarm)
        #expect(BrainProviderKind.allCases.filter(\.hasChildToWarm) == [.claudeCode])
        let (brain, events) = try Self.brain(.claudeCode)
        brain.warmUp()
        try await Self.settle()
        #expect(Self.errors(events()) == ["Moe isn't connected."], "the Claude warm-up was not attempted")
    }

    // MARK: - A warm-up never stands in front of a person

    /// Queued and not yet sent: dropped the moment a person asks.
    @Test func aQueuedWarmUpIsDroppedWhenAPersonAsks() throws {
        let (brain, _) = try Self.brain(.claudeCode)
        brain.queueForTesting(HermesBrain.warmUpText, starter: .background, silent: true, warmUp: true)
        #expect(brain.pendingForTesting.map(\.warmUp) == [true])
        brain.queueForTesting("hi", starter: .person)
        #expect(brain.pendingForTesting.map(\.text) == ["hi"])
    }

    /// A thread's priming is silent too, and keeps its place.
    @Test func primingIsNotDropped() throws {
        let (brain, _) = try Self.brain(.codex)
        brain.queueForTesting("the conversation so far", starter: .background, silent: true)
        brain.queueForTesting("hi", starter: .person)
        #expect(brain.pendingForTesting.map(\.text) == ["the conversation so far", "hi"])
    }

    /// In flight: it yields after `FirstAnswer.warmUpYield` of the person
    /// waiting behind it, and the person's turn is next.
    @Test func aWarmUpInFlightYieldsToThePerson() throws {
        let (brain, _) = try Self.brain(.claudeCode)
        brain.holdStreamForTesting(Self.roleChunk, startedAt: Date().addingTimeInterval(-60),
                                   silent: true, warmUp: true, starter: .background)
        brain.queueForTesting("hi", starter: .person, waitingSince: Date().addingTimeInterval(-10))
        #expect(brain.personWaitingForTesting)
        #expect(brain.stallCheckForTesting(at: Date()), "the warm-up gave way after only ten seconds")
        #expect(!brain.stallCheckForTesting(at: Date().addingTimeInterval(11)),
                "the warm-up still holds the connection twenty seconds in")
        #expect(brain.pendingForTesting.map(\.text) == ["hi"])
    }

    /// A healthy warm-up with nobody behind it is left alone.
    @Test func aWarmUpWithNobodyBehindItIsLeftAlone() throws {
        let (brain, _) = try Self.brain(.claudeCode)
        brain.holdStreamForTesting(Self.roleChunk, startedAt: Date().addingTimeInterval(-60),
                                   silent: true, warmUp: true, starter: .background)
        #expect(brain.stallCheckForTesting(at: Date()))
        brain.dropHeldStreamForTesting()
    }

    // MARK: - A first answer that never starts is asked again

    /// The opening role chunk and Hermes's own status are the engine, not
    /// the model: ninety seconds of only those and keepalives is sent again,
    /// once, with the note for the model and the person's words kept for the
    /// log, and the person is told on the status line.
    @Test func nothingFromTheModelIsSentAgainOnce() async throws {
        let (brain, events) = try Self.brain(.codex)
        let thread = "first-hi-" + UUID().uuidString
        brain.threadForTests = thread
        brain.holdStreamForTesting(Self.roleChunk + Self.status, startedAt: Date().addingTimeInterval(-95))
        for _ in 0..<3 { brain.feedHeldStreamForTesting(Self.keepalive) }
        #expect(!brain.stallCheckForTesting(at: Date()), "the silent turn was left in flight")
        try await Self.settle()
        let queued = brain.pendingForTesting
        #expect(queued.count == 1)
        #expect(queued.first?.retried == true)
        #expect(queued.first?.text.hasPrefix(FirstAnswer.retryNote) == true)
        #expect(queued.first?.logAs == "replay", "the log would show the note instead of the person's words")
        #expect(Self.statuses(events()) == [FirstAnswer.retryingStatus])
        #expect(Self.errors(events()).isEmpty, "a retry is not a failure")
        let kept = TurnStalls.read().filter { $0.thread == thread }
        #expect(kept.count == 1)
        #expect(kept.first?.wasRetried == true)
        #expect(kept.first?.provider == "openai-codex")
        #expect((kept.first?.quietSeconds ?? 0) >= 94)
    }

    /// Before ninety seconds: nothing.
    @Test func notBeforeNinetySeconds() throws {
        let (brain, _) = try Self.brain(.codex)
        brain.holdStreamForTesting(Self.roleChunk, startedAt: Date().addingTimeInterval(-80))
        #expect(brain.stallCheckForTesting(at: Date()))
        #expect(brain.pendingForTesting.isEmpty)
        brain.dropHeldStreamForTesting()
    }

    /// The second try is never retried; it ends at the stall with words.
    @Test func theSecondTryIsNotRetried() async throws {
        let (brain, events) = try Self.brain(.codex)
        brain.holdStreamForTesting(Self.roleChunk, startedAt: Date().addingTimeInterval(-95), retried: true)
        #expect(brain.stallCheckForTesting(at: Date()), "a retried turn was retried again")
        #expect(!brain.stallCheckForTesting(at: Date().addingTimeInterval(301)))
        try await Self.settle()
        #expect(Self.errors(events()) == [HermesBrain.stalledNote])
        #expect(brain.pendingForTesting.isEmpty)
    }

    /// A word, or a thought, means the model is answering: never thrown away.
    @Test func anAnswerThatHasStartedIsNeverResent() throws {
        for first in [Self.word("Hi"), Self.thinking] {
            let (brain, _) = try Self.brain(.codex)
            brain.holdStreamForTesting(Self.roleChunk + first, startedAt: Date().addingTimeInterval(-95))
            #expect(brain.stallCheckForTesting(at: Date().addingTimeInterval(-94)))
            #expect(brain.stallCheckForTesting(at: Date()), "an answer that had started was resent")
            #expect(brain.pendingForTesting.isEmpty)
            brain.dropHeldStreamForTesting()
        }
    }

    // MARK: - Activity

    @Test func activitySaysMoeAskedAgain() {
        let entry = TurnStalls.Entry(at: Date(), quietSeconds: 92, stepOpen: false, provider: "openai-codex",
                                     partial: false, kind: TurnStalls.Entry.retried)
        let event = Activity.event(stall: entry)
        #expect(event.title == "Moe asked again")
        #expect(event.detail.contains("1:32"))
    }

    /// Entries written before `kind` existed still read, as stalls.
    @Test func oldEntriesStillRead() throws {
        let json = #"[{"at":"2026-12-01T10:00:00Z","quietSeconds":300,"stepOpen":false,"provider":"openai-codex","partial":false,"thread":""}]"#
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let entries = try dec.decode([TurnStalls.Entry].self, from: Data(json.utf8))
        #expect(entries.count == 1)
        #expect(entries.first?.wasRetried == false)
    }
}
