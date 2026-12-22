import Foundation
import Testing
import MoeBrain
@testable import Moe

/// OpenAI retired gpt-5.5 from ChatGPT and Codex on every plan on 2026-10-14
/// (learn.chatgpt.com/docs/pricing, read 2026-09-24), gpt-5.4 and
/// gpt-5.4-mini on 2026-08-31, and took gpt-5.6-sol/-terra out of the picker
/// on 2026-12-02 (learn.chatgpt.com/docs/models, read 2026-12-22); the API
/// keeps them. A ChatGPT sign-in that still defaulted to one would stop
/// thinking, on the Mac and on the away machine alike.
struct CodexDefaultModelTests {
    static let retiredOnChatGPT: Set<String> = [
        "gpt-5.5", "gpt-5.4", "gpt-5.4-mini", "gpt-5.3-codex", "gpt-5.3-codex-spark", "gpt-5.2",
        "gpt-5.6-sol", "gpt-5.6-terra",
    ]

    @Test("a ChatGPT sign-in never defaults to a model ChatGPT has retired")
    func codexDefaultIsNotRetired() {
        let model = BrainProviderKind.codex.defaultModel
        #expect(model == "gpt-6.2-sol")
        #expect(!Self.retiredOnChatGPT.contains(model))
        #expect(BrainProviderKind.codex.curatedModels.contains(model))
    }

    @Test("the ChatGPT fallback list offers nothing ChatGPT has retired")
    func codexListIsNotRetired() {
        for model in BrainProviderKind.codex.curatedModels {
            #expect(!Self.retiredOnChatGPT.contains(model), "\(model)")
        }
        #expect(!Self.retiredOnChatGPT.contains(ModelTiers.cheapest["openai-codex"] ?? ""))
    }
}
