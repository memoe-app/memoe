import FluidAudio
import Foundation
import MoeComponents

/// The speech recogniser a meeting borrows from the app. `Moe` conforms
/// its already-loaded Parakeet backend, so the model is loaded once; the
/// CLI conforms a fresh manager; tests conform a stub.
public protocol MeetingAsr: Sendable {
    /// 16 kHz mono in, tokens with times relative to the buffer out.
    func transcribeTimed(_ samples16k: [Float]) async throws -> [TimedToken]
}

/// Speaker diarization over the whole system stream, run once at the end.
public protocol MeetingDiarizer: Sendable {
    func diarize(_ samples16k: [Float]) async throws -> [SpeakerSpan]
    /// The same, told the most voices worth finding when that is known
    /// (`OfflineDiarization.speakerLimit`). A diarizer with no such knob
    /// ignores it — the default below.
    func diarize(_ samples16k: [Float], maxSpeakers: Int?) async throws -> [SpeakerSpan]
}

extension MeetingDiarizer {
    public func diarize(_ samples16k: [Float], maxSpeakers: Int?) async throws -> [SpeakerSpan] {
        try await diarize(samples16k)
    }
}

/// "Is this the owner's voice?" — the voiceprint Moe already keeps for
/// knowing who said "Hey Moe" (`OwnerVoice` in the app). A similarity, 1 for
/// the same voice; nil when nobody is enrolled or the model is not there.
public protocol MeetingOwnerVoice: Sendable {
    func score(_ samples16k: [Float]) async -> Float?
}

/// What became of a meeting recorded on one microphone.
public struct RoomVerdict: Equatable, Sendable {
    /// How many voices were told apart.
    public var voices: Int
    /// Whether one of them was recognised as the owner's, and so is `you`.
    public var ownerFound: Bool
}

/// Which of the voices in a room is the owner's, if any.
///
/// The governing rule is the one the invite's names live under: a wrong
/// answer is worse than none. Calling the wrong voice `you` puts another
/// person's words and promises under the owner's name — so the best voice
/// has to be plainly the owner's (`floor`) and plainly more so than the
/// next (`margin`), and anything short of both leaves every voice numbered
/// and the question to the person ("This is me", on the meeting's page).
///
/// The numbers are `OwnerVoice`'s own: 0.55 is the similarity it asks
/// before it lets a turn update the stored voice. They are reasoned, not
/// yet measured in a room — the owner's first in-person meeting is the
/// measurement, and the log line `meeting: room voices …` is where it is
/// read.
public enum RoomOwner {
    public static let floor: Float = 0.55
    public static let margin: Float = 0.10

    /// `scores` is each voice's similarity to the owner; nil where it
    /// could not be measured.
    public static func pick(_ scores: [String: Float]) -> String? {
        let ranked = scores.sorted { $0.value > $1.value }
        guard let best = ranked.first, best.value >= floor else { return nil }
        if ranked.count > 1, best.value - ranked[1].value < margin { return nil }
        return best.key
    }

    /// Up to `seconds` of one voice, from its longest turns: enough for a
    /// voiceprint, and a long turn is less likely to have someone else
    /// talking over it.
    static func sample(of id: String, spans: [SpeakerSpan], in audio: [Float],
                       seconds: Double = 30, sampleRate: Double = meetingSampleRate) -> [Float] {
        var out: [Float] = []
        let want = Int(seconds * sampleRate)
        for span in spans.filter({ $0.speakerID == id && $0.end - $0.start >= 1 })
            .sorted(by: { $0.end - $0.start > $1.end - $1.start }) {
            let a = Swift.max(0, Swift.min(audio.count, Int(span.start * sampleRate)))
            let b = Swift.max(a, Swift.min(audio.count, Int(span.end * sampleRate)))
            out += audio[a..<b]
            if out.count >= want { break }
        }
        return Array(out.prefix(want))
    }
}

/// FluidAudio's diarizer (pyannote segmentation + WeSpeaker embeddings,
/// ~13 files downloaded once). Loads on first use; 0.5 s warm.
public final class FluidDiarizer: MeetingDiarizer, @unchecked Sendable {
    private let lock = NSLock()
    private var manager: DiarizerManager?

    public init() {}

    public func diarize(_ samples16k: [Float]) async throws -> [SpeakerSpan] {
        let m = try await load()
        let result = try m.performCompleteDiarization(samples16k, sampleRate: Int(meetingSampleRate))
        return result.segments.map {
            SpeakerSpan($0.speakerId, Double($0.startTimeSeconds), Double($0.endTimeSeconds),
                        embedding: $0.embedding)
        }
    }

