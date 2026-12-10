import Foundation
import Testing
@testable import MoeMeeting

// "Not on this computer" (OffDevice.swift). Synthetic numbers throughout;
// each guard was reverted once and the test watched going red — the revert
// is named on the test.

/// A meeting fed second by second: mic sound per second, call sound per
/// second, and whether a call was present at that second.
private func run(_ seconds: Int, mic: (Int) -> Double, call: (Int) -> Double = { _ in 0 },
                 present: (Int) -> Bool = { _ in false }) -> Int? {
    var watch = OffDeviceWatch()
    var m = 0.0, c = 0.0
    for t in 0...seconds {
        m += mic(t); c += call(t)
        if watch.observe(at: Double(t), micSoundSeconds: m, callSoundSeconds: c, callPresent: present(t)) {
            return t
        }
    }
    return nil
}

struct OffDeviceWatchTests {
    @Test func aConversationOnTheMicrophoneAloneIsAskedAboutAfterTheWindow() {
        // Talking most of the time, nothing from the call stream.
        let asked = run(120, mic: { $0 % 3 == 0 ? 0 : 1 })
        #expect(asked == 45)
    }

    @Test func notBeforeTheWindow() {
        // Revert: `guard now >= Self.window` removed — asked at 20 s.
        let asked = run(44, mic: { _ in 1 })
        #expect(asked == nil)
    }

    @Test func aCallWithAQuietFarEndForAMomentIsNotAsked() {
        // The far end speaks a little in every window: a call.
        let asked = run(300, mic: { _ in 1 }, call: { $0 % 20 == 0 ? 1 : 0 })
        #expect(asked == nil)
    }

    @Test func aCallAppOrWindowOrAnythingPlayingIsNeverAsked() {
        // Revert: the callPresent guard removed — asked at 45 s.
        let asked = run(300, mic: { _ in 1 }, present: { _ in true })
        #expect(asked == nil)
    }

    @Test func aCallThatEndsThenARoomIsAskedOnceTheWindowIsClear() {
        // A call app for the first two minutes, then people in the room.
        let asked = run(400, mic: { _ in 1 }, call: { $0 < 120 ? 1 : 0 }, present: { $0 < 120 })
        #expect(asked != nil && asked! >= 165 && asked! <= 167)
    }

    @Test func littleSpeechIsNotAConversation() {
        // Ten seconds of the person muttering in 45: not enough.
        let asked = run(300, mic: { $0 % 5 == 0 ? 1 : 0 })
        #expect(asked == nil)
    }

    @Test func onlyOnce() {
        var watch = OffDeviceWatch()
        var hits = 0
        for t in 0...300 {
            if watch.observe(at: Double(t), micSoundSeconds: Double(t), callSoundSeconds: 0, callPresent: false) {
                hits += 1
            }
        }
        #expect(hits == 1)
    }

    @Test func settledNeverAsks() {
        var watch = OffDeviceWatch()
        watch.settle()
        var asked = false
        for t in 0...120 {
            asked = asked || watch.observe(at: Double(t), micSoundSeconds: Double(t), callSoundSeconds: 0,
                                           callPresent: false)
        }
        #expect(!asked)
    }
}

struct OffDevicePolicyTests {
    @Test func theSettingAnswersForThePersonOnlyWhenItSays() {
        #expect(OffDevicePolicy.ask.place == nil)
        #expect(OffDevicePolicy.room.place == .room)
        #expect(OffDevicePolicy.phone.place == .phone)
        #expect(OffDevicePolicy.allCases.map(\.label)
                == ["Ask me", "Always people in the room", "Always a phone call"])
    }

    @Test func aPlaceRoundTripsThroughJSON() throws {
        let data = try JSONEncoder().encode(MeetingPlace.phone)
        #expect(try JSONDecoder().decode(MeetingPlace.self, from: data) == .phone)
    }
}

struct OffDeviceNotesTests {
    @Test func aCallOnThisMacSaysNothing() {
        #expect(OffDeviceCopy.notesLine(nil, voices: 3, ownerFound: true).isEmpty)
        #expect(OffDeviceCopy.notesLine(.thisMac, voices: 3, ownerFound: true).isEmpty)
    }

    @Test func aRoomOrAPhoneCallIsNeverCalledInferred() {
        for place in [MeetingPlace.room, .phone] {
            let line = OffDeviceCopy.notesLine(place, voices: 2, ownerFound: true)
            #expect(line.contains("not a recording fault"))
            #expect(line.contains("Do not say the speakers"))
        }
    }

