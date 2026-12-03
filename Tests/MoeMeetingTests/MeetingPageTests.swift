import Foundation
import Testing
@testable import MoeMeeting

// The meeting's page (2026-12-02 redesign): next steps by person, the
// people line, and what "Ask Moe about this" hands to a conversation.
// Invented meetings throughout.

@Suite struct MeetingPageShape {

    private func item(_ who: String, _ what: String, when: String = "", reminded: Bool? = nil) -> MeetingNotes.ActionItem {
        var i = MeetingNotes.ActionItem(who: who, what: what, when: when)
        i.reminded = reminded
        return i
    }

    @Test func nextStepsAreGroupedWithYoursFirstAndTheNameSaidOnce() {
        let groups = MeetingPage.groups([
            item("Dana", "Pull the churn numbers"),
            item("you", "Send the price sheet", when: "Friday"),
            item("Dana", "Book the review", reminded: true),
            item("", "Check the rounding bug"),
            item("Priya", "Draft the email"),
        ])
        #expect(groups.map(\.who) == ["You", "Dana", "Priya", "Someone"])
        #expect(groups[0].items.map(\.text) == ["Send the price sheet — by Friday"])
        // The name is the heading, not the start of every line.
        #expect(groups[1].items.map(\.text) == ["Pull the churn numbers", "Book the review"])
        // A tick still knows which item of the notes it is.
        #expect(groups[1].items.map(\.index) == [0, 2])
        #expect(groups[1].items.map(\.reminded) == [false, true])
        #expect(MeetingPage.groups([]).isEmpty)
    }

    @Test func thePeopleLineNamesWhoIsKnownAndCountsTheRest() {
        var r = MeetingRecord(startedAt: Date(timeIntervalSince1970: 0), durationSeconds: 60, folder: "/tmp/x")
        #expect(MeetingPage.people(r) == "")
        r.speakers = [1, 2]
        #expect(MeetingPage.people(r) == "with 2 other voices")
        r.speakerNames = [SpeakerName(speaker: 1, name: "Dana Roth", source: .user)]
        #expect(MeetingPage.people(r) == "with Dana Roth and 1 other")
        r.speakerNames.append(SpeakerName(speaker: 2, name: "Priya", source: .user))
        r.speakers = [1, 2, 3, 4]
        #expect(MeetingPage.people(r) == "with Dana Roth, Priya and 2 others")
    }

    /// A meeting is its folder; asking about it is a new conversation with
    /// its two files attached and the first words typed.
    @Test func askingAboutAMeetingAttachesItsNotesAndTranscript() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-ask-\(UUID().uuidString)")
            .appendingPathComponent("2026-11-11-1726")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        try "notes".write(to: dir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        try "[00:01] you: hello".write(to: dir.appendingPathComponent("transcript.txt"), atomically: true, encoding: .utf8)

        var r = MeetingRecord(startedAt: Date(timeIntervalSince1970: 1_700_000_000), durationSeconds: 60, folder: dir.path)
        r.summaryFile = "summary.md"
        r.notes = MeetingNotes(title: "Pricing review", summary: "s")
        #expect(MeetingAsk.files(r).map(\.lastPathComponent) == ["summary.md", "transcript.txt"])
        #expect(MeetingAsk.opening(r).hasPrefix("About my meeting “Pricing review” on "))
        #expect(MeetingAsk.opening(r).hasSuffix(": "))

        // No notes yet: the transcript alone. A file that is not there is not offered.
        r.summaryFile = nil
        #expect(MeetingAsk.files(r).map(\.lastPathComponent) == ["transcript.txt"])
        // A name that tries to leave the folder is taken as a file name in it.
        r.summaryFile = "../../etc/passwd"
        #expect(MeetingAsk.files(r).allSatisfy { $0.path.hasPrefix(dir.path) })
    }
}

@Suite struct LivePanel {

    private func seg(_ a: Double, _ b: Double, _ who: Speaker, _ text: String) -> Segment {
        Segment(start: a, end: b, speaker: who, text: text)
    }

