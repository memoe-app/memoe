import Foundation

// The transcript's shape, and every pure step that produces it: tokens →
// utterances, two streams → one timeline, diarization → speaker numbers,
// segments → `[mm:ss] who: text` lines. Nothing here touches audio, models
// or files, so all of it is unit-tested (Tests/MoeMeetingTests).

/// Who said a segment. The mic stream is always `you`; the system stream is
/// `them`, numbered once diarization has run at the end of the meeting.
public enum Speaker: Equatable, Hashable, Codable, Sendable {
    case you
    case them(Int?)

    /// The label written in the transcript: `you`, `them`, `them (speaker 2)`.
    public var label: String {
        switch self {
        case .you: return "you"
        case .them(nil): return "them"
        case .them(let n?): return "them (speaker \(n))"
        }
    }

    public var isYou: Bool { if case .you = self { return true } else { return false } }
}

/// One line of the transcript.
public struct Segment: Equatable, Codable, Sendable {
    public var start: Double
    public var end: Double
    public var speaker: Speaker
    public var text: String

    public init(start: Double, end: Double, speaker: Speaker, text: String) {
        self.start = start
        self.end = end
        self.speaker = speaker
        self.text = text
    }

    /// `[mm:ss] you: text`
    public var line: String { "[\(Timeline.clock(start))] \(speaker.label): \(text)" }

    /// The same with the meeting's names applied: `[mm:ss] Dan: text` for a
    /// voice that has one, and the numbered label for one that does not
    /// (Phase B — see `SpeakerNameBook`).
    public func line(names: SpeakerNameBook) -> String {
        "[\(Timeline.clock(start))] \(names.label(for: speaker)): \(text)"
    }
}

/// A recognised token with its times, relative to the audio it came from.
/// Mirrors FluidAudio's `TokenTiming` without depending on it, so the
/// utterance logic stays pure.
public struct TimedToken: Equatable, Sendable {
    public var token: String
    public var start: Double
    public var end: Double

    public init(_ token: String, _ start: Double, _ end: Double) {
        self.token = token
        self.start = start
        self.end = end
    }
}

/// A stretch of one diarized speaker in the system stream.
public struct SpeakerSpan: Equatable, Sendable {
    public var speakerID: String
    public var start: Double
    public var end: Double
    /// The diarizer's fingerprint of the voice over this stretch, when it
    /// gives one (`VoicePrints`).
    public var embedding: [Float]?

    public init(_ speakerID: String, _ start: Double, _ end: Double, embedding: [Float]? = nil) {
        self.speakerID = speakerID
        self.start = start
        self.end = end
        self.embedding = embedding
    }
}

public enum Timeline {

