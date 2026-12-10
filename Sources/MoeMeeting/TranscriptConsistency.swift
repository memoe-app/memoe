import Foundation

/// After the meeting: one name, one spelling, throughout the readable copy.
///
/// The edit pass sees a dozen lines at a time, so a name fixed in one batch
/// stays misheard in the next (a name put right as the invite spells it in
/// one line, left as heard in four others), and the live view's fixes land on text
/// the after-call pass then replaces. This pass reads the whole cleaned
/// transcript once, with no model, and unifies a name toward the spelling
/// the meeting's term list gives it.
///
/// A spelling is unified only when it is a name in the text (never written
/// lower-case, not an everyday word), is not itself a person or term of the
/// meeting, and either
///   * an accepted edit in this meeting already put it right — live or
///     after — toward that name (`evidence`), or
///   * it is plainly the same name spelt another way: the same sound, the
///     same first letter, at most two letters apart, and like only one name
///     the meeting knows.
public enum TranscriptConsistency {

    public struct Change: Equatable, Sendable {
        public var variant: String
        public var canonical: String
    }

    /// The spellings to unify across `lines` (the cleaned text).
    public static func changes(lines: [String], context: CleanupContext,
                               evidence: [TranscriptEdit],
                               isCommonWord: (String) -> Bool) -> [Change] {
        // Canonical spellings: each word of each person's name and of each
        // capitalised term, as spelt there.
        var canon: [String: String] = [:]   // folded → spelt
        for t in context.people + context.terms {
            for part in t.split(separator: " ") {
                let w = String(part).trimmingCharacters(in: .punctuationCharacters)
                guard w.count >= 3, w.first?.isUppercase == true else { continue }
                canon[TranscriptCleanup.fold(w)] = canon[TranscriptCleanup.fold(w)] ?? w
            }
        }
        guard !canon.isEmpty else { return [] }
        let present = Set(lines.flatMap(TranscriptCleanup.words))
        let onCall = Set(context.people.flatMap(TranscriptCleanup.words))

        // Every token, as written, and whether any copy of it is lower-case.
        var written: [String: Int] = [:]
        var lower = Set<String>()
        for line in lines {
            for raw in line.split(separator: " ") {
                let w = TranscriptEdits.stripPossessive(String(raw).trimmingCharacters(in: .punctuationCharacters))
                guard let f = w.first, f.isLetter else { continue }
                if f.isUppercase { written[w, default: 0] += 1 } else { lower.insert(w.lowercased()) }
            }
        }
        // Evidence: an accepted one-word name fix.
        var fixed: [String: Set<String>] = [:]
        for e in evidence where e.kind == .name || e.kind == .soundAlike {
            let f = e.from.trimmingCharacters(in: .punctuationCharacters)
            let t = TranscriptEdits.stripPossessive(e.to.trimmingCharacters(in: .punctuationCharacters))
            guard !f.contains(" "), !t.contains(" "), let spelt = canon[TranscriptCleanup.fold(t)] else { continue }
            fixed[TranscriptEdits.stripPossessive(f), default: []].insert(spelt)
        }

        var out: [Change] = []
        for variant in written.keys.sorted() {
            let fv = TranscriptCleanup.fold(variant)
            guard fv.count >= 2, canon[fv] == nil, !lower.contains(variant.lowercased()),
                  !isCommonWord(variant.lowercased()) else { continue }
            if let targets = fixed[variant], targets.count == 1, let t = targets.first {
                out.append(Change(variant: variant, canonical: t))
                continue
            }
            let alike = canon.filter { key, _ in
                key.first == fv.first
                    && Phonetic.key(key) == Phonetic.key(fv)
                    && Phonetic.levenshtein(Array(key), Array(fv)) <= 2
                    && (onCall.contains(key) || present.contains(key))
            }
            if alike.count == 1, let t = alike.first?.value {
                out.append(Change(variant: variant, canonical: t))
            }
        }
        return out
    }

    /// `line` with every whole-word copy of each variant (and its
    /// possessive) spelt the canonical way, and the edits that did it.
    public static func apply(_ changes: [Change], to line: String) -> (text: String, edits: [TranscriptEdit]) {
        var text = line
        var edits: [TranscriptEdit] = []
        for c in changes {
            var n = 0
            for suffix in ["'s", "\u{2019}s", ""] {
                var chars = Array(text)
                let spots = TranscriptEdits.occurrences(of: Array(c.variant + suffix), in: chars)
                for r in spots.reversed() { chars.replaceSubrange(r, with: Array(c.canonical + suffix)) }
                n += spots.count
                text = String(chars)
            }
            edits.append(contentsOf: Array(repeating: TranscriptEdit(from: c.variant, to: c.canonical, kind: .name,
                                                                     by: "consistency"), count: n))
        }
        return (text, edits)
    }
}
