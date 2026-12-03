import Foundation

/// Where in the meeting each next step was said.
///
/// A next step written by the AI is a claim about the meeting, and the only
/// way to check one was to open the transcript and read for it. Meetily and
/// Granola both link an item to its moment. This finds the line locally —
/// the words of the step against the words of each line, no second request
/// to anyone's AI — and keeps the time and the line with the item, so the
/// page can show *what was actually said* under it. When no line is a
/// plain match nothing is attached: a wrong quote is worse than none.
public enum MeetingEvidence {

    public struct Line: Equatable, Sendable {
        public var start: Double
        public var who: String
        public var text: String
        public init(start: Double, who: String, text: String) {
            self.start = start; self.who = who; self.text = text
        }
    }

    /// Lines of `transcript.txt`: "[mm:ss] who: text".
    public static func lines(_ transcript: String) -> [Line] {
        transcript.split(whereSeparator: \.isNewline).compactMap { raw in
            let s = raw.trimmingCharacters(in: .whitespaces)
            guard s.hasPrefix("["), let close = s.firstIndex(of: "]") else { return nil }
            let parts = s[s.index(after: s.startIndex)..<close].split(separator: ":").compactMap { Int($0) }
            guard parts.count == 2 || parts.count == 3 else { return nil }
            let seconds = parts.reduce(0) { $0 * 60 + $1 }
            let rest = s[s.index(after: close)...].trimmingCharacters(in: .whitespaces)
            guard let colon = rest.firstIndex(of: ":") else { return nil }
            let who = rest[..<colon].trimmingCharacters(in: .whitespaces)
            let text = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            return Line(start: Double(seconds), who: who, text: text)
        }
    }

    static let stop: Set<String> = [
        "that", "this", "with", "from", "have", "will", "would", "should", "could", "about", "their",
        "there", "they", "them", "then", "than", "what", "when", "which", "your", "yours", "into",
        "just", "like", "make", "sure", "also", "some", "more", "next", "week", "today", "tomorrow",
        "monday", "tuesday", "wednesday", "thursday", "friday", "before", "after", "going", "want",
        "need", "needs", "it's", "i'll", "we'll", "let's", "okay", "yeah", "send", "take", "look",
    ]

    /// The words that carry an item's meaning, cut to five letters so
    /// "pricing" and "price" and "prices" meet.
    static func words(_ text: String) -> Set<String> {
        Set(text.lowercased()
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { $0.count >= 4 && !stop.contains($0) }
            .map { String($0.prefix(5)) })
    }

    /// The line an item came from, or nil when none is a plain match: at
    /// least two of its words, and at least half of them, on one line.
    /// Ties go to the line spoken by the item's owner, then the later one —
    /// a step is usually agreed after it is discussed.
    public static func find(_ item: MeetingNotes.ActionItem, in lines: [Line]) -> Line? {
        let want = words(item.what)
        guard want.count >= 2 else { return nil }
        let owner = item.owner.lowercased()
        var best: (score: Int, own: Bool, line: Line)?
        for line in lines {
            let score = want.intersection(words(line.text)).count
            guard score >= 2, Double(score) >= Double(want.count) * 0.5 else { continue }
            let own = !owner.isEmpty && (owner == line.who.lowercased()
                                         || (owner == "you" && line.who.lowercased() == "you"))
            if let b = best, (b.score, b.own ? 1 : 0) > (score, own ? 1 : 0) { continue }
            best = (score, own, line)
        }
        return best?.line
    }

    /// Every item, with its moment where there is one.
    public static func attach(_ items: [MeetingNotes.ActionItem], to lines: [Line]) -> [MeetingNotes.ActionItem] {
        items.map { item in
            var item = item
            if let line = find(item, in: lines) {
                item.said = line.start
                item.quote = quote(line.text)
            }
            return item
        }
    }

    static func quote(_ text: String, limit: Int = 160) -> String {
        guard text.count > limit else { return text }
        let cut = text.prefix(limit)
        return (cut.lastIndex(of: " ").map { String(cut[..<$0]) } ?? String(cut)) + "…"
    }
}
