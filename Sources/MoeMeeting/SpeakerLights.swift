import Foundation

// Names from the call window itself: the meeting app's own "who is
// speaking" light, matched against the voices diarization separated.
//
// Every product that names people reliably on a call — Wispr Flow, Granola —
// reads the participant tiles and the speaking marker through the macOS
// Accessibility API and lines that timeline up with the audio afterwards.
// The reader that writes the timeline lives in the app
// (`Sources/Moe/Meeting/CallSpeakerReader.swift`); this file is the pure
// half: the log's shape, and the match.
//
// It was written against two real light timelines (Wispr's logs of the
// 2026-12-07 Meet and Teams calls, scrubbed into
// `Tests/fixtures/speaker-lights/`) and Memoe's own transcript of the same
// calls, not against invented numbers. What those showed, and what the
// rules below answer:
//
//   * The light trails the audio, and part of the gap is the clock join.
//     Measured −2.0 s in both meetings, with a sharp single peak, so the
//     lag is **found per meeting** (searched ±4 s), never hard-coded.
//   * Teams lights two or three tiles at once about a third of the time,
//     because its ring follows audio level and a cough lights it. Each lit
//     person gets a fraction of the time, and a crowd of three or more
//     counts half again.
//   * A failed read is **unknown, not nobody**. Unknown time is evidence of
//     nothing; it neither names nor un-names a voice.
//   * Teams appends badges to the accessible name ("Unverified",
//     "External unfamiliar"), rejoins mint new ids, and the self tile can
//     carry a control-sharing label instead of a name. Badges come off,
//     same names merge, labels that are not people are dropped.
//   * One person can own several voices (diarization splits people), and a
//     voice with no clear majority is *mixed*: it is reported, with the
//     moments the light changed hands inside it, and it is not named.
//   * **You are the microphone.** The owner's own tile is found from the
//     roster's self flag, or else from which tile lights while the mic
//     stream speaks, and is then never a candidate for a voice on the
//     system stream: a system voice that lights the owner's tile is the
//     owner's own voice coming back through the call.

// MARK: - The log

/// One meeting's `speaker-lights.ndjson`: what the call window said about
/// who was in the call and who was lit, as change-only rows.
///
/// The shape is Wispr Flow's `speakers.observations.ndjson`, on purpose, so
/// either file reads here:
///
///     {"meta":{"v":1,"platform":"google_meet","startedAtEpochMs":…,"markerClasses":["kssMZb"]}}
///     {"participant":{"pid":"p1","name":"…","self":false,"firstSeenMs":2809}}
///     {"obs":{"tMs":2809,"source":"meet_tab","speaking":["p1"],"muted":[]}}
///     {"obs":{"tMs":9120,"source":"meet_tab","reason":"source_missing","speaking":null}}
///     {"end":{"tMs":1745000}}
///
/// `tMs` is milliseconds from `startedAtEpochMs`. An `obs` with a `reason`
/// is unknown. One with no `speaking` key at all is a mute-only update and
/// the lit tiles carry forward. `speaking: []` is a real "nobody".
public struct SpeakerLightLog: Equatable, Sendable {

    public static let fileName = "speaker-lights.ndjson"

    public struct Meta: Equatable, Sendable {
        public var platform: String?
        public var client: String?
        public var markerClasses: [String]
        /// Wall-clock milliseconds of `tMs == 0`.
        public var startedAtEpochMs: Double?
        /// Seconds between re-writes of an unchanged state, when the writer
        /// promises them (Memoe's reader does; Wispr's log is change-only
        /// and promises nothing). With a heartbeat, a reading that outlives
        /// it is stale; without one, a reading holds until the next row.
        public var heartbeat: Double?

        public init(platform: String? = nil, client: String? = nil, markerClasses: [String] = [],
                    startedAtEpochMs: Double? = nil, heartbeat: Double? = nil) {
            self.platform = platform; self.client = client
            self.markerClasses = markerClasses; self.startedAtEpochMs = startedAtEpochMs
            self.heartbeat = heartbeat
        }
    }

    public struct Participant: Equatable, Sendable {
        public var pid: String
        public var name: String
        public var isSelf: Bool
        /// Seconds on the log's clock.
        public var firstSeen: Double?
        public var lastSeen: Double?

        public init(pid: String, name: String, isSelf: Bool = false, firstSeen: Double? = nil, lastSeen: Double? = nil) {
            self.pid = pid; self.name = name; self.isSelf = isSelf
            self.firstSeen = firstSeen; self.lastSeen = lastSeen
        }
    }

