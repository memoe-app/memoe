import Foundation
import Testing
@testable import Moe

/// The Claude sign-in fetches Claude Code itself when it is missing.
///
/// Reported 2026-11-27: a person who downloaded Memoe and chose Claude from
/// Settings › Brain was told "Claude Code isn't installed on this Mac yet."
/// Only onboarding ran the installer; every other way into the sheet went
/// straight to the sign-in tool. The install now lives in the flow, so these
/// drive the flow with a fake installer and never reach the network.
@MainActor
@Suite(.serialized)
struct ClaudeSignInInstallTests {

    private let starts = Counter()

    /// A flow that can never reach the real sign-in tool or the browser.
    private func fakeFlow() -> ClaudeSignInFlow {
        let flow = ClaudeSignInFlow()
        let starts = starts
        flow.openURL = { _ in }
        flow.runSignIn = { _, _ in
            starts.bump()
            return .failure(.init(message: "fake"))
        }
        return flow
    }

    /// Waits for `flow` to leave `.installing`, up to two seconds.
    private func settle(_ flow: ClaudeSignInFlow) async {
        for _ in 0..<200 {
            if case .installing = flow.phase { try? await Task.sleep(nanoseconds: 10_000_000) } else { return }
        }
    }

    @Test func aMissingToolIsFetchedBeforeTheSignIn() async {
        let flow = fakeFlow()
        flow.toolMissing = { true }
        let calls = Counter()
        flow.installTool = { progress in
            calls.bump()
            progress("› downloading Claude Code (about 200 MB — a minute or two)…")
            Thread.sleep(forTimeInterval: 0.1)
            return false
        }
        flow.begin()
        guard case .installing = flow.phase else {
            Issue.record("expected the sheet to start by fetching Claude Code, got \(flow.phase)")
            return
        }
        await settle(flow)
        #expect(calls.value == 1)
        #expect(flow.phase == .failed(ClaudeSignInFlow.installFailed, minted: false))
        #expect(flow.lastFailure == ClaudeSignInFlow.installFailed)
    }

    @Test func anInstallThatLeavesNoToolIsAFailureNotASignIn() async {
        let flow = fakeFlow()
        flow.toolMissing = { true }
        flow.installTool = { _ in true }   // said yes, but nothing runs
        flow.begin()
        await settle(flow)
        #expect(flow.phase == .failed(ClaudeSignInFlow.installFailed, minted: false))
    }

    @Test func cancellingDuringTheDownloadStartsNoSignIn() async {
        let flow = fakeFlow()
        var missing = true
        flow.toolMissing = { missing }
        flow.installTool = { _ in Thread.sleep(forTimeInterval: 0.2); return true }
        flow.begin()
        missing = false
        flow.cancel()
        await settle(flow)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(flow.phase == .idle)
        #expect(starts.value == 0)
    }

    @Test func resettingBeforeTheToolStartsNeverStartsIt() async {
        let flow = fakeFlow()
        flow.toolMissing = { false }
        flow.begin()
        flow.reset()   // still on the main actor: the run cannot have started
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(starts.value == 0)
        #expect(flow.phase == .idle)
    }

    @Test func cancellingBeforeTheToolStartsNeverStartsIt() async {
        let flow = fakeFlow()
        flow.toolMissing = { false }
        flow.begin()
        flow.cancel()
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(starts.value == 0)
        #expect(flow.phase == .idle)
    }

    @Test func aTestRunNeverStartsTheRealTool() {
        // The process this suite runs in has to be one the guard names.
        #expect(ClaudeSignIn.refusesRealTool(process: ProcessInfo.processInfo.processName, fake: nil))
        #expect(!ClaudeSignIn.refusesRealTool(process: "swiftpm-testing-helper", fake: "/tmp/fake"))
        #expect(!ClaudeSignIn.refusesRealTool(process: "Moe", fake: nil))
    }

    @Test func aToolAlreadyHereIsNotFetchedAgain() {
        let flow = fakeFlow()
        flow.toolMissing = { false }
        let calls = Counter()
        flow.installTool = { _ in calls.bump(); return true }
        flow.begin()
        #expect(flow.phase == .approving)
        flow.reset()
        #expect(calls.value == 0)
    }

    @Test func theInstallersLinesReadAsSentences() {
        #expect(ClaudeSignInFlow.installLine("› downloading Claude Code (about 200 MB — a minute or two)…")
                == "Downloading Claude Code (about 200 MB, a minute or two)…")
        #expect(ClaudeSignInFlow.installLine("✓ Claude Code installed: 2.1.0") == "Claude Code installed: 2.1.0")
        // A URL or a path is never shown to the person.
        #expect(!ClaudeSignInFlow.installLine("› fetching the installer from https://claude.ai/install.sh").contains("https"))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

/// The code box. Claude Code 2.1.332's own bytes (measured 2026-11-27): the
/// gaps between words are jumps to a column, not spaces.
struct ClaudeSignInCodePromptTests {
    static let prompt = "Paste\u{1B}[8Gcode\u{1B}[13Ghere\u{1B}[18Gif\u{1B}[21Gprompted\r\r\n"

    @Test func aPromptDrawnWithColumnJumpsStillAsksForTheCode() {
        let text = ClaudeSignIn.stripANSI(Self.prompt)
        #expect(ClaudeSignIn.wantsCode(text))
    }

    @Test func aRejectedCodeDrawnTheSameWayIsSeen() {
        let text = ClaudeSignIn.stripANSI("Invalid\u{1B}[9Gcode.\u{1B}[15GTry again\r\n")
        #expect(ClaudeSignIn.saysInvalidCode(text))
    }

    @Test func aTokenStillEndsWhereTheScreenMovesOn() {
        let tok = "sk-ant-oat01-" + String(repeating: "A", count: 95)
        let text = ClaudeSignIn.stripANSI(tok + "\u{1B}[2GStore this token securely")
        #expect(ClaudeSignIn.token(in: text, final: false) == tok)
    }
}