    /// `mm:ss`, minutes growing past 59 so an hour-long meeting reads
    /// `75:12` rather than wrapping — and total.
    ///
    /// `Int(someDouble)` traps on a NaN, an infinity, or anything past
    /// Int.max, and the durations and bookmark times this is called with
    /// come out of `meeting.json` — an editable file on disk. A record
    /// saying `"durationSeconds": 1e19` crashed the app the moment the
    /// Meetings tab drew its row. A number that cannot be a clock reads as
    /// one that ran off the end of the dial.
    public static let maxClockSeconds: Double = 100 * 60 * 60   // 100:00:00
    public static func clock(_ t: Double) -> String {
        // `t > 0` is false for a NaN as well as for a negative and for
        // -infinity, so this one comparison covers the whole low end.
        guard t > 0 else { return "00:00" }
        let s = Int(Swift.min(t, maxClockSeconds).rounded(.down))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// A recognised stretch as a transcript line: punctuation stranded at
    /// the head goes (the full stop of the sentence before, which the
    /// recogniser emits after the pause that split the line), and so does a
    /// comma or a dash left dangling at the tail. What ends a sentence
    /// stays.
    ///
    /// It used to strip both ends of everything, so every line on disk
    /// ended without its full stop or its question mark: "Is it not auto"
    /// and "It is not auto" were the same line, and once lines are joined
    /// into paragraphs (`paragraphs`) four sentences ran together as one.
    static func tidied(_ text: String) -> String {
        let lead = CharacterSet.whitespaces.union(.punctuationCharacters)
        var t = Substring(text)
        while let f = t.unicodeScalars.first, lead.contains(f) { t = t.dropFirst() }
        let dangling = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;:-\u{2013}\u{2014}"))
        while let l = t.unicodeScalars.last, dangling.contains(l) { t = t.dropLast() }
        return String(t)
    }

    /// Joins SentencePiece tokens into words, splitting into segments on
    /// pauses longer than `gap`. `offset` shifts the token times into the
    /// meeting's clock (the window's start). Sentence-final punctuation
    /// that lands at the head of the next segment is dropped.
    public static func segments(from tokens: [TimedToken], speaker: Speaker,
                                offset: Double = 0, gap: Double = 0.8) -> [Segment] {
        var out: [Segment] = []
        var text = ""
        var start = 0.0, end = 0.0
        func flush() {
            let t = tidied(text)
            if !t.isEmpty { out.append(Segment(start: start + offset, end: end + offset, speaker: speaker, text: t)) }
            text = ""
        }
        for tok in tokens where !isUnknown(tok.token) {
            let opens = tok.token.hasPrefix("▁") || tok.token.first?.isWhitespace == true
            if text.isEmpty {
                start = tok.start
            } else if tok.start - end > gap || (opens && runsLong(text, from: start, to: end)) {
                flush()
                start = tok.start
            }
            var piece = tok.token
            if piece.hasPrefix("▁") { piece = " " + piece.dropFirst() }
            text += piece
            end = max(end, tok.end)
        }
        flush()
        return out
    }

    /// The same, with the speaker looked up per word — the end-of-meeting
    /// pass, once diarization is in: a segment also splits where the
    /// speaker changes, so one long recognised stretch with two people in
    /// it becomes two lines. `speakerAt` gets the word's midpoint in the
    /// meeting clock (offset applied).
    ///
    /// Per word, and then moved to the end of the sentence when one is a
    /// word or two away. It was per *token*, and a token is a piece of a
    /// word: run over a two-voice recording made for the purpose
    /// (2026-12-02) it wrote
    ///
    ///     speaker 2: … I would like to open the support role in Janu
    ///     speaker 1: ary. January works. …
    ///     speaker 2: … tell me what the new number
    ///     speaker 1: is? Yes, I will delete them by Wednesday …
    ///
    /// — the diarizer's boundary is good to about a third of a second,
    /// which is a syllable or a short word either side of where the voice
    /// really changed. People do change mid-sentence, but far more rarely
    /// than a boundary lands one word off, so a change within
    /// `snapWords` of a full stop or a question mark is taken to be at it.
    public static func segments(from tokens: [TimedToken], offset: Double = 0, gap: Double = 0.8,
                                speakerAt: (Double) -> Speaker) -> [Segment] {
        // Words: a token that opens one starts with "▁"; the rest are its
        // remaining pieces and its punctuation.
        struct Word { var text: String; var start: Double; var end: Double; var speaker: Speaker }
        var words: [Word] = []
        for tok in tokens where !isUnknown(tok.token) {
            // Both spellings of "a word starts here": SentencePiece's own
            // mark, and the plain space FluidAudio's tokens arrive with —
            // measured, not assumed: with only the first, a real recording
            // came back as one word sixty seconds long and one speaker.
            let opens = tok.token.hasPrefix("▁") || tok.token.first?.isWhitespace == true
            if opens || words.isEmpty {
                var piece = tok.token
                if piece.hasPrefix("▁") { piece = String(piece.dropFirst()) }
                piece = piece.trimmingCharacters(in: .whitespaces)
                words.append(Word(text: piece, start: tok.start, end: tok.end, speaker: .them(nil)))
            } else {
                words[words.count - 1].text += tok.token
                words[words.count - 1].end = max(words[words.count - 1].end, tok.end)
            }
        }
        for i in words.indices {
            words[i].speaker = speakerAt((words[i].start + words[i].end) / 2 + offset)
        }
        var labelled = words.map { ($0.speaker, $0.text) }
        snapChangesToSentences(&labelled)
        for i in words.indices { words[i].speaker = labelled[i].0 }

        var out: [Segment] = []
        var text = ""
        var start = 0.0, end = 0.0
        var speaker = Speaker.them(nil)
        func flush() {
            let t = tidied(text)
            if !t.isEmpty { out.append(Segment(start: start + offset, end: end + offset, speaker: speaker, text: t)) }
            text = ""
        }
        for word in words {
            if text.isEmpty {
                start = word.start; speaker = word.speaker
            } else if word.speaker != speaker || word.start - end > gap || runsLong(text, from: start, to: end) {
                flush()
                start = word.start; speaker = word.speaker
            }
            text += " " + word.text
            end = max(end, word.end)
        }
        flush()
        return out
    }

    /// A line that has run this long ends at the next full stop, question
    /// mark or exclamation; one that has run `hardLongLine` ends at the
    /// next word whatever it is. The whole-stream pass hears a fluent
    /// speaker with no pause longer than `gap` for minutes at a time, and on
    /// 2026-12-08 wrote a 500-word line stamped with the second it began,
    /// two and a half minutes before its last word. Short enough that the
    /// stamp says where a sentence was said; long enough that a thought is
    /// not chopped mid-sentence (and `paragraphs`, which joins up to 45 s,
    /// does not stitch two of them back together).
    static let longLine: Double = 30
    static let hardLongLine: Double = 60

    /// Whether the line so far should end before the next word.
    static func runsLong(_ text: String, from start: Double, to end: Double) -> Bool {
        let length = end - start
        guard length >= longLine else { return false }
        if length >= hardLongLine { return true }
        guard let last = text.last else { return false }
        return last == "." || last == "?" || last == "!"
    }

    /// The recogniser's placeholder for a piece it has no spelling for
    /// (`<unk>`, and the other angle-bracketed specials a vocabulary
    /// carries). Never a word anyone said: on 2026-12-08 "Q<unk>A" reached
    /// the record and the readable copy both. Dropped before tokens become
    /// words, so the pieces either side join as they would have.
    static func isUnknown(_ token: String) -> Bool {
        var t = Substring(token)
        if t.hasPrefix("▁") { t = t.dropFirst() }
        t = t.drop(while: \.isWhitespace)
        return t.hasPrefix("<") && t.hasSuffix(">") && t.count >= 3
    }

    /// How far a change of speaker may be from the end of a sentence and
    /// still be moved to it.
    static let snapWords = 2

    /// Move each change of speaker to a sentence end within `snapWords`.
    /// `words[i].0` is who the diarizer gave the word to; `.1` its text.
    static func snapChangesToSentences(_ words: inout [(Speaker, String)]) {
        guard words.count > 1 else { return }
        func endsSentence(_ i: Int) -> Bool {
            guard let last = words[i].1.last else { return false }
            return last == "." || last == "?" || last == "!"
        }
        var i = 1
        while i < words.count {
            defer { i += 1 }
            guard words[i].0 != words[i - 1].0 else { continue }
            // Already at one: the word before ends a sentence.
            if endsSentence(i - 1) { continue }
            let before = words[i - 1].0, after = words[i].0
            // The nearest boundary `j` (a change placed before word j),
            // looking no further than the next change either way.
            var best: Int?
            for d in 1...snapWords {
                // Later: words i..<j were given to `after` too early.
                let later = i + d
                if later <= words.count - 1, endsSentence(later - 1),
                   (i..<later).allSatisfy({ words[$0].0 == after }) { best = later; break }
                // Earlier: words j..<i were left with `before` too long.
                let earlier = i - d
                if earlier >= 1, endsSentence(earlier - 1),
                   (earlier..<i).allSatisfy({ words[$0].0 == before }) { best = earlier; break }
            }
            guard let j = best else { continue }
            if j > i { for k in i..<j { words[k].0 = before } }
            else { for k in j..<i { words[k].0 = after } }
            i = max(i, j)
        }
    }

    /// A speaker-at-time function from diarization: the span containing
    /// the instant, else the nearest span by midpoint; numbered 1..N by
    /// first appearance. Empty spans → always `them` unnumbered.
    public static func speakerLookup(_ spans: [SpeakerSpan]) -> (Double) -> Speaker {
        guard !spans.isEmpty else { return { _ in .them(nil) } }
        var order: [String: Int] = [:]
        for span in spans.sorted(by: { $0.start < $1.start }) where order[span.speakerID] == nil {
            order[span.speakerID] = order.count + 1
        }
        return { t in
            let hit = spans.first { $0.start <= t && t <= $0.end }
                ?? spans.min { abs(($0.start + $0.end) / 2 - t) < abs(($1.start + $1.end) / 2 - t) }!
            return .them(order[hit.speakerID])
        }
    }

    /// The same for a room recorded on one microphone, where one of the
    /// voices may be the owner's: `owner` is the diarizer's id for the
    /// voice recognised as theirs, and is `you`; everyone else is numbered
    /// 1..N by first appearance, as on a call.
    public static func roomLookup(_ spans: [SpeakerSpan], owner: String?) -> (Double) -> Speaker {
        guard !spans.isEmpty else { return { _ in .you } }
        var order: [String: Int] = [:]
        for span in spans.sorted(by: { $0.start < $1.start })
        where span.speakerID != owner && order[span.speakerID] == nil {
            order[span.speakerID] = order.count + 1
        }
        return { t in
            let hit = spans.first { $0.start <= t && t <= $0.end }
                ?? spans.min { abs(($0.start + $0.end) / 2 - t) < abs(($1.start + $1.end) / 2 - t) }!
            return hit.speakerID == owner ? .you : .them(order[hit.speakerID])
        }
    }

    /// Both streams as one transcript, by start time. Stable for equal
    /// starts: `you` first, so a reply never lands before what it answered
    /// when both begin on the same second.
    public static func merge(_ a: [Segment], _ b: [Segment]) -> [Segment] {
        (a + b).sorted { l, r in
            if l.start != r.start { return l.start < r.start }
            return l.speaker.isYou && !r.speaker.isYou
        }
    }

    /// Drop `you` lines that are really the far end leaking into the mic.
    ///
    /// Echo cancellation converges when far-end audio *starts*, not when the
    /// recording does, so the first second or two of a call arrives on both
    /// channels. On the first controlled test that put the opening of a
    /// sentence under `you` and the whole sentence under `them`, word for
    /// word — the user had not said anything at all.
    ///
    /// Matching on text rather than on level is what makes this safe: two
    /// people really do both say "yeah", so a short echo of a real word is
    /// indistinguishable and is left alone. A run of `minimumWords` or more
    /// that also appears in an overlapping `them` line is not a coincidence.
    ///
    /// # On loudspeakers the echo is the whole meeting, and it is not word for word
    ///
    /// That rule was written for a second of leak under echo cancellation.
    /// While a call app holds the microphone Moe records it plainly (so the
    /// call keeps working), and then, on loudspeakers, the microphone hears
    /// everything the other side says — and the recogniser, given the same
    /// sentence through a room, hears it a little differently:
    ///
    ///     them: … the standard pack running 59.10. Um so agents on it are 16 …
    ///     you:  … the standard pack running fifty-nine point ten
    ///     you:  Um so eight ends on it are 16 …
    ///
    /// No four words in a row are the same line for line, so the exact rule
    /// kept both. Measured on the owner's saved meetings (2026-12-02), over
    /// `you` lines of four words or more, scoring each by how much of it
    /// appears in order in what the far end was saying at that moment
    /// (`echoCoverage`):
    ///
    ///   * three meetings on headphones — 176, 127 and 348 lines — had
    ///     **none** at 0.85 or above and one at 0.7 or above ("Yeah, it
    ///     looks pretty intense", agreeing with what had just been said);
    ///   * three meetings on loudspeakers — 281, 339 and 408 lines — had 87,
    ///     126 and 111 at 0.85 or above, and 105, 164 and 151 at 0.7: more
    ///     than a third of everything filed under the owner's name was
    ///     somebody else talking.
    ///
    /// The two populations do not overlap, which is what the rule is built
    /// on. A line that is nearly all there (`strictCoverage`, and long
    /// enough not to be a coincidence) goes in any meeting. When a meeting
    /// has several of those it is bleeding (`isBleeding`), and only then is
    /// the looser bar applied, and short lines that are word for word what
    /// the far end said in the same two seconds go as well. A meeting on
    /// headphones never reaches the looser rules, so somebody repeating the
    /// last four words back in agreement keeps their line.
    ///
    /// What this leaves, on purpose: a line the microphone wrote from both
    /// people at once — the owner's question and the far end's answer —
    /// scores in the middle and is kept whole. Dropping it loses the
    /// question; cutting it in half would be guessing where one voice
    /// stopped.
    /// The same, knowing when the call was on headphones: a `you` line
    /// said then is the wearer's, whatever it resembles, and is neither
    /// removed nor counted towards the meeting's verdict.
    ///
    /// # Known loudspeakers: the copy rule
    ///
    /// The verdict above waits for the meeting to prove it is bleeding —
    /// three near-perfect echoes — and a loudspeaker call whose echoes the
    /// recogniser hears a little differently never proves it. Two of the
    /// owner's calls on 2026-12-07 ran on the MacBook's speakers, the
    /// route was read and logged as such from the first second, and still
    /// 8–18 % of the words filed under `you` were other people's.
    ///
    /// `exposed` is where the route was read as loudspeakers
    /// (`MicIsolation.exposed`). There the microphone is known to hear the
    /// call, so the meeting is treated as bleeding without the proof, and
    /// one more rule applies (`copyCoverage`): a line of `copyWords` or
    /// more whose words are at least 60 % what the far end said, in order,
    /// within 1.5 s of it, is a copy of the call and goes. The looser
    /// window is the one the research measured (±1.5 s, 60 %); it is not
    /// used anywhere the microphone may be hearing only its wearer.
    public static func withoutEcho(_ segments: [Segment], isolated: [ClosedRange<Double>],
                                   exposed: [ClosedRange<Double>] = [],
                                   minimumWords: Int = 4) -> [Segment] {
        guard !isolated.isEmpty else { return withoutEcho(segments, exposed: exposed, minimumWords: minimumWords) }
        let safe = segments.filter { $0.speaker.isYou && MicIsolation.covers(isolated, $0) }
        guard !safe.isEmpty else { return withoutEcho(segments, exposed: exposed, minimumWords: minimumWords) }
        let rest = segments.filter { !($0.speaker.isYou && MicIsolation.covers(isolated, $0)) }
        return merge(safe, withoutEcho(rest, exposed: exposed, minimumWords: minimumWords))
    }

    public static func withoutEcho(_ segments: [Segment], exposed: [ClosedRange<Double>] = [],
                                   minimumWords: Int = 4) -> [Segment] {
        let far: [(seg: Segment, words: [String])] = segments.compactMap {
            $0.speaker.isYou ? nil : ($0, normalisedWords($0.text))
        }
        guard !far.isEmpty else { return segments }

        /// What the far end said within `slack` seconds of a line, in order.
        func farWords(around seg: Segment, slack: Double) -> [String] {
            var out: [String] = []
            for f in far where f.seg.start < seg.end + slack && seg.start < f.seg.end + slack {
                out += f.words
            }
            return out
        }

        enum Verdict { case mine, echo, loose, shortRepeat, copy }
        var verdicts: [Int: Verdict] = [:]
        var long = 0, strict = 0
        for (i, seg) in segments.enumerated() where seg.speaker.isYou {
            let mine = normalisedWords(seg.text)
            guard !mine.isEmpty else { continue }
            // Only where the route says the microphone hears the call.
            if usesCopyRule, mine.count >= copyWords, MicIsolation.covers(exposed, seg) {
                let (shared, coverage) = echoCoverage(of: mine, in: farWords(around: seg, slack: copySlack))
                if shared >= copyWords && coverage >= copyCoverage { verdicts[i] = .copy }
            }
            if mine.count < minimumWords {
                // Word for word, in the same two seconds. Only acted on in
                // a meeting that is bleeding.
                let phrase = " " + mine.joined(separator: " ") + " "
                let there = " " + farWords(around: seg, slack: 2).joined(separator: " ") + " "
                if there.contains(phrase), verdicts[i] == nil { verdicts[i] = .shortRepeat }
                continue
            }
            long += 1
            let phrase = mine.joined(separator: " ")
            // The original rule, unchanged: the whole line inside one
            // overlapping far-end line.
            let exact = far.contains { f in
                f.seg.start < seg.end + 1 && seg.start < f.seg.end + 1
                    && f.words.joined(separator: " ").contains(phrase)
            }
            let (shared, coverage) = echoCoverage(of: mine, in: farWords(around: seg, slack: echoSlack))
            if exact || (coverage >= strictCoverage && shared >= strictWords) {
                verdicts[i] = .echo
                strict += 1
            } else if verdicts[i] == nil, coverage >= looseCoverage && shared >= looseWords {
                verdicts[i] = .loose
            }
        }
        let bleedingMeeting = isBleeding(strictEchoes: strict, longLines: long)
        // On known loudspeakers a line is judged as in a bleeding meeting
        // whatever the count says.
        func bleeding(_ seg: Segment) -> Bool {
            bleedingMeeting || (usesCopyRule && MicIsolation.covers(exposed, seg))
        }
        // The person's lines with the far end's sentences cut out of them,
        // and how many carried a long one: a whole-line echo is not the
        // only evidence of a microphone hearing the speakers. Three lines
        // each holding eight words or more of what the far end had just
        // said is the same verdict (forced over 13,000 words of the owner's
        // meetings on headphones, the cut found 4 words in all).
        var trimmed: [Int: Segment?] = [:]
        var longRuns = 0
        if cutsEchoedRuns {
            for (i, seg) in segments.enumerated() where seg.speaker.isYou && verdicts[i] == nil {
                let out = withoutEchoedRuns(seg, far: farWords(around: seg, slack: echoRunSlack))
                guard out?.text != seg.text else { continue }
                trimmed[i] = out
                let lost = normalisedWords(seg.text).count - normalisedWords(out?.text ?? "").count
                if lost >= 8 { longRuns += 1 }
            }
        }
        let cutRuns = bleedingMeeting || longRuns >= 3
        // A long line judged a copy is cut, not dropped: on loudspeakers
        // the microphone never falls quiet for long, so one line can run
        // for minutes and hold the person's own words between the far
        // end's (`salvaged`).
        func gone(_ seg: Segment) -> Segment? {
            guard normalisedWords(seg.text).count >= salvageWords else { return nil }
            return salvaged(seg, far: farWords(around: seg, slack: echoRunSlack))
        }
        let out: [Segment?] = segments.enumerated().map { i, seg in
            switch verdicts[i] ?? .mine {
            case .mine:
                guard cutRuns || bleeding(seg), let out = trimmed[i] else { return seg }
                return out
            case .echo: return gone(seg)
            case .loose, .shortRepeat, .copy: return bleeding(seg) ? gone(seg) : seg
            }
        }
        if let trace = echoTrace {
            for (i, seg) in segments.enumerated() where seg.speaker.isYou && out[i] != seg {
                let rule = "\(verdicts[i] ?? .mine)"
                if let kept = out[i] { trace(seg, rule + " cut to: " + kept.text) } else { trace(seg, rule) }
            }
        }
        return out.compactMap { $0 }
    }

    /// What is left of a long `you` line judged a copy of the far end, once
    /// the far end's sentences are cut out of it.
    ///
    /// The whole-line rules were measured on lines of a sentence or two.
    /// On loudspeakers with nothing cancelling the echo the microphone is
    /// never quiet for the 0.8 s that ends a line, so a line runs on
    /// through turns: on the owner's stand-up of 2026-12-08 one line held
    /// 205 s — the end of a colleague's explanation, then four minutes of
    /// the owner's own answer — and the copy rule, finding 60 % of it in
    /// what the far end said, dropped all of it. Replayed with the
    /// loudspeaker leak put back, the owner's words in the transcript went
    /// from 93 % to 56 % at that one step.
    ///
    /// So a line of `salvageWords` or more is cut the way `withoutEchoedRuns`
    /// cuts — every run of five words the far end said, in order, within
    /// five seconds — and what stands between the cuts is kept piece by
    /// piece: a piece of `salvagePieceWords` or more that is not itself
    /// mostly the far end's words (`copyCoverage`, in order). A pure echo
    /// the recogniser heard a little differently leaves only short scraps
    /// and pieces that still read as the far end's, and goes as before.
    /// Returns nil when nothing of the person's is left.
    public static func salvaged(_ seg: Segment, far: [String]) -> Segment? {
        guard !far.isEmpty else { return seg }
        let tokens = seg.text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let cut = echoedTokens(tokens, far: far)
        var pieces: [[String]] = []
        var current: [String] = []
        for (t, token) in tokens.enumerated() {
            if cut.contains(t) {
                if !current.isEmpty { pieces.append(current); current = [] }
            } else {
                current.append(token)
            }
        }
        if !current.isEmpty { pieces.append(current) }
        let kept = pieces.filter { piece in
            let words = normalisedWords(piece.joined(separator: " "))
            guard words.count >= salvagePieceWords else { return false }
            return echoCoverage(of: words, in: far).coverage < copyCoverage
        }
        guard !kept.isEmpty else { return nil }
        var text = kept.map { $0.joined(separator: " ") }.joined(separator: " ")
        while let f = text.first, f == "," || f == "." || f == " " { text.removeFirst() }
        if let f = text.first, f.isLowercase { text = f.uppercased() + text.dropFirst() }
        var out = seg
        out.text = text
        return out
    }
    /// A copy this long or longer is cut rather than dropped.
    static let salvageWords = 25
    /// …and a piece between the cuts is kept from this length.
    static let salvagePieceWords = 6

    /// A `you` line with the far end's own sentence inside it, in a meeting
    /// that is bleeding: the run goes and the person's words stay.
    ///
    /// The whole-line rules above leave a line that is half echo, because
    /// it is half theirs. On loudspeakers that is most of what remains —
    /// on 2026-12-03 a twenty-minute call kept 17 such lines, 636 words,
    /// "Got it. She was very nervous about this whole bot being involved…"
    /// where the far end had said that sentence and the owner said "Got
    /// it". Cutting every run of five or more words that the far end said
    /// in the same words within five seconds took that call from 21.5% to
    /// 15.7% of words different from Wispr Flow's transcript, and each of
    /// the day's three other calls down too (19.1, 22.3, 11.1 from 21.6,
    /// 23.3, 11.6); over the owner's meetings on headphones it removed
    /// nothing. Five words, because "I think that we should" alone is
    /// common enough to agree by chance; the far end's words in order,
    /// because an echo is the same sentence.
    /// Returns nil when nothing of the person's is left.
    public static func withoutEchoedRuns(_ seg: Segment, far: [String]) -> Segment? {
        guard !far.isEmpty else { return seg }
        let tokens = seg.text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let gone = echoedTokens(tokens, far: far)
        guard !gone.isEmpty else { return seg }
        var text = tokens.enumerated().filter { !gone.contains($0.offset) }.map(\.element)
            .joined(separator: " ")
        while let f = text.first, f == "," || f == "." || f == " " { text.removeFirst() }
        guard normalisedWords(text).count >= 1 else { return nil }
        if let f = text.first, f.isLowercase { text = f.uppercased() + text.dropFirst() }
        var out = seg
        out.text = text
        return out
    }

    /// The tokens of a line that sit inside a run of `echoRun` or more words
    /// the far end said in the same order: a token goes only when every
    /// word in it was in a run.
    static func echoedTokens(_ tokens: [String], far: [String]) -> Set<Int> {
        var flat: [(word: String, token: Int)] = []
        for (t, token) in tokens.enumerated() {
            for w in normalisedWords(token) { flat.append((w, t)) }
        }
        guard flat.count >= echoRun else { return [] }
        let there = " " + far.joined(separator: " ") + " "
        var cut = [Bool](repeating: false, count: flat.count)
        var i = 0
        while i + echoRun <= flat.count {
            var end = 0
            var j = i + echoRun
            while j <= flat.count {
                let phrase = " " + flat[i..<j].map(\.word).joined(separator: " ") + " "
                guard there.contains(phrase) else { break }
                end = j
                j += 1
            }
            if end > 0 {
                for k in i..<end { cut[k] = true }
                i = end
            } else {
                i += 1
            }
        }
        guard cut.contains(true) else { return [] }
        // A token goes only when every word in it was in a run.
        var gone = Set<Int>()
        for t in 0..<tokens.count {
            let mine = flat.indices.filter { flat[$0].token == t }
            if !mine.isEmpty, mine.allSatisfy({ cut[$0] }) { gone.insert(t) }
        }
        return gone
    }
    static let echoRun = 5
    /// Test-only: told of every `you` line the echo rules remove or cut,
    /// with the rule's name. Nil in the app.
    nonisolated(unsafe) public static var echoTrace: ((Segment, String) -> Void)?
    /// The copy rule, on known loudspeakers only: this many words in order,
    /// this share of the line, within this many seconds of the far end.
    static let copyWords = 3
    static let copyCoverage = 0.6
    static let copySlack: Double = 1.5
    /// Off only to measure the rule against its absence (`--meeting-test`
    /// and `--echo-rerun` with `MOE_COPY_RULE=off`).
    nonisolated(unsafe) public static var usesCopyRule = true
    /// Off only to measure the rule against its absence (`--meeting-test`
    /// with `MOE_ECHO_RUNS=off`).
    nonisolated(unsafe) public static var cutsEchoedRuns = true
    public static let echoRunSlack: Double = 5

    /// How far either side of a `you` line the far end is read. The two
    /// streams are recognised in separate ten-second windows cut at
    /// different pauses, so the same sentence starts a second or two apart
    /// on the two of them.
    static let echoSlack: Double = 3
    /// Nearly all of the line, and enough words that it is not chance.
    static let strictCoverage = 0.85
    static let strictWords = 6
    /// The bar inside a meeting already known to be bleeding.
    static let looseCoverage = 0.7
    static let looseWords = 4

    /// Several lines that are nearly word for word the far end's, and a
    /// real share of what was filed under `you`: the microphone is hearing
    /// the loudspeakers. Three, so that one sentence read back off a slide
    /// is not a verdict on a whole meeting; a twentieth, so that three in a
    /// four-hundred-line meeting on headphones is not either (measured:
    /// none in 651 lines on headphones, 324 in 1,028 on loudspeakers).
    static func isBleeding(strictEchoes: Int, longLines: Int) -> Bool {
        strictEchoes >= 3 && Double(strictEchoes) >= Double(longLines) * 0.05
    }

    /// How much of `mine` appears, in order, in a stretch of `far` about
    /// its own length: the words shared, and that as a share of the line.
    ///
    /// In order, because an echo is the same sentence; and over a window
    /// rather than the whole of `far`, because thirty seconds of somebody
    /// talking contains "so", "I", "think", "that" and "we" in that order
    /// whatever the line was.
    static func echoCoverage(of mine: [String], in far: [String]) -> (shared: Int, coverage: Double) {
        guard !mine.isEmpty, !far.isEmpty else { return (0, 0) }
        let width = Swift.max(mine.count + 2, mine.count * 3 / 2)
        var best = 0
        if far.count <= width {
            best = commonInOrder(mine, far[...])
        } else {
            let step = Swift.max(1, mine.count / 4)
            var i = 0
            while true {
                let from = Swift.min(i, far.count - width)
                best = Swift.max(best, commonInOrder(mine, far[from..<(from + width)]))
                if from == far.count - width { break }
                i += step
            }
        }
        return (best, Double(best) / Double(mine.count))
    }

    /// The longest common subsequence, by length.
    static func commonInOrder(_ a: [String], _ b: ArraySlice<String>) -> Int {
        var previous = [Int](repeating: 0, count: b.count + 1)
        for x in a {
            var current = [0]
            current.reserveCapacity(b.count + 1)
            for (j, y) in b.enumerated() {
                current.append(x == y ? previous[j] + 1 : Swift.max(previous[j + 1], current[j]))
            }
            previous = current
        }
        return previous[b.count]
    }

    /// Drop `you` lines the microphone's own recording says nobody spoke.
    ///
    /// `withoutEcho` knows an echo by its words, which worked while the
    /// leak was transcribed as the far end's own sentence. A better model
    /// hears it differently: on the fixture recording, where nobody speaks
    /// into the microphone at all, the far end's "Testing 123, this is the
    /// system audio, we agreed to ship the meeting feature on Tuesday" came
    /// back under `you` as "Visit the" and "app and readership the meeting
    /// feature on Tuesday" (2026-11-30) — no four words in a row the same.
    ///
    /// The audio says what the words no longer do. Measured under those two
    /// lines (2026-12-02): the microphone at an RMS of 0.0053 and 0.0014,
    /// the far end at 0.043 and 0.060 over the same moments — eight and
    /// forty times louder. That is what the echo canceller leaves, not a
    /// person: the median real turn is 0.063 through voice processing, and
    /// the owner talking into the plain microphone measured about 0.008
    /// over a whole run, pauses included.
    ///
    /// So a `you` line goes when the microphone under it is that quiet
    /// *and* the far end is talking several times louder over it. A quiet
    /// line while the far end is silent is someone speaking quietly, and
    /// is kept; so is anything at the level of speech, whoever else is
    /// talking.
    public static func withoutLeak(_ segments: [Segment], mic: [Float], far: [Float],
                                   isolated: [ClosedRange<Double>] = [],
                                   sampleRate: Double = meetingSampleRate) -> [Segment] {
        guard !mic.isEmpty, !far.isEmpty else { return segments }
        // On headphones nothing leaks: those lines are not judged at all.
        if !isolated.isEmpty {
            let safe = segments.filter { $0.speaker.isYou && MicIsolation.covers(isolated, $0) }
            if !safe.isEmpty {
                let rest = segments.filter { !($0.speaker.isYou && MicIsolation.covers(isolated, $0)) }
                return merge(safe, withoutLeak(rest, mic: mic, far: far, sampleRate: sampleRate))
            }
        }
        let levels = segments.map { seg in
            (mic: rms(mic, from: seg.start, to: seg.end, sampleRate: sampleRate),
             far: rms(far, from: seg.start, to: seg.end, sampleRate: sampleRate))
        }
        // How loud this person is on this microphone, from the lines said
        // while the far end was quiet: those can only be theirs.
        let own = zip(segments, levels).filter { $0.0.speaker.isYou && $0.1.far < leakFarFloor }
            .map { $0.1.mic }.sorted()
        let ownVoice: Float? = own.isEmpty ? nil : own[own.count / 2]
        return zip(segments, levels).filter { seg, level in
            !seg.speaker.isYou || !isLeak(mic: level.mic, far: level.far, ownVoice: ownVoice)
        }.map(\.0)
    }

    /// The rule, on the two levels under one `you` line.
    ///
    /// `ownVoice` is what this person's own lines measure on this
    /// microphone, when any were said over a quiet far end. A microphone can
    /// be very quiet all meeting long: the owner's, with Chrome holding it
    /// and no gain control, peaked between -47 and -33 dBFS (2026-12-02,
    /// 18:18Z). There a line as quiet as the canceller's leftovers is simply
    /// how this person sounds, so a line is only a leak when it is also well
    /// under their own voice.
    public static func isLeak(mic: Float, far: Float, ownVoice: Float? = nil) -> Bool {
        guard mic < leakResidue, far >= leakFarFloor, far >= mic * leakFarOverMic else { return false }
        guard let ownVoice else { return true }
        return mic * leakUnderOwnVoice < ownVoice
    }
    /// A leak is at least this many times quieter than the person's own
    /// lines (12 dB).
    static let leakUnderOwnVoice: Float = 4

    /// Below this a `you` line may be what the canceller left (0.0053 and
    /// 0.0014 measured), and above it never is.
    static let leakResidue: Float = 0.007
    /// …when the far end is this many times louder over it (8× and 40×
    /// measured)…
    static let leakFarOverMic: Float = 5
    /// …and is talking at all (0.04–0.09 on the fixture).
    static let leakFarFloor: Float = 0.01

    static func rms(_ samples: [Float], from: Double, to: Double, sampleRate: Double) -> Float {
        let a = Swift.max(0, Swift.min(samples.count, Int(from * sampleRate)))
        let b = Swift.max(a, Swift.min(samples.count, Int(to * sampleRate)))
        guard b > a else { return 0 }
        var sum: Float = 0
        for i in a..<b { sum += samples[i] * samples[i] }
        return (sum / Float(b - a)).squareRoot()
    }

    /// Lowercased, punctuation dropped — an echo is the same words, not the
    /// same string: the two passes punctuate and capitalise differently.
    public static func normalisedWords(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Give every `them` segment the diarized speaker that overlaps it most;
    /// when nothing overlaps, the nearest span by midpoint. Speakers are
    /// numbered 1..N in order of first appearance, so the first person to
    /// talk is always "speaker 1" whatever id the diarizer chose. `you`
    /// segments and an empty diarization are left alone.
    public static func relabel(_ segments: [Segment], with spans: [SpeakerSpan]) -> [Segment] {
        guard !spans.isEmpty else { return segments }
        var order: [String: Int] = [:]
        for span in spans.sorted(by: { $0.start < $1.start }) where order[span.speakerID] == nil {
            order[span.speakerID] = order.count + 1
        }
        return segments.map { seg in
            guard case .them = seg.speaker else { return seg }
            var best: (id: String, overlap: Double)?
            for span in spans {
                let overlap = min(seg.end, span.end) - max(seg.start, span.start)
                if overlap > 0, overlap > (best?.overlap ?? 0) { best = (span.speakerID, overlap) }
            }
            let id = best?.id ?? spans.min {
                abs(($0.start + $0.end) / 2 - (seg.start + seg.end) / 2)
                    < abs(($1.start + $1.end) / 2 - (seg.start + seg.end) / 2)
            }!.speakerID
            var s = seg
            s.speaker = .them(order[id])
            return s
        }
    }

    /// Consecutive lines by one speaker, joined into the paragraph they
    /// were said as.
    ///
    /// A line ends wherever the speaker paused for 0.8 s, which is right
    /// while a meeting is live — the words appear as they are said — and
    /// wrong for a transcript somebody reads afterwards: the owner's saved
    /// meetings run to 869 lines for 87 minutes, with "But um", "to" and
    /// "Um" each on a line of their own under the same name as the lines
    /// either side.
    ///
    /// Joined only when nobody else spoke in between (the two are adjacent
    /// in the timeline), the pause was a breath rather than a silence
    /// (`maxGap`), and the paragraph would still be short enough that its
    /// one timestamp finds the moment (`maxSeconds`). Nothing is reworded:
    /// the text is the lines, with a space between.
    public static func paragraphs(_ segments: [Segment], maxGap: Double = 2,
                                  maxSeconds: Double = 45) -> [Segment] {
        var out: [Segment] = []
        for seg in segments {
            if var last = out.last, last.speaker == seg.speaker,
               seg.start - last.end <= maxGap, seg.end - last.start <= maxSeconds {
                last.text += " " + seg.text
                last.end = Swift.max(last.end, seg.end)
                out[out.count - 1] = last
            } else {
                out.append(seg)
            }
        }
        return out
    }

    /// The transcript as text, one segment per line.
    public static func format(_ segments: [Segment]) -> String {
        segments.map(\.line).joined(separator: "\n")
    }

    /// The same, with a name for every voice that has one (Phase B). A book
    /// with no names in it gives exactly what `format(_:)` gives, which is
    /// what makes "no calendar access" and "nobody was named" the same code
    /// path as today.
    public static func format(_ segments: [Segment], names: SpeakerNameBook) -> String {
        guard names.hasNames else { return format(segments) }
        return segments.map { $0.line(names: names) }.joined(separator: "\n")
    }

    /// Distinct `them` speaker numbers, ascending.
    public static func speakerNumbers(_ segments: [Segment]) -> [Int] {
        Array(Set(segments.compactMap { if case .them(let n?) = $0.speaker { return n } else { return nil } })).sorted()
    }

    /// Parses lines this module wrote (`[mm:ss] who: text`) back into
    /// segments. `end` is the next line's start, or `start` for the last;
    /// lines that do not match are skipped.
    /// `names` is how a transcript that was written with names is read back
    /// in: a `who` that is not `you`, `them` or `them (speaker N)` is looked
    /// up there, so "Dan:" returns as the voice it was written for. A name
    /// the book does not know is skipped, like any other unparseable line.
    public static func parse(_ text: String, names: SpeakerNameBook = SpeakerNameBook()) -> [Segment] {
        var out: [Segment] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let stamp = line[line.index(after: line.startIndex)..<close]
            let parts = stamp.split(separator: ":")
            guard parts.count == 2, let m = Int(parts[0]), let s = Int(parts[1]) else { continue }
            let rest = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            guard let colon = rest.range(of: ": ") else { continue }
            let who = String(rest[..<colon.lowerBound])
            let body = String(rest[colon.upperBound...])
            let speaker: Speaker
            if who == "you" { speaker = .you }
            else if who == "them" { speaker = .them(nil) }
            else if who.hasPrefix("them (speaker "), let n = Int(who.dropFirst("them (speaker ".count).dropLast()) { speaker = .them(n) }
            else if let n = names.speaker(named: who) { speaker = .them(n) }
            else { continue }
            let t = Double(m * 60 + s)
            out.append(Segment(start: t, end: t, speaker: speaker, text: body))
        }
        for i in out.indices.dropLast() { out[i].end = max(out[i].start, out[i + 1].start) }
        return out
    }
}

// MARK: - Windows

public enum Windowing {
    /// The frame to cut a window at: the quietest 100 ms in the last
    /// `searchSeconds` of `samples` (16 kHz), so a 30 s window ends in a
    /// pause rather than mid-word. Returns `samples.count` when the window
    /// is too short to search or nothing is quieter than the rest.
    public static func bestCut(_ samples: [Float], searchSeconds: Double = 3,
                               sampleRate: Double = meetingSampleRate) -> Int {
        let hop = Int(sampleRate * 0.1)
        let searchFrames = Int(sampleRate * searchSeconds)
        guard hop > 0, samples.count > searchFrames + hop else { return samples.count }
        let from = samples.count - searchFrames
        var best = samples.count
        var bestEnergy = Double.greatestFiniteMagnitude
        var i = from
        while i + hop <= samples.count {
            var e = 0.0
            for j in i..<(i + hop) { e += Double(samples[j] * samples[j]) }
            if e < bestEnergy { bestEnergy = e; best = i + hop / 2 }
            i += hop
        }
        return best
    }

