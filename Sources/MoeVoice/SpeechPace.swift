import Foundation

/// How fast a streaming voice is really rendering one sentence.
///
/// The head start (`SpeechOut.headStart`) is sized from this. Until
/// 2026-12-25 it was timed from the first frame to the end of the loop that
/// feeds the player, and that loop deliberately waits: the player is kept
/// 2.5 s ahead and no further. So a sentence that followed another took as
/// long to "render" as it took to *play*, and PocketTTS — 3.3× real time on
/// this Mac with a build running — read as about 1×. The next sentence was
/// then given a head start for an engine about to starve, up to 2 s of
/// audio: a silence made by the thing meant to prevent one.
///
/// Counted only up to the first wait. Until then the loop takes each frame
/// as it is made; after it, frames have been piling up behind the wait and
/// arrive at once, which would read as absurdly fast.
public struct RenderPace: Sendable {
    private let sampleRate: Double
    private var firstFrameAt: Date?
    private var lastFrameAt: Date?
    private var samples = 0
    private var closed = false

    /// Less than this and the clock is measuring jitter.
    public static let leastSeconds: Double = 0.1

    public init(sampleRate: Double) { self.sampleRate = sampleRate }

    /// A frame came out of the engine. The first one only starts the clock:
    /// its own cost is the latency before it, not the pace after it.
    public mutating func frame(_ count: Int, at now: Date) {
        guard !closed else { return }
        guard firstFrameAt != nil else { firstFrameAt = now; return }
        samples += count
        lastFrameAt = now
    }

    /// The loop is about to wait for the player: nothing after this counts.
    public mutating func willWait() { closed = true }

    /// Seconds of audio per second of rendering, or nil when too little was
    /// seen to say.
    public var speed: Double? {
        guard let start = firstFrameAt, let end = lastFrameAt, sampleRate > 0 else { return nil }
        let wall = end.timeIntervalSince(start)
        guard wall >= Self.leastSeconds else { return nil }
        return Double(samples) / sampleRate / wall
    }
}

/// A silence in the middle of a reply, and whose it was.
///
/// The underrun counter sees only a player that ran dry *inside* a sentence.
/// The silence people notice is between two of them, and it was counted
/// nowhere: from 12-09 to 12-25 the log held one underrun, while 182 of 671
/// spoken replies stopped mid-way.
public struct ReplySilence: Equatable, Sendable {
    /// Nothing to say yet: the brain is thinking or running a step.
    public let wordsMs: Int
    /// There were words, and the voice had not made sound of them yet.
    public let voiceMs: Int

    /// Shorter than this is a breath between sentences.
    public static let worthLoggingMs = 300

    public init?(quietSince: Date?, renderBegan: Date, soundAt: Date) {
        guard let quiet = quietSince else { return nil }
        let split = min(max(renderBegan, quiet), soundAt)
        wordsMs = Int((split.timeIntervalSince(quiet) * 1000).rounded())
        voiceMs = Int((soundAt.timeIntervalSince(split) * 1000).rounded())
        guard wordsMs + voiceMs >= Self.worthLoggingMs else { return nil }
    }

    public var logLine: String {
        "tts: \(wordsMs + voiceMs) ms of silence mid-reply — \(wordsMs) ms waiting for words, \(voiceMs) ms for the voice"
    }
}

/// Whether the next thing said may break at a clause instead of a full stop.
///
/// Worth it only when nothing is playing: at the start of a reply, and again
/// when the speaker has gone quiet mid-reply because the brain went off to
/// run something. The second case used to wait for the whole sentence, so
/// the silence ran on for as long as the sentence took to write.
public enum ClauseBreak {
    public static func allowed(nothingSaidYet: Bool, speakerQuiet: Bool) -> Bool {
        nothingSaidYet || speakerQuiet
    }
}
