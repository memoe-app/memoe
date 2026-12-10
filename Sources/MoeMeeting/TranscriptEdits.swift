import Foundation

/// One small change to one line of a meeting transcript: the words the
/// recogniser wrote (`from`, copied verbatim out of the line), what goes in
/// their place (`to`, empty to delete), and what kind of change it is.
///
/// The cleanup asks the model for these instead of rewritten lines
/// (docs/MEETING-ACCURACY.md, step 9). A rewritten line had to come back
/// exactly as many lines as were sent, and had to pass every check as a
/// whole: one doubtful change took every good one in the line with it, and
/// one merged fragment took the whole batch. An edit is checked on its own,
/// by its kind, and refused on its own.
public struct TranscriptEdit: Codable, Equatable, Sendable {

    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// A word the recogniser misheard as one that sounds like it.
        case soundAlike = "sound-alike"
        /// A person's name misheard or misspelt: only ever to a name the
        /// meeting knows.
        case name
        /// A false start or a repeat the speaker abandoned.
        case restart
        /// "um", "you know" and the like.
        case filler
        /// Punctuation and capitals only.
        case punctuation
        /// A number or time put in digits, with the same value.
        case number

        /// The kinds as a model may spell them. Anything else is not a kind.
        public init?(loose raw: String) {
            let k = raw.lowercased().filter { $0.isLetter }
            switch k {
            case "soundalike", "misheard", "homophone", "mishearing", "soundalikename": self = .soundAlike
            case "name", "propername", "propernoun", "namespelling": self = .name
            case "restart", "falsestart", "restartfalsestart", "repeat", "repetition", "stutter": self = .restart
            case "filler", "fillers", "disfluency": self = .filler
            case "punctuation", "casing", "capitalization", "capitalisation", "punctuationcasing", "format":
                self = .punctuation
            case "number", "numbers", "time", "numbertime", "numbertimeformat", "numeral", "date":
                self = .number
            default: return nil
            }
        }
    }

    public var from: String
    public var to: String
    public var kind: Kind
    /// nil: proposed by the model. "consistency": the pass after the meeting
    /// that spells one name one way (`TranscriptConsistency`).
    public var by: String?

    public init(from: String, to: String, kind: Kind, by: String? = nil) {
        self.from = from
        self.to = to
        self.kind = kind
        self.by = by
    }
}

/// What the cleanup knows about a meeting, sent with every request and
/// used by the checks: who was on it (names only), the words it is likely
/// to need (`MeetingVocabulary.terms`), and its title. Never the transcript
/// beyond a line either side of the lines being cleaned.
public struct CleanupContext: Equatable, Sendable {
    /// People on the call: the invite, the call window's roster, the voices
    /// named, the owner. Names only.
    public var people: [String]
    /// The meeting's term list, people's names included.
    public var terms: [String]
    /// The person's own vocabulary. A name edit may land on one of these as
    /// well as on a term; only the entries that sound like a word in a
    /// request are sent with it (`glossary(near:)`).
    public var glossary: [String]
    public var title: String?

    public init(people: [String] = [], terms: [String] = [], glossary: [String] = [], title: String? = nil) {
        self.people = people
        self.terms = terms
        self.glossary = glossary
        self.title = title
    }

    /// Every word a name edit may land on, folded.
    var nameWords: Set<String> {
        Set((people + terms + glossary).flatMap { TranscriptCleanup.words($0) })
    }

    /// Every word of a term or a person's name as it is spelt, case kept.
    var termSpellings: Set<String> {
        Set((people + terms).flatMap { $0.split(separator: " ").map { String($0).trimmingCharacters(in: .punctuationCharacters) } }
            .filter { $0.count >= 2 })
    }

    /// The glossary entries that sound like some word of `text`. Unfiltered
    /// candidates do worse than none (the research behind this pass), so a
    /// person's whole vocabulary is never sent.
    public func glossary(near text: String) -> [String] {
        // A word, or two or three run together: "quill mate" for "Quillmate".
        let ws = TranscriptCleanup.words(text)
        var keys = Set<String>()
        for n in 1...3 where ws.count >= n {
            for i in 0...(ws.count - n) { keys.insert(Phonetic.key(ws[i..<(i + n)].joined())) }
        }
        keys = keys.filter { $0.count >= 2 }
        guard !keys.isEmpty else { return [] }
        return glossary.filter { keys.contains(Phonetic.key(TranscriptCleanup.words($0).joined())) }
    }
}

