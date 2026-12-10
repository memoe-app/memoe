import Foundation

/// The sound of one voice in one meeting: the diarizer's own fingerprint of
/// it, averaged over everything that voice said.
///
/// Kept in `meeting.json` because the audio is not kept: a voice is usually
/// named on the meeting's page, minutes or days after the recording was
/// deleted, and this is all that is left to learn it from.
public struct VoicePrint: Equatable, Codable, Sendable {
    public var speaker: Int
    /// The mean over everything the voice said.
    public var vector: [Float]
    /// Its cleanest stretches, each on its own (`VoicePrints.exemplars`).
    /// Absent in a record written before there were any.
    public var exemplars: [[Float]]?
    /// Seconds of speech behind `vector`. Absent in older records.
    public var seconds: Double?
    /// Where each exemplar was said, `[start, end]` in meeting seconds, in
    /// the order of `exemplars`.
    public var exemplarTimes: [[Double]]?
    /// Which exemplars the call's light confirms as the person the voice
    /// was named for (`VoiceBook.confirmed`), in the order of `exemplars`.
    /// The only stretches the book learns a light-named voice from.
    public var lightConfirmed: [Bool]?
    public init(speaker: Int, vector: [Float], exemplars: [[Float]]? = nil, seconds: Double? = nil,
                exemplarTimes: [[Double]]? = nil) {
        self.speaker = speaker; self.vector = vector; self.exemplars = exemplars
        self.seconds = seconds; self.exemplarTimes = exemplarTimes
    }
    /// What to compare with: the clean stretches when there are some.
    public var samples: [[Float]] { (exemplars?.isEmpty == false ? exemplars! : [vector]) }
}

public enum VoicePrints {

    /// One fingerprint per voice, numbered exactly as the transcript numbers
    /// them (`Timeline.speakerLookup` / `roomLookup`): by first appearance,
    /// leaving out the voice recognised as the owner's. Each is the mean of
    /// that voice's segments, weighted by how long each ran, at unit length.
    public static func centroids(_ spans: [SpeakerSpan], owner: String? = nil) -> [VoicePrint] {
        var order: [String: Int] = [:]
        for span in spans.sorted(by: { $0.start < $1.start })
        where span.speakerID != owner && order[span.speakerID] == nil {
            order[span.speakerID] = order.count + 1
        }
        var sums: [Int: [Float]] = [:]
        var seconds: [Int: Double] = [:]
        for span in spans {
            guard let n = order[span.speakerID], let e = span.embedding, !e.isEmpty else { continue }
            seconds[n, default: 0] += max(0, span.end - span.start)
            let w = Float(max(0.1, span.end - span.start))
            var sum = sums[n] ?? [Float](repeating: 0, count: e.count)
            guard sum.count == e.count else { continue }
            for i in e.indices { sum[i] += e[i] * w }
            sums[n] = sum
        }
        return sums.keys.sorted().compactMap { n in
            let id = order.first { $0.value == n }?.key ?? ""
            let clean = cleanStretches(of: id, in: spans)
            return unit(sums[n]!).map {
                VoicePrint(speaker: n, vector: $0, exemplars: clean.map(\.vector), seconds: seconds[n],
                           exemplarTimes: clean.map { [$0.start, $0.end] })
            }
        }
    }

    /// A voice's cleanest stretches: its three longest segments of 1.5 to
    /// 10 seconds that no other voice talks over.
    ///
    /// The mean above is over *everything* — the half-second "yeah", the
    /// stretch where two people spoke at once — and that is what the next
    /// meeting was being compared with. Anarlog keeps the clean stretches
    /// instead and scores against the best of them (`crates/voiceprint`,
    /// MIT); the same person on a laptop microphone and on a headset is
    /// then two samples, not one average that is neither.
    public static func exemplars(of id: String, in spans: [SpeakerSpan], keep: Int = 3) -> [[Float]] {
        cleanStretches(of: id, in: spans, keep: keep).map(\.vector)
    }

