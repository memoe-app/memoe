import Testing
@testable import Moe
import MoeDictation

/// A voice turn's boost never puts a name over everyday words, the same rule
/// a meeting has. 2026-12-17: with about two hundred names from memory and
/// Contacts in the vocabulary, "did you already search my area" came back
/// with two contacts' names in place of "search" and "area", because the
/// voice path took the rescorer's rewritten text wholesale. The names here
/// are invented.
struct VoiceBoostGuardTests {
    static let common = CommonWords(["did", "you", "already", "search", "my", "area", "check", "the"])

    /// The swaps that day's turns made, refused; a real sound-alike name
    /// (the one the meeting test keeps) still goes through.
    @Test func aVoiceTurnRefusesANameOverAnEverydayWord() {
        #expect(!VocabularyBoost.keepCorrection(from: "search", to: "Sarah", common: Self.common))
        #expect(!VocabularyBoost.keepCorrection(from: "area", to: "Karen", common: Self.common))
        #expect(!VocabularyBoost.keepCorrection(from: "check", to: "Chesky", common: Self.common))
        #expect(VocabularyBoost.keepCorrection(from: "Quilan,", to: "Quillon", common: Self.common))
        // Not in macOS's word list is not "mangled" (owner, 2026-12-19:
        // "Asia" became a saved name, Akiva, three times).
        #expect(!VocabularyBoost.keepCorrection(from: "asia", to: "Akiva", common: Self.common))
        #expect(!VocabularyBoost.keepCorrection(from: "Asia", to: "Akiva", common: Self.common))
        #expect(VocabularyBoost.keepCorrection(from: "akeeva", to: "Akiva", common: Self.common))
        #expect(VocabularyBoost.keepCorrection(from: "Kiva", to: "Akiva", common: Self.common))
        #expect(VocabularyBoost.keepCorrection(from: "Bastian", to: "Bastien", common: Self.common))
        #expect(VocabularyBoost.keepCorrection(from: "Adal", to: "Adele", common: Self.common))
    }

    /// The dictionary behind `CommonWords.system` is Webster's 1934 list and
    /// has no "email", so "email" read as a mangled word and a company name
    /// from memory one sound away took its place (owner, 2026-12-17, 12-19
    /// and 12-20; "Evail" here is invented, EFL against EML). The real
    /// `system` also asks macOS's spell checker, which knows "email", and
    /// still lets a name fix a word it does not know.
    @Test func modernWordsTheOldDictionaryLacksStayAsSaid() {
        let system = CommonWords([], asksSpelling: true)
        #expect(!CommonWords.system.words.contains("email"))
        #expect(system.contains("email") && system.containsInflected("emails"))
        #expect(!VocabularyBoost.keepCorrection(from: "email", to: "Evail", common: system))
        #expect(!VocabularyBoost.keepCorrection(from: "Email", to: "Evail", common: .system))
        #expect(!VocabularyBoost.keepCorrection(from: "app", to: "Abb", common: system))
        #expect(!VocabularyBoost.keepCorrection(from: "asia", to: "Akiva", common: system))
        #expect(VocabularyBoost.keepCorrection(from: "akeeva", to: "Akiva", common: system))
        #expect(VocabularyBoost.keepCorrection(from: "Adal", to: "Adele", common: system))
        #expect(VocabularyBoost.keepCorrection(from: "Quilan,", to: "Quillon", common: system))
        // Asked in lower case, so a capitalised proper noun is not let in as
        // an everyday word.
        #expect(!SpellingWords.known("asia") && !SpellingWords.known("evail"))
        #expect(!CommonWords([]).contains("email"))
    }

    /// The text the voice entry point returns: refused corrections are
    /// dropped, the kept one is written in, every other word is as heard.
    @Test func theVoiceTextKeepsOnlyTheCorrectionsThatPass() {
        let heard = "did you already search my area and check Quilan, today"
        let rescored = "did you already Sarah my Karen and Chesky Quillon, today"
        let found: [(from: String, to: String)] = [("search", "Sarah"), ("area", "Karen"),
                                                   ("check", "Chesky"), ("Quilan", "Quillon")]
        let out = VocabularyBoost.guardedText(original: heard, rescored: rescored,
                                              found: found, common: Self.common).text
        #expect(out == "did you already search my area and check Quillon, today")
    }

    /// Nothing passes: nil, so the caller keeps what the recogniser heard.
    @Test func whenEveryCorrectionIsRefusedTheTurnIsAsHeard() {
        let found: [(from: String, to: String)] = [("search", "Sarah"), ("area", "Karen")]
        let out = VocabularyBoost.guardedText(original: "did you already search my area",
                                              rescored: "did you already Sarah my Karen",
                                              found: found, common: Self.common).text
        #expect(out == nil)
    }

    /// Everything passes: the rescorer's own text, as before the guard.
    @Test func whenEveryCorrectionPassesTheRescoredTextStands() {
        let found: [(from: String, to: String)] = [("Quilan", "Quillon")]
        let out = VocabularyBoost.guardedText(original: "ask Quilan about it",
                                              rescored: "ask Quillon about it",
                                              found: found, common: Self.common).text
        #expect(out == "ask Quillon about it")
    }

    /// FluidAudio's short-term taper, on the voice session as on the
    /// meeting's: a short name has to earn the swap from the audio.
    @Test func theVoiceRescorerTapersShortTerms() {
        #expect(VocabularyBoost.rescorerConfig.shortTermCbwTaperPivot == 5)
        #expect(!VocabularyBoost.rescorerConfig.spotterRescueEnabled)
    }
}
