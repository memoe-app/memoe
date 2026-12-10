import Foundation
import MoeIsland
import Testing
@testable import Moe

/// A limit the person hit (the edge's limits → moe-connectors'
/// `limit_card`) is always a card, and its button opens the pane that sells
/// plans. The owner, 2026-12-08: "a real message with what to do next",
/// never "connection down".
struct LimitCardTests {

    /// The file the plugin writes, read by the real reader, carries the
    /// button through to the card.
    @Test func theCardFileCarriesItsUpgradeButton() throws {
        let scratch = try #require(ProcessInfo.processInfo.environment["MOE_HOME"])
        let inbox = ReminderChannels.inbox
        try #require(inbox.path.hasPrefix(URL(fileURLWithPath: scratch).standardizedFileURL.path)
                     || inbox.path.hasPrefix(scratch))
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let name = "0000000000002-limittest.json"
        let url = inbox.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: url) }
        let body: [String: Any] = [
            "text": "You've used today's 200 app actions. They come back at 7:00 PM. "
                + "Away+ raises it to 200 an hour and 500 a day: Settings › Away.",
            "at": 1.0, "source": "moe-limit", "source_label": "Memoe", "chat_id": "screen",
            "subject": "limit:composio:day", "buy": "upgrade", "buy_title": "Upgrade"]
        try JSONSerialization.data(withJSONObject: body).write(to: url)
        let m = try #require(ReminderChannels.pending().first { $0.url.lastPathComponent == name })
        #expect(m.buy == "upgrade" && m.buyTitle == "Upgrade" && m.writer == "moe-limit")

        var input = NoticeInput(text: m.text, at: m.at)
        input.buy = m.buy
        input.buyTitle = m.buyTitle
        input.subject = m.subject
        let card = NoticeMaker.make(input)
        #expect(card.buy == InboxGate.upgradeButton)
        #expect(card.buyTitle == "Upgrade")
        #expect(card.subject == "limit:composio:day")
    }

    @Test func aLimitWithAnUpgradeIsACard() {
        var i = NoticeInput(text: "You've used today's 200 app actions.", at: Date())
        i.buy = "upgrade"
        #expect(InboxGate.decide(i, origin: InboxGate.Origin(writer: "moe-limit")) == .card(.buy))
    }

    /// The top plan has nothing to upgrade to; the person is still told.
    @Test func aLimitWithNoButtonIsStillACard() {
        let i = NoticeInput(text: "You've used today's 500 app actions. They come back at 7:00 PM.",
                            at: Date())
        #expect(InboxGate.decide(i, origin: InboxGate.Origin(writer: InboxGate.limitWriter))
                == .card(.limit))
    }
}

struct LimitButtonTests {
    @Test func theButtonFollowsTheWords() {
        #expect(Conductor.limitButton("You've used it. Away+ raises it to more: Settings › Away.") == "Upgrade")
        #expect(Conductor.limitButton("It isn't part of the free plan. Away includes it: Settings › Upgrade.") == "Upgrade")
        #expect(Conductor.limitButton("You've used it. A voice pack in Settings › Away adds more.") == "See packs")
        #expect(Conductor.limitButton("You've used today's 500 app actions.") == nil)
    }
}
