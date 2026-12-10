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
    /// of them, then the owner's own name, then the title's own words, then
    /// the names the owner gave voices — only those the invite backs up.
    ///
    /// An invitee with no display name is named from their address the way
    /// speaker naming already does it (`MeetingAttendee.displayName`:
    /// `dan.levy@…` → "Dan Levy", and never a role address like `hello@`).
    /// On 2026-12-07 a stand-up whose invite was nothing but addresses gave
    /// the recogniser and the cleanup one usable term, a word from the
    /// title, while the same addresses gave speaker naming four first names.
    ///
    /// The owner is in every meeting they record, and their name is said in
    /// most of them; with it missing, the stand-up's "surely" stood where
    /// their name was spoken five times.
    ///
    /// A remembered voice joins only when this invite names it too. The book
    /// holds everyone the owner ever named, and a name boosted into a call
    /// that person is not in becomes a word: on 2026-12-07 one such name
    /// replaced "closing", "scoping", "columns" and "cousins" — six times in
    /// one call, against none heard by another notetaker. A voice matched
    /// in this meeting, or a name read off the call's own roster, is the
    /// other corroboration, and arrives with those (docs/MEETING-ACCURACY.md).
    public static func terms(attendees: [MeetingAttendee], eventTitle: String?,
                             known: [String] = [], owner: String? = nil,
                             limit: Int = 60) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard t.count >= 3, t.rangeOfCharacter(from: .letters) != nil,
                  !t.contains("@"), seen.insert(t.lowercased()).inserted else { return }
            out.append(t)
        }
        func parts(_ name: String) -> [String] {
            name.split(separator: " ").map(String.init).filter { $0.count >= 3 }
        }
        let names = attendees.compactMap(\.displayName)
        for name in names { add(name) }
        for name in names { for part in parts(name) { add(part) } }
        if let owner = owner.flatMap(SpeakerNameBook.clean) {
            add(owner)
            for part in parts(owner) { add(part) }
        }
        for word in (eventTitle ?? "").split(whereSeparator: { $0.isWhitespace || "/|:·,()[]".contains($0) }) {
            let w = String(word)
            // Capitalised words only: in a title those are the names —
            // the company, the product, the project.
            guard let first = w.first, first.isUppercase, !generic.contains(w.lowercased()) else { continue }
            add(w)
        }
        // Every part of a remembered name must be on the invite (or be the
        // owner's): "Brisa" with "Brisa Tolm" invited, yes; a name nobody
        // invited, no.
        let invited = Set((names + [owner].compactMap { $0 }).flatMap(parts).map { $0.lowercased() })
        for name in known {
            let p = parts(name).map { $0.lowercased() }
            guard !p.isEmpty, p.allSatisfy(invited.contains) else { continue }
            add(name)
        }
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