/// Why one edit was not used. Logged as counts, never with the words.
public enum EditRefusal: String, Codable, Sendable, CaseIterable {
    /// `from` is not in the line, word for word.
    case notFound
    /// Another edit already took those words.
    case overlap
    /// `from` and `to` are the same, or `from` is empty.
    case noChange
    /// More words than the kind allows.
    case tooBig
    /// A sound-alike that does not sound alike.
    case notAlike
    /// A name edit to a name the meeting does not know, or a sound-alike
    /// that brings in one.
    case notAName
    /// The edit would rewrite a term the line already spells right.
    case term
    /// A negation or a number came or went.
    case meaning
    /// A deletion that adds words.
    case addsWords
    /// A restart whose deleted words are not said again after it.
    case notRepeated
    /// A filler deletion that takes more than filler.
    case notFiller
    /// A punctuation edit that changes a word.
    case notPunctuation
    /// A number edit whose value is not the same.
    case value
    /// More sound-alike and name edits than a line of its length can need.
    case budget
}

public enum TranscriptEdits {

    // MARK: - Applying a line's edits

    public struct Applied: Equatable, Sendable {
        public var text: String
        public var edits: [TranscriptEdit]
        public var refused: [EditRefusal]
    }

    /// The order edits are tried in: a name first, so a filler deletion
    /// that overlaps it cannot take its words.
    static let priority: [TranscriptEdit.Kind] = [.name, .soundAlike, .number, .restart, .filler, .punctuation]

