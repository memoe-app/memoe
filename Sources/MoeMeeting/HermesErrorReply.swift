import Foundation

/// Hermes's own "this turn failed" sentences, which its gateway sends back
/// as the reply itself — HTTP 200, the whole message, in the place an answer
/// goes.
///
/// A meeting's brain requests (a screenshot's caption, the notes, the
/// readable-transcript edits, the recap) read the reply as the model's
/// answer. On 2026-12-09 two screenshot captions were, word for word,
/// "⚠ Processing completed but no response was generated. This may be a
/// transient error — try sending your message again." So a reply that is
/// one of these is an error, thrown where the reply comes back
/// (`HermesMeetingBrain.complete`), never text.
///
/// The list is the one the email channel also keeps (`_FAILED_TURN`):
/// every whole-message template under `gateway.errors` in the pinned
/// Hermes's `locales/en.yaml`, plus the older wordings a Mac on an earlier
/// pin still sends. `HermesErrorReplyTests` walks that block of the pinned
/// file, so a template added upstream fails a test instead of becoming a
/// caption.
public enum HermesErrorReply {

    /// Anchored at the start of the reply. Hermes writes some marks with
    /// U+FE0F and some without; `matches` drops it before comparing.
    private static let pattern = "^(?:"
        // gateway/run.py, run_turn.py, run_inbound.py, run_busy.py (older pins)
        + #"⚠ Provider authentication failed[.:] "#
        + #"|⚠ The model provider rejected the request\. "#
        + #"|⏱ The model provider is rate-limiting requests\. "#
        + #"|⚠ The model server is not responding — "#
        + #"|⚠ The model provider failed after retries\. "#
        + #"|⚠ Session storage was temporarily unavailable, so this turn was stopped\b"#
        + #"|⚠ Session too large for the model's context window\.\n"#
        + #"|The request failed: [^\n]*\nTry again or use /reset to start a fresh session\.$"#
        + #"|Sorry, I encountered an unexpected error\.[^\n]*\nTry again or use /reset to start a fresh session\.$"#
        + #"|⚠ Your message was interrupted before processing started "#
        + #"|⏳ Another turn is still running on this session\. "#
        + #"|⏳ Gateway is [a-z ]{3,40} and is not accepting (?:another turn|new work) right now\.$"#
        // locales/en.yaml, gateway.errors — one alternative per whole message.
        + #"|⏱ The AI model service is rate-limiting requests\. "#              // rate_limited
        + #"|⚠ Sign-in to the AI model service failed\. "#                     // auth_failed
        + #"|⚠ The AI model service rejected this request\. "#                 // bad_request
        + #"|⚠ The connection to the AI model service was interrupted mid-request "#  // connection_interrupted
        + #"|⚠ The AI model service isn't reachable right now "#               // unreachable
        + #"|⚠ Hermes could not reach the AI model service "#                  // connection_unknown
        + #"|⚠ This conversation has grown too long for me to read all at once\. "#  // context_overflow
        + #"|⏱ The AI model service's usage limit is reached; "#               // usage_limit_resets
        + #"|⚠ The AI model service kept failing\. "#                          // provider_kept_failing
        + #"|⚠ Something went wrong and I couldn't finish this reply\."#        // generic_failed(_with_hint)
        + #"|⚠ I had to stop before finishing"#                                // stopped_before_finishing
        + #"|⚠ Processing completed but no response was generated\. "#         // no_response
        + #"|⚠ Your message wasn't processed \(the previous turn was still being cleaned up\)\. "#  // previous_turn_cleanup
        + #"|⚠ The model returned only a silence marker "#                     // unexpected_silence
        + #"|⚠ This session's history is temporarily unavailable, "#           // history_unavailable
        + #"|⚠ I couldn't connect to the AI model service, "#                  // no_credentials
        + #"|⚠ This chat belongs to a scheduled job and only runs that job, "# // cron_session_read_only
        + #"|⚠ This chat's working folder no longer exists "#                  // workspace_unavailable
        + #"|⚠ This chat can't use the API key it was started with any more"#  // launch_credentials_unavailable
        // gateway.notify / progress / busy
        + #"|Sorry, I encountered an error \([^)\n]{0,200}\)\.\n[\s\S]*\nTry again or use /reset to start a fresh session\.$"#
        + #"|Sorry, I encountered an error\.$"#
        + #"|⏱ Agent inactive for \d+ min — no tool calls or API responses\."#
        + #"|⏳ This agent is draining for a maintenance action "#
        + #"|⏳ Turn setup stalled with no agent activity and was cancelled\. "#
        + ")"

    private static let regex: NSRegularExpression = {
        // A literal pattern: a typo here is a crash in every test, not a
        // silent never-match.
        try! NSRegularExpression(pattern: pattern)
    }()

    /// True when `reply` is one of Hermes's failed-turn notices rather than
    /// an answer.
    public static func matches(_ reply: String) -> Bool {
        let text = reply.replacingOccurrences(of: "\u{FE0F}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        // Anchored at the start; a `$` inside an alternative is the end of
        // the whole reply, as in the edge's Python.
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, options: [.anchored], range: range) != nil
    }
}