    @Test func aTwoVoicePhoneCallNamesTheOtherSideTheCaller() {
        #expect(OffDeviceCopy.notesLine(.phone, voices: 2, ownerFound: true).contains("\"the caller\""))
        #expect(!OffDeviceCopy.notesLine(.phone, voices: 3, ownerFound: true).contains("\"the caller\""))
    }
}

private func t(_ s: Double, _ e: Double? = nil) -> TimedToken { TimedToken("▁w", s, e ?? s + 0.4) }

struct CallLessStretchesTests {
    @Test func aCallThatGoesSilentWhileTheMicTalksIsFound() {
        // Call words every few seconds for 5 min, then nothing for 10 min
        // while the microphone talks, then the call again.
        let call = stride(from: 0.0, to: 300, by: 3).map { t($0) }
            + stride(from: 900.0, to: 1200, by: 3).map { t($0) }
        let mic = stride(from: 0.0, to: 1200, by: 1).map { t($0, $0 + 0.6) }
        let found = CallLessStretches.find(call: call, mic: mic, duration: 1200)
        #expect(found.count == 1)
        #expect(abs(found[0].lowerBound - 297.4) < 1 && abs(found[0].upperBound - 900) < 0.01)
    }

    @Test func aFarEndListeningForAMinuteIsNotARoom() {
        // Revert: `minimum` at 30 — the minute is found.
        let call = stride(from: 0.0, to: 120, by: 3).map { t($0) } + stride(from: 185.0, to: 400, by: 3).map { t($0) }
        let mic = stride(from: 0.0, to: 400, by: 1).map { t($0, $0 + 0.6) }
        #expect(CallLessStretches.find(call: call, mic: mic, duration: 400).isEmpty)
    }

    @Test func aSilentStretchNobodySpokeInIsNotAConversation() {
        // Revert: the micShare filter removed — the silence is found.
        let call = stride(from: 0.0, to: 120, by: 3).map { t($0) }
        let mic = stride(from: 0.0, to: 120, by: 1).map { t($0, $0 + 0.6) }
        #expect(CallLessStretches.find(call: call, mic: mic, duration: 600).isEmpty)
    }

    @Test func aWholeMeetingWithNoCallAudioIsOneStretch() {
        let mic = stride(from: 0.0, to: 300, by: 1).map { t($0, $0 + 0.6) }
        #expect(CallLessStretches.find(call: [], mic: mic, duration: 300) == [0...300])
    }
}

struct OffDevicePromptTests {
    private func prompt(_ c: MeetingSummaryPrompt.Context) -> String {
        MeetingSummaryPrompt.user(transcript: "[00:01] you: hello", date: Date(timeIntervalSince1970: 0),
                                  duration: 600, bookmarks: [], captures: [], context: c)
    }

    /// The 12-07 notes said who said what "is inferred". Once the person
    /// has said it was a room, that sentence has no business in them.
    /// Revert: the `oneMicrophone, place != nil` branch removed — the
    /// generic paragraph comes back with "could not be told apart".
    @Test func aKnownRoomIsNeverReportedAsVoicesLost() {
        var c = MeetingSummaryPrompt.Context(oneMicrophone: true)
        c.place = .room
        let text = prompt(c)
        #expect(!text.contains("say in the summary, in a few words, that the speakers could not be told apart"))
        #expect(text.contains("meeting in a room"))
        #expect(!text.contains("a call whose audio did not reach the recorder"))
    }

    @Test func aPhoneCallIsCalledOneInEveryParagraph() {
        var c = MeetingSummaryPrompt.Context(oneMicrophone: true, room: RoomVerdict(voices: 2, ownerFound: true))
        c.place = .phone
        let text = prompt(c)
        #expect(text.contains("phone call on the person's phone"))
        #expect(!text.contains("This was a meeting in a room"))
        #expect(text.contains("\"the caller\""))
    }

    @Test func notAskedIsWhatItAlwaysWas() {
        let text = prompt(MeetingSummaryPrompt.Context(oneMicrophone: true))
        #expect(text.contains("could not be told apart"))
        var thisMac = MeetingSummaryPrompt.Context(oneMicrophone: true)
        thisMac.place = .thisMac
        #expect(prompt(thisMac) == text)
    }

    @Test func aRecordKeepsItsPlaceAndAnOldOneHasNone() throws {
        var r = MeetingRecord(startedAt: Date(timeIntervalSince1970: 0), durationSeconds: 60, folder: "/tmp/x")
        r.place = .phone
        let data = try MeetingRecord.encoder().encode(r)
        #expect(try MeetingRecord.decoder().decode(MeetingRecord.self, from: data).place == .phone)
        let old = #"{"startedAt":"1970-01-01T00:00:00Z","durationSeconds":60,"folder":"/tmp/x"}"#
        #expect(try MeetingRecord.decoder().decode(MeetingRecord.self, from: Data(old.utf8)).place == nil)
    }
}

