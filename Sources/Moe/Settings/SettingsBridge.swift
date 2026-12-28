import AppKit
import Foundation

/// The app's half of `moe_settings_change` and `moe_settings_show`
/// (moe-home/hermes-plugins/moe-screen/settings.py; docs/SETTINGS-ASSISTANT.md).
///
/// The plugin makes a named pipe only this user can open and posts a
/// distributed notification whose object is
/// `{"reply": <pipe>, "action": "change"|"show", "id": …, "value": …}`. The
/// app answers one line of JSON down the pipe, as `LocationBridge` does.
///
/// Anything on this Mac can post that notification, so the checks here are
/// the ones that count, whatever the plugin already refused:
/// - a turn the person started is in flight with a settings step running;
/// - the id is in `SettingsCatalogue`;
/// - a change is only ever for an entry whose `who` is `.moe`, with a value
///   the entry takes, applied through the entry's own `write`.
@MainActor
final class SettingsBridge {
    /// Kept equal to SIGNAL in moe-home/hermes-plugins/moe-screen/settings.py.
    static let signal = Notification.Name("com.moe.settings")

    /// Whether the person's own turn has a settings step running.
    var stepRunning: () -> Bool = { false }
    var log: (String) -> Void = { Log.write($0) }
    /// The step event and the plugin's signal travel separately and the
    /// signal can win. How long to give the step to show up.
    var stepGrace: TimeInterval = 2
    /// Opens Settings on a page with a row lit; replaced in tests.
    var open: (MainWindow.Section, String) -> Void = { _, _ in }
    /// Opens Connections on one service of the catalog (`connect_service`,
    /// for a service that takes a pasted key); replaced in tests.
    var openConnection: (String, String) -> Void = { _, _ in }
    private weak var conductor: Conductor?
    private var observer: NSObjectProtocol?

    init(conductor: Conductor? = nil) { self.conductor = conductor }

    static func isSettingsTool(_ name: String) -> Bool {
        ["moe_settings_change", "moe_settings_show", "connect_service", "moe_forget"].contains { name == $0 || name.hasSuffix("__" + $0) }
    }

    /// What `moe_forget` asks to delete (claimstore/forget.py). The app
    /// asks the person itself (`ForgetCard`) and deletes only on that yes:
    /// nothing in a request can say the person agreed.
    struct ForgetRequest: Equatable {
        var chats: [String] = []
        var meetings: [String] = []
        var everything = false
        var allMeetings = false
        var facts: [String] = []
        var factCount = 0
        /// Messages to take out of a chat that otherwise stays: chat id →
        /// the ids of its turns.
        var messages: [String: [String]] = [:]
    }

    /// Whether the step running is `moe_forget` itself, not any settings
    /// step: only it may ask for a delete.
    var forgetStepRunning: () -> Bool = { false }

    /// Asks, then deletes. Replaced in tests.
    var forget: (ForgetRequest) async -> [String: Any] = { _ in SettingsBridge.refused("Memoe is not ready.") }

    static func isForgetTool(_ name: String) -> Bool { name == "moe_forget" || name.hasSuffix("__moe_forget") }

