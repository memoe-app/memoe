import Foundation
import Testing
@testable import Moe

/// Settings › Privacy › Patient information (docs/HIPAA.md): warnings, never
/// switches. The disk check believes only `fdesetup`'s two exact answers; the
/// AI line warns on a monthly consumer plan and names the company otherwise.
struct PatientInfoReadinessTests {

    // MARK: - FileVault

    @Test func onlyTheTwoExactAnswersAreBelieved() {
        #expect(PatientInfoReadiness.parseFileVault("FileVault is On.\n", exitStatus: 0) == .on)
        #expect(PatientInfoReadiness.parseFileVault("FileVault is Off.\n", exitStatus: 0) == .off)
    }

    /// Anything else is unknown and is said to be unknown — an unrecognised
    /// answer must not take the healthy branch.
    @Test func everythingElseIsUnknownNotOn() {
        let unknown: [(String, Int32)] = [
            ("", 0),
            ("FileVault is On.\n", 1),                       // the tool failed
            ("Error: not supported on this volume\n", 0),
            ("FileVault is on\n", 0),                         // a new wording
            ("FileVault is On.\nEncryption in progress: Percent completed = 40\n", 0),
            ("FileVault is Off.\nDecryption in progress: Percent completed = 10\n", 0),
            ("Something else.\nFileVault is On.\n", 0),
        ]
        for (out, status) in unknown {
            #expect(PatientInfoReadiness.parseFileVault(out, exitStatus: status) == .unknown, "\(out)")
        }
    }

    @Test func offWarnsAndSaysWhereToTurnItOn() {
        let line = PatientInfoReadiness.disk(.off)
        #expect(line.tone == .warn)
        #expect(line.detail.contains("System Settings › Privacy & Security"))
        #expect(line.detail.contains("meetings"))
        #expect(PatientInfoReadiness.disk(.on).tone == .good)
        let unknown = PatientInfoReadiness.disk(.unknown)
        #expect(unknown.tone == .unknown)
        #expect(unknown.detail.contains("couldn't tell"))
    }

    // MARK: - The AI

    @Test func monthlyPlansWarnAboutTheBAA() {
        for provider in [BrainProviderKind.claudeCode, .codex] {
            let line = PatientInfoReadiness.ai(provider)
            #expect(line.tone == .warn, "\(provider)")
            #expect(line.detail == PatientInfoReadiness.monthlyPlanWarning)
        }
        let words = PatientInfoReadiness.monthlyPlanWarning
        #expect(words.contains("business associate agreement (BAA)"))
        // Anthropic and OpenAI sign BAAs on some business plans: the line
        // may never again say a sign-in can't be covered, and it puts the
        // choice where it belongs (owner, 2026-12-09).
        #expect(words.contains("covered only if your plan includes"))
        #expect(words.contains("personal plans don't"))
        #expect(words.contains("your responsibility, not Memoe's"))
        #expect(!words.contains("can't be covered"))
    }

    @Test func everyKeyProviderNamesItsCompany() {
        let keyed = BrainProviderKind.allCases.filter { $0.access == .apiKey }
        #expect(!keyed.isEmpty)
        for provider in keyed {
            let line = PatientInfoReadiness.ai(provider)
            #expect(line.tone == .good)
            #expect(line.detail == "Covered when you have a BAA with \(provider.shortName). Without one, "
                + "what you send it is your responsibility, not Memoe's.")
        }
    }

    @Test func aLocalModelSendsNothingToAnAICompany() {
        for provider in [BrainProviderKind.lmStudio, .local] {
            #expect(PatientInfoReadiness.ai(provider).detail == "Runs on this Mac; nothing goes to an AI company.")
        }
    }

    /// Every provider gets a line, and none of them claims compliance.
    @Test func noLineSaysCompliant() {
        let lines = BrainProviderKind.allCases.map(PatientInfoReadiness.ai)
            + [.on, .off, .unknown].map(PatientInfoReadiness.disk)
        for line in lines {
            #expect(!line.detail.lowercased().contains("compliant"))
            #expect(!line.detail.lowercased().contains("hipaa"))
        }
    }

    @Test func theLinkIsThePrivacyPagesSection() {
        #expect(PatientInfoReadiness.docsURL.absoluteString == "https://docs.memoe.app/privacy#patient-information")
    }

    // The page's half (PrivacyRow is the closed pane's) is PatientInfoPageTests,
    // beside the closed Away tests.

    // MARK: - Keeping meeting audio

    /// What the meeting-audio sweep is told about the person's choice. An
    /// unreadable config.json must count as keep: `Config.load()` would hand
    /// back the defaults, and the default deletes.
    @Test func theKeepChoiceIsReadNotDefaulted() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cfg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")

        #expect(!Config.meetingAudioKeptByChoice(at: url), "no file is the default, which deletes")
        try Data(#"{"meetingDeleteRecordings": false}"#.utf8).write(to: url)
        #expect(Config.meetingAudioKeptByChoice(at: url))
        try Data(#"{"meetingDeleteRecordings": true}"#.utf8).write(to: url)
        #expect(!Config.meetingAudioKeptByChoice(at: url))
        try Data("{ not json".utf8).write(to: url)
        #expect(Config.meetingAudioKeptByChoice(at: url))
    }
}