    public struct Observation: Equatable, Sendable {
        /// Seconds on the log's clock.
        public var t: Double
        /// Who was lit. Nil is unknown — a failed read, a missing window —
        /// never "nobody", which is `[]`.
        public var speaking: [String]?
        public var muted: [String]?
        public var reason: String?
        public var source: String?
        /// A mute-only update: whoever was lit is still lit.
        public var carriesForward: Bool

        public init(t: Double, speaking: [String]?, muted: [String]? = nil, reason: String? = nil,
                    source: String? = nil, carriesForward: Bool = false) {
            self.t = t; self.speaking = speaking; self.muted = muted
            self.reason = reason; self.source = source; self.carriesForward = carriesForward
        }
    }

    public var meta: Meta
    public var participants: [Participant]
    public var observations: [Observation]
    /// Where the log stops being evidence: the reader's `end` row, else
    /// nil and the last reading goes stale on its own.
    public var end: Double?

    public init(meta: Meta = Meta(), participants: [Participant] = [], observations: [Observation] = [],
                end: Double? = nil) {
        self.meta = meta; self.participants = participants
        self.observations = observations.sorted { $0.t < $1.t }; self.end = end
    }

    /// The log, or nil when the text holds no observation at all. A line
    /// that does not parse is skipped — the reader appends while the app
    /// runs, and a crash can leave half a line at the end.
    public static func parse(_ text: String) -> SpeakerLightLog? {
        var log = SpeakerLightLog()
        var byPid: [String: Int] = [:]
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = raw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let m = obj["meta"] as? [String: Any] {
                log.meta.platform = m["platform"] as? String
                log.meta.client = m["client"] as? String
                log.meta.markerClasses = (m["markerClasses"] as? [String]) ?? []
                log.meta.startedAtEpochMs = (m["startedAtEpochMs"] as? NSNumber)?.doubleValue
                log.meta.heartbeat = (m["heartbeatMs"] as? NSNumber).map { $0.doubleValue / 1000 }
            }
            if let p = obj["participant"] as? [String: Any], let pid = p["pid"] as? String {
                let name = (p["name"] as? String) ?? ""
                let first = (p["firstSeenMs"] as? NSNumber).map { $0.doubleValue / 1000 }
                let last = (p["lastSeenMs"] as? NSNumber).map { $0.doubleValue / 1000 }
                let isSelf = (p["self"] as? Bool) ?? false
                if let i = byPid[pid] {
                    // The reader re-emits a participant when something about
                    // them changed; the newest row wins, the first sighting
                    // stays the first.
                    if !name.isEmpty { log.participants[i].name = name }
                    log.participants[i].isSelf = log.participants[i].isSelf || isSelf
                    if log.participants[i].firstSeen == nil { log.participants[i].firstSeen = first }
                    if let last { log.participants[i].lastSeen = last }
                } else {
                    byPid[pid] = log.participants.count
                    log.participants.append(Participant(pid: pid, name: name, isSelf: isSelf,
                                                        firstSeen: first, lastSeen: last))
                }
            }
            if let o = obj["obs"] as? [String: Any], let t = (o["tMs"] as? NSNumber)?.doubleValue {
                let reason = o["reason"] as? String
                let hasKey = o.keys.contains("speaking")
                let speaking = o["speaking"] as? [String]
                log.observations.append(Observation(
                    t: t / 1000,
                    speaking: reason == nil ? speaking : nil,
                    muted: o["muted"] as? [String],
                    reason: reason ?? ((hasKey && speaking == nil) ? "unreadable" : nil),
                    source: o["source"] as? String,
                    carriesForward: reason == nil && !hasKey))
            }
            // Wispr writes `rec: paused` when its own recording stops; from
            // there the window was not being read.
            if let r = obj["rec"] as? [String: Any], let t = (r["tMs"] as? NSNumber)?.doubleValue,
               (r["state"] as? String) == "paused" {
                log.observations.append(Observation(t: t / 1000, speaking: nil, reason: "paused"))
            }
            if let e = obj["end"] as? [String: Any], let t = (e["tMs"] as? NSNumber)?.doubleValue {
                log.end = t / 1000
            }
        }
        guard !log.observations.isEmpty else { return nil }
        log.observations.sort { $0.t < $1.t }
        return log
    }

    /// The meeting's lights file, or nil when there is none — the ordinary
    /// case for every call the reader could not read, and for every
    /// meeting recorded before it existed.
    public static func load(folder: URL) -> SpeakerLightLog? {
        let url = folder.appendingPathComponent(fileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return parse(text)
    }

    /// Seconds to add to a log time to land on the meeting's clock. Zero
    /// when the log does not say when it started — the lag search then
    /// absorbs whatever is left, within its window.
    public func clockOffset(meetingStartedAt: Date) -> Double {
        guard let ms = meta.startedAtEpochMs else { return 0 }
        return ms / 1000 - meetingStartedAt.timeIntervalSince1970
    }
}

