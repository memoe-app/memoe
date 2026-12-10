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

    /// 2026-12-07: the dictionary has base forms only, so "calls",
    /// "closing", "scoping", "columns" and "cousins" read as non-words and
    /// each became a name. The pairs are that day's; the names are invented
    /// with the same sound keys (a name keyed SL, a name keyed KLN).
    @Test func anInflectedEverydayWordIsStillEveryday() {
        let common = CommonWords(["call", "close", "scope", "column", "cousin", "run", "try", "plan"])
        for heard in ["calls", "closing", "scoping", "columns", "cousins", "running", "tries", "planned",
                      "called", "closed"] {
            #expect(!VocabularyBoost.keepInMeeting(from: heard, to: "Sciallen", common: common), "\(heard)")
            #expect(!VocabularyBoost.keepInMeeting(from: heard, to: "Corvin", common: common), "\(heard)")
        }
    }

    /// The one way past the guard: the same sound. The owner's name heard as
    /// "surely" (both SRL) was blocked five times on 2026-12-07; a company
    /// name heard as two words twice. Invented names with the
    /// same keys stand in for the real ones.
    @Test func anEverydayWordGivesWayOnlyToTheSameSound() {
        let common = CommonWords(["surely", "tulip", "core", "able", "apple", "push", "just", "shall",
                                  "mark", "will", "grace", "certainly"])
        #expect(VocabularyBoost.keepInMeeting(from: "surely", to: "Sorelle", common: common))
        #expect(VocabularyBoost.keepInMeeting(from: "tulip core", to: "Tulipcor", common: common))
        // Measured wrong fixes from the same day, refused.
        #expect(!VocabularyBoost.keepInMeeting(from: "able", to: "Atell", common: common))
        #expect(!VocabularyBoost.keepInMeeting(from: "apple", to: "Atell", common: common))
        #expect(!VocabularyBoost.keepInMeeting(from: "push", to: "Pulsar", common: common))
        #expect(!VocabularyBoost.keepInMeeting(from: "just", to: "Mews", common: common))
        #expect(!VocabularyBoost.keepInMeeting(from: "shall", to: "Sielle", common: common))
        #expect(!VocabularyBoost.keepInMeeting(from: "certainly", to: "Sorelle", common: common))
        // Short words collide with names all day; a change of capitals is
        // not a fix.
        #expect(!VocabularyBoost.keepInMeeting(from: "mark", to: "Marc", common: common))
        #expect(!VocabularyBoost.keepInMeeting(from: "will", to: "Will", common: common))
        #expect(!VocabularyBoost.keepInMeeting(from: "grace", to: "Grace", common: common))
    }
}

/// A meeting's own names may be three letters; the person's standing
/// vocabulary may not. 2026-12-07: a three-letter attendee was dropped from
/// the list and came out "Ellie" all 14 times another notetaker heard it.
struct MeetingBoostShortNameTests {
    @Test func aMeetingKeepsItsThreeLetterNames() {
        let router = SpeechRouter(terms: { ["Kubernetes", "VPN"] },
                                  meetingStanding: { ["Kubernetes", "VPN"] })
        let terms = router.termsForBoost(adding: ["Ota", "Brisa Tolm"])
        #expect(terms.contains("Ota"))
        #expect(terms.contains("Brisa Tolm"))
        #expect(terms.contains("Kubernetes"))
        #expect(!terms.contains("VPN"))
        // Dictation keeps its floor of four.
        #expect(!VocabularyBoost.usable(["Ota", "Kubernetes"]).contains("Ota"))
    }

    /// FluidAudio's documented setting for short terms that collide with
    /// ordinary English, on the meeting session only.
    @Test func theMeetingSessionTapersShortTerms() {
        #expect(VocabularyBoost.meetingRescorerConfig.shortTermCbwTaperPivot == 5)
        #expect(!VocabularyBoost.meetingRescorerConfig.spotterRescueEnabled)
        #expect(VocabularyBoost.rescorerConfig.shortTermCbwTaperPivot <= 1)
    }
}
