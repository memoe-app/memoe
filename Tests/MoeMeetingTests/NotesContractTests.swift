import Foundation
import Testing
@testable import MoeMeeting

// The notes contract (docs/MEETING-ACCURACY.md, step 7): names, "you", or
// plainly nobody — never a voice's number — and an owner only as sure as
// the meeting makes it. Invented notes and names throughout. Each guard was
// reverted once and seen red; the revert is named on the test.

struct NotesContractTests {

    /// Voice 1 named by the call's light, voice 2 by the invite's one-to-one
    /// guess, voice 3 never named.
    private let names = SpeakerNameBook(names: [
        SpeakerName(speaker: 1, name: "Dana Roe", confidence: .likely, source: .platform),
        SpeakerName(speaker: 2, name: "Lee Park", confidence: .likely, source: .calendar),
        SpeakerName(speaker: 3, candidates: ["Lee Park", "Kim Ash"], confidence: .unsure, source: .calendar),
    ])

    private var notes: MeetingNotes {
        MeetingNotes(
            title: "Launch check with speaker 3",
            summary: "You and them (speaker 1) reviewed the launch. Speaker 3 raised the budget.",
            decisions: ["Ship on the 14th, as speaker 2 proposed"],
            actionItems: [
                MeetingNotes.ActionItem(who: "them (speaker 3)", what: "Send the deck to speaker 1", when: ""),
                MeetingNotes.ActionItem(who: "them (speaker 1)", what: "Book the room", when: "Friday"),
                MeetingNotes.ActionItem(who: "you", what: "Write the brief", when: ""),
                MeetingNotes.ActionItem(who: "Lee Park", what: "Check the numbers", when: ""),
                MeetingNotes.ActionItem(who: "Morgan", what: "Call the vendor", when: ""),
                MeetingNotes.ActionItem(who: "Kim", what: "Draft the post", when: ""),
                MeetingNotes.ActionItem(who: "", what: "Fix the build", when: ""),
            ],
            todos: ["speaker 3 wants monitoring"],
            openQuestions: ["Does Speaker #3 have the budget?"],
            topics: [MeetingNotes.Topic(heading: "Speaker 3's budget", points: ["speaker 1 asked about it."])])
    }

    private var enforced: MeetingNotes {
        NotesContract.enforce(notes, names: names, transcript: "[00:10] you: thanks Kim, can you draft it",
                              invited: ["Lee Park", "Kim Ash"], youName: "Owner Person")
    }

    /// The validator finds every number; after the contract there are none.
    /// Revert: `enforce` returning `notes` unchanged → violations remain. Red.
    @Test func noVoiceNumberSurvives() {
        #expect(NotesContract.violations(notes).count >= 7)
        #expect(NotesContract.violations(enforced).isEmpty)
        let md = enforced.markdown(date: Date(timeIntervalSince1970: 0), duration: 600)
        #expect(!NotesContract.mentionsAVoiceNumber(md))
    }

    @Test func aNamedVoiceIsItsNameAndAnUnnamedOneIsSomeone() {
        let n = enforced
        #expect(n.title == "Launch check with someone on the call")
        #expect(n.summary == "You and Dana Roe reviewed the launch. Someone on the call raised the budget.")
        #expect(n.decisions == ["Ship on the 14th, as Lee Park proposed"])
        #expect(n.todos == ["Someone on the call wants monitoring"])
        #expect(n.openQuestions == ["Does someone on the call have the budget?"])
        #expect(n.topics.first?.heading == "Someone on the call's budget")
        #expect(n.topics.first?.points == ["Dana Roe asked about it."])
        #expect(n.actionItems[0].what == "Send the deck to Dana Roe")
    }

    /// Revert: `confidence(of:)` returning `.likely` for every source →
    /// the light's name is no longer sure. Red.
    @Test func everyOwnerCarriesAConfidence() {
        let items = enforced.actionItems
        #expect(items.map(\.ownerConfidence) == [.unsure, .sure, .sure, .likely, .unsure, .likely, .unsure])
        // A light-named voice's number becomes its name.
        #expect(items[1].who == "Dana Roe")
        // An unnamed voice keeps its reference for a later naming to follow.
        #expect(items[0].who == "them (speaker 3)")
    }

    /// Unsure says so plainly: never a number, never the guess. Revert: the
    /// `ownerConfidence == .unsure` check in `owner` → "Morgan" is shown. Red.
    @Test func anUnsureOwnerIsSomeoneOnTheCall() {
        let items = enforced.actionItems
        #expect(items.map(\.owner) == ["", "Dana Roe", "You", "Lee Park", "", "Kim", ""])
        #expect(items[0].line == "- **Someone on the call**: Send the deck to Dana Roe")
        #expect(items[4].line == "- **Someone on the call**: Call the vendor")
        #expect(items[0].label == "Send the deck to Dana Roe")
    }

    /// The owner's own name is "you".
    @Test func theOwnersNameIsYou() {
        let n = NotesContract.enforce(
            MeetingNotes(title: "t", summary: "s", actionItems: [.init(who: "Owner Person", what: "x", when: "")]),
            names: names, youName: "Owner Person")
        #expect(n.actionItems[0].who == "you")
        #expect(n.actionItems[0].ownerConfidence == .sure)
    }

    /// An item written before the contract still never shows a number.
    /// Revert: the voice-number check in `owner` → "them (speaker 2)" is
    /// shown. Red.
    @Test func anOldRecordNeverShowsANumber() {
        let old = MeetingNotes.ActionItem(who: "them (speaker 2)", what: "Fix it", when: "")
        #expect(old.ownerConfidence == nil)
        #expect(old.owner == "")
        #expect(old.line == "- **Someone on the call**: Fix it")
        #expect(MeetingNotes.ActionItem(who: "speaker 4", what: "x", when: "").owner == "")
    }

    /// The last refusal: whatever reaches `summary.md` is scrubbed — a
    /// bookmark, a capture caption, a footer. Revert: `markdown` returning
    /// `md` unscrubbed → the bookmark keeps its number. Red.
    @Test func theSummaryFileIsScrubbedWhateverPathTheWordsTook() {
        let n = MeetingNotes(title: "t", summary: "s")
        let md = n.markdown(date: Date(timeIntervalSince1970: 0), duration: 60,
                            footer: ["speaker 2 dropped off at 10:00"])
        #expect(md.contains("Someone on the call dropped off"))
        #expect(!NotesContract.mentionsAVoiceNumber(md))
    }

    /// Text that is not a voice's number is left alone.
    @Test func otherNumbersAreLeftAlone() {
        #expect(NotesContract.scrub("The speakers cost $200") == "The speakers cost $200")
        #expect(NotesContract.scrub("loudspeaker 3 is broken") == "loudspeaker 3 is broken")
    }

    /// A rename later makes the owner sure.
    @Test func namingTheVoiceLaterMakesTheOwnerSure() {
        var record = MeetingRecord(startedAt: Date(timeIntervalSince1970: 0), durationSeconds: 60, folder: "/tmp/x")
        record.speakerNames = names.names
        record.notes = enforced
        let out = SpeakerRename.apply(record: record, transcript: "", summary: nil, speaker: 3, to: "Kim Ash")
        let item = out.record.notes?.actionItems[0]
        #expect(item?.who == "Kim Ash")
        #expect(item?.ownerConfidence == .sure)
        #expect(item?.owner == "Kim Ash")
    }
}
