import Foundation

/// The two waits in front of a person's turn that were not bounded by
/// anything they could see, and what happens when each runs out.
///
/// Reported 2026-12-08, on somebody else's Mac signed in with a ChatGPT plan:
/// they typed "hi", Moe kept loading and never answered; they stopped it,
/// typed "hi" again, and it answered at once. Two things stood between that
/// first "hi" and the model:
///
/// 1. **A warm-up nobody asked for.** At launch, and on every New
///    Conversation, Moe sends a silent "Respond with only the word: ready"
///    turn. On a Claude plan that turn starts Hermes's Claude Code child, the
///    six seconds a first question would otherwise pay. On every other brain
///    Hermes answers in its own process — there is no child to start — so the
///    warm-up is one more full model call with the whole system prompt and
///    every tool on it (billed, on a key), and the person's first turn queues
///    behind it. Measured on the owner's Mac, Claude plan, where the warm-up
///    is useful: a spoken question waited 8–13 s behind it
///    (moe.log 2026-12-07 16:17:27 and 19:48:30). On a ChatGPT plan the same
///    queue sits behind a Codex call that Hermes's own watchdog documents as
///    sometimes accepting the connection and sending nothing — "a reconnect
///    succeeds in ~2s" — and for a request over ~10k tokens Hermes waits
///    60–180 s for the first event before it reconnects
///    (agent/chat_completion_helpers.py, `_NonStreamWatchdogs`).
///    Stopping the turn dropped the warm-up with it, which is why the second
///    "hi" was answered at once.
///
/// 2. **A first answer that never starts.** Nothing ended a turn that had
///    heard nothing from the model short of the five-minute stall
///    (`TurnProgress.endAfter`), which then said "Try again" — the same thing
///    the person did by hand.
///
/// So: the warm-up is sent only where there is a child to warm
/// (`HermesBrain.warmUpLocked`), a queued warm-up is dropped the moment a
/// person's turn arrives, one in flight yields to the person after
/// `warmUpYield`, and a person's turn that has heard nothing from the model
/// after `retryAfter` is sent again, once, and the person is told so.
/// Provider-agnostic by construction: nothing here knows which model is on
/// the other end.
public enum FirstAnswer {

    /// How long a person's turn may wait behind a warm-up already in flight
    /// before the warm-up is dropped and the person's turn goes. Above the
    /// 8–13 s a Claude child takes to start on the owner's Mac, so a healthy
    /// warm-up still finishes and is still worth having.
    public static let warmUpYield: TimeInterval = 20

    /// How long a person's turn may go with nothing from the model — no word,
    /// no thinking, no step — before it is sent again. The same moment the
    /// working row turns amber (`TurnProgress.warnAfter`), so the screen and
    /// the retry tell one story.
    public static let retryAfter: TimeInterval = TurnProgress.warnAfter

    /// What to do with a warm-up in flight while a person's turn waits.
    public enum QueueVerdict: Equatable, Sendable {
        case wait
        /// Drop the warm-up; the person's turn goes now.
        case cut
    }

    /// `waitedBehind`: how long the person's turn has been queued behind it.
    /// Only a warm-up yields: a thread's priming carries the conversation the
    /// person's turn needs, and keeps its place.
    public static func queueVerdict(aheadIsWarmUp: Bool, waitedBehind: TimeInterval,
                                    yield: TimeInterval = warmUpYield) -> QueueVerdict {
        guard aheadIsWarmUp else { return .wait }
        return waitedBehind >= yield ? .cut : .wait
    }

    /// Whether the turn in flight should be sent again now.
    ///
    /// Only a turn somebody is waiting on, only once, only while the model
    /// has said nothing at all — not a word, not a thought, not a step — and
    /// never one that has already sent, paid or deleted something. A turn
    /// that has started answering is never thrown away; the quiet clock and
    /// the stall handle that one.
    public static func shouldRetry(sinceStart: TimeInterval, heardModel: Bool, stepOpen: Bool,
                                   consequential: Bool, alreadyRetried: Bool, silent: Bool,
                                   after: TimeInterval = retryAfter) -> Bool {
        guard !silent, !alreadyRetried, !heardModel, !stepOpen, !consequential else { return false }
        return sinceStart >= after
    }

    /// What the person sees while the second try runs. Shown, never spoken.
    public static let retryingStatus = "No answer yet — asking again"

    /// Put in front of the re-sent turn for the model, so a message that
    /// reached its transcript the first time is not read as said twice.
    public static let retryNote = """
        (This message was sent a moment ago and no answer came back, so it is \
        being sent again. Answer it once.)
        """

    /// One content-free line for the log — the stuck-turn report a problem
    /// report carries: which provider, which wait, how long, what happened.
    /// Never the person's words, never a model name.
    public static func reportLine(provider: String, wait: String, seconds: TimeInterval,
                                  outcome: String) -> String {
        "turn-wait: provider=\(provider) wait=\(wait) seconds=\(Int(seconds.rounded())) outcome=\(outcome)"
    }
}