// MARK: - Names off a tile

public enum SpeakerLightNames {

    /// Badge words a meeting app appends to a tile's accessible name. Teams
    /// writes "Sam Rivers Unverified" for the same person who rejoined with
    /// a badge; Zoom writes "(Host, me)".
    static let trailingBadges: [String] = [
        "external unfamiliar", "unverified", "external", "unfamiliar", "organizer", "organiser",
        "presenter", "attendee", "guest", "muted", "unmuted", "camera off", "video off",
    ]
    static let parenthesisedBadges: Set<String> = [
        "you", "me", "host", "co-host", "cohost", "guest", "external", "unverified", "organizer",
        "organiser", "presenter", "attendee", "muted", "pinned",
    ]

    /// Labels that sit where a name sits and are not a person: a
    /// control-sharing state Teams gave the self tile, a shared screen, a
    /// notetaker bot.
    static let notPeople: [String] = [
        "has control of", "is presenting", "presentation", "presenting", "screen share",
        "sharing screen", "notetaker", "note taker", "fireflies", "otter.ai", "otterpilot", "read.ai",
        "fathom", "tl;dv", "tldv", "recorder", "meeting assistant", "you are speaking", "is speaking",
        "your camera is off", "waiting room", "lobby",
    ]

    /// A label that is badges and nothing else: "Unverified", "(Guest)",
    /// "External, Organizer".
    public static func isBadgeOnly(_ raw: String) -> Bool {
        let bare = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " ()"))
        let parts = bare.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "(" || $0 == ")" }).map(String.init)
        guard !parts.isEmpty else { return false }
        return trailingBadges.contains(bare)
            || parts.allSatisfy({ parenthesisedBadges.contains($0) || trailingBadges.contains($0) })
    }

    /// A display name with badges off, and whether a badge said it is you —
    /// or nil when the label is not a person.
    public static func normalise(_ raw: String) -> (name: String, isSelf: Bool)? {
        var s = raw.precomposedStringWithCanonicalMapping
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let lower = s.lowercased()
        if notPeople.contains(where: { lower.contains($0) }) { return nil }
        if lower.split(separator: " ").contains("bot") || lower.hasSuffix("(bot)") { return nil }
        var isSelf = false
        var changed = true
        while changed {
            changed = false
            // "(Host, me)", "(You)", "(Guest)"
            if s.hasSuffix(")"), let open = s.lastIndex(of: "(") {
                let inner = s[s.index(after: open)..<s.index(before: s.endIndex)].lowercased()
                let words = inner.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
                if !words.isEmpty, words.allSatisfy({ parenthesisedBadges.contains($0) }) {
                    if words.contains("you") || words.contains("me") { isSelf = true }
                    s = String(s[..<open]).trimmingCharacters(in: .whitespaces)
                    changed = true
                    continue
                }
            }
            // "Name, Muted" — a status after a comma.
            if let comma = s.lastIndex(of: ",") {
                let tail = s[s.index(after: comma)...].trimmingCharacters(in: .whitespaces).lowercased()
                if trailingBadges.contains(tail) || tail == "you" || tail == "me" {
                    if tail == "you" || tail == "me" { isSelf = true }
                    s = String(s[..<comma]).trimmingCharacters(in: .whitespaces)
                    changed = true
                    continue
                }
            }
            let l = s.lowercased()
            for badge in trailingBadges where l.hasSuffix(" " + badge) {
                s = String(s.dropLast(badge.count + 1)).trimmingCharacters(in: .whitespaces)
                changed = true
                break
            }
        }
        // A badge on its own is not a person. Teams sets "Unverified" (and
        // "External", "Guest", "Organizer") as its own text beside a
        // guest's name; when that name is not name-shaped — an address, a
        // lower-case handle — the badge was all the tile said, and on
        // 2026-12-08 "Unverified" was named as a speaker for 15 minutes.
        // Only a whole label made of badges goes: "Sam Unverified" still
        // reads as Sam above.
        if isBadgeOnly(s) { return nil }
        guard s.contains(where: \.isLetter), let clean = SpeakerNameBook.clean(s) else { return nil }
        return (clean, isSelf)
    }
}

// MARK: - The match

public enum SpeakerLightMatch {

