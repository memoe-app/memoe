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

/// The code box no longer waits for the CLI's prompt wording. Twice the
/// prompt changed shape (bbd2fd4ed) and the box never appeared: the browser
/// showed a code and the person had nowhere to put it. These feed
/// `ClaudeSignIn.consume` recorded-shaped output directly — no process, no
/// browser, never the real `claude setup-token`.
struct ClaudeSignInCodeBoxTests {
    /// What the CLI draws before it waits: a docs link (never opened), the
    /// approval link, and a prompt in words nothing here recognises.
    static let linkNoPrompt =
        "See https://docs.example.com/setup-token for help.\r\n"
        + "Browser didn't open? Use the url below to sign in:\r\n\r\n"
        + "  \u{1B}[4mhttps://claude.ai/oauth/authorize?code=true&state=rec-1\u{1B}[0m\r\n\r\n"
        + "\u{1B}[2KEnter\u{1B}[7Gthe\u{1B}[11Gauthorization\u{1B}[25Gvalue\u{1B}[31G›\u{1B}[33G"
    static let token = "sk-ant-oat01-" + String(repeating: "B", count: 95)

    private final class Tape: @unchecked Sendable {
        var events: [String] = []
        var writes: [String] = []
        func event(_ e: ClaudeSignIn.Event) {
            switch e {
            case .url(let u): events.append("url:\(u.host ?? "")")
            case .codeNeeded: events.append("codeNeeded")
            case .codeRejected: events.append("codeRejected")
            case .tokenSeen: events.append("tokenSeen")
            }
        }
    }

    private func feed(_ s: String, _ state: ClaudeSignIn.RunState, _ tape: Tape, now: Date = Date()) {
        ClaudeSignIn.consume(Data(s.utf8), state: state, now: now,
                             event: { tape.event($0) }, write: { tape.writes.append($0) })
    }

    @Test func aLinkWithNoRecognisablePromptStillOffersTheCodeBox() {
        let state = ClaudeSignIn.RunState(), tape = Tape()
        #expect(!ClaudeSignIn.wantsCode(ClaudeSignIn.stripANSI(Self.linkNoPrompt)))   // the premise
        feed(Self.linkNoPrompt, state, tape)
        #expect(tape.events == ["url:claude.ai", "codeNeeded"])
        #expect(tape.writes.isEmpty)
    }

    @Test func theTokenArrivingWithNothingPastedFinishesTheSignIn() {
        let state = ClaudeSignIn.RunState(), tape = Tape()
        feed(Self.linkNoPrompt, state, tape)
        feed("\r\nYour long-lived token: \u{1B}[1m\(Self.token)\u{1B}[0m\u{1B}[1B\u{1B}[2KStore this token securely.\r\n", state, tape)
        #expect(tape.events == ["url:claude.ai", "codeNeeded", "tokenSeen"])
        #expect(state.token == Self.token)
        #expect(!state.codeTyped)               // "token arrived without a code typed"
        #expect(tape.writes == ["\n"])          // only the keypress after the token
    }

    @Test func aCodePastedBeforeThePromptIsTypedOnceWhenItAppears() {
        let state = ClaudeSignIn.RunState(), tape = Tape()
        let t0 = Date()
        feed("Browser didn't open? https://claude.ai/oauth/authorize?code=true&state=rec-2\r\n", state, tape, now: t0)
        // Pasted while the CLI is still drawing: held, not typed.
        ClaudeSignIn.offer(code: "abc#def", state: state, now: t0, write: { tape.writes.append($0) })
        #expect(tape.writes.isEmpty)
        #expect(state.hasPendingCode)
        // The prompt appears: typed, once.
        feed(ClaudeSignInCodePromptTests.prompt, state, tape, now: t0)
        #expect(tape.writes == ["abc#def\n"])
        // More output, the watchdog's ticks, a long wait: never again.
        feed("Paste code here if prompted > ", state, tape, now: t0)
        ClaudeSignIn.deliverPendingCode(state: state, now: t0.addingTimeInterval(60), write: { tape.writes.append($0) })
        #expect(tape.writes == ["abc#def\n"])
        #expect(state.codeTyped)
        feed("\r\nYour long-lived token: \(Self.token)\r\n", state, tape, now: t0)
        #expect(tape.events.last == "tokenSeen")
        #expect(tape.writes == ["abc#def\n", "\n"])
    }

    @Test func aHeldCodeIsTypedOnceEvenWhenThePromptIsNeverRecognised() {
        let state = ClaudeSignIn.RunState(), tape = Tape()
        let t0 = Date()
        feed(Self.linkNoPrompt, state, tape, now: t0)
        ClaudeSignIn.offer(code: "abc#def", state: state, now: t0, write: { tape.writes.append($0) })
        #expect(tape.writes.isEmpty)   // output only just arrived
        // The CLI goes quiet: the watchdog types it, once.
        ClaudeSignIn.deliverPendingCode(state: state, now: t0.addingTimeInterval(ClaudeSignIn.codeHoldMax + 1),
                                        write: { tape.writes.append($0) })
        ClaudeSignIn.deliverPendingCode(state: state, now: t0.addingTimeInterval(ClaudeSignIn.codeHoldMax + 2),
                                        write: { tape.writes.append($0) })
        #expect(tape.writes == ["abc#def\n"])
    }

    @Test func aCodePastedOnceTheToolIsWaitingIsTypedAtOnce() {
        let state = ClaudeSignIn.RunState(), tape = Tape()
        feed(Self.linkNoPrompt + "\r\n" + ClaudeSignInCodePromptTests.prompt, state, tape)
        ClaudeSignIn.offer(code: "xyz", state: state, write: { tape.writes.append($0) })
        #expect(tape.writes == ["xyz\n"])
        #expect(!state.hasPendingCode)
    }
}

/// The sheet, driven through the flow with a fake sign-in that never starts
/// a process: the box is up as soon as the link is, and a token that comes
/// back on its own takes the sheet to Done with nothing pasted.
@MainActor
@Suite(.serialized)
struct ClaudeSignInFlowCodeBoxTests {
    @Test func theBoxIsOfferedWithTheLinkAndTheTokenStillFinishesOnItsOwn() async {
        let flow = ClaudeSignInFlow()
        flow.openURL = { _ in }
        flow.toolMissing = { false }
        let gate = DispatchSemaphore(value: 0)
        flow.runSignIn = { event, _ in
            event(.url(URL(string: "https://claude.ai/oauth/authorize?code=true")!))
            event(.codeNeeded)
            gate.wait()
            event(.tokenSeen)
            return .success(())
        }
        var stored = 0
        flow.onStored = { stored += 1 }
        flow.begin()
        for _ in 0..<200 where flow.phase != .code(rejected: false) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(flow.phase == .code(rejected: false))
        #expect(flow.showsLink)
        #expect(flow.lastURL?.host == "claude.ai")
        gate.signal()
        for _ in 0..<200 where flow.phase != .done {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(flow.phase == .done)
        #expect(stored == 1)
    }
}