    /// A fingerprint of `samples16k` (up to ten seconds of one voice) from
    /// this diarizer's embedding model — the space the voice book keeps.
    public func embedding(of samples16k: [Float]) async throws -> [Float]? {
        guard samples16k.count >= Int(meetingSampleRate) else { return nil }
        let m = try await load()
        return try m.extractSpeakerEmbedding(from: samples16k)
    }

    private func load() async throws -> DiarizerManager {
        if let existing = lock.withLock({ manager }) { return existing }
        // On disk first, by Memoe's own fetcher — pinned and hash-checked —
        // so FluidAudio below finds it and downloads nothing itself. A build
        // that carries the model returns at once. Offline in a slim build
        // this throws a sentence a person can read, and the caller records
        // it and keeps the notes without speaker names.
        try await ComponentFetcher.shared.ensure(ComponentCatalog.speakerDiarization,
                                                 in: ComponentCatalog.modelsRoot)
        // …and FluidAudio's revision marker, which no folder Memoe has put
        // on a Mac carries (DiarizerRevision). Without it the library would
        // download after all, or refuse the folder offline.
        let vouch = DiarizerRevision.prepare(root: ComponentCatalog.modelsRoot)
        if case .refused(let why) = vouch { NSLog("meeting: diarizer revision not vouched: %@", why) }
        let models = try await DiarizerModels.downloadIfNeeded()
        let m = DiarizerManager(config: DiarizerConfig(minSpeechDuration: 0.5))
        m.initialize(models: models)
        lock.withLock { manager = m }
        return m
    }
}

extension TimedToken {
    public init(_ t: TokenTiming) {
        self.init(t.token, t.startTime, t.endTime)
    }

    /// Whisper's words as the tokens a timeline reads.
    ///
    /// For a meeting in a language Parakeet was not trained on (Hebrew,
    /// Arabic, Chinese, Japanese…), which used to be read by Parakeet anyway
    /// and came out as transliterated nonsense: measured 2026-12-08, a
    /// Hebrew sentence read as "Shalom, Bokertov, Hapgishhayomoseket…".
    /// Each word opens with a space, the way the timeline tells a new word
    /// from a piece of one; Whisper's own markers and empty words are
    /// dropped, and a word with its ends the wrong way round is given its
    /// start as its end.
    public static func fromWords(_ words: [(word: String, start: Double, end: Double)]) -> [TimedToken] {
        words.compactMap { w in
            let text = w.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !(text.hasPrefix("<|") && text.hasSuffix("|>")) else { return nil }
            return TimedToken(" " + text, w.start, Swift.max(w.start, w.end))
        }
    }
}

/// Transcribes a meeting as it happens: every `windowSeconds` (30 s) the
/// audio written since the last window is read back from each WAV, cut at
/// its quietest point so the window ends in a pause, and recognised; the
/// segments are kept in memory and appended to `transcript.txt` as they
/// come. At stop the remainder is transcribed, diarization runs on the
/// whole system stream, "them" becomes "them (speaker N)", and the file is
/// rewritten with the final labels.
public final class MeetingTranscriber: @unchecked Sendable {

    public let folder: URL
    public var transcriptURL: URL { folder.appendingPathComponent("transcript.txt") }
    public let windowSeconds: Double
    /// The echo canceller takes about a second to converge after the mic
    /// engine starts; until then the far end leaks into the mic at full
    /// level (-20 dBFS on the spike's recording, 0.3–1.2 s). That stretch
    /// is treated as silence so "them" is never also "you".
    public var micWarmUpSeconds: Double = 1.5
    private let asr: MeetingAsr
    private let diarizer: MeetingDiarizer?
    private let lock = NSLock()
    private var segments: [Segment] = []
    /// Every recognised token of the system stream, in the meeting clock,
    /// so the final pass can split lines where the diarizer says the
    /// speaker changed — not only between recognised segments.
    private var themTokens: [TimedToken] = []
    /// And of the microphone's, for the meeting that turns out to have been
    /// a room: several people on one stream (`diarizeRoom`).
    private var micTokens: [TimedToken] = []
    /// The owner's voiceprint, when the app has one to offer.
    public var ownerVoice: MeetingOwnerVoice?
    /// Where the conversation is, once the person said (`MeetingPlace`).
    /// In a room or on a phone call, nothing on the microphone is an echo
    /// of the call's audio, so the live transcript does not look for one.
    public var place: MeetingPlace? {
        get { lock.withLock { _place } }
        set { lock.withLock { _place = newValue } }
    }
    private var _place: MeetingPlace?
    /// Set when the meeting was a room and its voices were told apart.
    private(set) public var room: RoomVerdict?
    /// One line about that, for the log.
    private(set) public var roomLine: String?
    /// The microphone carried exactly one voice: somebody talking alone.
    private(set) public var oneVoice = false
    /// A fingerprint of each numbered voice, for remembering people
    /// between meetings (`VoiceBook`).
    private(set) public var voiceprints: [VoicePrint] = []
    private var consumed: [MeetingRecorder.Stream: Int] = [.system: 0, .mic: 0]
    private var written = 0
    /// How many speakers the diarizer found, once it has run.
    private(set) public var diarizedSpeakers: Int?
    /// Notes worth carrying into the record: a diarizer that failed, say.
    private(set) public var warnings: [String] = []