    /// The same, with where each was said.
    static func cleanStretches(of id: String, in spans: [SpeakerSpan], keep: Int = 3)
        -> [(vector: [Float], start: Double, end: Double)] {
        let others = spans.filter { $0.speakerID != id }
        return spans.filter { span in
            guard span.speakerID == id, let e = span.embedding, !e.isEmpty else { return false }
            let length = span.end - span.start
            guard length >= 1.5, length <= 10 else { return false }
            return !others.contains { $0.start < span.end && span.start < $0.end }
        }
        .sorted { ($0.end - $0.start) > ($1.end - $1.start) }
        .prefix(keep)
        .compactMap { span in unit(span.embedding!).map { ($0, span.start, span.end) } }
    }

    /// The unit mean of some vectors, or nil.
    public static func mean(_ vs: [[Float]]) -> [Float]? {
        guard let n = vs.first?.count, n > 0 else { return nil }
        var sum = [Float](repeating: 0, count: n)
        for v in vs where v.count == n { for i in v.indices { sum[i] += v[i] } }
        return unit(sum)
    }

    public static func unit(_ v: [Float]) -> [Float]? {
        let norm = v.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        guard norm > 1e-6, norm.isFinite else { return nil }
        return v.map { $0 / norm }
    }

    /// Cosine similarity; 0 for vectors that cannot be compared.
    public static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty, let ua = unit(a), let ub = unit(b) else { return 0 }
        var dot: Float = 0
        for i in ua.indices { dot += ua[i] * ub[i] }
        return dot
    }
}

/// The voices Moe has been told the names of, so the next meeting can use
/// them: Eli named once is Eli from then on.
///
/// Asked for by the owner on 2026-12-02, after two meetings in which a
/// fifth person stayed "Speaker 1" and everyone else was named afresh from
/// what was said. Jamie does this as a product; FluidAudio's diarizer
/// already produces the fingerprint; nothing here is a new model.
///
/// **What goes in** is a voice somebody put a name to: the person, on the
/// meeting's page, or the meeting itself through `TranscriptNaming`'s gate
/// or the one-to-one invite rule. A name that came *out* of this book is
/// never put back in, or one wrong match would teach itself.
///
/// **What comes out** is a name only when the match is plain: similarity at
/// or above `floor`, clear of the runner-up by `margin`, and no two voices
/// of one meeting given the same person. Otherwise the voice keeps its
/// number, which is the outcome this whole module defaults to — a wrong
/// name is worse than "Speaker 2".
///
/// # Hygiene (docs/MEETING-ACCURACY.md, step 8)
///
/// Measured on the owner's own meetings (2026-12-07): the voice model
/// separates clean voices well — the same person's whole-meeting averages
/// 0.77–0.93 apart, different people at most 0.33 — but the book scored
/// the best *single pair* of short samples, which on codec audio mostly
/// adds noise (2 of 11 true matches cleared 0.80 that way, 8 of 11 on the
/// averages), and it learned from voices the diarizer had merged, so three
/// of seven checkable entries were about half someone else. So:
///
///  * **Scoring** is the meeting's whole-voice average against the
///    person's (`centroid`), and a voice with less than `minSeconds` of
///    speech is not scored at all — the ghosts a diarizer leaves.
///  * **Candidates** are the people on the call's roster or invite when
///    either is known, never the whole book: someone not there cannot be
///    matched, however alike they sound.
///  * **Learning** takes a voice the person named, or one the call's light
///    named past `SpeakerLightMatch.learnShare` — and from the light only
///    the clean stretches the light itself confirms (`lightConfirmed`).
///    Each sample keeps where it came from (`Provenance`). An invite's
///    guess and the transcript's no longer teach it.
///  * **Audit** (`audited`): a sample that disagrees with the rest of its
///    entry is moved aside, not deleted, and an entry whose samples do not
///    agree with each other is held out of recognition until they do.
///
/// **The bar has not been measured on real people across real meetings.**
/// The owner's recordings are deleted after their notes, so there was
/// nothing to measure on. What was measured, 2026-12-02, is two synthetic
/// meetings of the same two `say` voices through the real diarizer: the
/// same voice across the two scored 0.91, and a different one **0.70** —
/// with the diarizer itself lumping the two voices together in one of the
/// meetings, so that 0.70 is partly its confusion and not a clean number.
/// It is still enough to say that 0.55, `RoomOwner`'s bar, would have put
/// a wrong name on a voice. So the bar starts high, at 0.80, and the log
/// line `meeting: voices …` prints every score so the first few real
/// meetings can move it. Starting high costs a missed name; starting low
/// costs a wrong one.
///
/// It is a fingerprint of other people's voices, and it stays on this Mac:
/// one file, mode 600, never synced, sent nowhere, with a switch to stop
/// keeping it and a button to forget it.
public struct VoiceBook: Equatable, Codable, Sendable {

