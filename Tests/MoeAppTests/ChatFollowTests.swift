import Testing
@testable import Moe

/// A scroll by hand holds the chat; the next message lets it follow again.
struct ChatFollowTests {
    @Test func followsUntilTheReaderScrolls() {
        var f = ChatFollow()
        #expect(f.following)
        f.scrolled(byHand: false)  // the chat's own scrollTo
        #expect(f.following)
        f.scrolled(byHand: true)
        #expect(!f.following)
        f.scrolled(byHand: false)  // it settling afterwards does not undo the hold
        #expect(!f.following)
    }

    @Test func theNextMessageFollowsAgain() {
        var f = ChatFollow()
        f.scrolled(byHand: true)
        f.reset()
        #expect(f.following)
    }
}
