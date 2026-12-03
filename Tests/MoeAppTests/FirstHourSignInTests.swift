import Foundation
import Testing
@testable import Moe

/// First hour, item 1 (2026-11-25): a plan sign-in does not reach Say hello
/// until the brain has been switched to it and has come up on it. The
/// ChatGPT path is the one this was found on — the config still named the
/// default provider while the switch ran behind the screen — so it is the
/// shape tested first; the Claude path goes through the same states.
@MainActor
struct FirstHourSignInTests {
    typealias SignIn = Onboarding.SignIn

    @Test("ChatGPT: stored → switching → restarting → up → Say hello, never before")
    func chatgptWaitsForTheBrain() {
        var s = SignIn()
        s.storing(.chatgpt)
        #expect(s.readying == .switching)
        // The sheet closes while the switch is still running: stay.
        #expect(s.finished(.chatgpt, ok: true) == nil)
        #expect(s.signedIn)
        // The old brain still answering on the default provider is not it.
        #expect(s.observe(provider: .claudeCode, connected: true) == nil)
        #expect(!Onboarding.brainReady(bootstrapDone: true, provider: .claudeCode, signIn: s,
                                       claudeTokenStored: false, connected: true))
        s.switched()
        #expect(s.readying == .starting)
        #expect(s.observe(provider: .codex, connected: false) == nil)
        #expect(s.observe(provider: .codex, connected: true) == .tryIt)
        #expect(s.readying == nil)
        #expect(Onboarding.brainReady(bootstrapDone: true, provider: .codex, signIn: s,
                                      claudeTokenStored: false, connected: true))
    }

    @Test("the brain coming up before the sheet closes moves on when it closes")
    func upBeforeTheSheetCloses() {
        var s = SignIn()
        s.storing(.chatgpt)
        s.switched()
        #expect(s.observe(provider: .codex, connected: true) == nil)
        #expect(s.finished(.chatgpt, ok: true) == .tryIt)
    }

    @Test("a brain already up on the provider before the switch does not count")
    func alreadyUpDoesNotCount() {
        var s = SignIn()
        s.storing(.chatgpt)
        #expect(s.observe(provider: .codex, connected: true) == nil)
        #expect(s.readying == .switching)
    }

    @Test("a ChatGPT sign-in the config never took is not ready to answer")
    func storedButNotTheChoice() {
        var s = SignIn()
        _ = s.finished(.chatgpt, ok: true)
        // The audit's case: the saved provider is still the default one,
        // and no Claude sign-in exists. It used to read as ready.
        #expect(!Onboarding.brainReady(bootstrapDone: true, provider: .claudeCode, signIn: s,
                                       claudeTokenStored: false, connected: false))
        // A ChatGPT provider whose brain never came up is not ready either.
        #expect(!Onboarding.brainReady(bootstrapDone: true, provider: .codex, signIn: SignIn(),
                                       claudeTokenStored: false, connected: false))
    }

    @Test("a brain that does not come up is said, and a later start still moves on")
    func problemThenUp() {
        var s = SignIn()
        s.storing(.chatgpt)
        s.switched()
        _ = s.finished(.chatgpt, ok: true)
        s.failed(SignIn.timedOut)
        #expect(s.readying == .problem(SignIn.timedOut))
        #expect(SignIn.notReady("ChatGPT", SignIn.timedOut).contains("Try again"))
        #expect(s.observe(provider: .codex, connected: true) == .tryIt)
    }

    @Test("Claude goes through the same states", arguments: [BrainPath.claude, BrainPath.chatgpt])
    func everyPlanWaits(path: BrainPath) throws {
        var s = SignIn()
        s.storing(path)
        #expect(s.finished(path, ok: true) == nil)
        s.switched()
        let p = try #require(path.providers.first)
        #expect(s.observe(provider: p, connected: true) == .tryIt)
    }

    @Test("the readying copy names no vendor model")
    func copyIsProviderAgnostic() {
        for line in [SignIn.gettingReady, SignIn.gettingReadyLine, SignIn.timedOut, SignIn.refused] {
            for name in ["Sonnet", "Opus", "Haiku", "GPT-", "gpt-"] { #expect(!line.contains(name)) }
        }
    }
}