    public struct Person: Equatable, Codable, Sendable {
        public var name: String
        /// The running mean, kept for a person learned before exemplars.
        public var vector: [Float]
        /// How many meetings this person has been learned from.
        public var meetings: Int
        public var updated: Date
        /// Clean samples of the voice, newest last, at most `maxExemplars`.
        public var exemplars: [[Float]]?
        /// Where each sample came from, in the order of `exemplars`. Absent
        /// for samples learned before it existed.
        public var provenance: [Provenance]?
        /// Samples the audit found disagreeing with the rest: kept, never
        /// scored against.
        public var quarantined: [[Float]]?
        /// Held out of recognition by the last audit: its samples do not
        /// agree with each other, so it is probably two people.
        public var held: Bool?

        var samples: [[Float]] { (exemplars?.isEmpty == false ? exemplars! : [vector]) }

        /// What a meeting's voice is compared with: the running average of
        /// every meeting it was learned from — unless the audit has moved a
        /// sample aside, which says that average has someone else in it,
        /// and then the average of the samples that are left.
        public var centroid: [Float] {
            if quarantined?.isEmpty == false, let ex = exemplars, !ex.isEmpty,
               let m = VoicePrints.mean(ex) { return m }
            return vector
        }
    }

    /// Where a sample was learned from.
    public struct Provenance: Equatable, Codable, Sendable {
        public enum Source: String, Codable, Sendable {
            /// The person named the voice.
            case named
            /// The call's light named it, and lit only this person while
            /// this stretch was said.
            case light
        }
        public var source: Source
        /// When the meeting it came from started.
        public var meeting: Date
        public init(source: Source, meeting: Date) { self.source = source; self.meeting = meeting }
    }

    public static let maxExemplars = 6

    public var people: [Person] = []

    /// On whole-meeting averages (2026-12-07, the owner's calls): the same
    /// person 0.77 at the lowest, different people 0.33 at the highest, a
    /// voice that is mostly a stranger with a known person inside it 0.65 to
    /// 0.70 against that person. The floor sits above that last band.
    public static let floor: Float = 0.75
    public static let margin: Float = 0.10
    /// A voice with less speech than this is not scored: the short ghosts
    /// a diarizer leaves (an echo, a cough) have a noisy average.
    public static let minSeconds = 20.0
    /// The audit: a sample whose mean likeness to the rest of its entry is
    /// under this is moved aside. Clean entries' samples measured 0.59 to
    /// 0.89 apart at their least alike; a polluted one held a sample at 0.02
    /// to 0.12 against the rest.
    public static let quarantineBelow: Float = 0.40

    public init(people: [Person] = []) { self.people = people }

    // MARK: Recognising

    public struct Match: Equatable, Sendable {
        public var speaker: Int
        public var name: String
        public var score: Float
    }

    /// Names for the voices of one meeting, each person at most once and
    /// each voice at most one person. `taken` are names already in use in
    /// this meeting (the invite or the owner's own), which are left alone.
    /// `onCall` is who the call's roster and the invite say was there; when
    /// it is given, nobody else is a candidate. Nil is "not known".
    public func recognise(_ prints: [VoicePrint], taken: Set<String> = [], onCall: [String]? = nil) -> [Match] {
        let used = Set(taken.map(MeetingAttendee.fold))
        var candidates: [Match] = []
        let eligible = people.filter { person in
            !used.contains(MeetingAttendee.fold(person.name)) && person.held != true
                && (onCall.map { Self.isOnCall(person.name, $0) } ?? true)
        }
        for print in prints {
            if let seconds = print.seconds, seconds < Self.minSeconds { continue }
            let ranked = eligible
                .map { ($0.name, Self.score(print, $0)) }
                .sorted { $0.1 > $1.1 }
            guard let best = ranked.first, best.1 >= Self.floor else { continue }
            if ranked.count > 1, best.1 - ranked[1].1 < Self.margin { continue }
            candidates.append(Match(speaker: print.speaker, name: best.0, score: best.1))
        }
        // Two voices that both sound like Eli: neither is called Eli.
        let byName = Dictionary(grouping: candidates) { MeetingAttendee.fold($0.name) }
        return candidates.filter { byName[MeetingAttendee.fold($0.name)]?.count == 1 }
            .sorted { $0.speaker < $1.speaker }
    }

