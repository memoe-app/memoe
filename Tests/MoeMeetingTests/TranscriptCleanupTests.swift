import Foundation
import Testing
@testable import MoeMeeting

/// The readable copy of a transcript. Every line, name and term here is
/// invented; the shapes are the ones docs/MEETING-ACCURACY.md (step 9)
/// describes from the owner's meetings, never their words.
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
}

// MARK: - The request

struct CleanupRequestTests {
    static let context = CleanupContext(people: ["Rhea Talbot", "Shirley Vance"],
                                        terms: ["Rhea Talbot", "Rhea", "Talbot", "Orbitline"],
                                        glossary: ["Kestrel", "Quillmate"], title: "Orbitline weekly")

    @Test func theRequestIsDataWithIdsNamesAndTheTitle() throws {
        let req = TranscriptCleanup.request(units: [.init(id: "L4", text: "the quill mate build is red")],
                                            before: "earlier line", after: "later line",
                                            context: Self.context,
                                            earlier: [TranscriptEdit(from: "Ria", to: "Rhea", kind: .name)])
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(req.utf8)) as? [String: Any])
        let lines = try #require(obj["lines"] as? [[String: String]])
        #expect(lines == [["id": "L4", "text": "the quill mate build is red"]])
        #expect(obj["people"] as? [String] == ["Rhea Talbot", "Shirley Vance"])
        #expect(obj["meeting"] as? String == "Orbitline weekly")
        #expect(obj["before"] as? String == "earlier line")
        #expect(obj["after"] as? String == "later line")
        #expect((obj["fixed_earlier"] as? [[String: String]])?.first == ["from": "Ria", "to": "Rhea"])
        // Only the vocabulary that sounds like something in the lines.
        #expect(obj["vocabulary"] as? [String] == ["Quillmate"])
    }

    /// A neighbouring line is a window, never the transcript.
    @Test func theNeighboursAreAWindowNotTheTranscript() throws {
        let long = (1...200).map { "w\($0)" }.joined(separator: " ")
        let req = TranscriptCleanup.request(units: [.init(id: "L2", text: "a b c")], before: long, after: long,
                                            context: CleanupContext())
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(req.utf8)) as? [String: Any])
        let before = try #require(obj["before"] as? String), after = try #require(obj["after"] as? String)
        #expect(before.split(separator: " ").count == TranscriptCleanup.window)
        #expect(before.hasSuffix("w200"), "the words nearest the batch")
        #expect(after.split(separator: " ").count == TranscriptCleanup.window)
        #expect(after.hasPrefix("w1 "))
    }
}

// MARK: - The reply, as different providers' small models give it

struct CleanupReplyShapeTests {
    @Test func aPlainReply() throws {
        let r = try #require(TranscriptCleanup.parse(#"{"edits":[{"id":"L1","from":"Mandel","to":"model","kind":"sound-alike"}]}"#))
        #expect(r.edits == [.init(id: "L1", edit: .init(from: "Mandel", to: "model", kind: .soundAlike))])
        #expect(r.malformed == 0)
    }

    @Test func aFenceAndASentenceAround() throws {
        let r = try #require(TranscriptCleanup.parse("Here are the edits:\n```json\n{\"edits\":[{\"id\":\"L2\",\"from\":\"um,\",\"to\":\"\",\"kind\":\"filler\"}]}\n```"))
        #expect(r.edits.map(\.edit.kind) == [.filler])
    }

    /// Reasoning models put their thinking first, sometimes with braces in
    /// it; only what follows is the answer.
    @Test func aReasoningBlockFirst() throws {
        let reply = "<think>maybe {\"edits\":[{\"id\":\"L9\",\"from\":\"x\",\"to\":\"y\",\"kind\":\"name\"}]}</think>\n{\"edits\":[]}"
        let r = try #require(TranscriptCleanup.parse(reply))
        #expect(r.edits.isEmpty)
    }

