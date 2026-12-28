import Foundation
import Testing
import MoeChat
@testable import MoeLedger

/// docs/RECALL.md: "Don't remember this chat" travels on the ledger as a
/// `chat.memory` record, so the recall index on every device can leave the
/// chat out. It names the chat as `chat`, never `thread`, so it cannot become
/// a thread's head or make a thread exist.
struct ChatMemoryRecordTests {

    private func fixture() -> (ConversationLedger, ConversationStore, URL) {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("moe-chatmem-tests-\(UUID().uuidString)", isDirectory: true)
        let store = ConversationStore(directory: root.appendingPathComponent("conversations"))
        let ledger = Ledger(directory: root.appendingPathComponent("ledger"), device: "mac-test")
        return (ConversationLedger(ledger: ledger, store: store), store, root)
    }

    @Test("the record's shape is the one the Python reader reads")
    func shape() throws {
        let (led, _, root) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try led.setRemembered(false, chat: "C1")
        let records = led.ledger.records(kind: "chat.memory")
        #expect(records.count == 1)
        #expect(records[0].body["chat"]?.stringValue == "C1")
        #expect(records[0].body["remember"] == .bool(false))
        #expect(records[0].body["thread"] == nil)
        #expect(records[0].body["from"] == nil)
    }

    @Test("it never makes a thread exist, nor moves a thread's head")
    func notAThread() throws {
        let (led, _, root) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try led.setRemembered(false, chat: "C1")
        #expect(led.projector.threads().isEmpty)
        #expect(led.projector.head(thread: "C1").isEmpty)
    }

    @Test("latest record wins")
    func latestWins() throws {
        let (led, _, root) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try led.setRemembered(false, chat: "C1")
        try led.setRemembered(true, chat: "C1")
        try led.setRemembered(false, chat: "C2")
        #expect(led.rememberedMarks() == ["C1": true, "C2": false])
    }

    @Test("a reserved id is not a chat")
    func reserved() throws {
        let (led, _, root) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try led.setRemembered(false, chat: ThreadKeyring.memoryKeyID)
        #expect(led.ledger.records(kind: "chat.memory").isEmpty)
    }

    @Test("the carry-over writes one back-dated record per marked chat, once")
    func carryOver() throws {
        let (led, _, root) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let marks: [String: ConversationStore.Marks] = [
            "C1": .init(forget: true), "C2": .init(forget: false), "C3": .init(forget: true),
        ]
        try led.setRemembered(false, chat: "C3")          // already on the ledger
        #expect(led.carryRememberMarks(marks, startedAt: { _ in start }) == 1)
        #expect(led.carryRememberMarks(marks, startedAt: { _ in start }) == 0)
        let c1 = led.ledger.records(kind: "chat.memory").filter { $0.body["chat"]?.stringValue == "C1" }
        #expect(c1.count == 1)
        #expect(c1[0].body["from"]?.stringValue == LedgerRecord.timestamps.string(from: start))
    }

    @Test("the async way in lands before a later synchronous one")
    func asyncOrdered() throws {
        let (led, _, root) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try led.setRemembered(false, chat: "C1", wait: false)
        try led.setRemembered(true, chat: "C1")
        #expect(led.rememberedMarks() == ["C1": true])
    }
}