    /// True when a buffer holds nothing worth transcribing: below
    /// `thresholdDb` rms (-60 dBFS is digital near-silence; room tone on a
    /// laptop mic is around -50).
    // MARK: A quiet microphone

    /// Where a window's loud frames are brought to before it is gated and
    /// recognised, and the most it may be raised by.
    ///
    /// Measured 2026-12-02 on the owner's own test meeting: the microphone
    /// was an aggregate device with Chrome holding it, no gain control, and
    /// the loudest frame in fifteen seconds was -47 dBFS, later -33. The
    /// same passage through the recogniser at three levels: -6 and -33 dBFS
    /// read identically; at -47 **nothing at all** came back, because every
    /// frame sat under `absoluteFloorDb` and the window was dropped as
    /// silence before the model ever saw it. The model does not mind a
    /// quiet voice. The gate did.
    ///
    /// So a quiet window is raised first. The gate's real test — standing
    /// 12 dB out of the window's own noise — is a ratio and is untouched by
    /// gain; only the absolute floor moves, by at most `maxLiftDb`.
    public static let liftTargetDb: Float = -26
    public static let maxLiftDb: Float = 18

    /// The gain, in dB, that brings a window's loud frames (its 95th
    /// percentile) up to `liftTargetDb`. Never negative, never more than
    /// `maxLiftDb`, and 0 for a window with nothing in it.
    public static func liftDb(_ samples: [Float], sampleRate: Double = meetingSampleRate) -> Float {
        let levels = frameLevelsDb(samples, sampleRate: sampleRate).sorted()
        guard !levels.isEmpty else { return 0 }
        let loud = levels[Swift.min(levels.count - 1, Int(Double(levels.count) * 0.95))]
        guard loud > -120 else { return 0 }
        return Swift.max(0, Swift.min(maxLiftDb, liftTargetDb - loud))
    }