    @Test func aBareArrayNumericIdsANullAndKindsSpeltTheirOwnWay() throws {
        let reply = #"[{"id":3,"from":"the the","to":null,"kind":"false start"},{"line":"L4","from":"eleven thirty","to":"11:30","kind":"Number/Time"}]"#
        let r = try #require(TranscriptCleanup.parse(reply))
        #expect(r.edits == [.init(id: "3", edit: .init(from: "the the", to: "", kind: .restart)),
                            .init(id: "L4", edit: .init(from: "eleven thirty", to: "11:30", kind: .number))])
    }

    @Test func nothingToChangeIsAnAnswerAndProseIsNot() {
        #expect(TranscriptCleanup.parse(#"{"edits":[]}"#)?.edits == [])
        #expect(TranscriptCleanup.parse("Sure! Nothing needs fixing.") == nil)
    }

    @Test func anItemThatIsNotAnEditCostsOnlyItself() throws {
        let reply = #"{"edits":[{"id":"L1","to":"x","kind":"name"},{"id":"L1","from":"a","to":"b","kind":"rephrase"},{"id":"L2","from":"Mandel","to":"model","kind":"misheard"}]}"#
        let r = try #require(TranscriptCleanup.parse(reply))
        #expect(r.malformed == 2)
        #expect(r.edits.map(\.id) == ["L2"])
    }
}

// MARK: - Each edit stands alone

struct CleanupEditTests {
    static let ctx = CleanupContext(people: ["Rhea Talbot", "Shirley Vance"],
                                    terms: ["Rhea Talbot", "Rhea", "Talbot", "Shirley Vance", "Shirley", "Vance", "Orbitline"],
                                    glossary: ["Quillmate"])

    func apply(_ line: String, _ edits: [TranscriptEdit]) -> TranscriptEdits.Applied {
        TranscriptEdits.apply(edits, to: line, context: Self.ctx)
    }

    @Test func aBadEditCostsOnlyItself() {
        let a = apply("We should not ship the Mandel on Friday",
                      [.init(from: "not ship", to: "ship", kind: .soundAlike),
                       .init(from: "Mandel", to: "model", kind: .soundAlike)])
        #expect(a.text == "We should not ship the model on Friday")
        #expect(a.refused == [.meaning])
        #expect(a.edits == [.init(from: "Mandel", to: "model", kind: .soundAlike)])
    }

    @Test func fromMustBeInTheLineWordForWord() {
        #expect(apply("the Mandel works", [.init(from: "mandel", to: "model", kind: .soundAlike)]).refused == [.notFound])
        #expect(apply("the Mandelbrot works", [.init(from: "Mandel", to: "model", kind: .soundAlike)]).refused == [.notFound],
                "a whole word, not part of one")
        // A curly apostrophe typed for a straight one still finds it.
        let a = apply("we don't have the, we don't have access", [.init(from: "we don\u{2019}t have the,", to: "", kind: .restart)])
        #expect(a.refused.isEmpty)
    }

    @Test func overlappingEditsTakeTheirWordsOnce() {
        let a = apply("ask Ria about it", [.init(from: "Ria", to: "Rhea", kind: .name),
                                           .init(from: "Ria about", to: "Rhea about", kind: .soundAlike)])
        #expect(a.text == "Ask Rhea about it")
        #expect(a.refused == [.overlap])
    }

    @Test func aLineGetsOnlyAFewSubstitutions() {
        let line = "cereal one cereal two cereal three cereal four"
        let a = apply(line, (0..<4).map { _ in .init(from: "cereal", to: "serial", kind: .soundAlike) })
        #expect(a.edits.count == 2)
        #expect(a.refused.filter { $0 == .budget }.count == 2)
    }
}

struct CleanupNameTests {
    let ctx = CleanupEditTests.ctx

    @Test func aNameLandsOnlyOnANameTheMeetingKnows() {
        #expect(TranscriptEdits.check(.init(from: "surely", to: "Shirley", kind: .name), context: ctx) == nil)
        #expect(TranscriptEdits.check(.init(from: "Ria's", to: "Rhea's", kind: .name), context: ctx) == nil)
        #expect(TranscriptEdits.check(.init(from: "surely", to: "Shelby", kind: .name), context: ctx) == .notAName)
    }

