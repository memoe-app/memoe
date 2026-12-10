import Foundation
import MoeIsland
import Testing
@testable import Moe

/// A due reminder is a Mac notification too (2026-12-09). What is posted,
/// what it says, and that one card is one notification, as plain functions;
/// the notification centre itself is behind `NotificationPosting`.
struct ReminderNotificationsTests {

    static func card(_ text: String, id: String = "n1", _ change: (inout NoticeInput) -> Void = { _ in })
        -> (InboxItem, InboxGate.Verdict) {
        var i = NoticeInput(text: text, at: Date(timeIntervalSince1970: 1_762_900_000))
        change(&i)
        return (NoticeMaker.make(i, id: id), InboxGate.decide(i))
    }

    @Test("the person's own reminder is posted; Moe's own notes and follow-ups are not")
    func onlyWhatWasAskedFor() {
        let (dentist, asked) = Self.card("Call the dentist") { $0.job = "dentist"; $0.jobID = "j1" }
        #expect(ReminderNotifications.decide(asked, enabled: true, noticeID: dentist.id, alreadyPosted: []) == .post)
        let (_, moes) = Self.card("I learned 22 things about you") { $0.job = "moe-digest" }
        #expect(ReminderNotifications.decide(moes, enabled: true, noticeID: "x", alreadyPosted: []) == .skip("not_a_reminder"))
        let (_, followUp) = Self.card("Did you send the deck?") { $0.loops = ["deck"] }
        #expect(ReminderNotifications.decide(followUp, enabled: true, noticeID: "y", alreadyPosted: []) == .skip("not_a_reminder"))
        let (_, offer) = Self.card("Want me to reply?") { $0.offer = "s1" }
        #expect(ReminderNotifications.decide(offer, enabled: true, noticeID: "z", alreadyPosted: []) == .skip("not_a_reminder"))
    }

    @Test("a reminder the scheduler delivered without a job name is posted too")
    func unattributedIsPosted() {
        let v = InboxGate.decide(NoticeInput(text: "Stand up", at: Date()), origin: InboxGate.Origin(writer: "cron"))
        #expect(ReminderNotifications.decide(v, enabled: true, noticeID: "c", alreadyPosted: []) == .post)
    }

    @Test("the setting off posts nothing; one card is one notification")
    func offAndDedupe() {
        let (n, v) = Self.card("Call the dentist") { $0.job = "dentist" }
        #expect(ReminderNotifications.decide(v, enabled: false, noticeID: n.id, alreadyPosted: []) == .skip("off"))
        #expect(ReminderNotifications.decide(v, enabled: true, noticeID: n.id, alreadyPosted: [n.id])
                == .skip("already_posted"))
    }

    @Test("its words, the sound, and an id that leads back to the card")
    func content() {
        let (n, _) = Self.card("Call the dentist about Thursday", id: "abc") { $0.job = "dentist" }
        let c = ReminderNotifications.content(for: n, meetingOn: false)
        #expect(c.identifier == "reminder.abc")
        #expect(c.body.contains("dentist"))
        #expect(!c.title.isEmpty)
        #expect(c.sound)
        #expect(ReminderNotifications.noticeID(fromIdentifier: c.identifier) == "abc")
        #expect(ReminderNotifications.noticeID(fromIdentifier: "something-else") == nil)
        #expect(ReminderNotifications.noticeID(fromIdentifier: "reminder.") == nil)
        // In a meeting it is still posted, without the chime.
        #expect(!ReminderNotifications.content(for: n, meetingOn: true).sound)
    }

    @Test("a long reminder is cut to what a notification shows")
    func longBody() {
        let (n, _) = Self.card(String(repeating: "word ", count: 300)) { $0.job = "dentist" }
        #expect(ReminderNotifications.content(for: n, meetingOn: false).body.count <= 400)
    }

    @Test("the switch is on by default, and a config without it reads as on")
    func defaultOn() throws {
        #expect(Config().reminderNotifications)
        let decoded = try JSONDecoder().decode(Config.self, from: Data("{}".utf8))
        #expect(decoded.reminderNotifications)
        let off = try JSONDecoder().decode(Config.self, from: Data("{\"reminderNotifications\": false}".utf8))
        #expect(!off.reminderNotifications)
    }

    final class FakePoster: NotificationPosting, @unchecked Sendable {
        var allowed: Bool
        var asks = 0
        var posts: [ReminderNotifications.Content] = []
        init(allowed: Bool) { self.allowed = allowed }
        func ensureAuthorized(ask: Bool, _ done: @escaping @Sendable (Bool) -> Void) {
            if ask { asks += 1 }
            done(allowed)
        }
        func post(_ content: ReminderNotifications.Content) { posts.append(content) }
    }

    @Test("the notifier posts a reminder once, asks first, and posts nothing when not allowed or off")
    @MainActor func notifier() {
        let poster = FakePoster(allowed: true)
        var on = true
        let notifier = ReminderNotifier(poster: poster, enabled: { on })
        let (n, v) = Self.card("Call the dentist", id: "r1") { $0.job = "dentist" }
        #expect(notifier.deliver(n, verdict: v, meetingOn: false) == .post)
        #expect(notifier.deliver(n, verdict: v, meetingOn: false) == .skip("already_posted"))
        #expect(poster.posts.map(\.identifier) == ["reminder.r1"])
        #expect(poster.asks == 1)

        let refused = FakePoster(allowed: false)
        let quiet = ReminderNotifier(poster: refused, enabled: { true })
        quiet.deliver(n, verdict: v, meetingOn: false)
        #expect(refused.posts.isEmpty, "macOS said no: nothing is posted")

        on = false
        let (m, w) = Self.card("Water the plants", id: "r2") { $0.job = "plants" }
        #expect(notifier.deliver(m, verdict: w, meetingOn: false) == .skip("off"))
        notifier.reminderWasSet()
        #expect(poster.asks == 1, "off: macOS is not asked")
        on = true
        notifier.reminderWasSet()
        #expect(poster.asks == 2, "a reminder being set is when macOS is asked")
    }

    @Test("with no notification centre (not a bundled app) nothing breaks and nothing is posted")
    @MainActor func noPoster() {
        let notifier = ReminderNotifier(poster: nil, enabled: { true })
        let (n, v) = Self.card("Call the dentist", id: "r3") { $0.job = "dentist" }
        #expect(notifier.deliver(n, verdict: v, meetingOn: false) == .post)
        notifier.reminderWasSet()
        #expect(SystemNotificationPoster.makeIfBundled() == nil)
    }
}