    // Every number the decision turns on, named. The three that decide a
    // name are 01-call-window-speakers.md §5.9's, checked against the two
    // real meetings in the fixtures.

    /// A voice is named only with this much lit time behind it.
    public static let minEvidenceSeconds = 20.0
    /// …the winner holds at least this share of it…
    public static let minShare = 0.70
    /// …and leads the runner-up by at least this much.
    public static let minLead = 0.25
    /// Below this much lit time a voice gets candidates, not even those.
    public static let minCandidateSeconds = 8.0
    /// The lag between the light and the audio is searched this far either
    /// way, in these steps.
    public static let lagWindow = 4.0
    public static let lagStep = 0.25
    /// The last reading of a log says nothing past this, and with a
    /// declared heartbeat neither does any reading older than one and a
    /// half heartbeats: Memoe's reader re-writes the state every ten
    /// seconds even when nothing changed, so a reader that died cannot
    /// pass for a steady light. Wispr's change-only log has gaps of a
    /// minute inside one person's monologue (p95 27 s on the Meet call),
    /// so a fixed cap would throw most of a meeting away.
    public static let staleAfter = 15.0
    public static let heartbeatsBeforeStale = 1.5
    /// Three or more lit at once is Teams's audio-level ring catching
    /// noise: each of them counts this much less again.
    public static let crowdDiscount = 0.5
    /// Lit while muted: probably the ring catching a keyboard.
    public static let mutedDiscount = 0.2
    /// The owner's tile from the microphone: the tile lit for this share of
    /// the mic stream's lit time, with at least this much of it.
    public static let ownerShare = 0.6
    public static let ownerMinSeconds = 10.0
    /// A voice with enough light and no clear majority is *mixed* when at
    /// least two people each hold this share and this many seconds of its
    /// lit time — two real people, not one person and a cough.
    public static let mixedShare = 0.10
    public static let mixedSeconds = 15.0
    /// A line counts as one person's when they hold this share of its lit
    /// time — what places a split point inside a mixed voice.
    public static let lineShare = 0.7
    /// The voice book may learn a voice from the light only past these: a
    /// bad run of the light must not teach a voice to every later meeting.
    public static let learnShare = 0.85
    public static let learnSeconds = 60.0

    public struct Share: Equatable, Sendable {
        public var name: String
        public var seconds: Double
        public var share: Double
        /// A tile that lit with no name on it (`Person.anonymous`): it
        /// holds its share of the light and is never anybody's name.
        public var anonymous: Bool = false
    }

    /// Where the light changed hands inside a mixed voice.
    public struct SplitPoint: Equatable, Sendable {
        public var at: Double
        public var from: String
        public var to: String
    }

    public enum Verdict: Equatable, Sendable {
        /// Clear: this voice is this person.
        case named(String)
        /// The voice lights the owner's own tile: the owner, heard back
        /// through the call. Never named — the owner is the microphone.
        case owner
        /// Two or more people share this voice. Not named.
        case mixed([SplitPoint])
        /// Some light, not enough or not clear enough.
        case unsure
        /// The light never covered this voice.
        case none
    }

    public struct Voice: Equatable, Sendable {
        public var speaker: Int
        /// Seconds this voice spoke while the window was readable.
        public var readable: Double
        /// Weighted seconds of light on this voice.
        public var lit: Double
        /// Who was lit while it spoke, most first.
        public var shares: [Share]
        public var verdict: Verdict

        public var name: String? { if case .named(let n) = verdict { return n } else { return nil } }
        public var top: Share? { shares.first }
    }

    public struct Result: Equatable, Sendable {
        /// Seconds the light trails (negative) or leads the audio, as found.
        public var lag: Double
        /// False when the search found no peak inside its window and the
        /// lag is the zero it fell back to.
        public var lagFound: Bool
        /// Share of the winning person over all lit time, at that lag.
        public var purity: Double
        /// The owner's tile, and how it was known.
        public var owner: String?
        public var ownerFrom: String?
        public var voices: [Voice]
        /// Share of the meeting the window was readable.
        public var readableShare: Double
        public var platform: String?

        public func voice(_ speaker: Int) -> Voice? { voices.first { $0.speaker == speaker } }