    public static func lifted(_ samples: [Float], sampleRate: Double = meetingSampleRate) -> [Float] {
        let db = liftDb(samples, sampleRate: sampleRate)
        guard db > 0.5 else { return samples }
        let g = powf(10, db / 20)
        return samples.map { Swift.max(-1, Swift.min(1, $0 * g)) }
    }

    // MARK: A pause

    /// How long a quiet stretch at the end of what has been heard counts as
    /// the end of a sentence, and how far under the loudest frame "quiet"
    /// is.
    public static let pauseSeconds: Double = 0.6
    public static let pauseUnderLoudDb: Float = 18

    /// True when `samples` ends in a pause: its last `pauseSeconds` are all
    /// well under its loudest frame. Nothing loud in it at all is not a
    /// pause — it is silence, and there is no sentence to end.
    public static func endsInPause(_ samples: [Float], sampleRate: Double = meetingSampleRate) -> Bool {
        let levels = frameLevelsDb(samples, sampleRate: sampleRate)
        let tail = Int((pauseSeconds / 0.1).rounded())
        guard levels.count > tail, let loud = levels.max() else { return false }
        return levels.suffix(tail).allSatisfy { $0 <= loud - pauseUnderLoudDb }
    }

    public static func isSilent(_ samples: [Float], thresholdDb: Float = -60) -> Bool {
        guard !samples.isEmpty else { return true }
        var sum: Double = 0
        for v in samples { sum += Double(v * v) }
        let rms = (sum / Double(samples.count)).squareRoot()
        return 20 * log10(max(Float(rms), 1e-10)) < thresholdDb
    }

