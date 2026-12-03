import Foundation

/// The names in what Moe remembers — people, places, companies, products —
/// as vocabulary terms, so the recogniser hears "Siobhan" as Siobhan in the
/// conversation that is about her. Pure, so the app's feed
/// (`MemoryVocabulary`) only has to read files.
///
/// Read from text Moe already keeps on this Mac, with no model call: the
/// learned profile (`memory/profile/*.md`, one fact per `- ` line, people as
/// `**Name** — …`) and Hermes's own memory (USER.md, MEMORY.md). What counts
/// as a name is deliberately narrow, because every term is a case-insensitive
/// rule and a rescoring target:
///
/// - a **bold** span at the start of a line — the profile's way of naming the
///   person or thing a line is about — first, since those are the people;
/// - a capitalised word that is **not** the first word of a sentence, which
///   in English is what a proper noun looks like ("talked to Priyanka about
///   Figma"); a sentence-initial capital says nothing, so it is skipped;
/// - then `ContactTerms.keeps` and the everyday-word list, exactly as for
///   Contacts: "Will" and "Bank" never become rules.
///
/// Weekdays and months are dropped too: capitalised mid-sentence, already
/// heard correctly, and they would spend the cap. Order is people first,
/// then the rest by how often they appear, so if the cap bites it is the
/// rarest that go.
public enum MemoryNames {

    /// The most terms the memory feed contributes. The boost takes 400 in
    /// all (`VocabularyBoost.maxTerms`), with the person's own vocabulary
    /// and learned spellings ahead of it; this leaves room for Contacts.
    public static let cap = 200

    static let calendarWords: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
    ]

    /// - Parameter texts: the files' contents, in any order.
    public static func extract(_ texts: [String], cap: Int = MemoryNames.cap,
                               common: CommonWords = .basic) -> [String] {
        var people: [String] = []
        var counts: [String: Int] = [:]
        var firstSeen: [String: Int] = [:]
        var spelling: [String: String] = [:]
        var order = 0

        func note(_ word: String) {
            let key = word.lowercased()
            if spelling[key] == nil { spelling[key] = word; firstSeen[key] = order; order += 1 }
            counts[key, default: 0] += 1
        }

        for text in texts {
            for raw in text.components(separatedBy: .newlines) {
                var line = raw.trimmingCharacters(in: .whitespaces)
                // Headings, rules and the "§" separators Hermes's files use.
                if line.isEmpty || line.hasPrefix("#") || line == "§" || line.hasPrefix("---") { continue }
                if line.hasPrefix("- ") || line.hasPrefix("* ") { line = String(line.dropFirst(2)) }
                // The profile's provenance tail: "[calendar, 2026-11-18, high]".
                if let r = line.range(of: #"\s*\[[^\]]*\]\s*$"#, options: .regularExpression) {
                    line.removeSubrange(r)
                }
                if line.hasPrefix("**"), let end = line.range(of: "**", range: line.index(line.startIndex, offsetBy: 2)..<line.endIndex) {
                    let name = String(line[line.index(line.startIndex, offsetBy: 2)..<end.lowerBound])
                    people.append(name)
                    line = String(line[end.upperBound...])
                }
                for word in properNouns(in: line.replacingOccurrences(of: "**", with: "")) { note(word) }
            }
        }

        let ranked = counts.keys.sorted {
            counts[$0]! != counts[$1]! ? counts[$0]! > counts[$1]! : firstSeen[$0]! < firstSeen[$1]!
        }.compactMap { spelling[$0] }
        let kept = ContactTerms.filter(people + ranked, cap: cap * 2, common: common)
        return Array(kept.filter { !calendarWords.contains($0.lowercased()) }.prefix(cap))
    }

    /// Capitalised words that do not open a sentence.
    static func properNouns(in line: String) -> [String] {
        var out: [String] = []
        var sentenceStart = true
        for piece in line.split(whereSeparator: \.isWhitespace) {
            var word = String(piece)
            let endsSentence = word.last.map { ".!?:;".contains($0) } ?? false
            word = word.trimmingCharacters(in: CharacterSet.punctuationCharacters
                .union(.symbols).subtracting(CharacterSet(charactersIn: "'’-")))
            // "Priyanka's" is Priyanka.
            for suffix in ["'s", "’s"] where word.hasSuffix(suffix) { word = String(word.dropLast(2)) }
            if !sentenceStart, let first = word.first, first.isUppercase { out.append(word) }
            sentenceStart = endsSentence
        }
        return out
    }
}
