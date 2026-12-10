import Foundation

/// People who joined the call late, by the call window's own roster, and the
/// rule that follows: **a voice is not named as someone before they joined.**
/// docs/MEETING-ACCURACY.md, the after-call pass.
///
/// The roster row for each participant carries when the reader first saw
/// them (`SpeakerLightLog.Participant.firstSeen`). On the eight-person Teams
/// call two people joined half an hour in; a diarizer that has already
/// heard someone else's voice can fold a newcomer into it, and a name that
/// came from anything but the light — the invite, the voice book, the
/// transcript — has no way of knowing the person was not there yet.
///
/// What it does, after every name is in:
///
///  * a voice named for a late joiner, by anything but the person at the
///    keyboard, that spoke `minBefore` seconds or more before they joined
///    (less `slack`, for the light's lag and the roster's) is wrong for
///    that stretch;
///  * when most of the voice comes after the join, or the name came from
///    the light itself, the lines from before it are split off into a new,
///    unnamed voice and the name stays on the rest;
///  * when most of it comes before, the name goes and the voice is numbered.
///
/// Never names anyone, never moves a line onto a name: it only takes a name
/// away from words that cannot be that person's.
public enum LateJoiners {

    /// Off only to measure the rule against its absence (`--meeting-test`
    /// with `MOE_LATE_JOINERS=off`).
    nonisolated(unsafe) public static var enabled = true

    /// First seen this long after the roster's first reading: late. Less is
    /// the ordinary trickle of people arriving at the start.
    public static let lateAfter = 60.0
    /// Speech this close before the join is forgiven: the light trails the
    /// audio by up to four seconds, and the roster is read three times a
    /// second but a tile can appear a few seconds after the voice.
    public static let slack = 10.0
    /// Speech before the join that makes the name wrong for it.
    public static let minBefore = 5.0

    public struct Join: Equatable, Sendable {
        public var name: String
        /// Seconds on the meeting's clock.
        public var at: Double
        /// Joined `lateAfter` or more after the roster's first reading.
        public var late: Bool
    }

    /// Everyone the roster saw, by folded name, with when they were first
    /// seen on the meeting's clock and whether that was late. The owner's
    /// own tile is never late; a participant with no first sighting is not
    /// known to be late and is left out.
    public static func joins(_ log: SpeakerLightLog, clockOffset: Double, invited: [String] = []) -> [String: Join] {
        let people = SpeakerLightMatch.people(log, invited: invited)
        var first: [String: (name: String, at: Double, isSelf: Bool)] = [:]
        for p in log.participants {
            guard let person = people[p.pid], !person.anonymous, let seen = p.firstSeen else { continue }
            if let had = first[person.key], had.at <= seen { continue }
            first[person.key] = (person.name, seen, person.isSelf)
        }
        // Late against the roster's own first reading, not the log's first
        // row: a window that could not be read for the first five minutes
        // shows everyone at minute five, and none of them is late.
        guard let start = first.values.map(\.at).min() else { return [:] }
        var out: [String: Join] = [:]
        for (key, f) in first {
            out[key] = Join(name: f.name, at: f.at + clockOffset, late: !f.isSelf && f.at - start >= lateAfter)
        }
        return out
    }

    /// The late join for a name as a voice carries it: the roster's
    /// spelling, or a first name only one person on the roster has.
    static func lateJoin(for name: String, in joins: [String: Join]) -> Join? {
        let key = MeetingAttendee.fold(name)
        if let j = joins[key] { return j.late ? j : nil }
        let first = { (s: String) in s.split(separator: " ").first.map(String.init) ?? s }
        let same = joins.filter { first($0.key) == first(key) }
        guard same.count == 1, let j = same.first?.value, j.late else { return nil }
        return j
    }

    public struct Outcome: Sendable {
        public var segments: [Segment]
        public var names: SpeakerNameBook
        /// A voice whose before-the-join lines went to a new voice.
        public var split: [Int: Int] = [:]
        /// Voices whose name was taken away.
        public var unnamed: [Int] = []
        /// One line for the log, nil when nothing changed.
        public var line: String?
    }

    /// `canSplit` false only takes names away — for a pass that runs after
    /// the notes were written from the lines as they are.
    public static func apply(segments: [Segment], names: SpeakerNameBook, joins: [String: Join],
                             canSplit: Bool = true) -> Outcome {
        var out = Outcome(segments: segments, names: names)
        guard enabled, joins.values.contains(where: \.late) else { return out }
        var next = (Timeline.speakerNumbers(segments).max() ?? 0) + 1
        var parts: [String] = []
        for entry in names.names {
            guard entry.source != .user, let name = names.name(for: entry.speaker),
                  let join = lateJoin(for: name, in: joins) else { continue }
            let cutoff = join.at - slack
            let mine = segments.indices.filter { segments[$0].speaker == .them(entry.speaker) }
            var before = 0.0, all = 0.0
            for i in mine {
                let s = segments[i]
                all += max(0, s.end - s.start)
                if s.start < cutoff { before += max(0, min(s.end, cutoff) - s.start) }
            }
            guard before >= minBefore else { continue }
            if canSplit, entry.source == .platform || all - before >= before {
                let piece = next
                next += 1
                for i in mine where (segments[i].start + segments[i].end) / 2 < cutoff {
                    out.segments[i].speaker = .them(piece)
                }
                out.split[entry.speaker] = piece
                parts.append("speaker \(entry.speaker)'s \(Int(before.rounded())) s before \(name) joined split into \(piece)")
            } else {
                var e = entry
                e.name = nil
                e.confidence = .unsure
                e.light = nil
                e.candidates.removeAll { MeetingAttendee.fold($0) == MeetingAttendee.fold(name) }
                out.names.names.removeAll { $0.speaker == entry.speaker }
                out.names.names.append(e)
                out.names.names.sort { $0.speaker < $1.speaker }
                out.unnamed.append(entry.speaker)
                parts.append("speaker \(entry.speaker) not \(name): \(Int(before.rounded())) s before they joined")
            }
        }
        if !parts.isEmpty { out.line = "late joiners: " + parts.joined(separator: "; ") }
        return out
    }
}
