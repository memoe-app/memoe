import Foundation
import Testing
@testable import MoeMeeting

/// `CallSwitch`: when the call window has moved on to another call.
///
/// The timelines are the shape of the 2026-12-08 recording that ran a Meet
/// stand-up into a Teams call (timings only; no names, no words): the tab
/// flicked between the two four times before settling on Teams at 46:17.
struct CallSwitchTests {
    static let meet = "google_meet/abc-defg-hij"
    static let teams = "teams"

    /// Reads once a second over `[from, to)`.
    static func run(_ s: inout CallSwitch, _ key: String?, _ from: Double, _ to: Double) -> [CallSwitch.Switch] {
        var out: [CallSwitch.Switch] = []
        var t = from
        while t < to { if let d = s.observe(key, at: t) { out.append(d) }; t += 1 }
        return out
    }

    @Test func theStandUpIntoTheDailyCallSwitchesOnceAfterTheFlicking() {
        var s = CallSwitch()
        var got: [CallSwitch.Switch] = []
        got += Self.run(&s, Self.meet, 0, 2704)          // …45:04
        got += Self.run(&s, nil, 2704, 2708)
        got += Self.run(&s, Self.teams, 2708, 2718)      // a glance, 10 s
        got += Self.run(&s, Self.meet, 2718, 2737)
        got += Self.run(&s, Self.teams, 2737, 2748)
        got += Self.run(&s, Self.meet, 2748, 2749)
        got += Self.run(&s, Self.teams, 2749, 2759)
        got += Self.run(&s, Self.meet, 2759, 2777)       // last Meet: 46:16
        got += Self.run(&s, Self.teams, 2777, 2869)      // Teams from 46:17
        got += Self.run(&s, nil, 2869, 2875)
        got += Self.run(&s, Self.teams, 2875, 3500)
        #expect(got.count == 1)
        #expect(got.first?.from == Self.meet)
        #expect(got.first?.to == Self.teams)
        #expect(got.first?.lastSeenOld == 2776)
        // Decided thirty seconds of Teams later, not at the end of the call.
        #expect(got.first?.decidedAt == 2807)
    }

    @Test func aGlanceAtAnotherCallIsNotASwitch() {
        var s = CallSwitch()
        var got = Self.run(&s, Self.meet, 0, 600)
        got += Self.run(&s, Self.teams, 600, 625)        // 25 s: under the hold
        got += Self.run(&s, Self.meet, 625, 900)
        #expect(got.isEmpty)
    }

    @Test func timeWithNoCallWindowCountsForNeitherSide() {
        // Ten seconds on the Teams tab, a minute in another app, ten more
        // on Teams: twenty seconds seen, not eighty.
        var s = CallSwitch()
        var got = Self.run(&s, Self.meet, 0, 600)
        got += Self.run(&s, Self.teams, 600, 610)
        got += Self.run(&s, nil, 610, 670)
        got += Self.run(&s, Self.teams, 670, 680)
        #expect(got.isEmpty)
        // …and it does switch once it has really been seen for the hold.
        got += Self.run(&s, Self.teams, 680, 700)
        #expect(got.count == 1)
    }

    @Test func aDroppedAndRejoinedCallIsTheSameCall() {
        // The stand-up dropped and restarted at about 24:08 on the same Meet.
        var s = CallSwitch()
        var got = Self.run(&s, Self.meet, 0, 1440)
        got += Self.run(&s, nil, 1440, 1470)
        got += Self.run(&s, "google_meet", 1470, 1500)   // the landing page on the way back in
        got += Self.run(&s, Self.meet, 1500, 2400)
        #expect(got.isEmpty)
    }

    @Test func anotherMeetIsAnotherCall() {
        var s = CallSwitch()
        var got = Self.run(&s, Self.meet, 0, 1800)
        got += Self.run(&s, "google_meet/xyz-abcd-efg", 1800, 1900)
        #expect(got.count == 1)
    }

    @Test func theKeyIsThePlatformAndMeetsCode() {
        #expect(CallSwitch.key(platform: .meet, url: "https://meet.google.com/abc-defg-hij?authuser=0") == "google_meet/abc-defg-hij")
        #expect(CallSwitch.key(platform: .meet, url: "https://meet.google.com/landing") == "google_meet")
        #expect(CallSwitch.key(platform: .teams, url: "https://teams.microsoft.com/v2/") == "teams")
        #expect(CallSwitch.key(platform: .zoom, url: nil) == "zoom")
    }
}
