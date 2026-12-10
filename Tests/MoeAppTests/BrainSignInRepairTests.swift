import Combine
import Foundation
import Testing
@testable import Moe

/// Ticket #32 and the owner's 2026-12-08 report (ChatGPT sign-in, model):
/// the gateway refusal Hermes now prints, whose gateway it is, the model a
/// ChatGPT account does not offer, and a sign-in that never shows a code.
@Suite struct GatewayRefusalTests {
    @Test func theHostSingletonsRefusalNamesItsHolder() {
        let tail = """
        ❌ A gateway already owns this host (PID 34589).
           One gateway per host serves every profile, so there is nothing to start here.
        """
        #expect(HermesSupervisor.lockHolder(in: tail) == 34589)
    }

    @Test func theOlderSpellingsStillRead() {
        #expect(HermesSupervisor.lockHolder(in: "Another gateway instance is already running (PID 812).") == 812)
        #expect(HermesSupervisor.lockHolder(in: "Gateway already running (PID 9).") == 9)
        #expect(HermesSupervisor.lockHolder(in: "Traceback: something else") == nil)
    }

    @Test func anotherAppsBackgroundHermesIsNotReplaced() {
        #expect(HermesSupervisor.classify(parent: 1, service: "com.nousresearch.hermes.runtime.ab12")
                == .anotherApp("com.nousresearch.hermes.runtime.ab12"))
        // The Hermes app's gateway as a child of the app itself.
        #expect(HermesSupervisor.classify(parent: 4242, service: "application.com.nousresearch.hermes.1.2")
                == .anotherApp("application.com.nousresearch.hermes.1.2"))
        // Some other launchd agent's own gateway.
        #expect(HermesSupervisor.classify(parent: 1, service: "com.example.agent")
                == .anotherApp("com.example.agent"))
    }

    @Test func moesOwnAndATerminalsAreStillTakenBack() {
        // Moe's own, orphaned when its wrapper died.
        #expect(HermesSupervisor.classify(parent: 1, service: "application.com.memoe.app.123.456") == .replaceable)
        // Started by hand in a terminal.
        #expect(HermesSupervisor.classify(parent: 811, service: "application.com.apple.Terminal.9.9") == .replaceable)
        #expect(HermesSupervisor.classify(parent: 811, service: nil) == .replaceable)
        #expect(HermesSupervisor.classify(parent: 1, service: "0") == .replaceable)
    }

    @Test func procArgsAreReadPastTheArguments() {
        var bytes: [UInt8] = []
        var argc: Int32 = 2
        withUnsafeBytes(of: &argc) { bytes += $0 }
        for s in ["/usr/bin/python3", "", "", "python3", "-m", "XPC_SERVICE_NAME=com.x.y", "A=b=c", ""] {
            bytes += Array(s.utf8) + [0]
        }
        let env = HermesSupervisor.parseProcArgs(bytes)
        #expect(env["XPC_SERVICE_NAME"] == "com.x.y")
        #expect(env["A"] == "b=c")
        #expect(env["-m"] == nil)
    }

    @Test func thisProcesssOwnEnvironmentIsReadable() {
        let env = HermesSupervisor.environment(of: getpid())
        #expect(env["PATH"] != nil)
    }

    @Test func theSentenceSaysWhatToDo() {
        let s = HermesSupervisor.anotherAppSentence("com.nousresearch.hermes.runtime.x")
        #expect(s.hasPrefix("The Hermes app"))
        #expect(s.contains("Quit that app"))
        #expect(!s.contains("PID"))
    }
}

@Suite struct OfferedModelTests {
    @Test func aModelTheAccountOffersStays() {
        #expect(BrainSetup.offeredReplacement(for: "b", live: ["a", "b"], preferred: "a") == nil)
    }

    @Test func oneItDoesNotIsMovedToTheDefaultWhenOffered() {
        #expect(BrainSetup.offeredReplacement(for: "gone", live: ["a", "def"], preferred: "def") == "def")
    }

    @Test func elseToTheAccountsOwnFirst() {
        #expect(BrainSetup.offeredReplacement(for: "gone", live: ["first", "second"], preferred: "def") == "first")
    }