    /// `line` with every edit that passes its checks applied, and the ones
    /// that did not, by reason. Each edit stands or falls alone.
    public static func apply(_ proposed: [TranscriptEdit], to line: String,
                             context: CleanupContext) -> Applied {
        let chars = Array(normalise(line))
        let ordered = proposed.enumerated().sorted {
            let a = priority.firstIndex(of: $0.element.kind) ?? 9, b = priority.firstIndex(of: $1.element.kind) ?? 9
            return a == b ? $0.offset < $1.offset : a < b
        }.map(\.element)
        var taken: [(range: Range<Int>, edit: TranscriptEdit)] = []
        var refused: [EditRefusal] = []
        let lineWords = TranscriptCleanup.words(line).count
        let budget = max(2, lineWords / 12)
        var substitutions = 0
        for edit in ordered {
            let from = normalise(edit.from)
            let to = edit.to.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !from.trimmingCharacters(in: .whitespaces).isEmpty, from != normalise(to) else {
                refused.append(.noChange); continue
            }
            let spots = occurrences(of: Array(from), in: chars)
            guard !spots.isEmpty else { refused.append(.notFound); continue }
            guard let spot = spots.first(where: { r in !taken.contains { $0.range.overlaps(r) } }) else {
                refused.append(.overlap); continue
            }
            let after = String(chars[spot.upperBound...])
            if let why = check(TranscriptEdit(from: from, to: to, kind: edit.kind, by: edit.by),
                               followedBy: after, context: context) {
                refused.append(why); continue
            }
            if edit.kind == .soundAlike || edit.kind == .name {
                guard substitutions < budget else { refused.append(.budget); continue }
                substitutions += 1
            }
            taken.append((spot, TranscriptEdit(from: from, to: to, kind: edit.kind, by: edit.by)))
        }
        guard !taken.isEmpty else { return Applied(text: line, edits: [], refused: refused) }
        var out = chars
        for t in taken.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            out.replaceSubrange(t.range, with: Array(t.edit.to))
        }
        let edits = taken.sorted { $0.range.lowerBound < $1.range.lowerBound }.map(\.edit)
        return Applied(text: tidy(String(out)), edits: edits, refused: refused)
    }

    /// Curly apostrophes and quotes as straight ones, so a model that types
    /// one kind for the other still finds its words. One character for one,
    /// so positions do not move.
    static func normalise(_ s: String) -> String {
        String(s.map { c -> Character in
            switch c {
            case "\u{2019}", "\u{2018}": return "'"
            case "\u{201C}", "\u{201D}": return "\""
            default: return c
            }
        })
    }

    /// Where `needle` stands in `hay` as whole words.
    static func occurrences(of needle: [Character], in hay: [Character]) -> [Range<Int>] {
        guard !needle.isEmpty, needle.count <= hay.count else { return [] }
        var out: [Range<Int>] = []
        let boundaryStart = needle.first.map(isWordChar) ?? false
        let boundaryEnd = needle.last.map(isWordChar) ?? false
        var i = 0
        while i + needle.count <= hay.count {
            if hay[i] == needle[0], Array(hay[i..<(i + needle.count)]) == needle {
                let okStart = !boundaryStart || i == 0 || !isWordChar(hay[i - 1])
                let end = i + needle.count
                let okEnd = !boundaryEnd || end == hay.count || !isWordChar(hay[end])
                if okStart && okEnd { out.append(i..<end) }
            }
            i += 1
        }
        return out
    }

    static func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "'" }

    /// Spacing and stray punctuation a deletion leaves behind, and the
    /// first letter up.
    static func tidy(_ s: String) -> String {
        var t = s
        for (a, b) in [("  ", " "), (" ,", ","), (" .", "."), (" ?", "?"), (" !", "!"), (",,", ","), (",.", "."), (", .", ".")] {
            while t.contains(a) { t = t.replacingOccurrences(of: a, with: b) }
        }
        t = t.trimmingCharacters(in: .whitespaces)
        while let f = t.first, f == "," || f == ";" || f == " " { t.removeFirst() }
        if let first = t.first, first.isLowercase { t = first.uppercased() + t.dropFirst() }
        return t
    }

    // MARK: - The checks, by kind

    /// Why `edit` may not stand, or nil. `after` is the rest of the line
    /// after its words, which a restart must say again.
    public static func check(_ edit: TranscriptEdit, followedBy after: String = "",
                             context: CleanupContext) -> EditRefusal? {
        let fw = TranscriptCleanup.words(edit.from), tw = TranscriptCleanup.words(edit.to)
        switch edit.kind {
        case .soundAlike:
            guard fw.count <= 4, tw.count <= 4, !tw.isEmpty, abs(fw.count - tw.count) <= 2,
                  edit.to.count <= edit.from.count * 2 + 4 else { return .tooBig }
            if let why = keepsMeaning(fw, tw) { return why }
            if rewritesATerm(edit, context: context) { return .term }
            if bringsInAName(edit, context: context) { return .notAName }
            let sim = Phonetic.similarity(edit.from, edit.to)
            let toTerm = nameParts(edit.to).allSatisfy(context.nameWords.contains)
            guard sim >= Phonetic.alike || (toTerm && sim >= Phonetic.nameAlike) else { return .notAlike }
            return nil
        case .name:
            guard fw.count <= 3, (1...4).contains(tw.count) else { return .tooBig }
            if let why = keepsMeaning(fw, tw) { return why }
            let known = context.nameWords
            guard nameParts(edit.to).allSatisfy(known.contains) else { return .notAName }
            if rewritesATerm(edit, context: context) { return .term }
            guard Phonetic.similarity(edit.from, edit.to) >= Phonetic.nameAlike else { return .notAlike }
            return nil
        case .restart:
            guard fw.count <= 12 else { return .tooBig }
            guard let removed = deleted(fw, keeping: tw, fromRight: true) else { return .addsWords }
            guard !removed.isEmpty else { return .noChange }
            // The repeat: what is kept of the span, then the rest of the line.
            let next = tw + TranscriptCleanup.words(after).prefix(removed.count + 8)
            let following = Set(next)
            for w in removed where TranscriptCleanup.negations.contains(w) || w.contains(where: \.isNumber)
                || Numbers.isNumberWord(w) {
                guard following.contains(w) else { return .meaning }
            }
            let content = removed.filter { !TranscriptCleanup.fillers.contains($0) }
            if !content.isEmpty {
                let again = content.filter(following.contains).count
                guard Double(again) >= Double(content.count) * 0.6 else { return .notRepeated }
            }
            return nil
        case .filler:
            guard fw.count <= 6 else { return .tooBig }
            guard let runs = deletedRuns(fw, keeping: tw) else { return .addsWords }
            guard !runs.isEmpty else { return .noChange }
            for run in runs where !coveredByFillers(run) { return .notFiller }
            return nil
        case .punctuation:
            guard fw.count <= 12 else { return .tooBig }
            // "on device" → "on-device" is the same words; words() splits at the hyphen.
            guard fw == tw else { return .notPunctuation }
            return nil
        case .number:
            guard fw.count <= 6, tw.count <= 6 else { return .tooBig }
            let fd = Numbers.digits(fw), td = Numbers.digits(tw)
            guard !fd.isEmpty, fd == td else { return .value }
            if negationsDiffer(fw, tw) { return .meaning }
            // Only the number's own words may come or go: "eleven thirty" →
            // "11:30", "five percent" → "5%", "three pm" → "3 pm".
            let fRest = fw.filter { !Numbers.isNumberWord($0) && !$0.contains(where: \.isNumber) }
            let tRest = tw.filter { !Numbers.isNumberWord($0) && !$0.contains(where: \.isNumber) }
            let mayGo: Set<String> = ["and", "point", "oclock", "percent", "dollars", "dollar", "cents", "am", "pm"]
            let mayCome: Set<String> = ["am", "pm", "oclock", "percent"]
            guard Set(fRest).subtracting(tRest).isSubset(of: mayGo),
                  Set(tRest).subtracting(fRest).isSubset(of: mayCome) else { return .value }
            return nil
        }
    }

    /// No negation and no number comes or goes.
    static func keepsMeaning(_ fw: [String], _ tw: [String]) -> EditRefusal? {
        if negationsDiffer(fw, tw) { return .meaning }
        if Numbers.digits(fw) != Numbers.digits(tw) { return .meaning }
        return nil
    }

    static func negationsDiffer(_ a: [String], _ b: [String]) -> Bool {
        a.filter(TranscriptCleanup.negations.contains).sorted() != b.filter(TranscriptCleanup.negations.contains).sorted()
    }

    /// The edit's words include a term spelt exactly as the meeting spells
    /// it, and the edit takes it away.
    static func rewritesATerm(_ edit: TranscriptEdit, context: CleanupContext) -> Bool {
        let spelt = context.termSpellings
        let toWords = Set(edit.to.split(separator: " ").map { String($0).trimmingCharacters(in: .punctuationCharacters) })
        return edit.from.split(separator: " ").map { String($0).trimmingCharacters(in: .punctuationCharacters) }
            .contains { spelt.contains($0) && !toWords.contains($0) }
    }

    /// A sound-alike may not bring in more capitalised words than it takes
    /// away, unless the meeting knows them: a proper noun the recogniser
    /// wrote may become the proper noun that was said ("Happy Sonnet" →
    /// "Happy Sunday"), but a common word may not become a name nobody on
    /// the call has, which is how a name edit would get past its own check.
    static func bringsInAName(_ edit: TranscriptEdit, context: CleanupContext) -> Bool {
        let known = context.nameWords
        func caps(_ s: String, skipFirst: Bool) -> Int {
            s.split(separator: " ").enumerated().filter { i, raw in
                let w = String(raw).trimmingCharacters(in: .punctuationCharacters)
                guard let f = w.first, f.isUppercase, !(i == 0 && skipFirst) else { return false }
                let folded = TranscriptCleanup.fold(stripPossessive(w))
                return folded != "i" && !w.hasPrefix("I'") && !known.contains(folded)
            }.count
        }
        let firstWasCap = edit.from.first?.isUppercase == true
        return caps(edit.to, skipFirst: firstWasCap) > caps(edit.from, skipFirst: firstWasCap)
    }

    /// The words of a name as the checks compare them: punctuation and a
    /// possessive off, folded. "Rhea's," → ["rhea"].
    static func nameParts(_ s: String) -> [String] {
        s.split(separator: " ").map {
            TranscriptCleanup.fold(stripPossessive(String($0).trimmingCharacters(in: .punctuationCharacters)))
        }.filter { !$0.isEmpty }
    }

    static func stripPossessive(_ w: String) -> String {
        for s in ["'s", "\u{2019}s", "s'"] where w.lowercased().hasSuffix(s) && w.count > s.count + 1 {
            return String(w.dropLast(s == "s'" ? 1 : 2))
        }
        return w
    }

    /// The words of `from` that `to` does not keep, when `to` is `from` with
    /// words taken out and nothing added; nil when it adds or reorders.
    /// `fromRight` keeps the later copy of a repeat, as a restart does.
    static func deleted(_ fw: [String], keeping tw: [String], fromRight: Bool) -> [String]? {
        guard let kept = match(fw, tw, fromRight: fromRight) else { return nil }
        return fw.enumerated().filter { !kept.contains($0.offset) }.map(\.element)
    }

    /// The runs of consecutive words `to` takes out of `from`.
    static func deletedRuns(_ fw: [String], keeping tw: [String]) -> [[String]]? {
        guard let kept = match(fw, tw, fromRight: false) else { return nil }
        var runs: [[String]] = [], cur: [String] = []
        for (i, w) in fw.enumerated() {
            if kept.contains(i) { if !cur.isEmpty { runs.append(cur); cur = [] } } else { cur.append(w) }
        }
        if !cur.isEmpty { runs.append(cur) }
        return runs
    }

    /// Indices of `fw` that spell `tw` in order, or nil.
    static func match(_ fw: [String], _ tw: [String], fromRight: Bool) -> Set<Int>? {
        var kept = Set<Int>()
        if fromRight {
            var i = fw.count - 1
            for w in tw.reversed() {
                while i >= 0 && fw[i] != w { i -= 1 }
                guard i >= 0 else { return nil }
                kept.insert(i); i -= 1
            }
        } else {
            var i = 0
            for w in tw {
                while i < fw.count && fw[i] != w { i += 1 }
                guard i < fw.count else { return nil }
                kept.insert(i); i += 1
            }
        }
        return kept
    }

    /// Filler, said on its own: the sounds, and the phrases that carry no
    /// meaning when they stand between commas.
    static let fillerPhrases: [[String]] = [
        ["you", "know"], ["i", "mean"], ["sort", "of"], ["kind", "of"], ["like"],
    ] + TranscriptCleanup.fillers.map { [$0] }

    static func coveredByFillers(_ run: [String]) -> Bool {
        var i = 0
        outer: while i < run.count {
            for p in fillerPhrases where i + p.count <= run.count && Array(run[i..<(i + p.count)]) == p {
                i += p.count
                continue outer
            }
            return false
        }
        return true
    }
}