        /// One line for the log, in the shape the voice book's line takes.
        public var line: String {
            let who = voices.map { v -> String in
                let top = v.shares.prefix(2).map { "\($0.name) \(Int(($0.share * 100).rounded()))%" }
                    .joined(separator: ", ")
                let verdict: String
                switch v.verdict {
                case .named(let n): verdict = "→ \(n)"
                case .owner: verdict = "→ owner's own voice"
                case .mixed(let s): verdict = "mixed (\(s.count) change\(s.count == 1 ? "" : "s"))"
                case .unsure: verdict = "unsure"
                case .none: verdict = "no light"
                }
                return "speaker \(v.speaker) [\(Int(v.lit.rounded())) s lit\(top.isEmpty ? "" : ": " + top)] \(verdict)"
            }
            return String(format: "lights%@: readable %d%%, lag %+.2f s%@, purity %.2f, owner %@; ",
                          platform.map { " (\($0))" } ?? "", Int((readableShare * 100).rounded()), lag,
                          lagFound ? "" : " (no peak)", purity, owner.map { "\($0) by \(ownerFrom ?? "?")" } ?? "unknown")
                + who.joined(separator: "; ")
        }
    }

    // MARK: People

    struct Person {
        var key: String
        var name: String
        var isSelf: Bool
        /// A tile that lit and carried only a badge — a guest whose own name
        /// was not name-shaped, a room joined as a guest. Someone was
        /// there and talking, so the light it holds stays theirs; nobody
        /// is named from it, and its key is no person's.
        var anonymous = false
    }

    /// The key of a nameless tile: no folded name can equal it.
    static func anonymousKey(_ pid: String) -> String { "\u{0}tile:" + pid }
    static let anonymousName = "a tile with no name"

    /// pid → person, with badges off, duplicates merged and non-people
    /// gone. A first name alone takes the invite's full spelling when
    /// exactly one invitee has that first name.
    ///
    /// **Only someone the call shows as a person.** The reader finds a
    /// "tile" as any name-shaped text alone in its part of the window, and
    /// a call window is more than its grid: on 2026-12-08 the Teams tab's
    /// app rail and, once the chat was opened, its whole sidebar came in —
    /// 66 "participants" in a call of eleven, among them Favorites,
    /// Copilot, OneDrive, Rejoin, the meeting's title and a dozen chat
    /// contacts, with "Favorites" taken for the owner. What told them
    /// apart was not their words but what the call did with them: every
    /// real speaker's tile lit at least once, and none of the 55 others
    /// ever did. So a participant counts when its tile has lit, or when
    /// the invite names them (someone who never spoke is still in the
    /// meeting). In a log that never saw a light at all — no marker
    /// readable — that evidence does not exist, and the roster is taken
    /// as read, as before.
    static func people(_ log: SpeakerLightLog, invited: [String]) -> [String: Person] {
        var out: [String: Person] = [:]
        var byKey: [String: Person] = [:]
        let lit = Set(log.observations.flatMap { $0.speaking ?? [] })
        let invitedKeys = Set(invited.map(MeetingAttendee.fold))
        // The owner's own tile need not light — on mute, or on a Teams log
        // that never lights the self tile. One tile marked as self is
        // taken on that mark; several, and only one that lit is (the
        // 2026-12-08 call marked both the owner and "Favorites").
        let selfNames = Set(log.participants.filter(\.isSelf).compactMap {
            SpeakerLightNames.normalise($0.name).map { MeetingAttendee.fold($0.name) }
        })
        let litSelf = log.participants.contains { $0.isSelf && lit.contains($0.pid) }
        let soleSelf = !litSelf && selfNames.count == 1
        for p in log.participants {
            guard let (raw, badgeSelf) = SpeakerLightNames.normalise(p.name) else {
                if lit.contains(p.pid), SpeakerLightNames.isBadgeOnly(p.name) {
                    let key = anonymousKey(p.pid)
                    out[p.pid] = Person(key: key, name: anonymousName, isSelf: false, anonymous: true)
                }
                continue
            }
            var name = raw
            var onInvite = invitedKeys.contains(MeetingAttendee.fold(name))
            if !name.contains(" ") {
                let first = MeetingAttendee.fold(name)
                let same = invited.filter {
                    MeetingAttendee.fold($0).split(separator: " ").first.map(String.init) == first
                }
                if same.count == 1 { name = same[0]; onInvite = true }
            }
            let markedSelf = soleSelf && (p.isSelf || badgeSelf)
            if !lit.isEmpty, !lit.contains(p.pid), !onInvite, !markedSelf { continue }
            let key = MeetingAttendee.fold(name)
            var person = byKey[key] ?? Person(key: key, name: name, isSelf: false)
            person.isSelf = person.isSelf || p.isSelf || badgeSelf
            byKey[key] = person
            out[p.pid] = person
        }
        // The merged self flag back onto every pid of that person.
        for (pid, person) in out where !person.anonymous { out[pid] = byKey[person.key] }
        return out
    }

