import Foundation
import MoeMeeting

/// Every way a meeting can begin, and the one question in front of it.
///
/// On 2026-12-08 the owner, with **Ask before starting** on, reported three
/// behaviours from one setting: no question at all, a question that opened
/// Memoe's window and wanted Start pressed a second time there, and meetings
/// that started by themselves. Each was a different starter going its own way:
///
/// - the call offer opened the panel under the notch, and the first click
///   into the call folded it away with nothing left on screen but a dot a
///   point larger. 20 of 40 calls noticed in two weeks were never answered
///   and ended unrecorded, 14 of them five minutes or longer;
/// - the menu, ⌃⌥M, the Meetings page and "start a meeting" said to Moe asked
///   on a sheet that hangs from Memoe's main window — which raises the window
///   over the call to ask what the person had just asked for;
/// - "When a call starts: Start recording" counted down and started whatever
///   **Ask before starting** said, and a call switch recorded the next call
///   with no question. Two switches on two pages, with the same idea in both
///   of their names, is how two Macs with "the same settings" disagree.
///
/// So: one question, on the island, answered in place; and **Ask before
/// starting** covers every starter.
enum MeetingStart {

    /// Who asked for the meeting. Written to the log with every start, so
    /// the next report can be read off the machine instead of guessed.
    enum Origin: String, Equatable, Sendable {
        case menu, hotkey, page, typed, model
        /// "Record" pressed on the call offer.
        case callOffer = "call offer"
        /// The "Start recording" countdown ran out.
        case countdown
        /// The call window moved on to another call (`CallSwitch`).
        case callSwitch = "call switch"
    }

    enum Decision: Equatable, Sendable {
        /// Start now: either nothing needs asking, or this *was* the answer.
        case start
        /// Put the question under the notch and wait.
        case ask
    }

    static func decide(_ origin: Origin, askBeforeStart: Bool) -> Decision {
        switch origin {
        // Pressing Record on the offer is the answer to the question.
        case .callOffer: return .start
        // A countdown is only ever armed with asking off (`countdown(mode:…)`);
        // one that somehow runs with it on must still not start by itself.
        case .countdown, .callSwitch, .menu, .hotkey, .page, .typed, .model:
            return askBeforeStart ? .ask : .start
        }
    }

    /// The "Start recording" countdown, in seconds, or nil for an offer that
    /// waits for an answer. Asking before starting wins over the countdown.
    static func countdown(mode: DetectMode, askBeforeStart: Bool) -> Int? {
        mode == .auto && !askBeforeStart ? 5 : nil
    }

    /// The folded island's line while a question waits. The panel folds on
    /// the first click elsewhere — into the call, usually — and the question
    /// must still be there, in words, when it does.
    static let waitingLine = "Record this call?"

    static func earLine(offerWaiting: Bool, startAskWaiting: Bool) -> String? {
        offerWaiting || startAskWaiting ? waitingLine : nil
    }

    /// The question for a start that has no call app named: the menu, the
    /// shortcut, the page, Moe. Same words as the consent sheet it replaces.
    static let askSentence = "Record this meeting? Moe will listen to your microphone and this call\u{2019}s audio, "
        + "and write notes when it ends. Tell the others it\u{2019}s taking notes."
    static let startLabel = "Start"
    static let notNowLabel = "Not now"

    /// The Meetings page switch, and what it now covers.
    static let askDetail = "Covers every start — the menu, \u{2303}\u{2325}M, asking Moe, and calls Moe notices. "
        + "The question appears under the notch, and Start starts it there."

    /// Settings › Meeting Capture › When a call starts, under "Start recording"
    /// while asking is on, so the two never quietly disagree.
    static let countdownOverridden = "\u{201C}Ask before starting\u{201D} is on (Meetings), so Moe offers and waits."
}