    /// The hard floor a 100 ms frame has to clear before it can count as
    /// speech at all, whatever the room it was recorded in.
    ///
    /// It is the *second* of two conditions, not the gate — see
    /// `hasSpeech`. An absolute floor on its own cannot do this job, and
    /// the attempt to make it is what this constant is left over from. It
    /// was -45, and -45 silenced the first real meeting: 95 seconds of
    /// talking became one transcript line, because that microphone sat
    /// around -52 dBFS. Raising it to -50 recovered that meeting and
    /// admitted, measured on this module's own fixtures, everything a
    /// laptop room produces: steady room tone at -49, a fan at -47 and at
    /// -51, an AGC'd near-silence at -50, a far-end leak at -52. A single
    /// number cannot separate "quiet speech" from "quiet noise" because
    /// the two overlap in level; only the *contrast* with the room
    /// separates them.
    ///
    /// So -50 stays, and it now means only: a frame quieter than this is
    /// not worth handing to a recogniser however far above its room it
    /// sits. It is where the one microphone we have measurements for
    /// stopped being distinguishable from its own noise, and it is 15 dB
    /// under ordinary speech at a laptop (-20…-35). Rejecting steady noise
    /// is `speechOverNoiseDb`'s job now, so nothing pushes this number up
    /// any more.
    public static let absoluteFloorDb: Float = -50

