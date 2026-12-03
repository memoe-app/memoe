import Testing
@testable import MoeIsland

struct SpeakingSpeedTests {
    @Test func aClickWalksTheChoicesAndComesRound() {
        var r = 1.0
        var seen: [Double] = []
        for _ in 0..<5 { r = SpeakingSpeed.next(after: r); seen.append(r) }
        #expect(seen == [1.2, 1.5, 1.7, 2, 1])
        #expect(SpeakingSpeed.next(after: 1.3) == 1.5)
    }

    @Test func labelsAndBounds() {
        #expect(SpeakingSpeed.choices.map(SpeakingSpeed.label) == ["1×", "1.2×", "1.5×", "1.7×", "2×"])
        #expect(SpeakingSpeed.clamped(9) == 2)
        #expect(SpeakingSpeed.clamped(0.1) == 0.5)
        #expect(SpeakingSpeed.clamped(.nan) == 1)
    }

    @Test func theSpeedSitsBesideEveryPlayButton() {
        let voiced = IslandTray.controls(working: false, inConversation: false, muted: false,
                                         offersWorkSilently: false, workingSilently: false,
                                         voiced: true, replyPaused: false, answerPlayable: true,
                                         answerShown: true, driving: false, speakingSpeed: 1.5)
        #expect(voiced.contains(.speed(1.5)))
        let silent = IslandTray.controls(working: false, inConversation: false, muted: false,
                                         offersWorkSilently: false, workingSilently: false,
                                         voiced: false, replyPaused: false, answerPlayable: false,
                                         answerShown: true, driving: false)
        #expect(!silent.contains { if case .speed = $0 { return true } else { return false } })
    }
}