/// A rough sound of a word: consonant classes in order, vowels only where
/// they begin it. Enough to tell "model" from "Mandel" apart from "Monday"
/// from "Friday", which is all a sound-alike check needs.
public enum Phonetic {

    /// A sound-alike must be at least this alike.
    public static let alike = 0.5
    /// Looser for a fix onto a name the meeting knows: names are heard
    /// worse than words, and the name list is the evidence.
    public static let nameAlike = 0.34

    public static func key(_ s: String) -> String {
        var out: [Character] = []
        var last: Character?
        var first = true
        for ch in s.lowercased() where ch.isLetter || ch.isNumber {
            var code: Character?
            var vowel = false
            switch ch {
            case "b", "f", "p", "v": code = "1"
            case "c", "g", "j", "k", "q", "s", "x", "z": code = "2"
            case "d", "t": code = "3"
            case "l": code = "4"
            case "m", "n": code = "5"
            case "r": code = "6"
            case "h", "w": code = nil
            case "a", "e", "i", "o", "u", "y":
                vowel = true
                code = first ? "0" : nil
            default: code = ch.isNumber ? ch : nil
            }
            if let c = code {
                if c != last { out.append(c) }
                last = c
            } else if vowel {
                last = nil
            }
            first = false
        }
        return String(out)
    }