    /// How far above the enclosing window's own noise floor a 100 ms frame
    /// must sit to count as speech.
    ///
    /// This is what actually rejects noise, and it rejects it for the
    /// right reason: room tone, a fan, an echo canceller's comfort noise
    /// and an AGC riding near-silence are all *steady*, so no frame of
    /// them stands out from the rest, at any level. Speech is not steady —
    /// syllables against pauses put 15–30 dB between the loud frames of a
    /// 100 ms analysis and the quiet ones, even for someone talking softly.
    ///
    /// 12 dB is deliberately below that range and well above what steady
    /// noise reaches. Measured (SpeechFloorTests): the noise cases here
    /// span 0.1–0.3 dB between their 10th percentile and their loudest
    /// frame, and a syllable-modulated far-end leak about 6 dB; ordinary
    /// speech clears the bar by 15 dB and more. The cost of 12 dB is real
    /// but narrow: a channel whose speech sits less than 12 dB above its
    /// own room is now rejected, and a recogniser given audio at that
    /// signal-to-noise ratio produces guesses anyway.
    public static let speechOverNoiseDb: Float = 12

    /// Which frame level counts as "the room": the 10th percentile.
    ///
    /// Not the minimum — one digitally-silent frame in a window would drag
    /// the baseline to -200 dBFS and let everything through. Not the
    /// median either: half of a busy window is speech, so the median moves
    /// with the talking it is supposed to be measured against. A tenth of
    /// a 30 s window is 3 s, and a 30 s window with less than 3 s of room
    /// in it is one where the relative test cannot help and the absolute
    /// floor is doing the work.
    public static let noisePercentile: Double = 0.10