    @Test func theGlossaryCountsAsKnown() {
        #expect(TranscriptEdits.check(.init(from: "quill mate", to: "Quillmate", kind: .name), context: ctx) == nil)
    }

    @Test func aNameIsNotSwappedForADifferentOne() {
        #expect(TranscriptEdits.check(.init(from: "Gordon", to: "Rhea", kind: .name), context: ctx) == .notAlike)
    }

    @Test func aTermSpeltRightStaysSpeltRight() {
        #expect(TranscriptEdits.check(.init(from: "Shirley", to: "surely", kind: .soundAlike), context: ctx) == .term)
    }
}

struct CleanupSoundAlikeTests {
    let ctx = CleanupEditTests.ctx

    @Test func aSoundAlikeThatSoundsAlikeIsTaken() {
        #expect(TranscriptEdits.check(.init(from: "Mandel", to: "model", kind: .soundAlike), context: ctx) == nil)
        #expect(TranscriptEdits.check(.init(from: "cereal", to: "serial", kind: .soundAlike), context: ctx) == nil)
    }

    @Test func aSoundAlikeThatDoesNotIsRefused() {
        #expect(TranscriptEdits.check(.init(from: "Friday", to: "Monday", kind: .soundAlike), context: ctx) == .notAlike)
        #expect(TranscriptEdits.check(.init(from: "ship", to: "cancel", kind: .soundAlike), context: ctx) == .notAlike)
    }

    @Test func aSoundAlikeIsSmall() {
        #expect(TranscriptEdits.check(.init(from: "we could maybe look at the", to: "we could", kind: .soundAlike),
                                      context: ctx) == .tooBig)
    }

    @Test func aSoundAlikeNeverBringsInANameNobodyKnows() {
        #expect(TranscriptEdits.check(.init(from: "planning", to: "Planko", kind: .soundAlike), context: ctx) == .notAName)
        // A capital the line already had is not a new name.
        #expect(TranscriptEdits.check(.init(from: "Happy Sonnet", to: "Happy Sunday", kind: .soundAlike), context: ctx) == nil)
    }

    @Test func aSoundAlikeNeverChangesANegationOrANumber() {
        #expect(TranscriptEdits.check(.init(from: "no", to: "know", kind: .soundAlike), context: ctx) == .meaning)
        #expect(TranscriptEdits.check(.init(from: "for", to: "four", kind: .soundAlike), context: ctx) == .meaning)
    }
}

struct CleanupRestartTests {
    let ctx = CleanupEditTests.ctx

    /// The false start that cost the whole line under the old negation
    /// count: deleting it removes one "can't", which is said again.
    @Test func aFalseStartWithANegationSaidAgainIsTaken() {
        let a = TranscriptEdits.apply([.init(from: "we can't ship the,", to: "", kind: .restart)],
                                      to: "we can't ship the, we can't ship it today", context: ctx)
        #expect(a.text == "We can't ship it today")
    }

    @Test func aRestartNeverTakesANegationThatIsNotSaidAgain() {
        let a = TranscriptEdits.apply([.init(from: "not", to: "", kind: .restart)],
                                      to: "we should not ship this on Friday", context: ctx)
        #expect(a.refused == [.meaning])
    }

    @Test func aRestartOnlyDeletes() {
        #expect(TranscriptEdits.check(.init(from: "we we", to: "we all", kind: .restart), context: ctx) == .addsWords)
    }

    @Test func aRestartIsWhatIsSaidAgain() {
        let a = TranscriptEdits.apply([.init(from: "the budget is", to: "", kind: .restart)],
                                      to: "the budget is fine for the quarter", context: ctx)
        #expect(a.refused == [.notRepeated])
    }
}

struct CleanupFillerPunctuationNumberTests {
    let ctx = CleanupEditTests.ctx

    @Test func aFillerIsOnlyFiller() {
        #expect(TranscriptEdits.check(.init(from: "so, you know, we", to: "so, we", kind: .filler), context: ctx) == nil)
        #expect(TranscriptEdits.check(.init(from: "the budget review", to: "the review", kind: .filler), context: ctx) == .notFiller)
    }

