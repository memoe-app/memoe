import Foundation
import Testing
@testable import MoeMeeting

/// The readable copy of a transcript (2026-12-03). The raw lines here are
/// the shapes Parakeet produced in the owner's meetings that morning.
struct TranscriptCleanupTests {

    @Test func rulesTakeOutFillersAndRepeatsAndNothingElse() {
        #expect(TranscriptCleanup.rules("so, um, we we should uh ship it") == "So, we should ship it")
        #expect(TranscriptCleanup.rules("um") == "um", "a line that is only filler is left as said")
        #expect(TranscriptCleanup.rules("I I think so") == "I think so")
        #expect(TranscriptCleanup.rules("that that is fine") == "That is fine")
        #expect(TranscriptCleanup.rules("No. Not now.") == "No. Not now.")
    }

    @Test func shortLinesNeverReachTheModel() {
        #expect(!TranscriptCleanup.worthAModel("Yeah."))
        #expect(!TranscriptCleanup.worthAModel("okay, thanks"))
        #expect(TranscriptCleanup.worthAModel("Is there a Mandel that does it"))
    }

    @Test func theRequestIsDataAndTheReplyMustMatchLineForLine() throws {
        let req = TranscriptCleanup.request(lines: ["a b c"], before: ["x"], terms: ["Wispr Flow"])
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(req.utf8)) as? [String: Any])
        #expect(obj["lines"] as? [String] == ["a b c"])
        #expect(obj["terms"] as? [String] == ["Wispr Flow"])
        #expect(TranscriptCleanup.parse(#"{"lines":["A","B"]}"#, count: 2) == ["A", "B"])
        #expect(TranscriptCleanup.parse("```json\n{\"lines\":[\"A\"]}\n```", count: 1) == ["A"])
        #expect(TranscriptCleanup.parse(#"{"lines":["A"]}"#, count: 2) == nil, "a missing line voids the reply")
        #expect(TranscriptCleanup.parse("Sure! Here you go.", count: 1) == nil)
    }

    @Test func aFixOfAMisheardWordIsTaken() {
        let raw = "Is there a Mandel that does it, or is it on-device?"
        let clean = "Is there a model that does it, or is it on-device?"
        #expect(TranscriptCleanup.accept(clean, raw: raw, terms: []) == nil)
        #expect(TranscriptCleanup.accept("How can we get up to par with what Wispr Flow transcribes?",
                                         raw: "How can we get up the part where the Wispr flow is transcribed?",
                                         terms: ["Wispr Flow"]) == nil)
    }

    @Test func whatShippedProductsGotWrongIsRefused() {
        let raw = "We should not ship this on Friday"
        #expect(TranscriptCleanup.accept("We should ship this on Friday.", raw: raw, terms: []) == .negation)
        #expect(TranscriptCleanup.accept("We should never not ship this on Friday.", raw: raw, terms: []) == .negation)
        #expect(TranscriptCleanup.accept("Sure, here is the cleaned line: we should not ship this on Friday.",
                                         raw: raw, terms: []) != nil)
        #expect(TranscriptCleanup.accept("", raw: raw, terms: []) == .empty)
        #expect(TranscriptCleanup.accept("Not Friday.", raw: raw, terms: []) == .shorter)
        #expect(TranscriptCleanup.accept("The team agreed that the release planned for the end of the week will not go out on Friday after all.",
                                         raw: raw, terms: []) != nil)
        #expect(TranscriptCleanup.accept("It costs 50 a month", raw: "it costs 15 a month", terms: []) == .number)
        #expect(TranscriptCleanup.accept("It costs 15 a month.", raw: "it costs 15 a month", terms: []) == nil)
    }

    @Test func theBookKeepsACleaningAcrossTheEndOfMeetingRedo() {
        var book = CleanBook()
        book.set("We should ship it.", for: "we should uh ship it")
        let live = [Segment(start: 0, end: 2, speaker: .you, text: "we should uh ship it")]
        let redone = [Segment(start: 0.1, end: 2.1, speaker: .you, text: "we should uh ship it"),
                      Segment(start: 3, end: 4, speaker: .you, text: "and then test")]
        #expect(book.apply(live).map(\.text) == ["We should ship it."])
        #expect(book.missing(redone).map(\.text) == ["and then test"])
        #expect(book.apply(redone).map(\.text) == ["We should ship it.", "and then test"])
    }
}

struct CleanBookReadableLineTests {
    @Test func theReadableCopyIsTheRecordLineForLine() {
        var book = CleanBook()
        book.set("Is there a model that does it?", for: "is there a Mandel that does it")
        #expect(CleanBook.readableLine("[01:02] Eli: is there a Mandel that does it", book: book)
                == "[01:02] Eli: Is there a model that does it?")
        #expect(CleanBook.readableLine("[01:05] Eli: something else", book: book) == "[01:05] Eli: something else")
        #expect(CleanBook.readableLine("# Notes", book: book) == "# Notes")
    }
}

struct CleanupPurposeTests {
    /// It runs every thirty seconds for a whole meeting: on an API key that
    /// is billed, so it is the cheapest model and never the person's own.
    @Test func cleanupStaysOnTheCheapestModel() {
        #expect(MeetingBrainPurpose.cleanup.usesCheapestModel)
        #expect(!MeetingBrainPurpose.cleanup.mayFallBackToChosenModel)
        #expect(MeetingBrainPurpose.scan.mayFallBackToChosenModel)
    }
}

struct RecordLinesTests {
    /// The record joins a speaker's pieces into one line; the book must be
    /// keyed by those lines or the page never finds a cleaned one
    /// (2026-12-03: six pieces cleaned, none shown).
    @Test func theBookIsKeyedByTheRecordsOwnLines() {
        let record = "[00:03] you: I'm testing off how uh you listen. Um I wonder\n[00:31] you: Success\n"
        let units = CleanBook.recordLines(record)
        #expect(units == ["I'm testing off how uh you listen. Um I wonder", "Success"])
        var book = CleanBook()
        book.set("I'm testing how you listen. I wonder", for: units[0])
        #expect(CleanBook.readableLine("[00:03] you: I'm testing off how uh you listen. Um I wonder", book: book)
                == "[00:03] you: I'm testing how you listen. I wonder")
    }
}