    /// The rms level of every whole 100 ms frame, dBFS.
    public static func frameLevelsDb(_ samples: [Float], sampleRate: Double = meetingSampleRate) -> [Float] {
        let hop = Int(sampleRate * 0.1)
        guard hop > 0, samples.count >= hop else { return [] }
        var out: [Float] = []
        out.reserveCapacity(samples.count / hop)
        var i = 0
        while i + hop <= samples.count {
            var e: Double = 0
            for j in i..<(i + hop) { e += Double(samples[j] * samples[j]) }
            out.append(Float(10 * log10(max(e / Double(hop), 1e-20))))
            i += hop
        }
        return out
    }

    /// The window's own noise floor — the `noisePercentile` frame level —
    /// or nil when there is not even one whole frame to measure.
    public static func noiseFloorDb(_ samples: [Float], sampleRate: Double = meetingSampleRate) -> Float? {
        let levels = frameLevelsDb(samples, sampleRate: sampleRate).sorted()
        guard !levels.isEmpty else { return nil }
        return levels[Swift.min(levels.count - 1, Int(Double(levels.count) * noisePercentile))]
    }

    /// True when at least `minFrames` 100 ms frames are both
    /// `overNoiseDb` above the enclosing window's noise floor **and**
    /// above `floorDb`. This is the gate before recognition.
    ///
    /// It has to be both. The echo-cancelled mic still carries the far end
    /// at -55…-70 dBFS (MEETING-MODE.md) and a recogniser handed that
    /// invents sentences — but so does one handed room tone at -49, a fan
    /// at -47, or an AGC holding silence at -50, all of which an absolute
    /// floor low enough to hear a quiet meeting must admit. What none of
    /// them do is *vary*: the relative half rejects them without knowing
    /// their level, and the absolute half stops the relative one firing on
    /// a faint tick in a digitally silent room, where the 10th percentile
    /// is -200 dBFS and everything is "12 dB above the floor".
    ///
    /// `noiseFloorDb` is the baseline to measure against. Pass the
    /// enclosing window's when checking part of one: a segment's own span
    /// is a second of speech with 100 ms of slack, and its own 10th
    /// percentile is the speech, so measuring a segment against itself
    /// passes everything.
    public static func hasSpeech(_ samples: [Float], minFrames: Int = 3,
                                 noiseFloorDb baseline: Float? = nil,
                                 overNoiseDb: Float = speechOverNoiseDb,
                                 floorDb: Float = absoluteFloorDb,
                                 sampleRate: Double = meetingSampleRate) -> Bool {
        let levels = frameLevelsDb(samples, sampleRate: sampleRate)
        guard !levels.isEmpty else { return false }
        let floor: Float
        if let baseline {
            floor = baseline
        } else {
            let sorted = levels.sorted()
            floor = sorted[Swift.min(sorted.count - 1, Int(Double(sorted.count) * noisePercentile))]
        }
        let bar = floor + overNoiseDb
        var loud = 0
        for db in levels where db >= bar && db > floorDb {
            loud += 1
            if loud >= minFrames { return true }
        }
        return false
    }
}

// MARK: - Clocks

/// How far the two streams' clocks wandered apart over the meeting.
/// The tap is clocked by the tapped app's output device, the mic by the
/// input device (MEETING-MODE.md, "Clocks"); after leading-silence padding
/// both files start at the same instant, so any difference in length at the
/// end is drift plus at most one IO buffer of stop jitter.
public struct DriftReport: Equatable, Codable, Sendable {
    public var systemSeconds: Double
    public var micSeconds: Double
    public var wallSeconds: Double
    /// mic − system, seconds. Positive: the mic clock ran fast.
    public var differenceSeconds: Double { micSeconds - systemSeconds }
    public var partsPerMillion: Double {
        wallSeconds > 0 ? differenceSeconds / wallSeconds * 1_000_000 : 0
    }
    /// Above this the interleave at the end of a long call may flip two
    /// short utterances (MEETING-MODE.md): worth a line in the notes.
    public static let noteworthySeconds = 0.1

