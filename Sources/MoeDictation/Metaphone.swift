import Foundation

/// Lawrence Philips' original Metaphone (1990): an English spelling reduced
/// to a key of how it sounds, so "surely" and "Sorelle" both come out "SRL"
/// while "calls" (KLS) and "Sielle" (SL), or "able" (ABL) and "Atell" (ATL),
/// do not.
///
/// Used where a correction would replace an everyday word with a name: the
/// vocabulary boost may do that only when the two are the same sound
/// (`VocabularyBoost.keepCorrection`). Deliberately the plain algorithm, not
/// Double Metaphone: one key, no alternates, so "the same sound" has exactly
/// one answer and a test can say what it is.
public enum Metaphone {

    /// The key for `word`, letters only (anything else is ignored, so
    /// "tulip core" and "Tulipcor" give the same key). Empty for a word with
    /// no letters.
    public static func key(_ word: String) -> String {
        var w: [Character] = word.uppercased().filter { ("A"..."Z").contains($0) }
        guard !w.isEmpty else { return "" }

        // Silent or altered first letters.
        if w.count > 1 {
            let two = String(w[0...1])
            if ["AE", "GN", "KN", "PN", "WR"].contains(two) { w.removeFirst() }
            else if w[0] == "X" { w[0] = "S" }
            else if two == "WH" { w.remove(at: 1) }
        }

        func at(_ i: Int) -> Character? { i >= 0 && i < w.count ? w[i] : nil }
        func isVowel(_ c: Character?) -> Bool { c.map { "AEIOU".contains($0) } ?? false }
        func frontVowel(_ c: Character?) -> Bool { c.map { "EIY".contains($0) } ?? false }

        var out = ""
        var i = 0
        while i < w.count {
            let c = w[i]
            let prev = at(i - 1), next = at(i + 1), after = at(i + 2)
            // A doubled letter sounds once, except C ("accent" is K-S).
            if c == prev, c != "C" { i += 1; continue }
            switch c {
            case "A", "E", "I", "O", "U":
                if i == 0 { out.append(c) }
            case "B":
                // Silent after M at the end: "dumb".
                if !(prev == "M" && i == w.count - 1) { out.append("B") }
            case "C":
                if next == "I", after == "A" { out.append("X") }               // -CIA-
                else if next == "H" {
                    out.append(prev == "S" ? "K" : "X")                          // SCH: K, CH: X
                    i += 1
                } else if frontVowel(next) {
                    if prev != "S" { out.append("S") }                           // SCE/SCI/SCY: silent
                } else { out.append("K") }
            case "D":
                if next == "G", frontVowel(after) { out.append("J"); i += 1 }    // -DGE-
                else { out.append("T") }
            case "G":
                if next == "H", !(i + 2 >= w.count || isVowel(after)) { break }  // -GH- not before a vowel
                if next == "N", i + 2 == w.count || (after == "E" && at(i + 3) == "D" && i + 4 == w.count) {
                    break                                                         // -GN, -GNED
                }
                if frontVowel(next), prev != "G" { out.append("J") } else { out.append("K") }
            case "H":
                // Sounded only before a vowel, and not after C G P S T
                // (whose digraphs are handled at that letter).
                if isVowel(next), !(prev.map { "CGPST".contains($0) } ?? false) { out.append("H") }
            case "K":
                if prev != "C" { out.append("K") }
            case "P":
                if next == "H" { out.append("F"); i += 1 } else { out.append("P") }
            case "Q":
                out.append("K")
            case "S":
                if next == "H" { out.append("X"); i += 1 }
                else if next == "I", after == "O" || after == "A" { out.append("X") }
                else { out.append("S") }
            case "T":
                if next == "I", after == "O" || after == "A" { out.append("X") }
                else if next == "H" { out.append("0"); i += 1 }
                else if !(next == "C" && after == "H") { out.append("T") }       // -TCH-: silent T
            case "V":
                out.append("F")
            case "W", "Y":
                if isVowel(next) { out.append(c) }
            case "X":
                out.append("KS")
            case "Z":
                out.append("S")
            default:                                                             // F J L M N R
                out.append(c)
            }
            i += 1
        }
        return out
    }
}
