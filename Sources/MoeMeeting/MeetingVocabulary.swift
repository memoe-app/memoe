import Foundation

/// The words a meeting is most likely to need spelled right, before anyone
/// says them: the names on the invite, the meeting's own title, and the
/// people whose voices the owner has named before.
///
/// The recogniser has been boosted with the person's own vocabulary since
/// dictation was built, and meetings with it since they could be — but the
/// one list that is *about this meeting* never reached it. A name the
/// invite spells "Siobhan" came out as whatever the model heard. Anarlog
/// and Meetily both feed the invite into the recogniser for this reason.
public enum MeetingVocabulary {

    /// Words in a title that are about meetings, not the subject of one.
    static let generic: Set<String> = [
        "meeting", "meetings", "call", "calls", "sync", "weekly", "daily", "monthly", "standup",
        "stand-up", "check-in", "catch", "catchup", "catch-up", "chat", "review", "intro", "with",
        "and", "the", "for", "about", "from", "team", "update", "updates", "planning", "notes",
        "zoom", "google", "meet", "teams", "invitation", "updated", "event", "busy", "hold", "tbd",
        "quick", "follow", "follow-up", "kickoff", "kick-off", "session", "discussion", "demo",
    ]

    /// At most `limit` terms, invite names first: full names, then each part
    /// of them, then the title's own words, then names the owner gave voices.
    /// Nothing from an email address — a local part is not how anyone says
    /// a name.
    public static func terms(attendees: [MeetingAttendee], eventTitle: String?,
                             known: [String] = [], limit: Int = 60) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard t.count >= 3, t.rangeOfCharacter(from: .letters) != nil,
                  !t.contains("@"), seen.insert(t.lowercased()).inserted else { return }
            out.append(t)
        }
        let names = attendees.compactMap { $0.name.flatMap(SpeakerNameBook.clean) }
        for name in names { add(name) }
        for name in names { for part in name.split(separator: " ") where part.count >= 3 { add(String(part)) } }
        for word in (eventTitle ?? "").split(whereSeparator: { $0.isWhitespace || "/|:·,()[]".contains($0) }) {
            let w = String(word)
            // Capitalised words only: in a title those are the names —
            // the company, the product, the project.
            guard let first = w.first, first.isUppercase, !generic.contains(w.lowercased()) else { continue }
            add(w)
        }
        for name in known { add(name) }
        return Array(out.prefix(limit))
    }
}

/// The meeting's own terms, handed to the recogniser before the calendar
/// has been read and filled in once it has. Set once, read every half
/// second from the transcriber's task.
public final class MeetingTerms: @unchecked Sendable {
    private let lock = NSLock()
    private var terms: [String]
    public init(_ terms: [String] = []) { self.terms = terms }
    public func set(_ new: [String]) { lock.lock(); terms = new; lock.unlock() }
    public func current() -> [String] { lock.lock(); defer { lock.unlock() }; return terms }
}