    // MARK: After the call

    /// Recognise each whole stream again at the end and put those words in
    /// place of the live ones (`AfterCallText`). Off only to measure the
    /// pass against its absence (`--meeting-test`).
    public var afterCallText = true
    /// The most voices worth asking the diarizer for, when the roster or the
    /// invite says (`OfflineDiarization.speakerLimit`). Nil: not known.
    public var speakerLimit: Int?
    /// One line each on what the after-call pass did, for the log.
    private(set) public var afterCallLines: [String] = []

    /// Called on any thread with the whole timeline so far, after each window.
    public var onUpdate: (([Segment]) -> Void)?

    // MARK: As it is said

    /// What is being said right now and is not yet in the timeline: the
    /// words since the last line was settled, read again every time there
    /// is more of them. Empty when nobody is mid-sentence.
    ///
    /// A line used to appear only when ten seconds of audio had filled a
    /// window, and the window was only asked about every two seconds — so
    /// what you said showed up between ten and twelve seconds later, in a
    /// block. The owner, on his first look at it (2026-12-02): "Why is it
    /// not in real time?"
    ///
    /// Two things changed, and neither is a second model. The recogniser
    /// reads ten seconds of audio in about fifty milliseconds, so:
    ///
    /// - **a line settles at the pause that ends it**, not at the ten-second
    ///   mark (`Windowing.endsInPause`); ten seconds is now only the most a
    ///   sentence may run before it is cut;
    /// - **until then the words so far are shown**, by reading the unsettled
    ///   audio again each half second. They are the same model's reading of
    ///   the same audio the settled line will be made from, so they change
    ///   only as the sentence grows.
    ///
    /// Never written to the transcript, never given to the notes: only
    /// `segments` is. A preview is a look at work in progress.
    public var onPreview: (([Segment]) -> Void)?

    /// When the call was on headphones (`MicIsolation`), asked for when
    /// needed. Nil is "not known": everything behaves as it did.
    public var isolatedRanges: (() -> [ClosedRange<Double>])?
    /// When the call was known to be on loudspeakers (`MicIsolation.exposed`):
    /// the microphone heard it, so a `you` line that is mostly what the far
    /// end said goes without waiting for the meeting to prove it is
    /// bleeding. Nil or empty is "not known".
    public var exposedRanges: (() -> [ClosedRange<Double>])?
    /// Test-only (`--meeting-test` with `MOE_MEETING_STAGES=1`): the lines
    /// after each step of `finish`, so a replay can say which step dropped
    /// what. Nil in the app.
    public var stageDump: ((String, [Segment]) -> Void)?

    /// The timeline as the panel should show it while the meeting runs:
    /// with the echoes a loudspeaker call puts on the microphone taken
    /// out as they arrive, by the same rule `finish` applies at the end.
    ///
    /// The live panel showed every far-end sentence twice for the whole of
    /// a loudspeaker call, and was only right in the saved transcript.
    /// The rule is unchanged and so is its caution — it removes nothing
    /// until the meeting has shown itself to be bleeding — and what is
    /// kept in `segments` is untouched, so `finish` judges it all again.
    public var liveTimeline: [Segment] {
        let all = timeline
        guard all.contains(where: { !$0.speaker.isYou }), !(place?.isOneMicrophone ?? false) else { return all }
        return Timeline.withoutEcho(all, isolated: isolatedRanges?() ?? [], exposed: exposedRanges?() ?? [])
    }
    private var previews: [MeetingRecorder.Stream: [Segment]] = [:]
    private var previewedAt: [MeetingRecorder.Stream: Int] = [:]
    /// The quietest floor each stream has shown lately. A short chunk that
    /// is all speech has no quiet tenth of its own to be measured against.
    private var runningFloor: [MeetingRecorder.Stream: Float] = [:]
    /// The least audio worth settling at a pause, and worth previewing.
    static let earliestSeconds: Double = 1.0
    /// A preview is read again when this much more has been heard.
    static let previewStepSeconds: Double = 0.5

    public var preview: [Segment] {
        lock.withLock { MeetingRecorder.Stream.allCases.flatMap { previews[$0] ?? [] }.sorted { $0.start < $1.start } }
    }

