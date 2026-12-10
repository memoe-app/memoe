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

// The copy rule on known loudspeakers (docs/MEETING-ACCURACY.md, step 3).
// A line the recogniser heard a little differently off the speakers: not
// word for word, so neither the exact nor the strict rule takes it, and a
// meeting with only this one never proves itself bleeding.
@Suite struct LoudspeakerCopies {

    private func seg(_ a: Double, _ b: Double, _ who: Speaker, _ text: String) -> Segment {
        Segment(start: a, end: b, speaker: who, text: text)
    }

    /// 11 words, 7 of them the far end's in order: 0.64 of the line — under
    /// the loose bar of a bleeding meeting (0.7), over the copy rule's 0.6.
    private var far: Segment { seg(100, 106, .them(1), "the shipment leaves the dock on thursday after the inspection") }
    private var copy: Segment { seg(100.5, 105, .you, "a shipment leave the dock um on thursday after an inspection") }
    /// The owner's own words a few seconds later, sharing a few.
    private var reply: Segment { seg(107, 110, .you, "okay so thursday works for me and the team") }

    @Test func theRouteKnowsWhereTheSpeakersWere() {
        var m = MicIsolation()
        #expect(m.exposed(until: 50).isEmpty)                 // never read: not known
        m.note(headphones: false, at: 2)
        #expect(m.exposed(until: 50) == [2...50])
        m.note(headphones: true, at: 10)
        m.note(headphones: false, at: 20)
        #expect(m.exposed(until: 50) == [2...10, 20...50])
        #expect(m.ranges(until: 50) == [10...20])
        var worn = MicIsolation()
        worn.note(headphones: true, at: 0)
        #expect(worn.exposed(until: 30).isEmpty)
    }

    @Test func onKnownLoudspeakersACopyOfTheCallGoes() {
        let out = Timeline.withoutEcho([far, copy, reply], isolated: [], exposed: [0...200])
        #expect(out.filter(\.speaker.isYou).map(\.text) == [reply.text])
        #expect(out.contains(far))
    }

    /// The same line where the route was never read, or read as headphones,
    /// is the person's: the copy rule is for loudspeakers only.
    @Test func withoutTheRouteTheLineIsKept() {
        #expect(Timeline.withoutEcho([far, copy, reply]).filter(\.speaker.isYou).count == 2)
        #expect(Timeline.withoutEcho([far, copy, reply], isolated: [0...200], exposed: [])
            .filter(\.speaker.isYou).count == 2)
        // Loudspeakers for the first minute only: the line at 100 s is kept.
        #expect(Timeline.withoutEcho([far, copy, reply], isolated: [], exposed: [0...60])
            .filter(\.speaker.isYou).count == 2)
    }

    /// Far from the far end's line, or under the share, it is a reply.
    @Test func aReplyIsNotACopy() {
        let late = seg(115, 118, .you, copy.text)
        #expect(Timeline.withoutEcho([far, late], isolated: [], exposed: [0...200]).contains(late))
        // Half the line the far end's: under 60 %, so the line stays — with
        // the far end's run cut out of it, as in a meeting that is bleeding.
        let half = seg(101, 105, .you, "the shipment leaves the dock but we need two more trucks for it")
        #expect(Timeline.withoutEcho([far, half], isolated: [], exposed: [0...200]).filter(\.speaker.isYou)
            .map(\.text) == ["But we need two more trucks for it"])
    }

    /// On loudspeakers a short line word for word what the far end said in
    /// the same two seconds goes too, as it does in a bleeding meeting;
    /// where the route is unknown it stays.
    /// A colleague's explanation, as the call carried it.
    private var explanation: Segment {
        seg(200, 230, .them(2), "these were the different buckets someone files a ticket a client agent a partner admin "
            + "the coach or a staff member files it and at some point during this process the router can decide "
            + "that it needs to be given to a person and that is when it becomes a ticket")
    }
    /// The owner's own answer, said right after it.
    private let answer = "Interesting I was actually thinking about it yesterday because the agents kept getting stuck "
        + "creating something and putting it into review without ever finishing it"

    /// On loudspeakers with nothing cancelling the echo the microphone never
    /// falls quiet for long, so its line runs on from the end of the far
    /// end's explanation into the owner's answer. Most of the line is the
    /// far end's, so the copy rule judges it a copy — and it used to drop
    /// the answer with it (2026-12-08, one line of 205 s). The copy is cut
    /// out; the answer stays, whole and unchanged.
    @Test func aLongRunOnLineKeepsTheOwnersAnswer() {
        let runOn = seg(201, 260, .you, explanation.text + " " + answer)
        let out = Timeline.withoutEcho([explanation, runOn], isolated: [], exposed: [0...400])
        #expect(out.filter(\.speaker.isYou).map(\.text) == [answer])
        #expect(out.contains(explanation))
    }

    /// A long line that is all the far end, heard a little differently off
    /// the speakers, still goes: what is left between the cuts is scraps,
    /// or pieces that still read as the far end's.
    @Test func aLongPureCopyStillGoes() {
        // Never five words in a row the same, so nothing is cut out of it:
        // it is one long piece, and that piece is still mostly the far
        // end's words in order.
        let misheard = seg(201, 229, .you, "these where the different buckets someone files the ticket a client agent "
            + "the partner admin the coach and a staff member file it and at some point doing this process the router "
            + "could decide that it need to be given to the person and that his when it becomes the ticket")
        let out = Timeline.withoutEcho([explanation, misheard], isolated: [], exposed: [0...400])
        #expect(out.filter(\.speaker.isYou).isEmpty)
    }

    /// A short copy is dropped whole, as before: cutting is for lines long
    /// enough to have run on through a turn.
    @Test func aShortCopyIsNotCut() {
        #expect(Timeline.salvageWords > copy.text.split(separator: " ").count)
        let out = Timeline.withoutEcho([far, copy, reply], isolated: [], exposed: [0...200])
        #expect(!out.contains { $0.speaker.isYou && $0.start == copy.start })
    }

    @Test func aShortRepeatOnLoudspeakersGoes() {
        let two = seg(101, 102, .you, "on thursday")
        #expect(!Timeline.withoutEcho([far, two], isolated: [], exposed: [0...200]).contains(two))
        #expect(Timeline.withoutEcho([far, two]).contains(two))
    }

}
