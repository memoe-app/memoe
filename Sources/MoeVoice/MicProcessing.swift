import Foundation

/// Which microphone Moe's audio graph should be holding: none, a plain
/// one, or one through Apple's voice processing (echo cancellation, gain,
/// noise suppression).
///
/// **Why plain whenever Moe is idle, and not "on, bypassed".** Voice
/// processing is not private to the process that asks for it. While any
/// process runs a voice-processing unit on the built-in microphone, the
/// hardware is in its processed mode for *every* process: measured on
/// 2026-09-02, a plain client's level fell about 30 dB the moment another
/// process enabled it and recovered the instant it was released. Calls in
/// a browser, Telegram, WhatsApp, a dictation app, a recorder — they all
/// got a quieter, processed microphone because Moe was sitting idle. The
/// bypass flag only stops the unit's own DSP, and stopping the engine is
/// not enough either: on 2026-11-30 an engine with voice processing set up
/// kept the microphone in its raw mode whether it had never started or had
/// been stopped. Only switching voice processing off, or letting the engine
/// go, gives the microphone back (`AudioFrontEnd.closeMain`).
///
/// **What that costs.** Voice processing is set up for each turn
/// (243–344 ms measured that day, before the first buffer) instead of once,
/// and `BridgeMic` listens to the turn meanwhile.
public enum MicProcessing {

    public enum Source: Equatable, Sendable, CustomStringConvertible {
        /// No microphone open.
        case none
        /// The plain microphone, as every other app hears it.
        case plain
        /// Through voice processing: a turn, or Moe's voice playing.
        case processed

        public var description: String {
            switch self {
            case .none: return "microphone closed"
            case .plain: return "voice processing off (idle)"
            case .processed: return "voice processing on (turn)"
            }
        }
    }

    /// - Parameters:
    ///   - wanted: something has asked for the microphone (a turn, the
    ///     wake word's standby, the minute kept open after a turn,
    ///     Settings recording a sample).
    ///   - available: voice processing may be used at all — the setting is
    ///     on, no call app holds the microphone, and this device has not
    ///     refused it.
    ///   - turn: the voice state needs the canceller
    ///     (`VoiceEngine.needsCanceller`), or a key press is about to open
    ///     one.
    ///   - playing: Moe's voice or a cue is coming out of the speakers.
    public static func source(wanted: Bool, available: Bool, turn: Bool, playing: Bool) -> Source {
        guard wanted else { return .none }
        guard available else { return .plain }
        return turn || playing ? .processed : .plain
    }

    /// What `BridgeMic` multiplies its samples by. A microphone that had one
    /// channel and now has more is in its raw mode, where its first channel
    /// was 26 dB quieter (2026-12-01). One that always had several is not.
    public static func bridgeGain(channelsAtStart: Int, channelsNow: Int) -> Float {
        channelsAtStart == 1 && channelsNow > 1 ? 20 : 1   // 20× is 26 dB
    }

    /// May voice processing stay set up between turns?
    ///
    /// Set up, it keeps the built-in microphone in its raw mode, and that
    /// only costs anyone who is listening to it. Letting it go after every
    /// turn was measured on the owner's MacBook Pro (2026-12-02): the next
    /// turn then waits 1.1–1.2 s for it with the main thread blocked, and
    /// the microphone is quiet for ~320 ms starting ~350 ms after the press
    /// — the first word. So it is kept while nobody else is on the
    /// microphone, and let go the moment anyone is (`MicNeighbours`).
    ///
    /// "Nobody else" leaves out the parts of macOS that hold the microphone
    /// all day (`/usr/libexec/historicalaudiod` on macOS 27, Siri's
    /// listener): with them counted it would never be kept. Whatever cannot
    /// be placed counts as someone.
    ///
    /// - Parameter others: where the program of each other process running
    ///   input is; nil for one that could not be read.
    /// How long it is kept after a turn before it is let go anyway.
    ///
    /// Kept, it also keeps macOS turning every other app's sound down:
    /// voice processing ducks the rest of the Mac's audio for as long as it
    /// is set up, not only while Moe is talking. On 2026-12-02 the owner's
    /// music went quiet after a turn and stayed quiet for seven minutes,
    /// until another app opened the microphone and Moe let go — "it went
    /// quiet, and then it went louder". A follow-up comes within seconds of
    /// an answer, so twenty seconds keeps its first word and its speed; past
    /// that, the next turn pays the second of setting up again, and nobody's
    /// audio waits on a turn that may never come.
    public static let keepForSeconds: Double = 20

    /// How long it is kept while another app is playing sound.
    ///
    /// Kept, it turns that sound down — Apple's smallest ducking level is
    /// still a dip, and there is no "off" (`AUVoiceIOOtherAudioDuckingLevel`).
    /// Twenty seconds of it after every answer was YouTube going "quieter
    /// and then louder" with follow-up listening off and no key held (owner,
    /// 2026-12-19). The owner chose five: a quick follow-up keeps its speed
    /// (first processed buffer 168 ms kept, 669 ms set up again, the same
    /// day's log), and the dip is a quarter as long.
    public static let keepForSecondsWhilePlaying: Double = 5

    /// How long to keep it, given who else is playing sound.
    public static func keepSeconds(playing: [String?]) -> Double {
        anyonePlaying(playing) ? keepForSecondsWhilePlaying : keepForSeconds
    }

    /// Whether any of these is an app playing sound, rather than macOS's own
    /// services. One that cannot be placed counts as an app.
    public static func anyonePlaying(_ playing: [String?]) -> Bool {
        !playing.allSatisfy(isSystemService)
    }

    /// Whether a kept set-up has outlived its welcome.
    public static func shouldLetGo(keptAt: Date, now: Date, after seconds: Double = keepForSeconds) -> Bool {
        now.timeIntervalSince(keptAt) >= seconds
    }

    public static func mayKeepSetUp(others: [String?]) -> Bool {
        others.allSatisfy(isSystemService)
    }

    public static func isSystemService(path: String?) -> Bool {
        guard let path else { return false }
        return ["/usr/libexec/", "/System/Library/", "/usr/sbin/"].contains { path.hasPrefix($0) }
    }

    /// The most audio a turn may lose at its start, for the `--mic-probe`.
    ///
    /// The microphone itself goes quiet while it changes mode, for every
    /// reader on it, `BridgeMic` included. Measured on the owner's MacBook
    /// Pro over five runs (2026-12-01 and 12-02): 110–389 ms, a little more
    /// when the switch itself is slow (0.5–1.6 s to the first processed
    /// buffer). Nothing Moe opens can hear through that. What Moe decides
    /// is whether the rest of the switch is heard: without the bridge the
    /// loss was 512–616 ms of a 686–790 ms switch — three quarters of it,
    /// where the bridge leaves under half.
    ///
    /// So two bounds: the hole is the device's size, and it is well under
    /// the switch.
    public static func bridgedLossAllowed(lostMs: Double, switchMs: Double?) -> Bool {
        guard lostMs <= deviceHoleMs else { return false }
        guard let switchMs, lostMs > smallLossMs else { return true }
        return lostMs <= switchMs * 0.6
    }
    /// The longest hole the device's own change of mode is allowed.
    public static let deviceHoleMs: Double = 450
    /// A loss this small is the device's hole whatever the switch took.
    public static let smallLossMs: Double = 250

    /// How long a turn that has ended keeps voice processing before the
    /// microphone goes plain again. Covers the closing cue and the short
    /// hops between turn states (thinking → capturing on a follow-up), so
    /// the graph does not switch back and forth inside one conversation.
    public static let releaseAfterSeconds: Double = 1.0
}
