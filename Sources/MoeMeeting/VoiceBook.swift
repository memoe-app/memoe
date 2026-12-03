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
    public init(speaker: Int, vector: [Float], exemplars: [[Float]]? = nil) {
        self.speaker = speaker; self.vector = vector; self.exemplars = exemplars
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
        for span in spans {
            guard let n = order[span.speakerID], let e = span.embedding, !e.isEmpty else { continue }
            let w = Float(max(0.1, span.end - span.start))
            var sum = sums[n] ?? [Float](repeating: 0, count: e.count)
            guard sum.count == e.count else { continue }
            for i in e.indices { sum[i] += e[i] * w }
            sums[n] = sum
        }
        return sums.keys.sorted().compactMap { n in
            let id = order.first { $0.value == n }?.key ?? ""
            return unit(sums[n]!).map { VoicePrint(speaker: n, vector: $0, exemplars: exemplars(of: id, in: spans)) }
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
        let others = spans.filter { $0.speakerID != id }
        return spans.filter { span in
            guard span.speakerID == id, let e = span.embedding, !e.isEmpty else { return false }
            let length = span.end - span.start
            guard length >= 1.5, length <= 10 else { return false }
            return !others.contains { $0.start < span.end && span.start < $0.end }
        }
        .sorted { ($0.end - $0.start) > ($1.end - $1.start) }
        .prefix(keep)
        .compactMap { unit($0.embedding!) }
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

        var samples: [[Float]] { (exemplars?.isEmpty == false ? exemplars! : [vector]) }
    }

    public static let maxExemplars = 6

    public var people: [Person] = []

    public static let floor: Float = 0.80
    public static let margin: Float = 0.10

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
    public func recognise(_ prints: [VoicePrint], taken: Set<String> = []) -> [Match] {
        let used = Set(taken.map(MeetingAttendee.fold))
        var candidates: [Match] = []
        for print in prints {
            let ranked = people
                .filter { !used.contains(MeetingAttendee.fold($0.name)) }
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

    /// How alike a meeting's voice and a known person are: the best of
    /// their clean samples against each other.
    static func score(_ print: VoicePrint, _ person: Person) -> Float {
        var best: Float = 0
        for a in print.samples { for b in person.samples { best = max(best, VoicePrints.similarity(a, b)) } }
        return best
    }

    /// Every score, for the log: "Eli 0.71, Justin 0.22".
    public func scores(_ print: VoicePrint) -> String {
        people.map { ($0.name, Self.score(print, $0)) }
            .sorted { $0.1 > $1.1 }.prefix(3)
            .map { "\($0.0) " + String(format: "%.2f", $0.1) }.joined(separator: ", ")
    }

    // MARK: Learning

    /// A named voice from one meeting, folded into what is known of that
    /// person: a running mean, so one odd recording does not move it far.
    public mutating func learn(_ name: String, _ vector: [Float], exemplars: [[Float]] = [],
                               at date: Date = Date()) {
        guard let name = SpeakerNameBook.clean(name), let v = VoicePrints.unit(vector) else { return }
        let key = MeetingAttendee.fold(name)
        defer {
            if !exemplars.isEmpty, let i = people.firstIndex(where: { MeetingAttendee.fold($0.name) == key }) {
                let all = (people[i].exemplars ?? []) + exemplars.compactMap(VoicePrints.unit)
                people[i].exemplars = Array(all.suffix(Self.maxExemplars))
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
    @discardableResult
    public mutating func learn(from record: MeetingRecord) -> [String] {
        guard let prints = record.voiceprints else { return [] }
        var learned: [String] = []
        for entry in record.speakerNames where entry.source != .voice {
            guard let name = SpeakerNameBook.clean(entry.name),
                  // The invite's one-to-one guess is `.likely`; the page
                  // and the transcript's gate are firmer. All three are a
                  // name with a reason behind it.
                  let print = prints.first(where: { $0.speaker == entry.speaker }) else { continue }
            learn(name, print.vector, exemplars: print.exemplars ?? [], at: record.startedAt)
            learned.append(name)
        }
        return learned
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
