import Foundation
import Testing
@testable import MoeMeeting

// One list, yours first (2026-12-17): the owner's own agreed items ranked
// and capped, what was asked of him set apart, everyone else's folded after.
// Every name, task and transcript here is invented.

private func item(_ who: String, _ what: String, _ when: String = "",
                  _ status: MeetingNotes.ActionItem.Status? = nil, _ importance: Int? = nil) -> MeetingNotes.ActionItem {
    MeetingNotes.ActionItem(who: who, what: what, when: when, status: status, importance: importance)
}

@Suite struct NextStepsTests {

    // MARK: Asked is not agreed

    @Test func statusAndImportanceAreReadHoweverTheModelSpellsThem() throws {
        let n = try #require(MeetingNotes.parse("""
        {"title": "T", "summary": "S", "action_items": [
          {"who": "you", "what": "Draft the onboarding checklist", "when": "", "status": "agreed", "importance": 3},
          {"who": "you", "what": "Look at the invoice export, Priya asked", "when": "", "status": "asked", "importance": "2"},
          {"who": "Priya", "what": "Rebook the venue", "when": "Monday", "status": "requested", "importance": "low"},
          {"who": "Omar", "what": "Ship the patch", "when": "", "status": "whatever", "importance": 9},
          {"who": "Omar", "what": "Write the release note", "when": ""}
        ]}
        """))
        let a = n.actionItems
        #expect(a.map(\.status) == [.agreed, .asked, .asked, nil, nil])
        #expect(a.map(\.importance) == [3, 2, 1, 3, nil])
        #expect(a[0].isYours && !a[1].isYours)
        #expect(a[1].isAsked && a[1].owner == "You")
        #expect(a[4].weight == 2, "an absent importance is ordinary")
    }

    @Test func theLiveScanReadsStatusToo() {
        let found = ActionItemScan.parse(#"{"actions":[{"who":"you","what":"Send the draft budget","when":"","status":"asked"}]}"#)
        #expect(found.first?.status == .asked)
    }

    /// The rule is in both prompts, the final notes' and the live scan's.
    @Test func bothPromptsCarryTheAskedOrAgreedRule() {
        for prompt in [MeetingSummaryPrompt.system, ActionItemScan.system] {
            #expect(prompt.contains(AskedOrAgreed.rule))
            #expect(prompt.contains(AskedOrAgreed.trivia))
            #expect(prompt.contains("\"status\""))
        }
        #expect(MeetingSummaryPrompt.system.contains("\"importance\""))
    }

    /// Asked at one moment and agreed later is one task, agreed.
    @Test func aLaterYesTurnsAnAskIntoAnAgreement() {
        let merged = ActionItemScan.merge([item("you", "Review the vendor contract draft", "", .asked)],
                                          [item("you", "review the vendor contract draft", "Friday", .agreed, 3)])
        #expect(merged.count == 1)
        #expect(merged[0].status == .agreed)
        #expect(merged[0].importance == 3)
    }

    // MARK: One list, yours first

    private var busyMeeting: MeetingNotes {
        MeetingNotes(title: "Stand-up", summary: "S", actionItems: [
            item("Priya", "Rebook the venue", "Monday", .agreed, 2),
            item("you", "Minor: rename the shared folder", "", .agreed, 1),
            item("you", "Send the pricing sheet to Omar", "Friday", .agreed, 3),
            item("you", "Check the export numbers", "", .agreed, 2),
            item("you", "Review the vendor contract draft", "", .asked, 2),
            item("you", "Book the user interviews", "", .agreed, 2),
            item("Omar", "Ship the patch", "", .agreed, 3),
            item("you", "Write up the hiring plan", "", .agreed, 3),
            item("", "Clean the backlog", "", .agreed, 2),
            item("you", "Update the roadmap slide", "", .agreed, 2),
            item("you", "Order the new monitors", "", .agreed, 1),
            item("Priya", "Call the caterer", "", .asked, 2),
        ], todos: ["Monitoring for the nightly job", "send the pricing sheet to Omar"])
    }

    @Test func yoursAreRankedAndCappedAndTheRestFold() {
        let s = NextSteps(busyMeeting)
        // Seven of his own, most important first, the notes' order within one weight.
        #expect(s.yours.map(\.text) == [
            "Send the pricing sheet to Omar — by Friday", "Write up the hiring plan",
            "Check the export numbers", "Book the user interviews", "Update the roadmap slide",
            "Minor: rename the shared folder", "Order the new monitors"])
        #expect(s.shown.count == NextSteps.shownLimit)
        #expect(s.folded.map(\.text) == ["Minor: rename the shared folder", "Order the new monitors"])
        // Never dropped: every one of his is in one of the two.
        #expect(s.shown.count + s.folded.count == 7)
        #expect(s.asked.map(\.text) == ["Review the vendor contract draft"])
        // Others by person in order of appearance, an unknown owner after,
        // what nobody took last — without the to-do his item already covers.
        #expect(s.others.map(\.who) == ["Priya", "Omar", NextSteps.someone, NextSteps.nobody])
        #expect(s.others[0].steps.map(\.text) == ["Rebook the venue — by Monday", "Call the caterer (asked, not agreed)"])
        #expect(s.others.last?.steps.map(\.text) == ["Monitoring for the nightly job"])
        #expect(s.restLine == "2 more of yours · 1 asked of you · 5 for others")
    }

    @Test func theMarkdownIsOneListYoursFirst() {
        let md = busyMeeting.markdown(date: Date(timeIntervalSince1970: 0), duration: 600)
        let yours = md.range(of: "## Your next steps\n\n- Send the pricing sheet to Omar — by Friday\n")
        let more = md.range(of: "**2 more of yours**\n\n- Minor: rename the shared folder\n- Order the new monitors")
        let asked = md.range(of: "## Asked of you\n\n")
        let rest = md.range(of: "## Everyone else\n\n- **Priya**: Rebook the venue — by Monday; Call the caterer (asked, not agreed)\n")
        #expect(yours != nil && more != nil && asked != nil && rest != nil)
        if let yours, let more, let asked, let rest {
            #expect(yours.lowerBound < more.lowerBound && more.lowerBound < asked.lowerBound
                    && asked.lowerBound < rest.lowerBound)
        }
        #expect(md.contains("- **Nobody took these**: Monitoring for the nightly job\n"))
        // The two parallel lists are gone.
        #expect(!md.contains("## Action items") && !md.contains("## To do"))
        // Exactly five lines under his heading before the fold.
        let section = md.components(separatedBy: "## Your next steps\n\n")[1].components(separatedBy: "\n\n")[0]
        #expect(section.split(separator: "\n").count == 5)
    }

    @Test func aToDoThatAnOwnedItemCoversIsDropped() {
        let items = [item("you", "Send the pricing sheet to Omar", "Friday")]
        #expect(NextSteps.unclaimed(["send pricing sheet to Omar", "Monitoring for the nightly job",
                                     "monitoring for the nightly job"], against: items)
                == ["Monitoring for the nightly job"])
    }

    /// Saved in reading order, whatever order the model wrote them in.
    @Test func settlingOrdersMergesAndDedupes() {
        let settled = NextSteps.settle(busyMeeting)
        let a = settled.actionItems
        #expect(a.first?.what == "Send the pricing sheet to Omar")
        let firstAsked = a.firstIndex { $0.owner == "You" && $0.isAsked }!
        let firstOther = a.firstIndex { $0.owner != "You" }!
        #expect(a[..<firstAsked].allSatisfy { $0.isYours })
        #expect(firstAsked < firstOther)
        #expect(a[firstOther...].allSatisfy { $0.owner != "You" })
        #expect(settled.todos == ["Monitoring for the nightly job"])
    }

    @Test func theLiveGroupsSetAsksApart() {
        let groups = MeetingPage.groups([item("Omar", "Ship the patch"),
                                         item("you", "Review the vendor contract draft", "", .asked),
                                         item("you", "Book the user interviews", "", .agreed)])
        #expect(groups.map(\.who) == ["You", MeetingPage.askedOfYou, "Omar"])
    }

    // MARK: Older records

    /// A `meeting.json` from before status and importance: it loads, every
    /// item agreed and ordinary, the to-dos in the one list.
    @Test func anOldRecordStillReadsAndRenders() throws {
        let json = """
        {"startedAt": "2026-10-01T09:00:00Z", "durationSeconds": 1200, "folder": "/tmp/none",
         "transcriptFile": "transcript.txt", "summarised": true, "speakers": [1],
         "notes": {"title": "Old sync", "summary": "S", "decisions": [], "open_questions": [],
                   "todos": ["Clean up the staging bucket"],
                   "action_items": [{"who": "Omar", "what": "Send the logs", "when": ""},
                                    {"who": "you", "what": "Draft the reply to the auditor", "when": "Tuesday",
                                     "reminded": true}]}}
        """
        let record = try MeetingRecord.decoder().decode(MeetingRecord.self, from: Data(json.utf8))
        let notes = try #require(record.notes)
        #expect(notes.actionItems.allSatisfy { $0.status == nil && $0.importance == nil })
        let s = NextSteps(notes)
        #expect(s.yours.map(\.text) == ["Draft the reply to the auditor — by Tuesday"])
        #expect(s.yours.first?.reminded == true && s.yours.first?.index == 1)
        #expect(s.others.map(\.who) == ["Omar", NextSteps.nobody])
        // And it writes back the same way it read.
        let again = try MeetingRecord.decoder().decode(MeetingRecord.self, from: record.json())
        #expect(again == record)
    }

    // MARK: Sharing

    @Test func aSharedDocumentLeadsWithTheSendersOwn() throws {
        var record = MeetingRecord(startedAt: Date(timeIntervalSince1970: 0), durationSeconds: 600, folder: "/tmp/none")
        record.notes = busyMeeting
        let doc = try #require(ShareDocument.render(record, level: .full, from: "Me"))
        let headings = doc.sections.map(\.heading)
        #expect(Array(headings.prefix(3)) == ["Summary", "Next steps", "Everyone else"])
        #expect(doc.sections[1].lines.count == 7)                       // all of his, ranked
        // Read by someone else: the sender's own lines carry the sender's name.
        #expect(doc.sections[1].lines.first == "Me: Send the pricing sheet to Omar — by Friday")
        #expect(doc.sections[2].lines.first == "Priya: Rebook the venue — by Monday; Call the caterer (asked, not agreed)")
        #expect(headings.contains("Asked of Me") && headings.contains("Nobody took these"))
        let nameless = try #require(ShareDocument.render(record, level: .full, from: ""))
        #expect(nameless.sections[1].lines.first == "You: Send the pricing sheet to Omar — by Friday")
        #expect(ShareDocument.namingSender("[00:00:03] You: Shall we?", "Sam") == "[00:00:03] Sam: Shall we?")
        #expect(ShareDocument.namingSender("You: hi", "Sam") == "Sam: hi")
        #expect(ShareDocument.namingSender("[00:00:09] Speaker 1: You: no", "Sam") == "[00:00:09] Speaker 1: You: no")
        let short = try #require(ShareDocument.render(record, level: .summaryAndActions, from: "Me"))
        #expect(!short.sections.map(\.heading).contains { $0.hasPrefix("Asked of") })
    }
}

// MARK: - A long meeting's parts, merged

/// Refuses the whole transcript; answers each part with the same commitment
/// in different words, and the last request with the parts' list made one.
private final class PartsBrain: MeetingBrain, @unchecked Sendable {
    let combineAnswer: String
    private let lock = NSLock()
    private var _combineAsked: [String] = []
    var combineAsked: [String] { lock.withLock { _combineAsked } }
    init(combineAnswer: String) { self.combineAnswer = combineAnswer }

    func complete(system: String, user: String) async throws -> String {
        if system.contains("consecutive parts") {
            lock.withLock { _combineAsked.append(user) }
            return combineAnswer
        }
        guard user.count <= 20_000 else { throw CancellationError() }
        let first = user.contains("part 1 of")
        let what = first ? "Send Dana the pricing sheet" : "Email the price list over to Dana"
        return """
        {"title": "Part", "summary": "A part.",
         "action_items": [{"who": "you", "what": "\(what)", "when": "Friday", "status": "agreed", "importance": 3},
                          {"who": "Omar", "what": "Fix the login timeout \(first ? "bug" : "issue") on staging", "when": "", "status": "agreed"}],
         "todos": ["Monitoring for the nightly job"]}
        """
    }
}

private func longMeeting() -> [Segment] {
    (0..<400).map { i in
        Segment(start: Double(i) * 12, end: Double(i) * 12 + 10, speaker: i % 2 == 0 ? .you : .them(1),
                text: "This is sentence number \(i) of an invented meeting about the spring pricing plan and the hiring schedule.")
    }
}

@Suite struct LongMeetingActionItems {

    private func write(_ brain: PartsBrain) async throws -> MeetingNotes {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-steps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = await MeetingSummary.write(
            folder: dir, segments: longMeeting(), startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            duration: 4_800, drift: DriftReport(systemSeconds: 4_800, micSeconds: 4_800, wallSeconds: 4_800),
            brain: brain, summarise: true)
        return try #require(out.record.notes)
    }

    /// The same commitment in two parts, in words too different for the
    /// code's word overlap: the combine step, which reads both, writes it once.
    @Test func theCombineStepMergesWhatThePartsSaidTwice() async throws {
        let brain = PartsBrain(combineAnswer: """
        {"title": "Whole", "summary": "All of it.",
         "action_items": [{"who": "you", "what": "Send Dana the pricing sheet", "when": "Friday", "status": "agreed", "importance": 3},
                          {"who": "Omar", "what": "Fix the login timeout bug on staging", "when": "", "status": "agreed"}],
         "todos": []}
        """)
        let notes = try await write(brain)
        #expect(notes.title == "Whole")
        #expect(notes.actionItems.filter { $0.owner == "You" }.map(\.what) == ["Send Dana the pricing sheet"])
        #expect(notes.actionItems.count == 2)
        // It was shown every part's list.
        let asked = try #require(brain.combineAsked.first)
        #expect(asked.contains("Email the price list over to Dana") && asked.contains("Send Dana the pricing sheet"))
    }

    /// A combine answer that lost every item does not lose the meeting's:
    /// the parts' list stands, and the code-side merge still says Omar's
    /// near-identical task once.
    @Test func aCombineThatDropsEverythingKeepsThePartsList() async throws {
        let notes = try await write(PartsBrain(combineAnswer: #"{"title": "Whole", "summary": "All.", "action_items": []}"#))
        #expect(notes.actionItems.filter { $0.owner == "You" }.count == 2)
        #expect(notes.actionItems.filter { $0.who == "Omar" }.count == 1)
        // Ranked and settled after the merge: his first.
        #expect(notes.actionItems.first?.owner == "You")
    }

    @Test func theCombineAnswerIsTakenOnlyWhenItReads() {
        let parts: [String: Any] = ["title": "P", "action_items": [["who": "you", "what": "A"]], "todos": ["T"]]
        let kept = NotesInParts.combined(parts, with: ["action_items": [], "todos": [1]])
        #expect((kept["action_items"] as? [Any])?.count == 1)
        #expect(kept["todos"] as? [String] == ["T"])
        let took = NotesInParts.combined(parts, with: ["action_items": [["who": "you", "what": "B"]], "todos": []])
        #expect(((took["action_items"] as? [[String: Any]])?.first?["what"] as? String) == "B")
        #expect((took["todos"] as? [String]) == [])
    }
}

// MARK: - The cap, end to end

private struct ManyItems: MeetingBrain {
    func complete(system: String, user: String) async throws -> String {
        let tasks = ["Draft the budget memo", "Call the landlord", "Rewrite the intro email", "Order spare cables",
                     "Plan the offsite agenda", "Fix the broken dashboard", "Interview two designers",
                     "Renew the domain", "Sort the expense receipts"]
        let items = tasks.enumerated().map { i, t in #"{"who": "you", "what": "\#(t)", "when": "", "status": "agreed", "importance": \#((i + 1) % 3 + 1)}"# }
        return #"{"title": "Busy", "summary": "S", "action_items": [\#(items.joined(separator: ","))]}"#
    }
}

@Suite struct NextStepsOnDisk {
    @Test func summaryMdShowsFiveOfYoursAndFoldsTheRest() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-cap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let segments = (0..<20).map { Segment(start: Double($0) * 5, end: Double($0) * 5 + 4, speaker: .you, text: "Line \($0)") }
        let out = await MeetingSummary.write(
            folder: dir, segments: segments, startedAt: Date(), duration: 100,
            drift: DriftReport(systemSeconds: 100, micSeconds: 100, wallSeconds: 100), brain: ManyItems(), summarise: true)
        let notes = try #require(out.record.notes)
        #expect(notes.actionItems.count == 9, "kept, every one")
        #expect(notes.actionItems.prefix(3).allSatisfy { $0.importance == 3 }, "saved most important first")
        let md = try String(contentsOf: dir.appendingPathComponent("summary.md"), encoding: .utf8)
        let mine = md.components(separatedBy: "## Your next steps\n\n")[1].components(separatedBy: "\n\n")[0]
        #expect(mine.split(separator: "\n").count == 5)
        #expect(md.contains("**4 more of yours**"))
    }
}