    /// How alike a meeting's voice and a known person are: the voice's
    /// whole-meeting average against the person's (`Person.centroid`).
    static func score(_ print: VoicePrint, _ person: Person) -> Float {
        VoicePrints.similarity(print.vector, person.centroid)
    }

    /// Whether a book name is someone the call says was there: the same
    /// name, or the same first name when only one person on the call has it.
    static func isOnCall(_ name: String, _ onCall: [String]) -> Bool {
        let key = MeetingAttendee.fold(name)
        let folded = onCall.map(MeetingAttendee.fold)
        if folded.contains(key) { return true }
        let first = { (s: String) in s.split(separator: " ").first.map(String.init) ?? s }
        guard !key.contains(" ") else { return false }
        return folded.filter { first($0) == key }.count == 1
    }

    /// Every score, for the log: "Eli 0.71, Justin 0.22".
    public func scores(_ print: VoicePrint) -> String {
        people.filter { $0.held != true }.map { ($0.name, Self.score(print, $0)) }
            .sorted { $0.1 > $1.1 }.prefix(3)
            .map { "\($0.0) " + String(format: "%.2f", $0.1) }.joined(separator: ", ")
    }

    // MARK: Learning

    /// A named voice from one meeting, folded into what is known of that
    /// person: a running mean, so one odd recording does not move it far.
    public mutating func learn(_ name: String, _ vector: [Float], exemplars: [[Float]] = [],
                               source: Provenance.Source = .named, at date: Date = Date()) {
        guard let name = SpeakerNameBook.clean(name), let v = VoicePrints.unit(vector) else { return }
        let key = MeetingAttendee.fold(name)
        defer {
            let fresh = exemplars.compactMap(VoicePrints.unit)
            if !fresh.isEmpty, let i = people.firstIndex(where: { MeetingAttendee.fold($0.name) == key }) {
                let had = people[i].exemplars ?? []
                // Older samples have no record of where they came from.
                let hadFrom = people[i].provenance.flatMap { $0.count == had.count ? $0 : nil }
                    ?? Array(repeating: Provenance(source: .named, meeting: .distantPast), count: had.count)
                let all = had + fresh
                let from = hadFrom + Array(repeating: Provenance(source: source, meeting: date), count: fresh.count)
                people[i].exemplars = Array(all.suffix(Self.maxExemplars))
                people[i].provenance = Array(from.suffix(Self.maxExemplars))
            }
        }
        if let i = people.firstIndex(where: { MeetingAttendee.fold($0.name) == key }),
           people[i].vector.count == v.count {
            let n = Float(min(people[i].meetings, 20))
            var mean = people[i].vector
            for k in mean.indices { mean[k] = (mean[k] * n + v[k]) / (n + 1) }
            people[i].vector = VoicePrints.unit(mean) ?? v
            people[i].meetings += 1
            people[i].updated = date
        } else {
            people.removeAll { MeetingAttendee.fold($0.name) == key }
            people.append(Person(name: name, vector: v, meetings: 1, updated: date))
        }
    }

    public mutating func forget(_ name: String) {
        let key = MeetingAttendee.fold(name)
        people.removeAll { MeetingAttendee.fold($0.name) == key }
    }

