import Foundation

/// What Moe's log may hold of what is said in a chat.
///
/// "Don't remember this chat" kept a chat out of memory and left every word
/// of it, both sides, in the log on this Mac. In such a chat the log now says
/// how long something was and never what it was.
enum LoggedWords {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var open = false

    /// The chat that is open is not remembered. For the log lines that belong
    /// to no turn yet (what the microphone heard). A turn carries its own
    /// answer, taken when it was asked.
    static var hidden: Bool {
        get { lock.withLock { open } }
        set { lock.withLock { open = newValue } }
    }

    /// `words` as the log may have them. `hide` is the turn's own answer;
    /// left out, it is the open chat's.
    static func show(_ words: some StringProtocol, hide: Bool = hidden) -> String {
        hide ? "(not kept: \(words.count) characters, in a chat that isn't remembered)" : String(words)
    }
}
