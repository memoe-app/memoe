import Foundation

/// How long a turn has gone without a sign of life, and what that means.
///
/// The owner, on a fresh install signed in with ChatGPT: Moe said it was
/// working on something, nothing happened, and the screen never said so.
/// "Working" was fed only by the open turn's stream, and the one clock that
/// could have ended it — URLSession's two-minute idle timeout — never fires,
/// because Hermes sends a `: keepalive` comment every thirty seconds of
/// silence and every byte resets that timer. The only real bound was the
/// hour-long resource timeout.
///
/// So the clock here counts **real** events only: a piece of the answer, a
/// piece of thinking, a step starting or finishing, a status from the
/// engine. A keepalive is a comment line on the wire and never reaches it —
/// that is the whole point. Provider-agnostic by construction: nothing here
/// knows which model is on the other end, only that it has gone quiet.
///
/// Two thresholds:
///
/// - **90 s** — the working row turns amber, "No progress for 1:40", with
///   Stop and Try again. Shown, never spoken.
/// - **5 min** — the turn is ended locally as stalled, logged, and kept
///   where Settings can show it. While a step is still open (a long shell
///   command, a helper running in the foreground) the bound is **20 min**,
///   the same in-tool threshold Hermes itself uses before it calls one of
///   its own helpers stalled (`tools/async_delegation.py`,
///   `_STALE_IN_TOOL_SECONDS = 1200`): a step that is running is not
///   silence, and heavy work must not be killed for taking long.
public struct TurnProgress: Equatable, Sendable {

    public static let warnAfter: TimeInterval = 90
    public static let endAfter: TimeInterval = 300
    public static let endAfterInStep: TimeInterval = 1200

    public enum Verdict: Equatable, Sendable {
        /// Something real arrived recently.
        case fine
        /// Nothing for this long: show it.
        case quiet(TimeInterval)
        /// Nothing for this long: give up on the turn.
        case stalled(TimeInterval)
    }

    /// When the last real event arrived (or the turn began).
    public private(set) var lastEvent: Date

    public init(start: Date) { lastEvent = start }

    /// A real event arrived.
    public mutating func heard(at now: Date) {
        if now > lastEvent { lastEvent = now }
    }

    public func quietFor(now: Date) -> TimeInterval {
        max(0, now.timeIntervalSince(lastEvent))
    }

    public func verdict(now: Date, stepOpen: Bool,
                        warnAfter: TimeInterval = TurnProgress.warnAfter,
                        endAfter: TimeInterval? = nil) -> Verdict {
        let quiet = quietFor(now: now)
        let end = endAfter ?? (stepOpen ? Self.endAfterInStep : Self.endAfter)
        if quiet >= end { return .stalled(quiet) }
        if quiet >= warnAfter { return .quiet(quiet) }
        return .fine
    }

    /// "No progress for 1:40" — or, with a step still open, "Searching
    /// your mail · no progress for 1:40", so a long step reads as the step
    /// it is and not as nothing at all.
    public static func quietLabel(_ seconds: TimeInterval, step: String? = nil) -> String {
        let clock = clock(seconds)
        if let step = step?.trimmingCharacters(in: .whitespacesAndNewlines), !step.isEmpty {
            return "\(step) · no progress for \(clock)"
        }
        return "No progress for \(clock)"
    }

    /// "1:40", "12:03".
    public static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }
}
