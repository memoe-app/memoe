import Foundation

/// The call window's light, used a second time: to split a voice that is two
/// people, and to move a single line the light plainly says someone else
/// spoke. docs/MEETING-ACCURACY.md, the after-call pass.
///
/// `SpeakerLightMatch` names a whole voice or nobody. On the eight-person
/// Teams call two of the diarizer's voices were each two people, and the
/// matcher rightly refused to name either — which left a third of the call
/// unnamed. The light knows more than that, line by line: inside a mixed
/// voice most lines are held by one person, and that is enough to cut the
/// voice into per-person pieces that each get named the ordinary way.
///
/// The rule the matcher lives by holds here too: **never buy coverage with
/// wrong names.** Nothing here names anyone. It only moves lines between
/// voices, and the matcher, run again over the result, decides every name
/// with its own thresholds (twenty seconds of light, a 70 % share, a 0.25
/// lead). A line whose light is unclear stays where it was; a piece too
/// small to be named stays unnamed; the owner's own tile is never a
/// destination, because a system line lit by it is the owner's voice coming
/// back through the call. Two voices are joined only when the matcher named
/// each of them, on its own evidence, as the same person.
public enum SpeakerLightRefine {

    /// Off only to measure the pass against its absence (`--meeting-test`).
    nonisolated(unsafe) public static var enabled = true

    /// A line moves on its own light only with this much of it (weighted
    /// seconds, as the matcher counts them): less is a glance at a tile.
    public static let lineMinLit = 1.5

    public struct Outcome: Sendable {
        public var segments: [Segment]
        /// The match over the refined lines — what names the voices.
        public var result: SpeakerLightMatch.Result
        /// Mixed voices that were split, and the voices their lines went to.
        public var split: [Int: [Int]]
        /// Lines of a named voice moved to another by their own light.
        public var moved: Int
        /// Voices the light named as the same person as a voice with more
        /// light, folded into it.
        public var joined: [Int: Int] = [:]
        /// One line for the log, nil when nothing changed.
        public var line: String?
    }

    public static func refine(log: SpeakerLightLog, clockOffset: Double, segments: [Segment],
                              youName: String? = nil, invited: [String] = [],
                              enabled: Bool = SpeakerLightRefine.enabled) -> Outcome {
        let first = SpeakerLightMatch.match(log: log, clockOffset: clockOffset, segments: segments,
                                            youName: youName, invited: invited)
        guard enabled else { return Outcome(segments: segments, result: first, split: [:], moved: 0, line: nil) }
        let people = SpeakerLightMatch.people(log, invited: invited)
        let spans = SpeakerLightMatch.spans(log, people: people, offset: clockOffset)
        let owner = first.owner.map(MeetingAttendee.fold)
        // A tile with no name holds no line: its lines may be several
        // people in one room, and moving them together would make one
        // voice of them.
        let nameless = Set(people.values.filter(\.anonymous).map(\.key))

        // Who holds each system line, by its own light at the meeting's lag.
        func holder(_ s: Segment) -> (key: String, seconds: Double)? {
            let t = SpeakerLightMatch.tally([(1, s.start, s.end)], spans, lag: first.lag)
            let lit = t.lit[1] ?? [:]
            let all = lit.values.reduce(0, +)
            guard all >= lineMinLit, let top = lit.max(by: { $0.value < $1.value }),
                  top.value / all >= SpeakerLightMatch.lineShare, top.key != owner,
                  !nameless.contains(top.key) else { return nil }
            return (top.key, top.value)
        }
        var held: [Int: (key: String, seconds: Double)] = [:]
        for (i, s) in segments.enumerated() {
            if case .them(_?) = s.speaker, let h = holder(s) { held[i] = h }
        }

        // Where a person's lines go: the voice already named for them (the
        // one with the most light), else one new voice per person.
        var target: [String: Int] = [:]
        for v in first.voices.sorted(by: { $0.lit > $1.lit }) {
            guard let n = v.name else { continue }
            let key = MeetingAttendee.fold(n)
            if target[key] == nil { target[key] = v.speaker }
        }
        var next = (Timeline.speakerNumbers(segments).max() ?? 0) + 1
        func destination(_ key: String) -> Int {
            if let t = target[key] { return t }
            target[key] = next; next += 1
            return target[key]!
        }

        var out = segments
        var split: [Int: [Int]] = [:]
        var moved = 0
        var joined: [Int: Int] = [:]
        for v in first.voices {
            let mine = held.filter { if case .them(let n?) = segments[$0.key].speaker { return n == v.speaker }; return false }
            switch v.verdict {
            case .mixed:
                // Per person, the light they hold on this voice's lines; a
                // piece only for someone holding as much as the matcher asks
                // of a person in a mixed voice. Two pieces or none.
                var seconds: [String: Double] = [:]
                for (_, h) in mine { seconds[h.key, default: 0] += h.seconds }
                let pieces = Set(seconds.filter { $0.value >= SpeakerLightMatch.mixedSeconds }.map(\.key))
                guard pieces.count >= 2 else { continue }
                var to: Set<Int> = []
                for (i, h) in mine where pieces.contains(h.key) {
                    let d = destination(h.key)
                    out[i].speaker = .them(d)
                    to.insert(d)
                }
                split[v.speaker] = to.sorted()
            case .named(let n):
                // The line pass: a line of a named voice that the light
                // plainly gives to someone else goes to that person.
                let key = MeetingAttendee.fold(n)
                for (i, h) in mine where h.key != key {
                    out[i].speaker = .them(destination(h.key))
                    moved += 1
                }
                // One person the diarizer heard as two voices, each of which
                // the matcher names on its own evidence: the rest of this
                // voice joins the one with the most light. Without it only
                // that one keeps the name and this one is left numbered.
                if let t = target[key], t != v.speaker {
                    for (i, s) in segments.enumerated() where out[i].speaker == .them(v.speaker) && s.speaker == .them(v.speaker) {
                        out[i].speaker = .them(t)
                    }
                    joined[v.speaker] = t
                }
            case .owner, .unsure, .none:
                continue
            }
        }
        guard !split.isEmpty || moved > 0 || !joined.isEmpty else {
            return Outcome(segments: segments, result: first, split: [:], moved: 0, line: nil)
        }
        let result = SpeakerLightMatch.match(log: log, clockOffset: clockOffset, segments: out,
                                             youName: youName, invited: invited)
        var parts: [String] = []
        for (from, to) in split.sorted(by: { $0.key < $1.key }) {
            let pieces = to.map { n in "\(n)" + (result.voice(n)?.name.map { " (\($0))" } ?? " (unnamed)") }
            parts.append("speaker \(from) split into " + pieces.joined(separator: ", "))
        }
        for (from, to) in joined.sorted(by: { $0.key < $1.key }) {
            parts.append("speaker \(from) joined speaker \(to)" + (result.voice(to)?.name.map { " (\($0))" } ?? ""))
        }
        if moved > 0 { parts.append("\(moved) line\(moved == 1 ? "" : "s") moved by their own light") }
        return Outcome(segments: out, result: result, split: split, moved: moved, joined: joined,
                       line: "lights refined: " + parts.joined(separator: "; "))
    }
}