    // MARK: The light as intervals

    struct Span {
        var start: Double
        var end: Double
        /// nil: unknown. Otherwise person key → weight.
        var lit: [String: Double]?
    }

    /// The log as back-to-back spans on the meeting's clock.
    static func spans(_ log: SpeakerLightLog, people: [String: Person], offset: Double) -> [Span] {
        var out: [Span] = []
        var current: [String]? = nil
        let obs = log.observations
        let hold = log.meta.heartbeat.map { $0 * heartbeatsBeforeStale } ?? .infinity
        for (i, o) in obs.enumerated() {
            if o.carriesForward {
                // Mute changes only: the lit set carries.
            } else {
                current = o.speaking
            }
            let isLast = i + 1 == obs.count
            let next = isLast ? (log.end ?? o.t + staleAfter) : obs[i + 1].t
            let end = min(next, o.t + (isLast && log.end == nil ? staleAfter : hold))
            guard end > o.t else { continue }
            var lit: [String: Double]?
            if let speaking = current {
                let muted = Set(o.muted ?? [])
                var keys: [String: Bool] = [:]       // person → muted
                for pid in speaking {
                    guard let p = people[pid] else { continue }
                    keys[p.key] = (keys[p.key] ?? true) && muted.contains(pid)
                }
                let n = Double(keys.count)
                var weights: [String: Double] = [:]
                for (key, isMuted) in keys {
                    var w = 1 / n
                    if keys.count >= 3 { w *= crowdDiscount }
                    if isMuted { w *= mutedDiscount }
                    weights[key] = w
                }
                lit = weights
            }
            out.append(Span(start: o.t + offset, end: end + offset, lit: lit))
        }
        return out
    }

    struct Tally {
        var readable: [Int: Double] = [:]
        var lit: [Int: [String: Double]] = [:]
    }

    /// Who was lit while each voice spoke, with the light moved by `lag`.
    /// Voice 0 is the microphone.
    static func tally(_ voices: [(speaker: Int, start: Double, end: Double)], _ spans: [Span], lag: Double) -> Tally {
        var t = Tally()
        // Back to back and in order, so their ends are sorted too.
        let ends = spans.map(\.end)
        for v in voices where v.end > v.start {
            // First span that could reach this voice.
            var lo = 0, hi = ends.count
            let from = v.start - lag
            while lo < hi { let mid = (lo + hi) / 2; if ends[mid] <= from { lo = mid + 1 } else { hi = mid } }
            var i = lo
            while i < spans.count, spans[i].start + lag < v.end {
                let s = spans[i]
                let ov = min(v.end, s.end + lag) - max(v.start, s.start + lag)
                if ov > 0, let lit = s.lit {
                    t.readable[v.speaker, default: 0] += ov
                    for (key, w) in lit { t.lit[v.speaker, default: [:]][key, default: 0] += ov * w }
                }
                i += 1
            }
        }
        return t
    }

    static func purity(_ t: Tally, excluding: Set<Int>) -> (purity: Double, mass: Double) {
        var top = 0.0, all = 0.0
        for (speaker, lit) in t.lit where !excluding.contains(speaker) {
            top += lit.values.max() ?? 0
            all += lit.values.reduce(0, +)
        }
        return (all > 0 ? top / all : 0, all)
    }

    // MARK: The whole match

