/// Whether the chat keeps scrolling itself to the newest words.
///
/// While an answer streams, every new word and every working step scrolled
/// the chat back to the answer (`IslandView.chatView`). A person scrolling up
/// to read was pulled back a moment later, which reads as a scroll that is
/// stuck (the owner, 2026-11-15). So a scroll by hand holds the view where
/// the person put it, and following resumes with the next message, or when
/// the chat is shown again.
struct ChatFollow: Equatable {
    private(set) var following = true

    /// A scroll phase arrived; `byHand` is a trackpad, wheel or scroller
    /// drag, never the chat's own `scrollTo`.
    mutating func scrolled(byHand: Bool) {
        if byHand { following = false }
    }

    /// A new message, or the chat shown again: follow the newest.
    mutating func reset() { following = true }
}
