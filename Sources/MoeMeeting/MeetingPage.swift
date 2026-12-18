import Foundation

/// What the meeting's page shows, worked out away from the view so it can
/// be tested: the action items by person, the people line under the title,
/// and what is handed to a conversation about the meeting.
///
/// The owner, on the page after his first two long meetings (2026-12-02):
/// "It seems a little intense and long… it just needs a full redesign." It
/// was four screens: every section open, seven action items each starting
/// with a name and ending in a switch, and eight topics of discussion
/// between the questions and the people. The redesign is one screen — what
/// was agreed and who owes what — with the long parts folded under it.
public enum MeetingPage {

    public struct Group: Equatable, Sendable {
        public var who: String
        /// The items, each with its place in the notes (what a tick needs).
        public var items: [Entry]
    }
    public struct Entry: Equatable, Sendable {
        public var index: Int
        public var text: String
        public var reminded: Bool
        /// What was said, and when, as the page shows it under the step:
        /// "12:04 · “I can get the sheet over by Friday”". Nil without one.
        public var evidence: String?
    }

    static func evidence(_ item: MeetingNotes.ActionItem) -> String? {
        guard let quote = item.quote, !quote.isEmpty else { return nil }
        let time = item.said.map { Timeline.clock($0) + " · " } ?? ""
        return time + "\u{201C}" + quote + "\u{201D}"
    }

    /// The action items grouped by who took them: you first, then everyone
    /// else in the order they first appear, then anything nobody owns.
    /// The name is said once, as the group's heading, not on every line.
    /// What was asked of you and not agreed is a group of its own, after
    /// yours: a request is not a commitment (`AskedOrAgreed`).
    public static func groups(_ items: [MeetingNotes.ActionItem]) -> [Group] {
        var order: [String] = []
        var byWho: [String: [Entry]] = [:]
        for (i, item) in items.enumerated() {
            var who = heading(item.owner)
            if who == "You", item.isAsked { who = askedOfYou }
            if byWho[who] == nil { order.append(who) }
            var text = item.what + (item.when.isEmpty ? "" : " — by \(item.when)")
            if item.isAsked, who != askedOfYou { text += " (asked, not agreed)" }
            byWho[who, default: []].append(Entry(index: i, text: text, reminded: item.reminded == true,
                                                 evidence: evidence(item)))
        }
        func rank(_ who: String) -> Int { who == "You" ? 0 : who == askedOfYou ? 1 : who == unowned ? 3 : 2 }
        return order.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map { Group(who: $0.element, items: byWho[$0.element] ?? []) }
    }

    public static let unowned = "Someone"
    public static let askedOfYou = "Asked of you"

    static func heading(_ owner: String) -> String {
        let t = owner.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t.lowercased() == "someone" { return unowned }
        return t.lowercased() == "you" ? "You" : t
    }

    /// "with Eli, Justin and 2 others" — the named voices, then a count of
    /// the ones nobody has named. Empty for a meeting with no other voice.
    public static func people(_ record: MeetingRecord) -> String {
        let book = record.nameBook
        let numbers = Set(record.speakers).union(book.names.map(\.speaker)).sorted()
        let named = numbers.compactMap { book.entry(for: $0)?.name }.filter { !$0.isEmpty }
        let unnamed = numbers.count - named.count
        var parts = named
        if unnamed > 0 { parts.append(named.isEmpty ? "\(unnamed) \(unnamed == 1 ? "other voice" : "other voices")"
                                                      : "\(unnamed) \(unnamed == 1 ? "other" : "others")") }
        guard !parts.isEmpty else { return "" }
        if parts.count == 1 { return "with \(parts[0])" }
        return "with " + parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
    }

    /// "8 topics"
    public static func count(_ n: Int, _ one: String, _ many: String) -> String {
        "\(n) \(n == 1 ? one : many)"
    }
}

/// A conversation with Moe about one meeting.
///
/// A meeting is its folder: the notes and the transcript are two files in
/// it, and the folder's name — `2026-12-02-1400`, the minute it began — is
/// the only identifier a meeting has or needs. So "ask about this meeting"
/// is a new conversation with those two files attached, exactly as if they
/// had been dragged into the box, and a line already typed that says which
/// meeting it is. Nothing is pasted into the message and nothing is looked
/// up by the model: it opens the files it was handed. That is the same on
/// every provider, because attachments already are.
public enum MeetingAsk {