    public init(systemSeconds: Double, micSeconds: Double, wallSeconds: Double) {
        self.systemSeconds = systemSeconds
        self.micSeconds = micSeconds
        self.wallSeconds = wallSeconds
    }

    public init(systemFrames: Int, micFrames: Int, wallSeconds: Double, sampleRate: Double = meetingSampleRate) {
        self.init(systemSeconds: Double(systemFrames) / sampleRate,
                  micSeconds: Double(micFrames) / sampleRate, wallSeconds: wallSeconds)
    }

    public var isNoteworthy: Bool { abs(differenceSeconds) > Self.noteworthySeconds }

    /// Above this many parts per million the two lengths did not drift
    /// apart — one stream stopped delivering for a while. Audio clocks
    /// differ by tens of ppm, a couple of hundred at worst (this Mac's
    /// longest call: 133 ppm over 107 minutes). The owner's report on
    /// 2026-12-08 had a "clock drift" line on a one-minute meeting: over
    /// 100 ms in 64 s is at least 1,560 ppm, which no crystal does, and
    /// the same meeting's transcript stopped after seventeen seconds.
    public static let gapPartsPerMillion = 1_000.0

    /// One stream is short by more than drift can explain: audio went
    /// missing, and the note says so instead of blaming the clocks.
    public var isGap: Bool { isNoteworthy && abs(partsPerMillion) > Self.gapPartsPerMillion }

    /// One line for `meeting.json` and the notes; empty when there is
    /// nothing to say.
    public var note: String {
        guard isNoteworthy else { return "" }
        if isGap {
            let missing = abs(differenceSeconds)
            let amount = missing < 1 ? "\(Int((missing * 1000).rounded())) ms" : "\(Int(missing.rounded())) s"
            let which = differenceSeconds > 0 ? "The call audio" : "The microphone"
            return "\(which) was missing about \(amount) over \(Timeline.clock(wallSeconds)) — a device "
                 + "dropout, not clock drift; anything said in that stretch may be missing from the transcript."
        }
        let ms = Int((abs(differenceSeconds) * 1000).rounded())
        let which = differenceSeconds > 0 ? "mic ran ahead of the call audio" : "call audio ran ahead of the mic"
        return "Clock drift: \(which) by \(ms) ms over \(Timeline.clock(wallSeconds)) "
             + "(~\(Int(abs(partsPerMillion).rounded())) ppm); timestamps near the end may be off by that much."
    }
}