    /// Everything a finished or corrected meeting can teach: each voice
    /// that has a name somebody or something other than this book gave it,
    /// and a fingerprint. Returns the names learned.
    ///
    /// Only two kinds of name teach it. The person's own (`.user`), with
    /// every clean sample. And the call's light (`.platform`), when it was
    /// overwhelming and long — a bad run of it must not follow this person
    /// into every later meeting — and then only the samples the light itself
    /// confirms, stretch by stretch (`VoicePrint.lightConfirmed`). The
    /// invite's guess, the transcript's and the book's own never teach it:
    /// those are where the merged voices came in.
    @discardableResult
    public mutating func learn(from record: MeetingRecord) -> [String] {
        guard let prints = record.voiceprints else { return [] }
        var learned: [String] = []
        // In a room or on a phone call the person is recording people who
        // never joined anything: a voice is kept only when they said the
        // person it belongs to agreed (`voicesConsented`).
        let consentOnly = record.place?.isOneMicrophone == true
        for entry in record.speakerNames {
            if consentOnly, !record.voicesConsented.contains(entry.speaker) { continue }
            guard let name = SpeakerNameBook.clean(entry.name),
                  let print = prints.first(where: { $0.speaker == entry.speaker }) else { continue }
            switch entry.source {
            case .user:
                learn(name, print.vector, exemplars: print.exemplars ?? [], source: .named, at: record.startedAt)
            case .platform:
                guard let light = entry.light, light.share >= SpeakerLightMatch.learnShare,
                      light.seconds >= SpeakerLightMatch.learnSeconds else { continue }
                let ex = print.exemplars ?? []
                let ok = print.lightConfirmed ?? []
                let confirmed = ex.indices.filter { $0 < ok.count && ok[$0] }.map { ex[$0] }
                learn(name, print.vector, exemplars: confirmed, source: .light, at: record.startedAt)
            case .calendar, .transcript, .voice:
                continue
            }
            learned.append(name)
        }
        return learned
    }

    // MARK: Hygiene

    /// What the audit found in one entry. Counts only, for the log.
    public struct Finding: Equatable, Sendable {
        public var name: String
        public var samples: Int
        /// Moved aside by this audit.
        public var quarantined: Int
        /// The least alike two of the samples left.
        public var leastAlike: Float?
        public var held: Bool
    }

    /// The book with each entry's disagreeing samples moved aside (never
    /// deleted) and an entry held out of recognition when what is left
    /// still does not agree: fewer than two samples, or two of them under
    /// `quarantineBelow` of each other, or half of them moved aside.
    public func audited() -> (book: VoiceBook, findings: [Finding]) {
        var out = self
        var findings: [Finding] = []
        for i in out.people.indices {
            var p = out.people[i]
            var ex = p.exemplars ?? []
            var from = p.provenance.flatMap { $0.count == ex.count ? $0 : nil }
            let before = ex.count
            var moved: [[Float]] = []
            if ex.count >= 3 {
                let keep = ex.indices.map { k -> Bool in
                    let others = ex.indices.filter { $0 != k }
                    let mean = others.map { VoicePrints.similarity(ex[k], ex[$0]) }.reduce(0, +) / Float(others.count)
                    return mean >= Self.quarantineBelow
                }
                moved = ex.indices.filter { !keep[$0] }.map { ex[$0] }
                from = from.map { f in f.indices.filter { keep[$0] }.map { f[$0] } }
                ex = ex.indices.filter { keep[$0] }.map { ex[$0] }
            }
            var least: Float?
            for a in ex.indices { for b in ex.indices where b > a {
                let s = VoicePrints.similarity(ex[a], ex[b])
                least = min(least ?? s, s)
            } }
            var held = false
            if before >= 2 {
                held = ex.count < 2 || (least ?? 1) < Self.quarantineBelow || moved.count * 2 >= before
            }
            if !moved.isEmpty {
                p.quarantined = (p.quarantined ?? []) + moved
                p.exemplars = ex
                p.provenance = from
            }
            p.held = held ? true : nil
            out.people[i] = p
            findings.append(Finding(name: p.name, samples: before, quarantined: moved.count,
                                    leastAlike: least, held: held))
        }
        return (out, findings)
    }

    // MARK: The file

    public static func load(_ url: URL) -> VoiceBook {
        guard let data = try? Data(contentsOf: url),
              let book = try? JSONDecoder().decode(VoiceBook.self, from: data) else { return VoiceBook() }
        return book
    }

    public func save(_ url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