    @Test func aTurnOfSpeechIsOneBlockWithItsSpeakerSaidOnce() {
        let blocks = LiveTranscript.blocks([
            seg(0, 3, .you, "Shall we start."),
            seg(3.5, 6, .you, "I have the numbers."),
            seg(7, 9, .them(2), "Go ahead."),
            seg(10, 12, .you, "Thanks."),
        ])
        #expect(blocks.map(\.text) == ["Shall we start. I have the numbers.", "Go ahead.", "Thanks."])
        #expect(blocks.map(\.speaker) == [.you, .them(2), .you])
        #expect(blocks.map(\.start) == [0, 7, 10])
        #expect(blocks.map(\.id) == [0, 1, 2])
    }

    @Test func aLongSilenceStartsANewParagraphForTheSameSpeaker() {
        let blocks = LiveTranscript.blocks([seg(0, 3, .you, "One."), seg(40, 42, .you, "Two.")])
        #expect(blocks.map(\.text) == ["One.", "Two."])
    }

    /// The words still arriving are their own dim block, never merged into
    /// what has settled — so what may change is always told apart.
    @Test func theWordsStillArrivingAreADimTail() {
        let blocks = LiveTranscript.blocks([seg(0, 3, .them(1), "We agreed on Friday.")],
                                           preview: [seg(3.2, 4, .them(1), "and I will")])
        #expect(blocks.map(\.provisional) == [false, true])
        #expect(blocks[1].text == "and I will")
        #expect(LiveTranscript.blocks([], preview: []).isEmpty)
    }

    @Test func speakersAreNamedPlainly() {
        #expect(LiveTranscript.who(.you) == "You")
        #expect(LiveTranscript.who(.them(nil)) == "Them")
        #expect(LiveTranscript.who(.them(3)) == "Speaker 3")
    }

    /// Scrolling back to read is not undone by the next line.
    @Test func itFollowsTheEndUntilThePersonLeavesIt() {
        // At the end: follows.
        #expect(LiveTranscript.follows(distanceFromEnd: 0, was: false))
        // A new line pushed the end 40 pt away: still following.
        #expect(LiveTranscript.follows(distanceFromEnd: 40, was: true))
        // The person scrolled up a screen: stops, and stays stopped as
        // lines keep arriving.
        #expect(!LiveTranscript.follows(distanceFromEnd: 200, was: true))
        #expect(!LiveTranscript.follows(distanceFromEnd: 40, was: false))
        // Back at the bottom: follows again.
        #expect(LiveTranscript.follows(distanceFromEnd: 10, was: false))
    }
}

@Suite struct AskingAcrossMeetings {

    private func meeting(_ base: URL, _ name: String, _ at: Double, notes: String?) throws -> MeetingRecord {
        let folder = base.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var r = MeetingRecord(startedAt: Date(timeIntervalSince1970: at), durationSeconds: 1800,
                              folder: folder.path, speakers: [], summarised: notes != nil)
        if let notes {
            try notes.write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
            r.summaryFile = "summary.md"
        }
        return r
    }

    @Test func theDigestIsEveryMeetingsNotesNewestFirst() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("moe-ask-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let old = try meeting(base, "a", 1_000_000, notes: "# Old\nwe chose blue")
        let none = try meeting(base, "b", 2_000_000, notes: nil)
        let new = try meeting(base, "c", 3_000_000, notes: "# New\nwe chose green")
        let (text, count) = MeetingAsk.digest([old, none, new])
        #expect(count == 2)
        let green = try #require(text.range(of: "we chose green")), blue = try #require(text.range(of: "we chose blue"))
        #expect(green.lowerBound < blue.lowerBound)
        #expect(text.contains("Folder: \(new.folder)"))
        #expect(text.hasPrefix("# Notes from 2 of my meetings"))
        // The cap keeps the newest and says how many it kept.
        let capped = MeetingAsk.digest([old, new], maxCharacters: 150)
        #expect(capped.count == 1 && capped.text.contains("green"))
        #expect(MeetingAsk.digest([none]).count == 0)
    }

    @Test func theOpeningSaysWhichMeetings() {
        #expect(MeetingAsk.openingForMany(12, matching: "") == "Across my last 12 meetings: ")
        #expect(MeetingAsk.openingForMany(3, matching: " pricing ") == "Across my 3 meetings that mention \u{201C}pricing\u{201D}: ")
    }
}