    /// The files to attach: the notes if there are any, and the transcript.
    public static func files(_ record: MeetingRecord) -> [URL] {
        let folder = URL(fileURLWithPath: record.folder, isDirectory: true)
        var out: [URL] = []
        if let notes = record.summaryFile {
            out.append(folder.appendingPathComponent(TranscriptFile.safeName(notes)))
        }
        out.append(folder.appendingPathComponent(TranscriptFile.safeName(record.transcriptFile)))
        out.append(MyNotes.url(folder))
        return out.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Several meetings at once — "what did we decide about pricing this
    /// month?" — as one file: each meeting's notes, newest first, under its
    /// title, date and folder, so the AI can open a transcript when the
    /// notes are not enough. Meetings without notes are left out; it stops
    /// at `limit` meetings or `maxCharacters`, whichever comes first, and
    /// says how many it holds.
    public static func digest(_ records: [MeetingRecord], limit: Int = 25,
                              maxCharacters: Int = 80_000) -> (text: String, count: Int) {
        var parts: [String] = []
        var used = 0
        for record in records.sorted(by: { $0.startedAt > $1.startedAt }) {
            guard parts.count < limit, let name = record.summaryFile else { continue }
            let folder = URL(fileURLWithPath: record.folder, isDirectory: true)
            guard let notes = try? String(contentsOf: folder.appendingPathComponent(TranscriptFile.safeName(name)),
                                          encoding: .utf8) else { continue }
            let part = """
            ## \(MeetingListing.title(record)) — \(MeetingListing.dateLabel(record.startedAt)), \(max(1, Int(record.durationSeconds / 60))) min
            Folder: \(record.folder)

            \(notes.trimmingCharacters(in: .whitespacesAndNewlines))
            """
            guard used + part.count <= maxCharacters || parts.isEmpty else { break }
            parts.append(part)
            used += part.count
        }
        guard !parts.isEmpty else { return ("", 0) }
        let head = "# Notes from \(parts.count) of my meetings, newest first\n\n"
            + "Each meeting's full transcript is transcript.txt in its folder.\n\n"
        return (head + parts.joined(separator: "\n\n---\n\n") + "\n", parts.count)
    }

    public static func openingForMany(_ count: Int, matching query: String) -> String {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty
            ? "Across my last \(count) meetings: "
            : "Across my \(count) meetings that mention \u{201C}\(q)\u{201D}: "
    }

    /// What waits in the box, for the person to finish: which meeting, and
    /// then their question.
    public static func opening(_ record: MeetingRecord) -> String {
        "About my meeting “\(MeetingListing.title(record))” on \(MeetingListing.dateLabel(record.startedAt)): "
    }
}

/// The live transcript as a conversation: one block per turn of speech,
/// the speaker named once over what they said.
///
/// The panel drew one row per recognised segment, each with its speaker in
/// a gutter — so somebody talking for a minute was six rows that each began
/// "YOU", in a column a third of the panel wide. The owner, after two long
/// meetings with it (2026-12-02): "All horrendous."
public enum LiveTranscript {

    public struct Block: Equatable, Sendable, Identifiable {
        public var id: Int
        public var speaker: Speaker
        public var start: Double
        public var text: String
        /// Still being said: not settled, and drawn dimmer.
        public var provisional: Bool
        /// A microphone line in a room or on a phone call that is not yet
        /// known to be the person's: "Someone", not "You".
        public var someone = false
        public init(id: Int, speaker: Speaker, start: Double, text: String, provisional: Bool,
                    someone: Bool = false) {
            self.id = id; self.speaker = speaker; self.start = start; self.text = text
            self.provisional = provisional; self.someone = someone
        }
    }

    /// Consecutive lines by one speaker become one block; a new block
    /// starts when the speaker changes, or after `gap` seconds of nobody
    /// continuing, so a person who comes back to a thought a minute later
    /// starts a new paragraph. The words still arriving (`preview`) join
    /// the last block when they are the same speaker's, as its dim tail.
    ///
    /// `someone` marks a line as said by somebody in the room who is not yet
    /// known to be the person (`LiveOwnerCheck`); such lines never join a
    /// "You" block, nor the other way round.
    public static func blocks(_ settled: [Segment], preview: [Segment] = [], gap: Double = 8,
                              someone: (Segment) -> Bool = { _ in false }) -> [Block] {
        var out: [Block] = []
        var lastEnd = 0.0
        func add(_ seg: Segment, provisional: Bool) {
            let text = seg.text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return }
            let isSomeone = seg.speaker.isYou && someone(seg)
            if let i = out.indices.last, out[i].speaker == seg.speaker, out[i].someone == isSomeone,
               out[i].provisional == provisional, seg.start - lastEnd <= gap {
                out[i].text += " " + text
            } else {
                out.append(Block(id: out.count, speaker: seg.speaker, start: seg.start,
                                 text: text, provisional: provisional, someone: isSomeone))
            }
            lastEnd = seg.end
        }
        for seg in settled { add(seg, provisional: false) }
        for seg in preview { add(seg, provisional: true) }
        return out
    }

    /// "You", "Them" until the voices are told apart, "Speaker 2" after.
    public static func who(_ block: Block) -> String { block.someone ? "Someone" : who(block.speaker) }

    /// Whether a live line is "Someone": in a room or on a phone call, a
    /// microphone line not yet heard as the person's own voice.
    public static func someone(place: MeetingPlace?, owner: LiveOwnerCheck) -> (Segment) -> Bool {
        guard place?.isOneMicrophone == true else { return { _ in false } }
        return { !owner.isOwner($0.start) }
    }

    public static func who(_ speaker: Speaker) -> String {
        switch speaker {
        case .you: return "You"
        case .them(nil): return "Them"
        case .them(let n?): return "Speaker \(n)"
        }
    }

    // MARK: Staying at the newest line

    /// Whether the transcript should keep following the newest words,
    /// given how far its end is from view.
    ///
    /// It followed unconditionally: every new line, and since the words
    /// started arriving live every half second, the view was pulled back to
    /// the bottom — so scrolling up to reread something was undone before
    /// it could be read. "You can't scroll up by transcript."
    ///
    /// Now: within `near` of the end it follows; pulled further than `away`
    /// from it, it stops and stays where the person put it until they come
    /// back down (or press Latest). Between the two it keeps whatever it was
    /// doing, so a new line growing the content does not itself count as
    /// leaving the end.
    public static func follows(distanceFromEnd d: Double, was: Bool,
                               near: Double = 24, away: Double = 90) -> Bool {
        if d <= near { return true }
        if d >= away { return false }
        return was
    }
}