    /// Per-voice name evidence from the light.
    ///
    /// `segments` are the meeting's lines on its own clock: `.them(n)` the
    /// diarized voices of the call audio, `.you` the microphone. `youName`
    /// is the name Moe knows the owner by; `invited` the invite's names
    /// (`SpeakerNaming.nameable`), used only to spell a first name in full.
    public static func match(log: SpeakerLightLog, clockOffset: Double, segments: [Segment],
                             youName: String? = nil, invited: [String] = []) -> Result {
        let people = people(log, invited: invited)
        let names = Dictionary(people.values.map { ($0.key, $0.name) }, uniquingKeysWith: { a, _ in a })
        let nameless = Set(people.values.filter(\.anonymous).map(\.key))
        let spans = spans(log, people: people, offset: clockOffset)
        var voices: [(speaker: Int, start: Double, end: Double)] = []
        for s in segments {
            switch s.speaker {
            case .you: voices.append((0, s.start, s.end))
            case .them(let n?): voices.append((n, s.start, s.end))
            case .them(nil): continue
            }
        }
        let clusters = Array(Set(voices.map(\.speaker).filter { $0 > 0 })).sorted()

        // The lag: the shift that makes each voice's light most one person.
        var best = (lag: 0.0, purity: -1.0)
        var atZero = 0.0, mass = 0.0
        let steps = Int((lagWindow / lagStep).rounded())
        for k in -steps...steps {
            let lag = Double(k) * lagStep
            let (p, m) = purity(tally(voices, spans, lag: lag), excluding: [0])
            if k == 0 { atZero = p; mass = m }
            // Ties go to the smaller shift.
            if p > best.purity + 1e-9 || (abs(p - best.purity) <= 1e-9 && abs(lag) < abs(best.lag)) {
                best = (lag, p)
            }
        }
        var lag = best.lag
        var lagFound = true
        if abs(best.lag) >= lagWindow - 1e-9 || mass < minEvidenceSeconds {
            // A best shift at the edge of the window is not a peak; with
            // almost no light there is nothing to find one in.
            lag = 0; lagFound = false
        }
        let tally = tally(voices, spans, lag: lag)
        let purityAtLag = lagFound ? best.purity : atZero

        // The owner's tile: the roster says so, or the name Moe knows them
        // by, or the microphone does.
        var owner: String?
        var ownerFrom: String?
        // Sorted, so that which self-marked tile is the owner never rests
        // on a dictionary's order.
        if let p = people.values.filter(\.isSelf).sorted(by: { $0.key < $1.key }).first {
            owner = p.key; ownerFrom = "roster"
        } else if let you = youName.map(MeetingAttendee.fold), !you.isEmpty, names[you] != nil {
            owner = you; ownerFrom = "name"
        } else if let mic = tally.lit[0] {
            let all = mic.values.reduce(0, +)
            if let top = mic.max(by: { $0.value < $1.value }), all > 0, !nameless.contains(top.key),
               top.value >= ownerMinSeconds, top.value / all >= ownerShare {
                owner = top.key; ownerFrom = "microphone"
            }
        }

        var out: [Voice] = []
        for c in clusters {
            let lit = tally.lit[c] ?? [:]
            let all: Double = lit.values.reduce(0, +)
            let ordered: [(key: String, value: Double)] = lit.sorted { a, b in
                a.value != b.value ? a.value > b.value : a.key < b.key
            }
            let keys: [String] = ordered.map { $0.key }
            let shares: [Share] = ordered.map { e in
                Share(name: names[e.key] ?? e.key, seconds: e.value, share: all > 0 ? e.value / all : 0,
                      anonymous: nameless.contains(e.key))
            }
            var verdict: Verdict = all >= minCandidateSeconds ? .unsure : .none
            if let first = shares.first, all >= minEvidenceSeconds {
                let lead = first.share - (shares.dropFirst().first?.share ?? 0)
                if first.anonymous {
                    // Most of this voice lit a tile with no name: someone
                    // was talking, and the light cannot say who.
                    verdict = .unsure
                } else if first.share >= minShare, lead >= minLead {
                    verdict = keys.first == owner ? .owner : .named(first.name)
                } else if first.share < minShare, shares.filter({ $0.share >= mixedShare && $0.seconds >= mixedSeconds }).count >= 2 {
                    verdict = .mixed(splits(of: c, voices: voices, spans: spans, lag: lag, names: names))
                }
            }
            out.append(Voice(speaker: c, readable: tally.readable[c] ?? 0, lit: all, shares: shares, verdict: verdict))
        }

        let talked = voices.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
        let readable = tally.readable.values.reduce(0, +)
        return Result(lag: lag, lagFound: lagFound, purity: purityAtLag,
                      owner: owner.flatMap { names[$0] }, ownerFrom: ownerFrom, voices: out,
                      readableShare: talked > 0 ? min(1, readable / talked) : 0,
                      platform: log.meta.platform)
    }

    /// Inside a mixed voice: each of its lines that one person holds, and
    /// the moments the holder changes.
    static func splits(of speaker: Int, voices: [(speaker: Int, start: Double, end: Double)],
                       spans: [Span], lag: Double, names: [String: String]) -> [SplitPoint] {
        var out: [SplitPoint] = []
        var last: String?
        for v in voices where v.speaker == speaker {
            let t = tally([(speaker, v.start, v.end)], spans, lag: lag)
            let lit = t.lit[speaker] ?? [:]
            let all = lit.values.reduce(0, +)
            guard all > 0, let top = lit.max(by: { $0.value < $1.value }), top.value / all >= lineShare else { continue }
            let name = names[top.key] ?? top.key
            if let last, last != name { out.append(SplitPoint(at: v.start, from: last, to: name)) }
            last = name
        }
        return out
    }
}

// MARK: - Into the book

extension SpeakerNameBook {

