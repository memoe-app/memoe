import Foundation
import Testing
@testable import Moe

/// Hermes's copy of a deleted chat goes with it (docs/FORGET.md): queued,
/// drained in batches, the session in use left for later, and nothing lost
/// when Hermes cannot delete one yet.
@Suite(.serialized)
struct HermesCopiesTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hermes-copies-\(UUID().uuidString)/hermes-forget.json")
    }

    @Test func queuedSessionsAreDeletedButNotTheOneInUse() {
        let at = scratch()
        var ran: [[String]] = []
        let old = HermesCopies.run
        HermesCopies.run = { ids, _ in ran.append(ids); return ids }
        defer { HermesCopies.run = old }
        HermesCopies.forget(["s1", "s2", "busy"], busy: "busy", at: at, wait: true)
        #expect(ran == [["s1", "s2"]])
        #expect(HermesCopies.load(at) == HermesCopies.State(pending: ["busy"], done: ["s1", "s2"]))
        HermesCopies.drain(busy: nil, at: at, wait: true)
        #expect(ran.last == ["busy"] && HermesCopies.load(at).pending.isEmpty)
    }

    @Test func whatHermesCouldNotDeleteStaysQueued() {
        let at = scratch()
        let old = HermesCopies.run
        HermesCopies.run = { ids, _ in ids.filter { $0 != "stuck" } }
        defer { HermesCopies.run = old }
        HermesCopies.forget(["a", "stuck"], busy: nil, at: at, wait: true)
        #expect(HermesCopies.load(at).pending == ["stuck"])
        #expect(HermesCopies.load(at).done == ["a"])
    }

    @Test func manyGoInBatches() {
        let at = scratch()
        var sizes: [Int] = []
        let old = HermesCopies.run
        HermesCopies.run = { ids, _ in sizes.append(ids.count); return ids }
        defer { HermesCopies.run = old }
        HermesCopies.forget((0..<(HermesCopies.batch * 2 + 3)).map { "s\($0)" }, busy: nil, at: at, wait: true)
        #expect(sizes == [HermesCopies.batch, HermesCopies.batch, 3])
        #expect(HermesCopies.load(at).pending.isEmpty)
    }

    /// A chat rewritten without some messages keeps what the rest taught;
    /// a deleted one does not. Asking again undoes "done".
    @Test func keptFactsTravelWithTheirSessions() {
        let at = scratch()
        var calls: [([String], Bool)] = []
        let old = HermesCopies.run
        HermesCopies.run = { ids, keep in calls.append((ids, keep)); return ids }
        defer { HermesCopies.run = old }
        HermesCopies.forget(["gone"], busy: nil, at: at, wait: true)
        HermesCopies.forget(["part"], busy: nil, keepFacts: true, at: at, wait: true)
        #expect(calls.map(\.0) == [["gone"], ["part"]] && calls.map(\.1) == [false, true])
        HermesCopies.forget(["gone"], busy: nil, at: at, wait: true)
        #expect(calls.count == 3 && calls[2].0 == ["gone"])
        #expect(HermesCopies.load(at).keepFacts.isEmpty)
    }
}

/// The card is the app's own, and says what goes (docs/FORGET.md).
struct ForgetCardTests {
    @Test func everyItemIsNamedAndEverythingIsCounted() {
        let one = ForgetCard.words(chats: [.init(title: "Rokid glasses", when: "Dec 24, 2026")], meetings: [],
                                   facts: ["Likes\u{202e} figs"], factCount: 1, everything: false)
        #expect(one.headline == "Delete 1 chat and 1 fact?")
        #expect(one.body.contains("• Rokid glasses — Dec 24, 2026") && one.body.contains("• Likes  figs") == false)
        #expect(one.body.contains("Likes figs") && one.body.contains("can't be undone"))
        #expect(!one.body.contains("\u{202e}"))
        let all = ForgetCard.words(chats: Array(repeating: .init(title: "x", when: ""), count: 3), meetings: [],
                                   facts: [], factCount: 7, everything: true)
        #expect(all.headline == "Delete everything Memoe remembers?")
        #expect(all.body.contains("Every chat (3), every fact Moe knows about you (7).") && all.body.contains("Meetings are kept."))
    }
}

/// The old diary and the log lose a deleted chat's words, and nothing else.
@Suite(.serialized)
struct ScrubTests {
    @Test func logLinesWithWordsAreRecognised() {
        #expect(Scrub.logWords("[2026-12-25T10:00:00Z] → my budget is   15") == "my budget is 15")
        #expect(Scrub.logWords("[2026-12-25T10:00:00Z] ← Noted.") == "Noted.")
        #expect(Scrub.logWords("[2026-12-25T10:00:00Z] heard: hey moe") == "hey moe")
        #expect(Scrub.logWords("[2026-12-25T10:00:00Z] hermes: started") == nil)
    }
}