    func watch(_ conductor: Conductor) {
        self.conductor = conductor
        guard observer == nil else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Self.signal, object: nil, queue: .main) { [weak self] note in
            guard let request = note.object as? String else { return }
            Task { @MainActor in await self?.handle(request: request) }
        }
    }

    struct Request: Equatable {
        enum Action: String { case change, show, connect, forget }
        var reply: String
        var action: Action
        var id: String
        var value: String?

        init?(_ raw: String) {
            // A forget names every chat it deletes; nothing else is long.
            guard raw.utf8.count <= 262_144,
                  let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                  let reply = obj["reply"] as? String, reply.hasPrefix("/"),
                  let action = (obj["action"] as? String).flatMap(Action.init(rawValue:)),
                  let id = obj["id"] as? String, !id.isEmpty, id.count <= 80,
                  action == .forget || raw.utf8.count <= 4096 else { return nil }
            self.reply = reply
            self.action = action
            self.id = id
            self.value = obj["value"] as? String
        }
    }

    static func refused(_ say: String) -> [String: Any] { ["status": "refused", "say": say] }

    /// Only chat ids, plain meeting folder names and the facts' words (shown,
    /// never acted on: facts are retracted by the plugin, on this side's yes).
    static func forgetRequest(_ value: String?) -> ForgetRequest? {
        guard let raw = value, let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var r = ForgetRequest()
        r.everything = (obj["everything"] as? Bool) == true || (obj["all_chats"] as? Bool) == true
        r.allMeetings = r.everything && (obj["all_meetings"] as? Bool) == true
        if !r.everything {
            r.chats = Array((obj["chats"] as? [String] ?? []).filter { UUID(uuidString: $0) != nil }.prefix(100))
            r.meetings = Array((obj["meetings"] as? [String] ?? []).filter {
                !$0.isEmpty && $0.count <= 200 && !$0.contains("/") && !$0.contains("\0") && $0 != "." && $0 != ".."
            }.prefix(100))
            r.facts = Array((obj["facts"] as? [String] ?? []).prefix(100).map { String($0.prefix(200)) })
            for (chat, turns) in (obj["messages"] as? [String: Any] ?? [:]) where UUID(uuidString: chat) != nil {
                let ids = (turns as? [String] ?? []).filter { !$0.isEmpty && $0.count <= 80 }
                if !ids.isEmpty, r.messages.count < 100 { r.messages[chat] = Array(ids.prefix(500)) }
            }
        }
        r.factCount = max(0, obj["fact_count"] as? Int ?? r.facts.count)
        return r
    }

    /// The answer for a request, gate included. What `handle` writes.
    func answer(_ r: Request) async -> [String: Any] {
        var waited: TimeInterval = 0
        while !stepRunning(), waited < stepGrace {
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 0.1
        }
        guard stepRunning() else {
            log("settings: refused \(r.action.rawValue) \(r.id.prefix(40)) — no settings step in a turn of the person's")
            return Self.refused("Not done: no turn of the person's at the Mac is asking for it.")
        }
        if r.action == .forget {
            guard forgetStepRunning() else {
                log("settings: refused forget — the step running is not moe_forget")
                return Self.refused("Nothing was deleted: only Moe's forget step can ask for that.")
            }
            guard let request = Self.forgetRequest(r.value) else {
                return Self.refused("Nothing was deleted: the request was not readable.")
            }
            log("settings: the brain asked to forget \(request.everything ? "everything" : "\(request.chats.count) chat(s), \(request.meetings.count) meeting(s), \(request.factCount) fact(s)")")
            return await forget(request)
        }
        if r.action == .connect {
            // Only a catalog slug: the row is looked up by it, and nothing is
            // connected or started here. The person presses Connect.
            guard r.id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else {
                return Self.refused("That is not a service.")
            }
            openConnection(r.id, String((r.value ?? r.id).prefix(60)))
            log("settings: the brain opened Connections on \(r.id)")
            return ["status": "ok", "say": "Connections is open on it."]
        }
        guard let entry = SettingsCatalogue.entry(r.id) else {
            if let id = SettingsCatalogue.replaced[r.id], let now = SettingsCatalogue.entry(id) {
                return Self.refused("Nothing was changed: that setting is now “\(now.title)” (id \(id)), with different choices.")
            }
            return Self.refused("Memoe has no setting with that id.")
        }
        await SettingsCatalogue.Live.refresh()
        let page = SettingsView.label(SettingsWindow.Selection.landing(entry.page), awayTier: nil)
        switch r.action {
        case .connect, .forget:
            return Self.refused("That is not a setting.")   // answered above
        case .show:
            open(entry.page, entry.title)
            log("settings: the brain opened \(entry.id) on \(page)")
            return ["status": "ok", "title": entry.title, "page": page,
                    "say": "Settings is open on \(page), with “\(entry.title)” highlighted."]
        case .change:
            guard entry.who == .moe else {
                log("settings: refused change \(entry.id) — the person's to flip")
                return Self.refused("“\(entry.title)” is the person's to change. Offer to open it instead.")
            }
            guard let conductor else { return Self.refused("Memoe is not ready.") }
            guard let value = r.value.flatMap({ SettingsCatalogue.normalise($0, for: entry) }) else {
                return Self.refused("“\(entry.title)” does not take that value.")
            }
            let was = entry.read(conductor)
            guard entry.write(conductor, value) else {
                log("settings: \(entry.id) did not take \(value)")
                return Self.refused("“\(entry.title)” could not be changed just now; it is still \(was).")
            }
            let now = entry.read(conductor)
            SettingsCatalogue.publish(conductor)
            log("settings: the brain changed \(entry.id) \(was) → \(now)")
            return ["status": "ok", "title": entry.title, "page": page, "was": was, "now": now,
                    "say": "“\(entry.title)” is now \(now) (it was \(was)). It is on Settings › \(page)."]
        }
    }

    func handle(request raw: String) async {
        guard let request = Request(raw) else {
            log("settings: refused — not a request")
            return
        }
        let reply = await answer(request)
        guard var data = try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        if !LocationBridge.write(data, toPipe: request.reply) {
            log("settings: nobody was reading the reply")
        }
    }
}