    /// The light's verdicts into the book, in their place in the order:
    /// **a person's own answer, then the call window, then the voice book,
    /// then the transcript, then the invite.** Called after the invite's
    /// match and before the voice book and the transcript, which only ever
    /// fill a place that is still empty — so this is the whole of the
    /// precedence.
    ///
    ///   * Never over a name a person gave (`.user`).
    ///   * A clear verdict names the voice `likely`, from `platform`. If
    ///     the same name sat on another voice from a weaker source, it
    ///     comes off there: one name, one voice.
    ///   * One person owning two voices — diarization split them — names
    ///     the one with the most light; the others carry the name as a
    ///     candidate. A book whose names repeat cannot be read back from
    ///     its transcript, which is how a later rename finds its lines.
    ///   * Unsure and mixed voices gain the light's people as candidates,
    ///     most-lit first, and keep whatever name they had.
    ///   * Nothing about the owner: their voice is the microphone.
    public mutating func applyPlatform(_ result: SpeakerLightMatch.Result) {
        // Per person, the voice with the most light.
        var holder: [String: SpeakerLightMatch.Voice] = [:]
        // A voice the user already named is not in the running: they said
        // who it is, so the light's name goes to the next-best voice.
        for v in result.voices where entry(for: v.speaker)?.source != .user {
            guard let n = v.name.flatMap(Self.clean) else { continue }
            let key = MeetingAttendee.fold(n)
            if let h = holder[key], h.lit >= v.lit { continue }
            holder[key] = v
        }
        for v in result.voices {
            var entry = entry(for: v.speaker) ?? SpeakerName(speaker: v.speaker)
            if entry.source == .user { continue }
            // Never the owner: their voice is the microphone.
            let owner = result.owner.map(MeetingAttendee.fold)
            let candidates = v.shares.filter { $0.share >= 0.1 && !$0.anonymous && MeetingAttendee.fold($0.name) != owner }
                .compactMap { Self.clean($0.name) }
            if let n = v.name.flatMap(Self.clean), holder[MeetingAttendee.fold(n)]?.speaker == v.speaker {
                // Off any other voice that had it from something weaker.
                if let other = names.first(where: { $0.speaker != v.speaker && $0.name.map(MeetingAttendee.fold) == MeetingAttendee.fold(n) }) {
                    if other.source == .user { continue }
                    var o = other
                    o.name = nil
                    o.confidence = .unsure
                    o.light = nil
                    names.removeAll { $0.speaker == other.speaker }
                    names.append(o)
                }
                entry.name = n
                entry.confidence = .likely
                entry.source = .platform
                entry.candidates.removeAll { MeetingAttendee.fold($0) == MeetingAttendee.fold(n) }
                entry.candidates.insert(n, at: 0)
                if let top = v.top { entry.light = SpeakerName.Light(share: top.share, seconds: top.seconds) }
            } else {
                // A clear verdict that lost to a longer voice of the same
                // person, an unsure one, a mixed one: candidates only.
                guard entry.name == nil, !candidates.isEmpty else { continue }
                entry.candidates = candidates + entry.candidates.filter { c in
                    !candidates.contains { MeetingAttendee.fold($0) == MeetingAttendee.fold(c) }
                }
            }
            names.removeAll { $0.speaker == v.speaker }
            names.append(entry)
        }
        names.sort { $0.speaker < $1.speaker }
    }
}

// MARK: - Confirming a stretch

extension SpeakerLightMatch {
    /// Whether the light lit `name` and nobody else over `start…end` (on
    /// the meeting's clock, moved by the meeting's `lag`): readable for
    /// nearly all of it, that person lit for most of it, nobody else at
    /// all. What the voice book may learn a light-named voice from
    /// (`VoicePrint.lightConfirmed`): self-labelled, stretch by stretch.
    public static func confirms(log: SpeakerLightLog, clockOffset: Double, lag: Double, name: String,
                                invited: [String] = [], start: Double, end: Double) -> Bool {
        guard end > start else { return false }
        let people = people(log, invited: invited)
        let t = tally([(1, start, end)], spans(log, people: people, offset: clockOffset), lag: lag)
        let length = end - start
        let lit = t.lit[1] ?? [:]
        let key = MeetingAttendee.fold(name)
        guard (t.readable[1] ?? 0) >= length * confirmReadable,
              lit.keys.allSatisfy({ $0 == key }), (lit[key] ?? 0) >= length * confirmLit else { return false }
        return true
    }
    /// Readable for this share of the stretch, the person lit for this.
    public static let confirmReadable = 0.9
    public static let confirmLit = 0.6
}
