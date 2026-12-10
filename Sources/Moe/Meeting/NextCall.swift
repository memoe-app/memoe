import Foundation

/// The next call, while the last meeting's notes are still being written.
///
/// Writing the notes of an hour's call takes minutes — re-reading the audio,
/// grouping the voices, the notes themselves — and until 2026-12-08 the
/// whole of that time counted as "busy": a call that began in it was held
/// back and offered only once the notes were done. That day a Telegram call
/// began 63 seconds after a two-hour Chrome call ended; it was offered 3
/// minutes and 15 seconds in, when the person had long stopped looking at
/// the island, and its 30 minutes were never recorded.
///
/// The notes need the recording, not the microphone: `MeetingSession.finish`
/// lets go of the microphone, the call audio and the call window in its
/// first seconds. From then on the next call can be offered — and recorded —
/// at once, and the earlier notes finish behind it.
enum NextCall {
    /// Whether a meeting may start now: nothing is on, or the meeting that
    /// was on has let go of everything it captured.
    static func mayStart(_ meeting: Conductor.MeetingState, captureFree: Bool) -> Bool {
        switch meeting {
        case .off, .done: return true
        case .stopping: return captureFree
        case .starting, .recording: return false
        }
    }

    /// What Quit should treat the meeting as. With notes still being written
    /// behind a newer meeting (or after it), quitting would leave them
    /// unfinished as surely as it would the newer meeting's own.
    static func quitState(_ meeting: Conductor.MeetingState, notesBehind: Int) -> Conductor.MeetingState {
        guard notesBehind > 0 else { return meeting }
        switch meeting {
        case .recording, .stopping: return meeting
        case .off, .starting, .done: return .stopping
        }
    }
}
