import Foundation
import Testing
@testable import MoeMeeting

// The transcript keeping up with the person talking (2026-12-02): a line
// settles at its pause rather than at the ten-second mark, the words so
// far are shown until then, and a quiet microphone is heard at all.
//
// The audio is tones standing in for speech and digital noise standing in
// for a room; the recogniser is a stand-in that says how much it was given.
// What is under test is when it is asked and what is done with the answer.

private let rate = 16_000

private func voice(_ seconds: Double, amplitude: Float = 0.2) -> [Float] {
    (0..<Int(seconds * Double(rate))).map { amplitude * Float(sin(Double($0) * 0.3)) }
}
private func room(_ seconds: Double, amplitude: Float = 0.0008) -> [Float] {
    var g = SystemRandomNumberGenerator()
    return (0..<Int(seconds * Double(rate))).map { _ in Float.random(in: -amplitude...amplitude, using: &g) }
}

/// One word per call, saying how many tenths of a second it was handed.
private final class Counting: MeetingAsr, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var calls: Int { lock.withLock { _calls } }
    func transcribeTimed(_ samples: [Float]) async throws -> [TimedToken] {
        lock.withLock { _calls += 1 }
        let tenths = samples.count * 10 / rate
        return [TimedToken("▁heard\(tenths)", 0.1, 0.6)]
    }
}

/// A meeting folder whose microphone file grows as the test says.
private final class Desk {
    let dir: URL
    private(set) var mic: [Float] = []
    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: dir) }
    func url(_ s: MeetingRecorder.Stream) -> URL { dir.appendingPathComponent(s == .mic ? "mic.wav" : "system.wav") }
    func say(_ more: [Float]) throws {
        mic += more
        var data = Wav.header(dataBytes: UInt32(mic.count * 2))
        mic.withUnsafeBufferPointer { p in Wav.pcm16(p).withUnsafeBytes { data.append(contentsOf: $0) } }
        try data.write(to: url(.mic))
    }
    func frames(_ s: MeetingRecorder.Stream) -> Int { s == .mic ? mic.count : 0 }
}

@Suite struct QuietMicrophone {

    @Test func aQuietWindowIsRaisedAndALoudOneIsLeftAlone() {
        // -47 dBFS peak: what the owner's microphone gave on 2026-12-02.
        let quiet = room(2) + voice(2, amplitude: 0.003) + room(1)
        let lift = Windowing.liftDb(quiet)
        #expect(lift > 15 && lift <= Windowing.maxLiftDb)
        #expect(Windowing.liftDb(room(1) + voice(3, amplitude: 0.3)) == 0)
        #expect(Windowing.liftDb([Float](repeating: 0, count: rate)) == 0)
    }

    /// The bug itself: every frame under the absolute floor, so the window
    /// was thrown away as silence before the recogniser saw it.
    @Test func speechAtMinus47IsHeardOnceRaised() {
        let quiet = room(2, amplitude: 0.0002) + voice(2, amplitude: 0.003) + room(1, amplitude: 0.0002)
        #expect(!Windowing.hasSpeech(quiet, noiseFloorDb: Windowing.noiseFloorDb(quiet)))
        let up = Windowing.lifted(quiet)
        #expect(Windowing.hasSpeech(up, noiseFloorDb: Windowing.noiseFloorDb(up)))
    }

    /// Raising a room with nobody in it must not make it speak.
    @Test func anEmptyRoomIsStillEmptyOnceRaised() {
        let up = Windowing.lifted(room(5))
        #expect(!Windowing.hasSpeech(up, noiseFloorDb: Windowing.noiseFloorDb(up)))
    }
}

@Suite struct AsItIsSaid {

    @Test func aPauseIsQuietAtTheEndAndNotSilenceThroughout() {
        #expect(Windowing.endsInPause(voice(1.5) + room(0.7)))
        #expect(!Windowing.endsInPause(voice(2)))
        #expect(!Windowing.endsInPause(voice(1.5) + room(0.3)))
        #expect(!Windowing.endsInPause(room(3)))
    }