    @Test func punctuationChangesNoWord() {
        #expect(TranscriptEdits.check(.init(from: "on device", to: "on-device", kind: .punctuation), context: ctx) == nil)
        #expect(TranscriptEdits.check(.init(from: "its done", to: "It's done.", kind: .punctuation), context: ctx) == nil)
        #expect(TranscriptEdits.check(.init(from: "ship", to: "skip", kind: .punctuation), context: ctx) == .notPunctuation)
    }

    /// "11 30" written "11:30" was refused by the old digit-set check.
    @Test func aTimeOrNumberKeepsItsValue() {
        #expect(TranscriptEdits.check(.init(from: "11 30", to: "11:30", kind: .number), context: ctx) == nil)
        #expect(TranscriptEdits.check(.init(from: "eleven thirty", to: "11:30", kind: .number), context: ctx) == nil)
        #expect(TranscriptEdits.check(.init(from: "fifteen percent", to: "15%", kind: .number), context: ctx) == nil)
        #expect(TranscriptEdits.check(.init(from: "twenty five", to: "25", kind: .number), context: ctx) == nil)
        #expect(TranscriptEdits.check(.init(from: "11 30", to: "12:30", kind: .number), context: ctx) == .value)
        #expect(TranscriptEdits.check(.init(from: "fifteen", to: "50", kind: .number), context: ctx) == .value)
    }

    @Test func aNumberEditBringsNoOtherWords() {
        #expect(TranscriptEdits.check(.init(from: "three", to: "3 pm", kind: .number), context: ctx) == nil)
        #expect(TranscriptEdits.check(.init(from: "at eleven", to: "11", kind: .number), context: ctx) == .value)
        #expect(TranscriptEdits.check(.init(from: "eleven", to: "11 tomorrow", kind: .number), context: ctx) == .value)
    }
}

// MARK: - One spelling per name

struct CleanupConsistencyTests {
    let ctx = CleanupContext(people: ["Rhea Talbot", "Marek Osei", "Ari Lund"],
                             terms: ["Rhea Talbot", "Rhea", "Marek Osei", "Marek", "Ari Lund", "Ari", "Orbitline"])
    let common: (String) -> Bool = { ["mark"].contains($0) }

    @Test func aSecondSpellingOfANameOnTheCallIsUnified() {
        let lines = ["Thanks Rhia.", "Rhia's numbers look fine.", "Rhea agreed."]
        let c = TranscriptConsistency.changes(lines: lines, context: ctx, evidence: [], isCommonWord: common)
        #expect(c == [.init(variant: "Rhia", canonical: "Rhea")])
        let (text, edits) = TranscriptConsistency.apply(c, to: lines[1])
        #expect(text == "Rhea's numbers look fine.")
        #expect(edits == [.init(from: "Rhia", to: "Rhea", kind: .name, by: "consistency")])
    }

    @Test func anEverydayWordIsNeverAVariant() {
        let c = TranscriptConsistency.changes(lines: ["Mark it as done, Marek."], context: ctx, evidence: [], isCommonWord: common)
        #expect(c.isEmpty)
    }

    @Test func aWordAlsoWrittenLowerCaseIsNotAName() {
        let c = TranscriptConsistency.changes(lines: ["Rhia said so.", "the rhia plant"], context: ctx, evidence: [],
                                              isCommonWord: common)
        #expect(c.isEmpty)
    }