    /// 1 for the same sound, 0 for nothing alike.
    public static func similarity(_ a: String, _ b: String) -> Double {
        let ka = Array(key(a)), kb = Array(key(b))
        let n = max(ka.count, kb.count)
        guard n > 0 else { return 1 }
        return 1 - Double(levenshtein(ka, kb)) / Double(n)
    }

    static func levenshtein<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count), cur = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}

/// The value of the numbers in some words, as one string of digits: "eleven
/// thirty" and "11:30" are both "1130", "twenty five" and "25" both "25".
enum Numbers {
    static let units: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
        "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    static func isNumberWord(_ w: String) -> Bool {
        units[w] != nil || tens[w] != nil || w == "hundred" || w == "thousand"
    }

    static func digits(_ words: [String]) -> String {
        var out = ""
        var cur: Int?
        var afterTens = false, afterHundred = false
        func flush() {
            if let c = cur { out += String(c) }
            cur = nil; afterTens = false; afterHundred = false
        }
        for w in words {
            if w.contains(where: \.isNumber) {
                flush()
                out += w.filter(\.isNumber)
            } else if let u = units[w] {
                if let c = cur, (afterTens && u < 10) || afterHundred {
                    cur = c + u
                } else {
                    flush(); cur = u
                }
                afterTens = false; afterHundred = false
            } else if let t = tens[w] {
                if let c = cur, afterHundred { cur = c + t } else { flush(); cur = t }
                afterTens = true; afterHundred = false
            } else if w == "hundred" {
                cur = (cur ?? 1) * 100; afterHundred = true; afterTens = false
            } else if w == "thousand" {
                cur = (cur ?? 1) * 1000; afterHundred = true; afterTens = false
            } else if w == "and", afterHundred {
                continue
            } else {
                flush()
            }
        }
        flush()
        return out
    }
}
