import Testing
@testable import Moe

/// A question typed under the live transcript shows its answer: the panel
/// moves to Ask Moe whatever the setting (2026-12-03).
struct MeetingAskSwitchesTabTests {
    @Test func askingFromTheLiveTranscriptShowsTheAnswer() {
        #expect(IslandView.sendShowsChat(page: .transcript, recording: true))
        #expect(!IslandView.sendShowsChat(page: .todo, recording: true))
        #expect(!IslandView.sendShowsChat(page: .transcript, recording: false))
    }
}