    /// Ten seconds, not thirty.
    ///
    /// A window is only recognised once it is *full*, so the wait before a
    /// sentence appears is up to a whole window plus the poll interval —
    /// thirty seconds meant a line you had just said showed up twenty
    /// seconds later, which is far too late to be reading along with a call.
    ///
    /// The cost is real but small. Parakeet runs at roughly 190× realtime on
    /// Apple silicon, so ten seconds of audio is about fifty milliseconds of
    /// work; tripling the number of passes is nothing. What genuinely
    /// suffers is diarisation, which clusters speakers within a window and
    /// has less to cluster from — speaker numbering can drift more between
    /// windows on a busy call. Reading along in near-real-time is worth more
    /// than perfectly stable "#2" labels, and the labels are re-derived for
    /// the saved transcript at the end anyway.
    public init(folder: URL, asr: MeetingAsr, diarizer: MeetingDiarizer?, windowSeconds: Double = 10) {
        self.folder = folder
        self.asr = asr
        self.diarizer = diarizer
        self.windowSeconds = windowSeconds
    }

    public var timeline: [Segment] { lock.withLock { segments } }

    /// Frames available and not yet transcribed, per stream.
    public func pending(available: (MeetingRecorder.Stream) -> Int) -> [MeetingRecorder.Stream: Int] {
        lock.withLock {
            var out: [MeetingRecorder.Stream: Int] = [:]
            for s in MeetingRecorder.Stream.allCases { out[s] = available(s) - (consumed[s] ?? 0) }
            return out
        }
    }

    /// One live pass: transcribe a full window from each stream that has
    /// one. `final` takes whatever is left instead. Returns true if
    /// anything was recognised.
    @discardableResult
    public func tick(available: (MeetingRecorder.Stream) -> Int,
                     url: (MeetingRecorder.Stream) -> URL, final: Bool = false) async -> Bool {
        let windowFrames = Int(windowSeconds * meetingSampleRate)
        var any = false
        var previewChanged = false
        for stream in MeetingRecorder.Stream.allCases {
            let from = lock.withLock { consumed[stream] ?? 0 }
            let have = available(stream) - from
            let earliest = Int(Self.earliestSeconds * meetingSampleRate)
            guard have > 0, final || have >= earliest else { continue }
            let full = final || have >= windowFrames
            let want = final ? have : min(have, windowFrames)
            guard var samples = try? Wav.readFrames(url(stream), from: from, count: want), !samples.isEmpty else { continue }
            if stream == .mic {
                let warm = Int(micWarmUpSeconds * meetingSampleRate) - from
                if warm > 0 { for i in 0..<min(warm, samples.count) { samples[i] = 0 } }
            }
            // A quiet microphone is raised before anything is decided
            // about it (`Windowing.liftDb`).
            samples = Windowing.lifted(samples)
            if !full {
                // Less than a window. Three things it can be:
                let own = Windowing.noiseFloorDb(samples)
                let base = floor(stream, own: own, settle: false)
                let speech = Windowing.hasSpeech(samples, noiseFloorDb: base)
                if !speech {
                    // 1. Nothing said. Let it go once there is a few
                    //    seconds of it, so silence does not pile up in
                    //    front of the next sentence and delay it.
                    if have >= 3 * earliest {
                        _ = floor(stream, own: own, settle: true)
                        lock.withLock {
                            consumed[stream] = from + samples.count
                            previews[stream] = nil; previewedAt[stream] = nil
                        }
                        previewChanged = true
                    }
                    continue
                }
                if !Windowing.endsInPause(samples) {
                    // 2. Somebody is mid-sentence: show the words so far.
                    let last = lock.withLock { previewedAt[stream] ?? 0 }
                    let step = Int(Self.previewStepSeconds * meetingSampleRate)
                    guard from + samples.count - last >= step else { continue }
                    lock.withLock { previewedAt[stream] = from + samples.count }
                    let offset = Double(from) / meetingSampleRate
                    if let tokens = try? await asr.transcribeTimed(samples) {
                        let speaker: Speaker = stream == .mic ? .you : .them(nil)
                        let lines = Timeline.segments(from: tokens, speaker: speaker, offset: offset)
                        // A newer window may have settled while this was read.
                        lock.withLock {
                            if (consumed[stream] ?? 0) == from { previews[stream] = lines }
                        }
                        previewChanged = true
                    }
                    continue
                }
                // 3. A sentence, and the pause after it: settle it now.
            }
            var cut = samples.count
            if !final, full { cut = Windowing.bestCut(samples); samples.removeSubrange(cut...) }
            lock.withLock {
                consumed[stream] = from + cut
                if previews[stream] != nil { previewChanged = true }
                previews[stream] = nil; previewedAt[stream] = nil
            }
            // Not merely "not silent": the echo-cancelled mic still carries
            // the far end faintly, and a recogniser fed that invents words.
            //
            // The window's own noise floor, measured once here, is both the
            // baseline for this gate and the baseline every segment of this
            // window is judged against below — a segment cannot supply its
            // own (see `segmentHasSpeech`).
            //
            // …or the stream's, when that is quieter. A chunk that is all
            // sentence — which is what settling at the pause produces, and
            // what ten seconds of somebody not drawing breath always was —
            // has no quiet tenth of its own, and measured against itself
            // nothing in it stands out.
            let baseline = floor(stream, own: Windowing.noiseFloorDb(samples), settle: full)
            if !Windowing.hasSpeech(samples, noiseFloorDb: baseline) { continue }
            let offset = Double(from) / meetingSampleRate
            do {
                let tokens = try await asr.transcribeTimed(samples)
                let speaker: Speaker = stream == .mic ? .you : .them(nil)
                // Every line must stand on audio that has speech energy of
                // its own; a recogniser given a window with one loud second
                // will happily write sentences over the quiet rest of it.
                let fresh = Timeline.segments(from: tokens, speaker: speaker, offset: offset)
                    .filter { Self.segmentHasSpeech($0, in: samples, offset: offset, noiseFloorDb: baseline) }
                guard !fresh.isEmpty else { continue }
                // The same rule applies to the tokens kept for the final
                // pass: a token whose segment was dropped as hallucinated
                // must not come back when "them" is rebuilt per speaker.
                let kept = tokens.filter { tok in
                    fresh.contains { $0.start - 0.05 <= tok.start + offset && tok.end + offset <= $0.end + 0.05 }
                }
                lock.withLock {
                    segments = Timeline.merge(segments, fresh)
                    let timed = kept.map { TimedToken($0.token, $0.start + offset, $0.end + offset) }
                    if stream == .system { themTokens += timed } else { micTokens += timed }
                }
                any = true
            } catch {
                lock.withLock { warnings.append("transcription failed at \(Timeline.clock(offset)): \(error)") }
            }
        }
        if any {
            appendNewLines()
            onUpdate?(timeline)
        }
        if final { lock.withLock { previews = [:]; previewedAt = [:] } }
        if previewChanged || any || final { onPreview?(preview) }
        return any
    }

