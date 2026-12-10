import Foundation
import Testing
@testable import Moe

/// Checking a Mac source never asks macOS for it (MacAccess.swift). These
/// pin the words a never-asked source reports, and what Connections does
/// with them: an off row whose button is "Turn on" (card, then one sheet),
/// never an amber "Needs your permission" and never a row that is silently
/// connected.
@MainActor
struct MacAccessTests {
    @Test func aNeverAskedSourceSaysSoAndIsNotAnError() {
        let line = MacAccess.statusLine(name: "Reminders", pane: "Reminders", access: .notAsked,
                                        okLine: "ok: reading Reminders (EventKit)")
        #expect(line.hasPrefix("not-asked: "))
        #expect(!line.hasPrefix("ok:"), "a check that has not been answered must not read as connected")
        #expect(MacAccess.exitCode(.notAsked) == EventKitBridge.deniedExit)
        // Notes not running is no evidence either way: the same, never "ok".
        #expect(MacAccess.statusLine(name: "Notes", pane: "Automation", access: .unknown, okLine: "ok: x")
                    .hasPrefix("not-asked: "))
    }

    @Test func grantedAndRefusedKeepTheirLines() {
        #expect(MacAccess.statusLine(name: "Calendar", pane: "Calendars", access: .granted,
                                     okLine: "ok: reading Calendar (EventKit)") == "ok: reading Calendar (EventKit)")
        #expect(MacAccess.exitCode(.granted) == 0)
        let denied = MacAccess.statusLine(name: "Calendar", pane: "Calendars", access: .denied, okLine: "ok: x")
        #expect(denied.hasPrefix("needs-setup: "))
        #expect(denied.contains("Privacy & Security › Calendars"))
    }

    @Test func eventKitAndContactsAnswersMapWithoutAsking() {
        #expect(MacAccess.events(.notDetermined) == .notAsked)
        #expect(MacAccess.events(.fullAccess) == .granted)
        #expect(MacAccess.events(.writeOnly) == .denied)
        #expect(MacAccess.events(.denied) == .denied)
        #expect(MacAccess.contacts(.notDetermined) == .notAsked)
        #expect(MacAccess.contacts(.authorized) == .granted)
        #expect(MacAccess.contacts(.denied) == .denied)
        #expect(MacAccess.automation(.notAsked) == .notAsked)
        #expect(MacAccess.automation(.unknown) == .unknown)
    }

    @Test func aNeverAskedRowIsOffWithATurnOnButton() {
        let spec = MacSources.Spec(key: "reminders", label: "Reminders", blurb: "", setupScript: "")
        let line = MacAccess.statusLine(name: "Reminders", pane: "Reminders", access: .notAsked, okLine: "ok: x")
        let row = MacSources.connection(for: spec, statusLine: line)
        #expect(row.state == .notConnected, "never asked is off, not amber")
        #expect(row.askFirst)
        #expect(ConnectionDetail.primaryTitle(row) == "Turn on")

        let refused = MacSources.connection(for: spec, statusLine: MacAccess.statusLine(
            name: "Reminders", pane: "Reminders", access: .denied, okLine: "ok: x"))
        #expect(!refused.askFirst, "a refused grant goes to System Settings; asking again shows nothing")
        #expect(refused.state == .needsAttention)
    }

    /// A Claude sign-in after the config moved to another provider (a
    /// ChatGPT sign-in tried first, a key) must switch the brain, not only
    /// restart it on the other provider.
    @Test func aClaudeSignInSwitchesTheBrainUnlessItIsAlreadyTheClaudePlan() {
        #expect(Onboarding.SignIn.isCurrent(.claudeCode, configured: .claudeCode))
        #expect(!Onboarding.SignIn.isCurrent(.claudeCode, configured: .codex))
        #expect(!Onboarding.SignIn.isCurrent(.claudeCode, configured: .anthropic))
        // ChatGPT always writes a model its account offers.
        #expect(!Onboarding.SignIn.isCurrent(.codex, configured: .codex))
    }

    @Test func everyAskableSourceHasACard() {
        for key in ["calendar", "reminders", "contacts", "notes", "call-recordings"] {
            let g = MacAccessAsk.guide(for: key)
            #expect(g != nil, "\(key) would raise a sheet with no Memoe card in front of it")
            #expect(!(g?.what.isEmpty ?? true) && !(g?.ifDeclined.isEmpty ?? true))
        }
        #expect(MacAccessAsk.guide(for: "imessage") == nil, "Full Disk Access is not asked by a sheet")
    }
}