    @Test func aFixMadeOnceIsMadeEverywhere() {
        let lines = ["Corey will send it.", "Ask Corey."]
        #expect(TranscriptConsistency.changes(lines: lines, context: ctx, evidence: [], isCommonWord: common).isEmpty,
                "not alike enough to unify on spelling alone")
        let c = TranscriptConsistency.changes(lines: lines, context: ctx,
                                              evidence: [.init(from: "Corey", to: "Ari", kind: .name)], isCommonWord: common)
        #expect(c == [.init(variant: "Corey", canonical: "Ari")])
    }

    @Test func aNameOnTheCallIsNeverAVariantOfAnother() {
        let ctx2 = CleanupContext(people: ["Rhea Talbot", "Rhia Lund"], terms: ["Rhea", "Rhia"])
        // Even when one edit made that mistake once.
        let c = TranscriptConsistency.changes(lines: ["Rhia and Rhea"], context: ctx2,
                                              evidence: [.init(from: "Rhia", to: "Rhea", kind: .name)],
                                              isCommonWord: common)
        #expect(c.isEmpty)
    }

    @Test func aSpellingLikeTwoNamesIsLeftAlone() {
        let ctx2 = CleanupContext(people: ["Dana Holt", "Dina Park"], terms: ["Dana", "Dina"])
        let c = TranscriptConsistency.changes(lines: ["Dena said so."], context: ctx2, evidence: [], isCommonWord: common)
        #expect(c.isEmpty)
    }
}

// MARK: - The run: batches, gaps and retries, against a stub brain

/// A brain that answers from a script, and records what it was asked.
final class EditScriptBrain: MeetingBrain, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String]
    private(set) var asked: [String] = []
    let delay: Double
    init(_ replies: [String], delay: Double = 0) { self.replies = replies; self.delay = delay }
    func complete(system: String, user: String) async throws -> String {
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        lock.lock(); defer { lock.unlock() }
        asked.append(user)
        return replies.isEmpty ? #"{"edits":[]}"# : replies.removeFirst()
    }
}

struct CleanupRunTests {
    let units: [TranscriptCleanup.Unit] = [
        .init(id: "L1", text: "is there a Mandel for it"),
        .init(id: "L2", text: "okay so we just ship it on Friday"),
        .init(id: "L3", text: "the cereal number is on the box"),
        .init(id: "L4", text: "and the build is green again today"),
    ]

    /// No line-count contract: a reply with edits for some lines answers
    /// all of them, and an id it made up costs nothing.
    @Test func aLineTheReplyLeavesOutIsAnsweredUnchanged() async {
        let brain = EditScriptBrain([#"{"edits":[{"id":"L1","from":"Mandel","to":"model","kind":"sound-alike"},{"id":"L3","from":"cereal","to":"serial","kind":"sound-alike"},{"id":"L9","from":"x","to":"y","kind":"filler"}]}"#])
        let o = await TranscriptCleanupRun.clean(units, before: nil, after: nil, context: CleanupContext(),
                                                 brain: brain, deadline: 5)
        #expect(o.unanswered.isEmpty)
        #expect(o.cleaned["L1"]?.text == "Is there a model for it")
        #expect(o.cleaned["L2"]?.text == "okay so we just ship it on Friday")
        #expect(o.cleaned["L3"]?.text == "The serial number is on the box")
        #expect(o.strays == 1)
    }

    @Test func anUnreadableReplyIsAskedAgainHalved() async {
        let brain = EditScriptBrain(["I'm sorry, I can't help with that.",
                                   #"{"edits":[{"id":"L1","from":"Mandel","to":"model","kind":"sound-alike"}]}"#,
                                   #"{"edits":[]}"#])
        let o = await TranscriptCleanupRun.clean(units, before: "b", after: "a", context: CleanupContext(),
                                                 brain: brain, deadline: 5)
        #expect(o.retries == 1)
        #expect(o.requests == 3)
        #expect(o.unanswered.isEmpty)
        #expect(o.cleaned["L1"]?.text == "Is there a model for it")
    }

    @Test func aLateReplyLeavesItsLinesAsTheRulesMadeThem() async {
        let brain = EditScriptBrain([], delay: 2)
        let o = await TranscriptCleanupRun.clean(Array(units.prefix(1)), before: nil, after: nil,
                                                 context: CleanupContext(), brain: brain, deadline: 0.2)
        #expect(o.unanswered == ["L1"])
        #expect(o.cleaned.isEmpty)
    }

    @Test func batchesAreBoundedByLinesAndWords() {
        let many = (1...30).map { TranscriptCleanup.Unit(id: "L\($0)", text: "a b c d e") }
        #expect(TranscriptCleanupRun.batches(many).map(\.count) == [12, 12, 6])
        let long = (1...3).map { TranscriptCleanup.Unit(id: "L\($0)", text: Array(repeating: "w", count: 300).joined(separator: " ")) }
        #expect(TranscriptCleanupRun.batches(long).map(\.count) == [1, 1, 1])
    }
}

// MARK: - The book

struct CleanBookTests {
    @Test func aBookFromBeforeEditsStillReads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cleanbook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"lines":{"is there a Mandel":"Is there a model?"}}"#.utf8)
            .write(to: dir.appendingPathComponent(CleanBook.file))
        #expect(CleanBook.load(dir).clean("is there a Mandel") == "Is there a model?")
    }

    @Test func theEditsAreKeptBesideTheLineForAnAudit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cleanbook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var book = CleanBook()
        let e = TranscriptEdit(from: "Mandel", to: "model", kind: .soundAlike)
        book.set("Is there a model", for: "is there a Mandel", edits: [e])
        book.count([.notAlike, .notAlike, .meaning])
        book.save(dir)
        let back = CleanBook.load(dir)
        #expect(back.edits["is there a Mandel"] == [e])
        #expect(back.refused == ["notAlike": 2, "meaning": 1])
        #expect(back == book)
    }

    @Test func theReadableCopyIsTheRecordLineForLine() {
        var book = CleanBook()
        book.set("Is there a model that does it?", for: "is there a Mandel that does it")
        #expect(CleanBook.readableLine("[01:02] Rhea: is there a Mandel that does it", book: book)
                == "[01:02] Rhea: Is there a model that does it?")
        #expect(CleanBook.readableLine("[01:05] Rhea: something else", book: book) == "[01:05] Rhea: something else")
        #expect(CleanBook.readableLine("# Notes", book: book) == "# Notes")
        #expect(CleanBook.recordLines("[00:03] you: I wonder\n[00:31] you: Success\n") == ["I wonder", "Success"])
    }

