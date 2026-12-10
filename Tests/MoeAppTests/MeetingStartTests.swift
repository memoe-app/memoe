import Foundation
import Testing
import MoeMeeting
@testable import Moe

/// `MeetingStart`: one question before a meeting, on the island, honoured
/// by every starter (2026-12-08: no ask, an ask that opened the window and
/// wanted Start twice, and meetings that started by themselves).
@MainActor
struct MeetingStartTests {

    static let everyStarterButTheAnswer: [MeetingStart.Origin] =
        [.menu, .hotkey, .page, .typed, .model, .countdown, .callSwitch]

    @Test func askingCoversEveryStarterExceptTheAnswerItself() {
        for origin in Self.everyStarterButTheAnswer {
            #expect(MeetingStart.decide(origin, askBeforeStart: true) == .ask, "\(origin) started without asking")
            #expect(MeetingStart.decide(origin, askBeforeStart: false) == .start)
        }
        // Record on the call offer *is* the answer.
        #expect(MeetingStart.decide(.callOffer, askBeforeStart: true) == .start)
    }

    @Test func aCountdownIsNeverArmedWhileAskingIsOn() {
        #expect(MeetingStart.countdown(mode: .auto, askBeforeStart: true) == nil)
        #expect(MeetingStart.countdown(mode: .auto, askBeforeStart: false) == 5)
        #expect(MeetingStart.countdown(mode: .ask, askBeforeStart: false) == nil)
    }

    @Test func aWaitingQuestionStaysOnTheFoldedIsland() {
        #expect(MeetingStart.earLine(offerWaiting: true, startAskWaiting: false) == "Record this call?")
        #expect(MeetingStart.earLine(offerWaiting: false, startAskWaiting: true) == "Record this call?")
        #expect(MeetingStart.earLine(offerWaiting: false, startAskWaiting: false) == nil)
    }

    /// The menu, with asking on: the question goes under the notch and
    /// nothing records — no window, no sheet, no `.starting` left behind.
    @Test func theMenuAsksUnderTheNotchAndRecordsNothingUntilAnswered() throws {
        try StallGuardConductorTests.requireScratchHome()
        var config = Config()
        config.meetingAskBeforeStart = true
        let c = Conductor(config: config)
        var wanted = false
        c.onWantsIsland = { if $0 { wanted = true } }
        c.requestMeeting(from: .menu)
        #expect(c.meetingStartAsk == .menu)
        #expect(c.meeting == .off)
        #expect(wanted, "the island was not asked to show the question")
        // Asked twice: still one question.
        c.requestMeeting(from: .hotkey)
        #expect(c.meetingStartAsk == .menu)
        c.answerMeetingStartAsk(false)
        #expect(c.meetingStartAsk == nil)
        #expect(c.meeting == .off)
    }
}
