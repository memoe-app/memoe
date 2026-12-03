import Foundation
import Testing
import MoeBrain
@testable import Moe

/// First hour, item 5 (2026-11-25): a plan's usage limit is told as a limit,
/// with when it lifts, on every provider — never as "busy, ask again in a
/// few minutes", which then fails the same way for hours.
struct UsageLimitTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func words(_ message: String, _ provider: BrainProviderKind, reason: String? = nil,
                       retryable: Bool? = nil, resetsAt: Double? = nil) -> String {
        switch BrainTrouble.verdict(reason: reason, retryable: retryable, message: message,
                                    provider: provider, resetsAt: resetsAt, now: now) {
        case .temporary(let s): return s
        case .hard(_, let s): return "HARD: " + s
        case .thisRequest(let s): return "REQ: " + s
        case .unknown: return "UNKNOWN"
        }
    }

    @Test("ChatGPT's plan limit with 'try again in' says the limit and when it lifts")
    func chatgptPlanCap() {
        let s = words("You've hit your usage limit. Upgrade to Pro or try again in 45 minutes.", .codex)
        #expect(s.contains("usage limit on ChatGPT"), "\(s)")
        #expect(s.contains("It lifts in about 45 minutes"), "\(s)")
        #expect(!s.contains("few minutes"), "\(s)")
        #expect(s != BrainTrouble.temporarySentence(.codex))
    }

    @Test("Claude's weekly limit names the provider's own moment")
    func claudeWeekly() {
        let s = words("claude turn failed: You've hit your weekly limit · resets Sep 26 at 10pm (America/New_York)", .claudeCode)
        #expect(s.contains("usage limit on Claude"), "\(s)")
        #expect(s.contains("It lifts Sep 26 at 10pm"), "\(s)")
    }

    @Test("hours away is a clock time, not a count of minutes")
    func hoursAreAClock() {
        let s = words("Rate limit reached: usage limit for this window. Resets in 3h 10m.", .codex)
        #expect(s.contains("It lifts at ") || s.contains("It lifts tomorrow at "), "\(s)")
    }

    @Test("Hermes's own reset stamp is read on a pin that carries it")
    func structuredReset() {
        let s = words("Rate limit exceeded", .openAI, reason: "rate_limit", retryable: true,
                      resetsAt: now.timeIntervalSince1970 + 600)
        #expect(s.contains("Ask me again in about 10 minutes"), "\(s)")
    }

    @Test("a plan's 'billing' wall is a window, not credit to top up")
    func planBillingIsAWindow() {
        let s = words("usage_limit_reached: The usage limit has been reached", .codex, reason: "billing")
        #expect(!s.hasPrefix("HARD"), "\(s)")
        #expect(s.contains("didn't say when"), "\(s)")
    }

    @Test("a burst with no reset still says the short wait, and real credit stays hard")
    func unchangedCases() {
        #expect(words("429 Too Many Requests", .openAI) == BrainTrouble.temporarySentence(.openAI))
        #expect(words("Error code: 429 - insufficient_quota: You exceeded your current quota", .openAI).hasPrefix("HARD"))
    }

    @Test("every provider gets its own name and no vendor model")
    func everyProvider() {
        for p in BrainProviderKind.allCases {
            let s = words("You've hit your usage limit. Try again in 20 minutes.", p)
            #expect(s.contains(p.shortName) || s.contains(p.shortName.capitalized), "\(p): \(s)")
            for name in ["Sonnet", "Opus", "Haiku", "gpt-", "GPT-"] { #expect(!s.contains(name)) }
        }
    }

    @Test("durations and moments are read from the words")
    func parsing() {
        #expect(UsageLimit.seconds(in: "2h 13m") == 7980)
        #expect(UsageLimit.seconds(in: "120 seconds") == 120)
        #expect(UsageLimit.lifts(in: "try again at 5:21 PM", now: now) == .said("5:21 PM"))
        #expect(UsageLimit.lifts(in: "something went wrong", now: now) == .unknown)
        #expect(UsageLimit.when(.said("5:21 PM"), now: now) == "at 5:21 PM")
    }

    @Test("the usage-cap card names no vendor, and says when it lifts when told")
    func capCard() throws {
        let card = try #require(FixOffer(ToolFix(code: .claudeUsageCap, extras: ["detail": "resets in 30 minutes"])))
        #expect(card.why.contains("lifts in about 30 minutes"), "\(card.why)")
        #expect(!card.why.contains("Claude"))
    }
}