    /// The floor to judge a chunk against: its own quiet tenth or the
    /// quietest the stream has shown lately, whichever is lower. A lower
    /// reading is taken at once; the memory only rises when a chunk is
    /// `settle`d — a decibel each time, so a room that has become noisier
    /// is believed within a minute and one loud sentence is not.
    private func floor(_ stream: MeetingRecorder.Stream, own: Float?, settle: Bool) -> Float? {
        lock.withLock {
            guard let own else { return runningFloor[stream] }
            guard let had = runningFloor[stream] else { runningFloor[stream] = own; return own }
            let now = min(own, settle ? had + 1 : had)
            runningFloor[stream] = now
            return now
        }
    }

    /// The audio under a segment (with 100 ms of slack either side) has
    /// at least two 100 ms frames that stand out from the room.
    ///
    /// `noiseFloorDb` is the *enclosing window's* noise floor and this
    /// function must never be asked to work without it. A segment's span
    /// is the segment plus 100 ms of slack: its quietest tenth is either
    /// speech or that slack, and the slack in a padded window is digital
    /// silence at -200 dBFS. Either way a segment measured against itself
    /// has a baseline that passes everything, which is the whole filter
    /// gone — silently, on exactly the hallucinated lines it exists to
    /// drop.
    static func segmentHasSpeech(_ seg: Segment, in samples: [Float], offset: Double,
                                 noiseFloorDb: Float?) -> Bool {
        let a = max(0, Int((seg.start - offset - 0.1) * meetingSampleRate))
        let b = min(samples.count, Int((seg.end - offset + 0.1) * meetingSampleRate))
        guard b > a else { return false }
        return Windowing.hasSpeech(Array(samples[a..<b]), minFrames: 2, noiseFloorDb: noiseFloorDb)
    }