struct LiveOwnerCheckTests {
    private func seg(_ s: Double, _ e: Double, _ who: Speaker = .you) -> Segment {
        Segment(start: s, end: e, speaker: who, text: "words")
    }

    @Test func micLinesAreSomeoneUntilHeardAsThePerson() {
        var check = LiveOwnerCheck()
        let lines = [seg(0, 0.8), seg(1, 4), seg(5, 9), seg(10, 12, .them(nil))]
        // A "yeah" is not judged; the first real line is.
        #expect(check.next(lines) == lines[1])
        check.record(lines[1], score: 0.71)
        #expect(check.next(lines) == lines[2])
        check.record(lines[2], score: 0.30)
        #expect(check.next(lines) == nil)
        let someone = LiveTranscript.someone(place: .room, owner: check)
        #expect(!someone(lines[1]) && someone(lines[2]))
        let blocks = LiveTranscript.blocks(lines, gap: 100, someone: someone)
        #expect(blocks.map { LiveTranscript.who($0) } == ["Someone", "You", "Someone", "Them"])
    }

    @Test func onACallOnThisMacTheMicrophoneIsYou() {
        // Revert: `someone` ignoring the place — "Someone" on every call.
        let f = LiveTranscript.someone(place: nil, owner: LiveOwnerCheck())
        #expect(!f(seg(0, 3)))
        #expect(!LiveTranscript.someone(place: .thisMac, owner: LiveOwnerCheck())(seg(0, 3)))
    }

    @Test func noVoiceprintLeavesEveryLineSomeone() {
        var check = LiveOwnerCheck()
        check.record(seg(1, 4), score: nil)
        #expect(!check.isOwner(1))
    }
}

struct PhoneCallMatchTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func theCallTheRecordingCoversIsOffered() {
        let calls = [PhoneCall(start: t0.addingTimeInterval(-3600), seconds: 300, name: "A", address: nil, answered: true),
                     PhoneCall(start: t0.addingTimeInterval(20), seconds: 580, name: "B", address: "+10000000000", answered: true)]
        #expect(PhoneCallMatch.best(calls, meetingStart: t0, duration: 600)?.label == "B")
    }

    @Test func twoCandidatesOrAMissedCallOfferNothing() {
        // Revert: `scored.count == 1` as `!scored.isEmpty` — one is guessed.
        let two = [PhoneCall(start: t0, seconds: 300, name: "A", address: nil, answered: true),
                   PhoneCall(start: t0.addingTimeInterval(300), seconds: 300, name: "B", address: nil, answered: true)]
        #expect(PhoneCallMatch.best(two, meetingStart: t0, duration: 600) == nil)
        let missed = [PhoneCall(start: t0, seconds: 600, name: "A", address: nil, answered: false)]
        #expect(PhoneCallMatch.best(missed, meetingStart: t0, duration: 600) == nil)
    }

    @Test func aNumberWithoutANameIsOfferedAsTheNumber() {
        let calls = [PhoneCall(start: t0, seconds: 600, name: " ", address: "+10000000000", answered: true)]
        #expect(PhoneCallMatch.best(calls, meetingStart: t0, duration: 600)?.label == "+10000000000")
    }
}

struct OffDeviceConsentTests {
    private func record(place: MeetingPlace?, consented: [Int]) -> MeetingRecord {
        var r = MeetingRecord(startedAt: Date(timeIntervalSince1970: 0), durationSeconds: 600, folder: "/tmp/x")
        r.place = place
        r.voicesConsented = consented
        var names = SpeakerNameBook()
        names.assign("Alex", to: 1)
        r.speakerNames = names.names
        var v = [Float](repeating: 0, count: 8); v[0] = 1
        r.voiceprints = [VoicePrint(speaker: 1, vector: v)]
        return r
    }

    /// Revert: the `consentOnly` guard removed — a room voice is kept
    /// because it was named.
    @Test func aRoomVoiceIsKeptOnlyWithConsent() {
        var book = VoiceBook()
        #expect(book.learn(from: record(place: .room, consented: [])).isEmpty)
        #expect(book.people.isEmpty)
        #expect(book.learn(from: record(place: .room, consented: [1])) == ["Alex"])
    }

    @Test func aCallOnThisMacIsUnchanged() {
        var book = VoiceBook()
        #expect(book.learn(from: record(place: nil, consented: [])) == ["Alex"])
    }
}
