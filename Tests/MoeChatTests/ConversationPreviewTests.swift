import Foundation
import Testing
@testable import MoeChat

struct ConversationPreviewTests {

    private func convo(_ turns: [(ConversationStore.StoredTurn.Role, String)]) -> ConversationStore.Conversation {
        .init(startedAt: Date(), updatedAt: Date(), turns: turns.map { .init(role: $0.0, text: $0.1) })
    }

    @Test func theLastThingSaidAndWhoSaidIt() {
        #expect(ConversationPreview.line(convo([(.you, "hi"), (.moe, "Table at 7:00."), (.system, "note")])) == "Table at 7:00.")
        #expect(ConversationPreview.line(convo([(.moe, "Done."), (.you, "thanks")])) == "You: thanks")
        #expect(ConversationPreview.line(convo([])) == "")
    }

    @Test func markdownIsTakenOff() {
        #expect(ConversationPreview.plain("## Two things\n\n- **Standup** at `9:30`\n1. [Nopa](https://x.y/z)")
                == "Two things Standup at 9:30 Nopa")
        #expect(ConversationPreview.plain("| Flight | Price |\n|---|---:|\n| TP 1361 | €184 |") == "Flight, Price TP 1361, €184")
        #expect(ConversationPreview.plain("In Terminal:\n```bash\ndu -sh *\n```") == "In Terminal: du -sh *")
        #expect(ConversationPreview.plain(String(repeating: "word ", count: 500)).count <= 160)
    }

    @Test func whenItWas() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: "UTC"))
        let en = Locale(identifier: "en_US")
        let now = try #require(cal.date(from: .init(year: 2025, month: 3, day: 12, hour: 15)))
        func when(_ y: Int, _ m: Int, _ d: Int, _ h: Int) throws -> String {
            let at = try #require(cal.date(from: .init(year: y, month: m, day: d, hour: h)))
            return ConversationPreview.when(at, now: now, calendar: cal, locale: en)
        }
        #expect(try when(2025, 3, 12, 9).hasPrefix("9:00"))
        #expect(try when(2025, 3, 11, 23) == "Yesterday")
        #expect(try when(2025, 3, 7, 9) == "Friday")
        #expect(try when(2025, 3, 5, 9) == "Mar 5")
        #expect(try when(2024, 12, 5, 9) == "Dec 5, 2024")
    }
}