    @Test func afterTheMeetingOnlyTheRecordsLinesAreKept() {
        var book = CleanBook()
        book.set("A live piece", for: "a live piece")
        book.set("The record line", for: "the record line")
        book.keep(only: ["the record line"])
        #expect(book.lines == ["the record line": "The record line"])
    }
}

// MARK: - What the cleanup knows, and what it costs

struct CleanupContextTests {
    @Test func theNamesOnTheCallAreItsContext() {
        let invite = [MeetingAttendee(name: "rhea.talbot@example.com", email: "rhea.talbot@example.com"),
                      MeetingAttendee(name: "Marek Osei", email: "m@example.com")]
        let c = CleanupContext.build(attendees: invite, title: "Orbitline weekly", named: ["Ari Lund", "you"],
                                     roster: ["Dana Holt"], owner: "Shirley Vance")
        #expect(c.people == ["Rhea Talbot", "Marek Osei", "Dana Holt", "Ari Lund", "Shirley Vance"])
        #expect(c.terms.contains("Orbitline"))
        #expect(c.terms.contains("Dana Holt"), "a roster name is a term")
        #expect(c.title == "Orbitline weekly")
    }
}

struct CleanupPurposeTests {
    /// It runs every few seconds for a whole meeting: on an API key that
    /// is billed, so it is the cheapest model and never the person's own.
    @Test func cleanupStaysOnTheCheapestModel() {
        #expect(MeetingBrainPurpose.cleanup.usesCheapestModel)
        #expect(!MeetingBrainPurpose.cleanup.mayFallBackToChosenModel)
        #expect(MeetingBrainPurpose.scan.mayFallBackToChosenModel)
    }

    /// Each request carries its own window; a session would carry the
    /// whole transcript so far in its history.
    @Test func eachCleanupRequestIsItsOwnSession() {
        #expect(!MeetingBrainPurpose.cleanup.isContinuous)
        #expect(MeetingBrainPurpose.scan.isContinuous)
    }
}