    /// Append lines not yet on disk. Segments only ever arrive at the end of
    /// the timeline by stream, but the merge interleaves two streams, so
    /// the file is the timeline in arrival order and gets rewritten in
    /// time order at `finish`.
    private func appendNewLines() {
        let (all, start) = lock.withLock { () -> ([Segment], Int) in
            let start = written
            written = segments.count
            return (segments, start)
        }
        guard start < all.count else { return }
        let text = all[start...].map(\.line).joined(separator: "\n") + "\n"
        if let h = try? FileHandle(forWritingTo: transcriptURL) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: Data(text.utf8))
        } else {
            FileManager.default.createFile(atPath: transcriptURL.path, contents: Data(text.utf8),
                                           attributes: [.posixPermissions: 0o600])
        }
    }

    /// A meeting recorded on one microphone: tell its voices apart, and
    /// find the owner's among them.
    ///
    /// Three of the owner's twelve saved meetings are a room — 136, 401 and
    /// 191 lines, every one under `you`, and each of them two people
    /// talking. The diarizer that numbers the far end of a call does the
    /// same job on a microphone; it was simply never pointed at one.
    ///
    /// One voice is left exactly as it was: somebody talking to themselves
    /// is `you`. Two or more are numbered like the far end of a call,
    /// except the one `RoomOwner.pick` says is the owner's — and when it
    /// will not say, all of them are numbered and the meeting's page asks.
    private func diarizeRoom(_ diarizer: MeetingDiarizer, mic url: URL) async {
        do {
            let audio = try Wav.read(url)
            guard Windowing.hasSpeech(audio) else { return }
            let spans = try await diarizer.diarize(audio)
            let ids = Array(Set(spans.map(\.speakerID))).sorted()
            guard ids.count >= 2 else {
                lock.withLock {
                    roomLine = "room: one voice on the microphone, left as you"
                    oneVoice = ids.count == 1
                }
                return
            }
            var scores: [String: Float] = [:]
            if let ownerVoice {
                for id in ids {
                    let sample = RoomOwner.sample(of: id, spans: spans, in: audio)
                    if let s = await ownerVoice.score(sample) { scores[id] = s }
                }
            }
            let owner = RoomOwner.pick(scores)
            let lookup = Timeline.roomLookup(spans, owner: owner)
            lock.withLock {
                diarizedSpeakers = ids.count
                voiceprints = VoicePrints.centroids(spans, owner: owner)
                let far = segments.filter { !$0.speaker.isYou }
                segments = Timeline.merge(Timeline.segments(from: micTokens, speakerAt: lookup), far)
                room = RoomVerdict(voices: ids.count, ownerFound: owner != nil)
                let said = scores.sorted { $0.value > $1.value }
                    .map { String(format: "%.2f", $0.value) }.joined(separator: ", ")
                roomLine = "room voices: \(ids.count) told apart on the microphone; "
                    + (scores.isEmpty ? "no voiceprint to compare with" : "similarity to the owner \(said)")
                    + (owner != nil ? " — one is you" : " — none is plainly you")
            }
        } catch {
            let said = (error as? ComponentError)?.localizedDescription ?? "telling the room's voices apart failed: \(error)"
            lock.withLock { warnings.append(said) }
        }
    }

    /// The call-less stretches of a meeting that was partly a call: the
    /// room pass, on those stretches only.
    ///
    /// More careful than the whole-meeting pass, because a stretch is a
    /// guess about the meeting where a whole one-microphone recording is
    /// not: a person presenting for two minutes while the far end listens
    /// looks the same. So it changes the transcript only when it finds two
    /// voices or more *and* one of them is plainly the person's — then the
    /// person keeps "you" and the others are numbered after the call's own
    /// voices. Otherwise every line stays as it was.
    private func diarizeStretches(_ diarizer: MeetingDiarizer, mic url: URL,
                                  within stretches: [ClosedRange<Double>]) async {
        func inside(_ t: Double) -> Bool { stretches.contains { $0.contains(t) } }
        do {
            var audio = try Wav.read(url)
            // Silence outside the stretches, so the clock is unchanged and
            // the call's own stretches cannot be mistaken for the room.
            var kept = [Float](repeating: 0, count: audio.count)
            for r in stretches {
                let a = max(0, Int(r.lowerBound * meetingSampleRate))
                let b = min(audio.count, Int(r.upperBound * meetingSampleRate))
                if a < b { kept.replaceSubrange(a..<b, with: audio[a..<b]) }
            }
            audio = kept
            guard Windowing.hasSpeech(audio) else { return }
            let spans = try await diarizer.diarize(audio).filter { inside(($0.start + $0.end) / 2) }
            let ids = Array(Set(spans.map(\.speakerID))).sorted()
            let minutes = stretches.reduce(0.0) { $0 + $1.upperBound - $1.lowerBound } / 60
            let span = String(format: "%.1f min in %d stretch(es)", minutes, stretches.count)
            guard ids.count >= 2 else {
                lock.withLock { roomLine = "call-less stretches: \(span), one voice, left as you" }
                return
            }
            var scores: [String: Float] = [:]
            if let ownerVoice {
                for id in ids {
                    let sample = RoomOwner.sample(of: id, spans: spans, in: audio)
                    if let s = await ownerVoice.score(sample) { scores[id] = s }
                }
            }
            let said = scores.sorted { $0.value > $1.value }.map { String(format: "%.2f", $0.value) }
                .joined(separator: ", ")
            guard let owner = RoomOwner.pick(scores) else {
                lock.withLock {
                    roomLine = "call-less stretches: \(span), \(ids.count) voices, none plainly you "
                        + "(\(scores.isEmpty ? "no voiceprint" : said)) — left as you"
                }
                return
            }
            let lookup = Timeline.roomLookup(spans, owner: owner)
            lock.withLock {
                // Numbered after the call's own voices, so speaker 2 of the
                // room is never speaker 2 of the call.
                let offset = segments.compactMap { seg -> Int? in
                    if case .them(let n?) = seg.speaker { return n }
                    return nil
                }.max() ?? 0
                let shifted: (Double) -> Speaker = { t in
                    if case .them(let n?) = lookup(t) { return .them(n + offset) }
                    return lookup(t)
                }
                let room = Timeline.segments(from: micTokens.filter { inside($0.start) }, speakerAt: shifted)
                let rest = segments.filter { !($0.speaker.isYou && inside($0.start)) }
                segments = Timeline.merge(rest, room)
                let prints = VoicePrints.centroids(spans, owner: owner).map { p -> VoicePrint in
                    var p = p; p.speaker += offset; return p
                }
                voiceprints += prints
                roomLine = "call-less stretches: \(span), \(ids.count) voices told apart; "
                    + "similarity to the owner \(said) — one is you"
            }
        } catch {
            let said = (error as? ComponentError)?.localizedDescription ?? "telling the room's voices apart failed: \(error)"
            lock.withLock { warnings.append(said) }
        }
    }

    /// The after-call text, per stream: the whole recording recognised in
    /// one pass, kept where the live pass heard speech (`AfterCallText`).
    /// Any stream it cannot read, or whose pass fails or overruns, keeps its
    /// live words untouched.
    private func reTranscribe(url: (MeetingRecorder.Stream) -> URL) async {
        let started = Date()
        var changed = false
        var said: [String] = []
        for stream in [MeetingRecorder.Stream.mic, .system] {
            let live = lock.withLock { stream == .system ? themTokens : micTokens }
            guard !live.isEmpty, FileManager.default.fileExists(atPath: url(stream).path),
                  var audio = try? Wav.read(url(stream)), !audio.isEmpty else { continue }
            if stream == .mic {
                let warm = Int(micWarmUpSeconds * meetingSampleRate)
                for i in 0..<min(warm, audio.count) { audio[i] = 0 }
            }
            audio = Windowing.lifted(audio)
            let seconds = Double(audio.count) / meetingSampleRate
            // Its own bound, well inside the meeting's (`MeetingFinishBudget`):
            // a pass that has not come back by then is abandoned for the
            // live words, so the notes are never what waits on it.
            let asr = self.asr
            let samples = audio
            let outcome = await Deadline.run(seconds: Self.afterCallSeconds(recorded: seconds)) {
                () -> Result<[TimedToken], AfterCallFailure> in
                do { return .success(try await asr.transcribeTimed(samples)) }
                catch { return .failure(AfterCallFailure(text: "\(error)")) }
            }
            let name = stream == .mic ? "microphone" : "call audio"
            switch outcome {
            case nil:
                said.append("\(name): took too long, live words kept")
            case .failure(let f)?:
                said.append("\(name): failed (\(f.text)), live words kept")
            case .success(let full)?:
                let merged = AfterCallText.merge(live: live, full: full)
                lock.withLock {
                    if stream == .system { themTokens = merged.tokens } else { micTokens = merged.tokens }
                }
                changed = changed || merged.replaced > 0
                said.append("\(name): \(merged.replaced) of \(merged.replaced + merged.kept) stretches read again")
            }
        }
        guard !said.isEmpty else { return }
        if changed {
            lock.withLock {
                let you = Timeline.segments(from: micTokens, speaker: .you)
                let them = Timeline.segments(from: themTokens, speaker: .them(nil))
                segments = Timeline.merge(you, them)
            }
        }
        let took = String(format: "%.1f", Date().timeIntervalSince(started))
        lock.withLock { afterCallLines.append("text after the call (\(took) s): " + said.joined(separator: "; ")) }
    }

    struct AfterCallFailure: Error, Sendable { var text: String }

    /// Twenty-five seconds plus a twentieth of the recording, per stream:
    /// about twice the measured cost (0.024× realtime per stream, a debug
    /// build on the owner's Mac), and sized so both streams together still
    /// leave the meeting's budget (`MeetingFinishBudget`) its diarization
    /// and the summary's own 180 s. A pass slower than that is abandoned
    /// for the live words rather than costing the meeting its notes.
    static func afterCallSeconds(recorded seconds: Double) -> Double {
        25 + 0.05 * Swift.max(0, seconds.isFinite ? seconds : 0)
    }

    /// The end of the meeting: transcribe the remainder, diarize the
    /// system stream, relabel, rewrite `transcript.txt` in time order.
    public func finish(available: (MeetingRecorder.Stream) -> Int,
                       url: (MeetingRecorder.Stream) -> URL, pauses: PauseLog = PauseLog()) async -> [Segment] {
        await tick(available: available, url: url, final: true)
        stageDump?("1-live", lock.withLock { segments })
        // Before anything is grouped or named, and before the recording is
        // deleted: the words themselves, read again from the whole stream.
        if afterCallText { await reTranscribe(url: url) }
        stageDump?("2-aftercall-text", lock.withLock { segments })
        // A room first: when nothing came from the call's audio, the
        // microphone is the meeting, and it is the microphone that has more
        // than one person on it.
        if let diarizer, MeetingSummaryPrompt.isOneMicrophone(timeline) {
            await diarizeRoom(diarizer, mic: url(.mic))
        }
        // (No call audio file at all — a recording that was added, or a
        // crash before the tap opened — is nothing to tell apart, and not
        // a failure to report.)
        if let diarizer, room == nil, FileManager.default.fileExists(atPath: url(.system).path) {
            do {
                let system = try Wav.read(url(.system))
                if Windowing.hasSpeech(system) {
                    let spans = try await diarizer.diarize(system, maxSpeakers: speakerLimit)
                    if let note = (diarizer as? AfterCallDiarizer)?.lastNote {
                        lock.withLock { afterCallLines.append(note) }
                    }
                    let lookup = Timeline.speakerLookup(spans)
                    lock.withLock {
                        diarizedSpeakers = Set(spans.map(\.speakerID)).count
                        voiceprints = VoicePrints.centroids(spans)
                        // Rebuild "them" from the tokens with the speaker
                        // per token; "you" lines are kept as they are.
                        let you = segments.filter(\.speaker.isYou)
                        let them = Timeline.segments(from: themTokens, speakerAt: lookup)
                        segments = Timeline.merge(you, them)
                    }
                }
            } catch {
                // A component that could not be fetched explains itself in
                // a whole sentence; anything else keeps its raw description.
                let said = (error as? ComponentError)?.localizedDescription ?? "diarization failed: \(error)"
                lock.withLock { warnings.append(said) }
            }
        }
        // A meeting that is partly a call on this Mac and partly not: the
        // stretches the call said nothing in, while the microphone talked,
        // are a room of their own (`CallLessStretches`).
        if let diarizer, room == nil, FileManager.default.fileExists(atPath: url(.mic).path) {
            let (call, mic) = lock.withLock { (themTokens, micTokens) }
            let duration = Double(available(.mic)) / meetingSampleRate
            let stretches = CallLessStretches.find(call: call, mic: mic, duration: duration)
            // The whole meeting is the one-microphone case, done above.
            if !stretches.isEmpty, !call.isEmpty {
                await diarizeStretches(diarizer, mic: url(.mic), within: stretches)
            }
        }
        stageDump?("2b-stretches", lock.withLock { segments })
        // Off the record: the audio was already silence, but a window that
        // straddled the pause may have a line starting inside it.
        if !pauses.spans.isEmpty {
            lock.withLock { segments.removeAll { pauses.covers($0.start) } }
        }
        // Both streams are in now, so the far end is finally there to
        // compare against — the echo can only be recognised once its
        // original exists. Not in a room: there every line came from the
        // one microphone, and nothing on it is an echo of anything.
        let isolated = isolatedRanges?() ?? []
        let exposed = exposedRanges?() ?? []
        stageDump?("3-diarized", lock.withLock { segments })
        if room == nil {
            lock.withLock { segments = Timeline.withoutEcho(segments, isolated: isolated, exposed: exposed) }
        }
        stageDump?("4-without-echo", lock.withLock { segments })
        // And what its words no longer give away, its level does.
        if room == nil, lock.withLock({ segments.contains(where: \.speaker.isYou) }),
           let mic = try? Wav.read(url(.mic)), let far = try? Wav.read(url(.system)) {
            lock.withLock { segments = Timeline.withoutLeak(segments, mic: mic, far: far, isolated: isolated) }
        }
        stageDump?("5-without-leak", lock.withLock { segments })
        // What is saved is read, so it is saved in paragraphs. Only the
        // file: the timeline handed back stays line by line, because the
        // capture check counts lines against the clock and a bookmark is
        // labelled with the one line under it.
        let final = timeline
        let text = Timeline.format(Timeline.paragraphs(final)) + (final.isEmpty ? "" : "\n")
        try? text.write(to: transcriptURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: transcriptURL.path)
        onUpdate?(final)
        return final
    }
}
