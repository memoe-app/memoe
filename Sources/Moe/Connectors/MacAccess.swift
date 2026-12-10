import AppKit
import Contacts
import EventKit

// **Checking never asks.** (Owner, 2026-12-08: "it right away asked for
// Notes and right away asked for Reminders, not in a clean, streamlined way,
// and not explaining what it is.")
//
// Every Mac source's `status` used to be a real read: `notes.sh status`
// scripted Notes.app, and `Moe --reminders/--calendar/--contacts --status`
// went through `ensureAccess`, which raises the macOS sheet whenever the
// answer is "not determined". Status is asked by things nobody pressed —
// the welcome's Learn step and Settings › Background (`consent_list.py
// list`, every source in parallel), Connections (`MacSources.checkAll`),
// the sync timer — so on a fresh Mac those sheets arrived in a burst, with
// no Memoe screen in front of them, while the person was reading the
// welcome.
//
// Now a status reads the answer macOS already has and never asks for one:
//
//   granted   → "ok: …"            (the row is connected)
//   notAsked  → "not-asked: …"     (the row is off; its button asks, with
//                                   an explanation first — `MacAccessAsk`)
//   denied    → "needs-setup: …"   (the row shows how to turn it on)
//
// The one place a sheet is raised is `MacAccessAsk.ask`, behind a Memoe card
// the person confirmed, or a read the person asked for themselves.

enum MacAccess: String, Equatable, Sendable {
    case granted, denied
    case notAsked = "not-asked"
    /// No evidence either way: Notes is not running, so macOS cannot say
    /// whether Memoe may send it Apple events without launching it.
    case unknown

    static func events(_ s: EKAuthorizationStatus) -> MacAccess {
        switch s {
        case .fullAccess: return .granted
        case .notDetermined: return .notAsked
        case .denied, .restricted, .writeOnly: return .denied
        @unknown default: return .unknown
        }
    }

    static func contacts(_ s: CNAuthorizationStatus) -> MacAccess {
        switch s {
        case .notDetermined: return .notAsked
        case .denied, .restricted: return .denied
        // .authorized, and macOS 15's limited grant: some access is access.
        default: return .granted
        }
    }

    static func automation(_ c: AutomationConsent) -> MacAccess {
        switch c {
        case .granted: return .granted
        case .denied: return .denied
        case .notAsked: return .notAsked
        case .unknown: return .unknown
        }
    }

    /// The status line a connector prints. Pure, so the words are tested
    /// without a Mac's grants. `okLine` is the source's own "ok:" line.
    static func statusLine(name: String, pane: String, access: MacAccess, okLine: String) -> String {
        switch access {
        case .granted:
            return okLine
        case .notAsked, .unknown:
            return "not-asked: Memoe asks before it reads \(name) — turn it on in Connections"
        case .denied:
            return "needs-setup: allow Memoe to use \(name) (System Settings › Privacy & Security › \(pane))"
        }
    }

    /// The exit code that goes with it: 0 only when granted, else the
    /// bridges' "no access" code, which every connector already reads.
    static func exitCode(_ access: MacAccess) -> Int32 {
        access == .granted ? 0 : EventKitBridge.deniedExit
    }
}

/// `Moe --automation-status <bundle id>`: Memoe's Automation answer for one
/// app, never asking — `granted`, `denied`, `not-asked` or `unknown`. The
/// Notes connectors read it before they script Notes, so a check or a
/// background read can never raise the Automation sheet.
enum AutomationStatusCommand {
    static func run(_ args: ArraySlice<String>) -> Never {
        guard let id = args.first, !id.isEmpty, !id.hasPrefix("-") else {
            EventKitBridge.fail("usage: Moe --automation-status <bundle id>")
        }
        let a = MacAccess.automation(AutomationConsent.probe(bundleID: id))
        print(a.rawValue)
        exit(0)
    }
}

extension PermissionGuide {
    /// Automation for Notes alone: the card in front of the one sheet that
    /// lets Memoe read Notes (Apple Notes and Recorded calls). Not in `all`:
    /// Settings › Permissions shows Automation as a whole.
    static let notesAutomation = PermissionGuide(
        id: "automation-notes",
        name: "Automation › Notes",
        what: "So Moe can read your notes — and the transcripts your iPhone saved there from recorded calls — when it is helping you.",
        ifDeclined: "Moe keeps working. It won't read your notes, and it will say so rather than guess.",
        steps: "System Settings → Privacy & Security → Automation → Memoe → switch on Notes.",
        settings: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation",
        needsRelaunch: false,
        codes: [],
        probe: .automationTarget)
}

/// **The explaining card, then the sheet.** A Mac source that has never been
/// asked about is off, and its Connections button says "Turn on". Pressing it
/// shows what Memoe does with it and what happens if you say no
/// (`PermissionGuide`, the same words Settings › Permissions uses), and only
/// on Continue raises macOS's own sheet — one, for that source.
@MainActor
enum MacAccessAsk {
    /// The guide whose words the card uses, for a Mac source's key.
    static func guide(for source: String) -> PermissionGuide? {
        switch source {
        case "calendar": return .calendar
        case "reminders": return .reminders
        case "contacts": return .contacts
        case "notes", "call-recordings": return .notesAutomation
        default: return nil
        }
    }

    /// The card's title for a source.
    static func title(for source: String, label: String) -> String {
        "Let Memoe read \(label)?"
    }

    /// Card first; the sheet only on Continue. `done(true)` when access is
    /// granted afterwards.
    static func ask(_ source: String, label: String, over window: NSWindow?,
                    done: @escaping (Bool) -> Void) {
        guard let g = guide(for: source) else { done(false); return }
        Notice.show(over: window,
                    title: title(for: source, label: label),
                    body: "\(g.what)\n\n\(g.ifDeclined)",
                    detail: "macOS asks next. You can change it later in System Settings › Privacy & Security.",
                    confirm: "Continue",
                    dismiss: "Not now") { confirmed in
            guard confirmed else { done(false); return }
            Task { @MainActor in done(await request(source)) }
        }
    }

    /// Raise exactly one macOS sheet, for this source. Never called without
    /// the card above.
    static func request(_ source: String) async -> Bool {
        switch source {
        case "calendar":
            return (try? await EKEventStore().requestFullAccessToEvents()) ?? false
        case "reminders":
            return (try? await EKEventStore().requestFullAccessToReminders()) ?? false
        case "contacts":
            return (try? await CNContactStore().requestAccess(for: .contacts)) ?? false
        case "notes", "call-recordings":
            return await askNotes()
        default:
            return false
        }
    }

    nonisolated static let notesBundleID = "com.apple.Notes"

    /// Automation is asked of a running app: `AEDeterminePermissionToAutomateTarget`
    /// answers -600 for one that is not. So Notes is opened behind Memoe's
    /// window (not activated) and the question is asked once it is up.
    private static func askNotes() async -> Bool {
        if !NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == notesBundleID }),
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: notesBundleID) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            cfg.hides = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }
        return await Task.detached { () -> Bool in
            var target = AEAddressDesc()
            let bytes = Array(notesBundleID.utf8)
            guard AECreateDesc(DescType(typeApplicationBundleID), bytes, bytes.count, &target) == noErr else {
                return false
            }
            defer { AEDisposeDesc(&target) }
            return AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard),
                                                         AEEventID(typeWildCard), true) == noErr
        }.value
    }
}
