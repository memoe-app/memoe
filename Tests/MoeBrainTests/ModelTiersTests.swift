import Foundation
import Testing
@testable import MoeBrain

/// The cheap-model table: one copy in Swift, one in
/// `moe-home/hermes/model-tiers.json` for configure-hermes.py. Two copies of
/// a table drift, and a drifted one sends the app's meeting scan and Hermes's
/// cron to different models on the same brain.
struct ModelTiersTests {

    private var jsonURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("moe-home/hermes/model-tiers.json")
    }

    @Test("the Swift table is exactly model-tiers.json")
    func swiftMatchesJSON() throws {
        let data = try Data(contentsOf: jsonURL)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let table = try #require(object?["cheapest"] as? [String: String])
        #expect(table == ModelTiers.cheapest)
    }

    @Test("a provider with an entry gets its own cheap model, never another's")
    func cheapestPerProvider() {
        #expect(ModelTiers.cheapest(provider: "claude-code-cli", chosen: "opus") == "haiku")
        #expect(ModelTiers.cheapest(provider: "openai-codex", chosen: "gpt-6.2-sol") == "gpt-6-luna")
        #expect(ModelTiers.cheapest(provider: "deepseek", chosen: "deepseek-v4-pro") == "deepseek-flash")
    }

    @Test("no cheap model is one the table has retired, and retired ids still count as Moe's")
    func retiredIsNotCurrent() throws {
        // `retired` is how configure-hermes.py recognises a cron.model Moe
        // wrote before a bump. An id on both lists would be retired and
        // current at once, and the list going missing strands every install
        // on the old id.
        let data = try Data(contentsOf: jsonURL)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let retired = try #require(object?["retired"] as? [String])
        #expect(retired.contains("gpt-5.4-mini"))
        for (provider, model) in ModelTiers.cheapest {
            #expect(!retired.contains(model), "\(provider): \(model) is listed as retired")
        }
    }

    @Test("no entry, or no chosen model, keeps what the person has")
    func fallsBackToChosen() {
        #expect(ModelTiers.cheapest(provider: "custom", chosen: "llama3.1") == "llama3.1")
        #expect(ModelTiers.cheapest(provider: "lmstudio", chosen: "qwen") == "qwen")
        #expect(ModelTiers.cheapest(provider: "moe-custom", chosen: "") == "")
        // Empty means "Hermes's config default"; naming a model over it is a guess.
        #expect(ModelTiers.cheapest(provider: "claude-code-cli", chosen: " ") == "")
    }
}
