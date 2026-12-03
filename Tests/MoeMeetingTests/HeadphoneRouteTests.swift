import Foundation
import Testing
@testable import MoeMeeting

// Knowing when the call is on headphones (2026-12-02; the idea and the
// device rules are Anarlog's). Invented lines throughout.

@Suite struct HeadphoneRouteRules {

    private func hp(_ transport: String, _ name: String, source: UInt32? = nil) -> Bool {
        HeadphoneRoute.isHeadphones(transport: transport, dataSource: source, name: name, uid: "")
    }

    /// Wrong in the safe direction: anything not plainly worn is a speaker.
    @Test func onlyWhatIsPlainlyWornIsHeadphones() {
        #expect(hp("Bluetooth", "Dana's AirPods Pro"))
        #expect(hp("Bluetooth", "WH-1000XM5"))
        #expect(hp("USB", "Jabra Headset"))
        #expect(hp("built-in", "MacBook Pro Speakers", source: HeadphoneRoute.headphoneSource))
        #expect(hp("built-in", "External Headphones"))

        #expect(!hp("built-in", "MacBook Pro Speakers"))
        #expect(!hp("built-in", "MacBook Pro Speakers", source: 0x6973_706B))   // 'ispk'
        #expect(!hp("Bluetooth", "JBL Flip 6"))
        #expect(!hp("Bluetooth", "Bose SoundLink Mini"))
        #expect(!hp("Bluetooth", "Beats Pill"))
        #expect(!hp("USB", "Studio Display Speakers"))
        #expect(!hp("HDMI", "LG TV"))
        #expect(!hp("AirPlay", "Living Room"))
        #expect(!hp("aggregate", "Headphones aggregate"))
        #expect(!hp("", ""))
    }

    @Test func theIsolatedStretchesAreKeptAsTheRouteChanges() {
        var m = MicIsolation()
        var changes: [Bool] = []
        changes.append(m.note(headphones: false, at: 0))
        #expect(m.ranges(until: 10).isEmpty)
        changes.append(m.note(headphones: true, at: 10))
        changes.append(m.note(headphones: true, at: 12))
        #expect(m.isIsolatedNow)
        #expect(m.ranges(until: 30) == [10...30])
        changes.append(m.note(headphones: false, at: 40))
        changes.append(m.note(headphones: true, at: 60))
        #expect(changes == [false, true, false, true, true])
        #expect(m.ranges(until: 90) == [10...40, 60...90])
    }
}

@Suite struct EchoKnowingTheRoute {

    private func seg(_ a: Double, _ who: Speaker, _ text: String) -> Segment {
        Segment(start: a, end: a + 3, speaker: who, text: text)
    }

    /// A loudspeaker meeting: the far end, and the microphone repeating it.
    private var bleeding: [Segment] {
        let said = [
            "we should move the launch to the fourteenth of january",
            "the budget sheet needs to be redone before friday afternoon",
            "priya will send the contract to legal on monday morning",
            "the warehouse move is the biggest risk this quarter",
            "let us agree the hiring plan at the thursday meeting",
        ]
        var out: [Segment] = []
        for (i, line) in said.enumerated() {
            out.append(seg(Double(i) * 10, .them(1), line))
            out.append(seg(Double(i) * 10 + 0.4, .you, line))
        }
        return out
    }

    @Test func onSpeakersTheEchoesGoAsBefore() {
        #expect(Timeline.withoutEcho(bleeding, isolated: []).filter(\.speaker.isYou).isEmpty)
    }

    /// The same words under `you` while on headphones are the wearer's:
    /// kept, and not counted towards calling the meeting a bleeding one.
    @Test func onHeadphonesNothingOfYoursIsAnEcho() {
        let all = Timeline.withoutEcho(bleeding, isolated: [0...100])
        #expect(all.filter(\.speaker.isYou).count == 5)
        #expect(all.map(\.start) == all.map(\.start).sorted())

        // Headphones for the first half only: those lines stay, the rest go.
        let half = Timeline.withoutEcho(bleeding, isolated: [0...25])
        #expect(half.filter(\.speaker.isYou).map(\.start) == [0.4, 10.4, 20.4])
    }

    @Test func aQuietLineOnHeadphonesIsNotALeak() {
        let rate = 100.0
        let segs = [seg(0, .them(1), "one two three four five"), seg(0.2, .you, "quiet but mine")]
        let far = [Float](repeating: 0.2, count: 400)
        let mic = [Float](repeating: 0.002, count: 400)
        #expect(Timeline.withoutLeak(segs, mic: mic, far: far, sampleRate: rate).filter(\.speaker.isYou).isEmpty)
        #expect(Timeline.withoutLeak(segs, mic: mic, far: far, isolated: [0...10], sampleRate: rate)
            .filter(\.speaker.isYou).count == 1)
    }
}
