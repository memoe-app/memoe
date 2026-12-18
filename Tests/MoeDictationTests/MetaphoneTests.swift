import Testing
@testable import MoeDictation

/// The sound key the meeting boost's gate compares (`VocabularyBoost
/// .keepCorrection`). Expected keys are Philips' 1990 rules worked by hand;
/// the pairs are the shapes measured on 2026-12-07, with invented names.
struct MetaphoneTests {
    @Test func keysFollowTheRules() {
        #expect(Metaphone.key("surely") == "SRL")
        #expect(Metaphone.key("Sorelle") == "SRL")
        #expect(Metaphone.key("calls") == "KLS")
        #expect(Metaphone.key("Sielle") == "SL")
        #expect(Metaphone.key("science") == "SNS")          // SC before a front vowel: silent C
        #expect(Metaphone.key("able") == "ABL")
        #expect(Metaphone.key("Atell") == "ATL")
        #expect(Metaphone.key("closing") == "KLSNK")
        #expect(Metaphone.key("Corvin") == "KRFN")
        #expect(Metaphone.key("knight") == "NT")            // KN-, -GH- before a consonant
        #expect(Metaphone.key("phone") == "FN")
        #expect(Metaphone.key("thick") == "0K")
        #expect(Metaphone.key("church") == "XRX")
        #expect(Metaphone.key("school") == "SKL")
        #expect(Metaphone.key("edge") == "EJ")
        #expect(Metaphone.key("nation") == "NXN")
        #expect(Metaphone.key("Xavier") == "SFR")
        #expect(Metaphone.key("whale") == "WL")
        #expect(Metaphone.key("dumb") == "TM")
        #expect(Metaphone.key("yes") == "YS")
        #expect(Metaphone.key("tax") == "TKS")
    }

    @Test func spacingAndPunctuationDoNotCount() {
        #expect(Metaphone.key("tulip core") == Metaphone.key("Tulipcor"))
        #expect(Metaphone.key("Sorelle,") == "SRL")
        #expect(Metaphone.key("123").isEmpty)
    }
}

/// `/usr/share/dict/words` has base forms only; the meeting gate has to
/// know "calls" is "call".
struct CommonWordsInflectionTests {
    let common = CommonWords(["call", "close", "scope", "column", "cousin", "run", "try", "plan", "sure"])

    @Test func regularInflectionsAreEveryday() {
        for w in ["calls", "Closing", "scoping", "columns", "cousins", "running", "tries", "tried",
                  "planned", "called", "closed", "surely"] {
            #expect(common.containsInflected(w), "\(w)")
        }
    }

    @Test func aNonWordIsNot() {
        for w in ["Corvin", "Sielle", "ss", "clos", "Brisa"] {
            #expect(!common.containsInflected(w), "\(w)")
        }
        // The plain lookup is unchanged.
        #expect(!common.contains("calls"))
    }
}