    @Test func anUnreadListIsNoVerdict() {
        #expect(BrainSetup.offeredReplacement(for: "anything", live: [], preferred: "def") == nil)
    }
}

@MainActor
@Suite(.serialized) struct ChatGPTSignInStallTests {
    /// A sign-in that never prints a code until it is cancelled.
    final class Stall: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var runs: Int { lock.lock(); defer { lock.unlock() }; return count }
        func run(_ h: ChatGPTSignIn.Handle, codeOnRun: Int?, _ prompt: @escaping @Sendable (URL, String) -> Void)
            -> ChatGPTSignIn.Outcome {
            lock.lock(); count += 1; let n = count; lock.unlock()
            if n == codeOnRun {
                prompt(URL(string: "https://auth.openai.com/codex/device")!, "ABCD-1234")
                Thread.sleep(forTimeInterval: 0.3)
                return .success
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sleep")
            p.arguments = ["30"]
            try? p.run()
            guard h.attach(p) else { return .failure("Cancelled.") }
            p.waitUntilExit()
            return .failure("Cancelled.")
        }
    }

    private func settle(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Waits for `done`, up to `limit`. The flow's timers and this check share
    /// the main queue, and in the full suite (4,700 tests, many on the main
    /// actor) that queue can be minutes late: the 0.3 s and 0.8 s timers then
    /// both fire before a fixed 0.5 s sleep returns, and "it said it was slow"
    /// is read after the restart has already cleared it. So the tests wait
    /// for an outcome, and what happened on the way is recorded as it happens.
    private func until(_ limit: Double = 30, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(limit)
        while !done(), Date() < end { await settle(0.05) }
    }

    @Test func aStalledStartIsSaidThenStartedAgainThenAnswered() async {
        let stall = Stall()
        let saved = (ChatGPTSignInFlow.runner, ChatGPTSignInFlow.slowAfter, ChatGPTSignInFlow.restartAfter)
        defer { (ChatGPTSignInFlow.runner, ChatGPTSignInFlow.slowAfter, ChatGPTSignInFlow.restartAfter) = saved }
        ChatGPTSignInFlow.runner = { stall.run($0, codeOnRun: 2, $1) }
        ChatGPTSignInFlow.slowAfter = 0.3
        ChatGPTSignInFlow.restartAfter = 0.8
        let flow = ChatGPTSignInFlow()
        flow.openURL = { _ in }
        // Every time the sheet says "still working", with what it was doing
        // then: @Published sends before the value is stored, so phase and
        // attempt read here are the state the sentence was said in.
        var saidSlow: [(phase: ChatGPTSignInFlow.Phase, attempt: Int)] = []
        let watch = flow.$slowStart.sink { [unowned flow] slow in
            if slow { saidSlow.append((flow.phase, flow.attempt)) }
        }
        defer { watch.cancel() }
        flow.begin()
        await until { flow.phase == .done }
        #expect(saidSlow.first.map { $0.phase == .starting && $0.attempt == 1 } == true,
                "the first try said it was slow before it was started again")
        #expect(stall.runs == 2)
        #expect(flow.attempt == 2)
        #expect(flow.phase == .done)
        flow.cancel()
    }

    @Test func twoStallsEndInASentenceNotASpinner() async {
        let stall = Stall()
        let saved = (ChatGPTSignInFlow.runner, ChatGPTSignInFlow.slowAfter, ChatGPTSignInFlow.restartAfter)
        defer { (ChatGPTSignInFlow.runner, ChatGPTSignInFlow.slowAfter, ChatGPTSignInFlow.restartAfter) = saved }
        ChatGPTSignInFlow.runner = { stall.run($0, codeOnRun: nil, $1) }
        ChatGPTSignInFlow.slowAfter = 0.2
        ChatGPTSignInFlow.restartAfter = 0.5
        let flow = ChatGPTSignInFlow()
        flow.openURL = { _ in }
        flow.begin()
        await until { if case .failed = flow.phase { return true } else { return false } }
        #expect(flow.phase == .failed(ChatGPTSignInFlow.didNotStart))
        #expect(stall.runs == 2)
        #expect(!flow.slowStart)
    }
}
