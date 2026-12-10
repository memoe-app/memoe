import AppKit
import Foundation
import MoeIsland
import UserNotifications

/// **A reminder you asked for is a Mac notification too.**
///
/// Until 2026-12-09 a due reminder reached this Mac only as the island's
/// amber pulse: no sound, nothing in Notification Centre, nothing on a Mac
/// whose island was out of sight. Now each one the person asked for — their
/// own reminder or routine, as `InboxGate` judges it — is also posted to
/// Notification Centre with its words and the system sound, under the app's
/// own name. The island still pulses; it makes no sound, so the notification
/// is the one audible alert. Clicking it brings Moe forward with that card
/// open.
///
/// Permission is asked the first time a reminder is set or arrives, never at
/// launch (`askIfNeeded`). Settings › Running in the background › Reminders,
/// **Show reminders as Mac notifications**, turns it off.
enum ReminderNotifications {

    /// What to do with one notice, decided from plain values so the suite can
    /// drive it without a notification centre.
    enum Decision: Equatable {
        case post
        case skip(String)
    }

    /// Post only what the person asked for: their reminder or routine
    /// (`askedFor`), or one the scheduler delivered without naming a job
    /// (`unattributed` — it may be theirs, and the inbox shows it too).
    /// Never Moe's own follow-ups, offers or notes, and never twice for one
    /// card.
    static func decide(_ verdict: InboxGate.Verdict, enabled: Bool,
                       noticeID: String, alreadyPosted: Set<String>) -> Decision {
        guard enabled else { return .skip("off") }
        switch verdict {
        case .card(.askedFor), .card(.unattributed): break
        default: return .skip("not_a_reminder")
        }
        guard !alreadyPosted.contains(noticeID) else { return .skip("already_posted") }
        return .post
    }

    /// The words, the sound and the id of one notification.
    struct Content: Equatable {
        var identifier: String
        var title: String
        var body: String
        /// Silent while a meeting is on: the island holds it, and a chime in
        /// somebody's call is the worse mistake.
        var sound: Bool
    }

    /// The notification's id is the card's, so a card raised again replaces
    /// its notification rather than adding one.
    static let idPrefix = "reminder."

    static func content(for n: InboxItem, meetingOn: Bool) -> Content {
        let body = n.summary.isEmpty ? n.body : n.summary
        let title = n.title.isEmpty || n.title == body ? "Reminder" : n.title
        return Content(identifier: idPrefix + n.id, title: title,
                       body: String(body.prefix(400)), sound: !meetingOn)
    }

    /// The card a clicked notification is about, or nil for one that is not
    /// ours.
    static func noticeID(fromIdentifier id: String) -> String? {
        guard id.hasPrefix(idPrefix) else { return nil }
        let rest = String(id.dropFirst(idPrefix.count))
        return rest.isEmpty ? nil : rest
    }
}

/// The notification centre, behind a seam: the suite gives a fake, and a
/// process that is not a bundled app (`swift test`, a CLI verb) gets none,
/// because `UNUserNotificationCenter.current()` traps outside an app bundle.
protocol NotificationPosting: AnyObject, Sendable {
    /// True when notifications may be posted; asks the person when they
    /// have not been asked yet.
    func ensureAuthorized(ask: Bool, _ done: @escaping @Sendable (Bool) -> Void)
    func post(_ content: ReminderNotifications.Content)
}

final class SystemNotificationPoster: NSObject, NotificationPosting, UNUserNotificationCenterDelegate,
                                      @unchecked Sendable {

    /// Nil outside a real `.app`.
    static func makeIfBundled() -> SystemNotificationPoster? {
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return SystemNotificationPoster()
    }

    /// Clicked: the card's id. Set by `Conductor`.
    var onOpen: (@MainActor (String) -> Void)?

    private var center: UNUserNotificationCenter { UNUserNotificationCenter.current() }

    override init() {
        super.init()
        center.delegate = self
    }

    func ensureAuthorized(ask: Bool, _ done: @escaping @Sendable (Bool) -> Void) {
        let center = self.center
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                done(true)
            case .notDetermined:
                guard ask else { done(false); return }
                center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                    if let error { Log.write("reminders: notification permission failed: \(error)") }
                    Log.write("reminders: Mac notifications \(granted ? "allowed" : "not allowed")")
                    done(granted)
                }
            default:
                done(false)
            }
        }
    }

    func post(_ c: ReminderNotifications.Content) {
        let content = UNMutableNotificationContent()
        content.title = c.title
        content.body = c.body
        if c.sound { content.sound = .default }
        let request = UNNotificationRequest(identifier: c.identifier, content: content, trigger: nil)
        center.add(request) { error in
            if let error { Log.write("reminders: could not post a Mac notification: \(error)") }
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Shown even while Moe is in front: the island alone is easy to miss.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.identifier
        Task { @MainActor in
            if let card = ReminderNotifications.noticeID(fromIdentifier: id) {
                NSApp.activate(ignoringOtherApps: true)
                self.onOpen?(card)
            }
            completionHandler()
        }
    }
}

/// What `Conductor` holds: the decision, the record of what was posted, and
/// the poster. Separate from `Conductor` so the suite can drive it with a
/// fake poster and read what reached the centre.
@MainActor
final class ReminderNotifier {
    let poster: NotificationPosting?
    /// Read each time, so the switch takes effect on the next reminder.
    var enabled: () -> Bool
    /// Cards already posted this launch: a card raised again, absorbed into,
    /// or re-read is not a second alert.
    private(set) var posted: Set<String> = []
    /// What reached the poster, for the suite.
    private(set) var sent: [ReminderNotifications.Content] = []

    init(poster: NotificationPosting?, enabled: @escaping () -> Bool) {
        self.poster = poster
        self.enabled = enabled
    }

    /// A reminder was just set (the brain reached for the scheduler): the
    /// moment to ask macOS, so the first one that comes due can be shown.
    func reminderWasSet() {
        guard enabled(), let poster else { return }
        poster.ensureAuthorized(ask: true) { _ in }
    }

    /// A card reached the inbox: post it when it is a reminder the person
    /// asked for and has not been posted yet.
    @discardableResult
    func deliver(_ n: InboxItem, verdict: InboxGate.Verdict, meetingOn: Bool) -> ReminderNotifications.Decision {
        let decision = ReminderNotifications.decide(verdict, enabled: enabled(), noticeID: n.id,
                                                    alreadyPosted: posted)
        guard decision == .post else { return decision }
        posted.insert(n.id)
        let content = ReminderNotifications.content(for: n, meetingOn: meetingOn)
        sent.append(content)
        guard let poster else { return decision }
        poster.ensureAuthorized(ask: true) { allowed in
            guard allowed else {
                Log.write("reminders: not posted to Notification Centre — notifications are not allowed for this app")
                return
            }
            poster.post(content)
        }
        return decision
    }
}