    /// Mid-sentence: the words so far are offered, and nothing is settled.
    @Test func wordsAreShownWhileTheSentenceIsStillBeingSaid() async throws {
        let desk = try Desk()
        let asr = Counting()
        let t = MeetingTranscriber(folder: desk.dir, asr: asr, diarizer: nil)
        t.micWarmUpSeconds = 0
        var shown: [[Segment]] = []
        t.onPreview = { shown.append($0) }

        try desk.say(room(0.4) + voice(1.2))
        await t.tick(available: desk.frames, url: desk.url)
        #expect(t.timeline.isEmpty)
        #expect(t.preview.map(\.text) == ["heard16"])
        #expect(shown.last?.first?.speaker == .you)

        // Not asked again until there is more to read.
        let before = asr.calls
        await t.tick(available: desk.frames, url: desk.url)
        #expect(asr.calls == before)

        try desk.say(voice(0.8))
        await t.tick(available: desk.frames, url: desk.url)
        #expect(t.preview.map(\.text) == ["heard24"])
        #expect(t.timeline.isEmpty)
    }

    /// The pause that ends the sentence settles it: into the timeline and
    /// the file, and out of the preview — seconds, not a ten-second window.
    @Test func aLineSettlesAtItsPause() async throws {
        let desk = try Desk()
        let t = MeetingTranscriber(folder: desk.dir, asr: Counting(), diarizer: nil)
        t.micWarmUpSeconds = 0
        try desk.say(room(0.4) + voice(1.6))
        await t.tick(available: desk.frames, url: desk.url)
        #expect(t.timeline.isEmpty && !t.preview.isEmpty)

        try desk.say(room(0.8))
        await t.tick(available: desk.frames, url: desk.url)
        #expect(t.timeline.map(\.text) == ["heard28"])
        #expect(t.preview.isEmpty)
        let file = try String(contentsOf: t.transcriptURL, encoding: .utf8)
        #expect(file.contains("you: heard28"))

        // And the next sentence starts from where that one ended.
        try desk.say(voice(1.3))
        await t.tick(available: desk.frames, url: desk.url)
        #expect(t.preview.map(\.text) == ["heard13"])
        #expect(t.timeline.count == 1)
    }

    /// A preview is never the record: stopping mid-sentence settles the
    /// audio properly and leaves no preview behind.
    @Test func stoppingMidSentenceKeepsTheWordsAndClearsThePreview() async throws {
        let desk = try Desk()
        let t = MeetingTranscriber(folder: desk.dir, asr: Counting(), diarizer: nil)
        t.micWarmUpSeconds = 0
        try desk.say(room(0.4) + voice(1.6))
        await t.tick(available: desk.frames, url: desk.url)
        #expect(!t.preview.isEmpty)
        await t.tick(available: desk.frames, url: desk.url, final: true)
        #expect(t.preview.isEmpty)
        #expect(t.timeline.map(\.text) == ["heard20"])
    }

    /// Silence is let go, so it does not sit in front of the next sentence.
    @Test func silenceIsNotSavedUpAndNeverAskedAbout() async throws {
        let desk = try Desk()
        let asr = Counting()
        let t = MeetingTranscriber(folder: desk.dir, asr: asr, diarizer: nil)
        t.micWarmUpSeconds = 0
        try desk.say(room(4))
        await t.tick(available: desk.frames, url: desk.url)
        #expect(asr.calls == 0)
        #expect(t.pending(available: desk.frames)[.mic] == 0)
        #expect(t.timeline.isEmpty && t.preview.isEmpty)
    }

    /// A sentence that never pauses is still cut at the window, as before.
    @Test func tenSecondsIsStillTheMostALineWaits() async throws {
        let desk = try Desk()
        let t = MeetingTranscriber(folder: desk.dir, asr: Counting(), diarizer: nil)
        t.micWarmUpSeconds = 0
        try desk.say(room(3.2))
        await t.tick(available: desk.frames, url: desk.url)
        try desk.say(voice(10))
        await t.tick(available: desk.frames, url: desk.url)
        #expect(t.timeline.count == 1)
    }
}

@Suite struct TalkingAlone {

    private func prompt(_ c: MeetingSummaryPrompt.Context) -> String {
        MeetingSummaryPrompt.user(transcript: "[00:01] you: testing", date: Date(timeIntervalSince1970: 0),
                                  duration: 47, bookmarks: [], captures: [], context: c)
    }

    /// One voice on the microphone is the person alone, and the notes are
    /// told so — not that "the speakers could not be told apart".
    @Test func oneVoiceIsNotAMeetingWhoseSpeakersWereLost() {
        var alone = MeetingSummaryPrompt.Context(oneMicrophone: true)
        alone.oneVoice = true
        let text = prompt(alone)
        #expect(text.contains("talking alone"))
        #expect(!text.contains("could not be told apart"))

        let unknown = prompt(MeetingSummaryPrompt.Context(oneMicrophone: true))
        #expect(unknown.contains("could not be told apart"))
        #expect(!unknown.contains("talking alone"))
    }
}
