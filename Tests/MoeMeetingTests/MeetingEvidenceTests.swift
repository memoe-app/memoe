import Foundation
import Testing
@testable import MoeMeeting

@Suite struct ActionItemEvidence {

    private let transcript = """
    [00:05] you: Morning, can everyone hear me?
    [02:10] them (speaker 2): The pricing sheet still has last quarter's break on it.
    [12:34] you: Fine, I'll redo the pricing sheet with the new break and send it round by Friday.
    [14:02] Dana: I can check the invoices against the volume numbers.
    [1:02:03] you: Thanks all.
    """

    @Test func transcriptLinesAreRead() {
        let lines = MeetingEvidence.lines(transcript)
        #expect(lines.count == 5)
        #expect(lines[2].start == 754 && lines[2].who == "you")
        #expect(lines[4].start == 3723)
    }

    @Test func aStepFindsTheLineItWasAgreedOn() {
        let lines = MeetingEvidence.lines(transcript)
        let item = MeetingNotes.ActionItem(who: "you", what: "Send the revised pricing sheet with the new break", when: "Friday")
        let found = MeetingEvidence.find(item, in: lines)
        // Both lines mention the sheet and the break; the owner's wins.
        #expect(found?.start == 754)
        let dana = MeetingNotes.ActionItem(who: "Dana", what: "Check invoices against volume numbers", when: "")
        #expect(MeetingEvidence.find(dana, in: lines)?.who == "Dana")
    }

    @Test func noPlainMatchMeansNoQuote() {
        let lines = MeetingEvidence.lines(transcript)
        let item = MeetingNotes.ActionItem(who: "you", what: "Book the offsite venue", when: "")
        #expect(MeetingEvidence.find(item, in: lines) == nil)
        let attached = MeetingEvidence.attach([item], to: lines)
        #expect(attached[0].quote == nil && attached[0].said == nil)
    }

    @Test func thePageShowsTheTimeAndTheLine() {
        var item = MeetingNotes.ActionItem(who: "you", what: "Send the sheet", when: "")
        item.said = 754; item.quote = "I'll send it round."
        let entry = MeetingPage.groups([item])[0].items[0]
        #expect(entry.evidence == "12:34 · \u{201C}I'll send it round.\u{201D}")
        // An old record without it still loads and shows nothing.
        let old = try? JSONDecoder().decode(MeetingNotes.ActionItem.self,
                                            from: Data(#"{"who":"you","what":"x","when":""}"#.utf8))
        #expect(old != nil && old?.quote == nil)
    }

    @Test func longLinesAreCutAtAWord() {
        let long = String(repeating: "word ", count: 60)
        let q = MeetingEvidence.quote(long)
        #expect(q.count <= 161 && q.hasSuffix("…"))
    }
}
