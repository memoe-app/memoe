import Testing
@testable import Moe
import MoeDictation

/// A meeting boosts with the meeting's names and the person's own words,
/// never the names cached from memory and Contacts (2026-12-03: against
/// Wispr Flow on the same call, "yeah" → a contact's name 15 times with them, none
/// without; 19.2% → 17.0% of words different).
struct MeetingBoostVocabularyTests {
    @Test func aMeetingNeverBoostsTheCachedNames() {
        let router = SpeechRouter(terms: { ["Quillon Marsh", "Kubernetes"] },
                                  meetingStanding: { ["Kubernetes"] })
        let terms = router.termsForBoost(adding: ["Bramblewood"])
        #expect(terms.contains("Bramblewood"))
        #expect(terms.contains("Kubernetes"))
        #expect(!terms.contains("Quillon Marsh"))
        // Dictation keeps the whole vocabulary.
        #expect(router.termsForBoost().contains("Quillon Marsh"))
    }
}

/// A meeting's boost never puts a name over everyday words (2026-12-03: an
/// hour's call, every "able" an invitee's name; 10.3% → 9.5% against
/// Wispr Flow with this, on the call's own audio).
struct MeetingBoostCommonWordTests {
    @Test func aNameNeverReplacesEverydayWords() {
        let common = CommonWords(["able", "else", "pull", "just"])
        #expect(!VocabularyBoost.keepInMeeting(from: "able", to: "Quillon", common: common))
        #expect(!VocabularyBoost.keepInMeeting(from: "else,", to: "Quillon", common: common))
        #expect(!VocabularyBoost.keepInMeeting(from: "just I'm", to: "Quillon", common: common))
        #expect(VocabularyBoost.keepInMeeting(from: "Quilan,", to: "Quillon", common: common))
    }
}
