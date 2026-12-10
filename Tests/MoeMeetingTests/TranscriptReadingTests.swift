import Foundation
import Testing
@testable import MoeMeeting

// What changed on 2026-12-02, after reading the owner's twelve saved
// meetings: the far end heard twice on loudspeakers, lines that were not
// sentences, action items nobody agreed, and voices nobody named. The lines
// below are shaped like those transcripts and carry none of their words.

private func you(_ t: String, _ a: Double, _ b: Double) -> Segment {
    Segment(start: a, end: b, speaker: .you, text: t)
}
private func them(_ t: String, _ a: Double, _ b: Double, _ n: Int? = nil) -> Segment {
    Segment(start: a, end: b, speaker: .them(n), text: t)
}

struct EchoOnLoudspeakersTests {

    /// One far-end sentence and the microphone's hearing of it through a
    /// room: a number spelled out, a word misheard, the end clipped.
    static let pairs: [(far: String, heard: String)] = [
        ("Okay, so the plans are essentially the tiers. So we have the basic tier running 42.10 right now",
         "Okay, so the plans are essentially the tiers. So we have the basic tier running forty-two point ten"),
        ("So every customer has its own gateway, and that gateway is about twenty dollars a month or so",
         "So every customer has its own gateway. Um and that gateway, it's about 20 dollars a month"),
        ("I should have it show an actual diff, you know, with the lines, I am going to fix that this week",
         "I should have it show an actual diff, you know, with blindness. I am going to fix that this week"),
        ("Let me just close the door one second and then we can look at what the report says about Tuesday",
         "Let me just close the door one second and then we can look at what the report said"),
        ("Now this is very interesting because if it is a good enough lesson then it should move up to everyone",
         "Now this is very interesting because if it is a good enough listen then it should move up"),
        ("The second thing I wanted to show you is the activity page, which lists every change by date",
         "The second thing I wanted to show you is the activity page which lists every change by day"),
    ]

    /// A meeting where the microphone hears the loudspeakers: each far-end
    /// line a second or two before its echo, ten seconds apart.
    static func bleeding() -> [Segment] {
        var out: [Segment] = []
        for (i, pair) in pairs.enumerated() {
            let t = Double(i) * 10
            out.append(them(pair.far, t, t + 7, 1))
            out.append(you(pair.heard, t + 1, t + 8))
        }
        return out
    }

    @Test func theFarEndHeardThroughTheRoomIsDropped() {
        // Not one of these is word for word inside its original, which is
        // all the rule used to look for.
        for pair in Self.pairs {
            let a = Timeline.normalisedWords(pair.heard).joined(separator: " ")
            let b = Timeline.normalisedWords(pair.far).joined(separator: " ")
            #expect(!b.contains(a))
        }
        let out = Timeline.withoutEcho(Self.bleeding())
        #expect(out.filter(\.speaker.isYou).isEmpty)
        #expect(out.count == Self.pairs.count)
    }

    @Test func whatTheOwnerSaidInABleedingMeetingIsKept() {
        var meeting = Self.bleeding()
        meeting.append(you("I think we should move the review to Thursday because Dana is away", 71, 75))
        meeting.append(them("Sure, Thursday works for me, I will tell the others", 76, 79, 1))
        let out = Timeline.withoutEcho(meeting)
        #expect(out.filter(\.speaker.isYou).map(\.text) == ["I think we should move the review to Thursday because Dana is away"])
    }

    /// A line that is most of what was just said is somebody agreeing —
    /// unless the meeting is known to be bleeding.
    @Test func aLooseMatchOnlyCountsOnceTheMeetingIsBleeding() {
        let far = them("Honestly the whole dashboard looks pretty intense to me right now", 100, 104, 1)
        let back = you("Yeah, the dashboard looks pretty intense", 103, 105)
        let (shared, coverage) = Timeline.echoCoverage(of: Timeline.normalisedWords(back.text),
                                                       in: Timeline.normalisedWords(far.text))
        #expect(coverage >= Timeline.looseCoverage && coverage < Timeline.strictCoverage)
        #expect(shared >= Timeline.looseWords)
        // On headphones: kept.
        #expect(Timeline.withoutEcho([far, back]).count == 2)
        // In a meeting that bleeds: it is the loudspeakers again.
        #expect(!Timeline.withoutEcho(Self.bleeding() + [far, back]).contains(back))
    }

    @Test func aShortRepeatGoesOnlyInABleedingMeeting() {
        let far = them("Go to settings and then open billing", 100, 103, 1)
        let short = you("Settings", 101, 102)
        #expect(Timeline.withoutEcho([far, short]).count == 2)
        #expect(!Timeline.withoutEcho(Self.bleeding() + [far, short]).contains(short))
        // A short line of the owner's own is kept either way.
        let own = you("No thanks", 101, 102)
        #expect(Timeline.withoutEcho(Self.bleeding() + [far, own]).contains(own))
    }

    /// The verdict needs several near-exact lines and a real share of the
    /// meeting; the numbers are the owner's meetings.
    @Test func bleedingIsAVerdictOnAMeeting() {
        #expect(!Timeline.isBleeding(strictEchoes: 0, longLines: 348))     // headphones
        #expect(!Timeline.isBleeding(strictEchoes: 2, longLines: 10))      // a slide read back, twice
        #expect(!Timeline.isBleeding(strictEchoes: 3, longLines: 176))     // three in a long meeting
        #expect(Timeline.isBleeding(strictEchoes: 87, longLines: 281))
        #expect(Timeline.isBleeding(strictEchoes: 8, longLines: 16))
    }

    @Test func commonWordsInALongStretchAreNotAnEcho() {
        // Thirty seconds of talk holds "so i think that we" in order by
        // chance; a window the line's own size does not.
        let far = "so the first thing is that i wanted to check with finance and i think the answer is that we wait"
        let mine = "so i think that we should cancel the whole order today"
        let (_, coverage) = Timeline.echoCoverage(of: Timeline.normalisedWords(mine), in: Timeline.normalisedWords(far))
        #expect(coverage < Timeline.looseCoverage)
    }
}

struct TranscriptParagraphTests {

    @Test func oneSpeakersLinesBecomeAParagraph() {
        let out = Timeline.paragraphs([you("But um", 4, 5), you("anyways, he is getting reports.", 6, 8),
                                       them("Right.", 8.5, 9, 1), you("So that is the answer.", 9.5, 11)])
        #expect(out.map(\.text) == ["But um anyways, he is getting reports.", "Right.", "So that is the answer."])
        #expect(out[0].start == 4 && out[0].end == 8)
    }

    @Test func aSilenceOrAMinuteStartsANewOne() {
        // A pause longer than a breath.
        #expect(Timeline.paragraphs([you("One.", 0, 1), you("Two.", 5, 6)]).count == 2)
        // And a monologue is cut so a timestamp still finds the moment.
        let long = (0..<30).map { you("Line \($0).", Double($0) * 3, Double($0) * 3 + 2.5) }
        let out = Timeline.paragraphs(long)
        #expect(out.count > 1)
        #expect(out.allSatisfy { $0.end - $0.start <= 45 })
        // Nothing is lost or reworded.
        #expect(out.map(\.text).joined(separator: " ") == long.map(\.text).joined(separator: " "))
    }

    @Test func aLineKeepsWhatEndsTheSentence() {
        #expect(Timeline.tidied(" . Is it not auto?") == "Is it not auto?")
        #expect(Timeline.tidied("We agreed to ship.") == "We agreed to ship.")
        #expect(Timeline.tidied("and then, ") == "and then")
        #expect(Timeline.tidied(" , ") == "")
    }

    /// What the notes are rewritten from: echo out, paragraphs in — and the
    /// file untouched if any line of it does not read back.
    @Test func theRewriteReadsACleanedTranscriptOrTheFileAsItIs() {
        let segs = EchoOnLoudspeakersTests.bleeding()
        let text = Timeline.format(segs) + "\n"
        let read = MeetingNotesRewrite.readable(text, names: SpeakerNameBook())
        #expect(!read.contains("] you:"))
        #expect(read.contains("them (speaker 1):"))
        let edited = text + "a line somebody typed in by hand\n"
        #expect(MeetingNotesRewrite.readable(edited, names: SpeakerNameBook()) == edited)
    }
}

struct NotesShapeTests {

    static let reply = #"""
    {"title":"Pricing review","summary":"You and speaker 2 went through pricing.",
     "topics":[{"heading":"Pricing","points":["The basic tier stays at $40 until March.","Two customers pushed back on the annual plan."]},
               {"heading":"Empty","points":[]},
               {"points":["A point with no heading still counts."]}],
     "action_items":[{"who":"you","what":"Send the new price sheet","when":"Friday"},
                     {"who":"them (speaker 2)","what":"Check the churn numbers","when":"not specified"},
                     {"who":"them","what":"Look at the invoice bug","when":"by later"}],
     "speakers":[{"speaker":2,"name":"Dana","evidence":"[00:05] them (speaker 2): Hi, this is Dana from finance."}]}
    """#

    @Test func topicsParseAndPrint() throws {
        let n = try #require(MeetingNotes.parse(Self.reply))
        #expect(n.topics.map(\.heading) == ["Pricing", ""])
        #expect(n.topics[0].points.count == 2)
        let md = n.markdown(date: Date(timeIntervalSince1970: 0), duration: 600)
        #expect(md.contains("## Discussion\n\n### Pricing\n\n- The basic tier stays at $40 until March."))
        #expect(md.contains("- A point with no heading still counts."))
        // Round trip, and a record written before topics existed still loads.
        let back = try JSONDecoder().decode(MeetingNotes.self, from: JSONEncoder().encode(n))
        #expect(back == n)
        let old = try JSONDecoder().decode(MeetingNotes.self, from: Data(#"{"title":"T","summary":"S"}"#.utf8))
        #expect(old.topics.isEmpty)
    }

    @Test func aDeadlineNobodySetIsNotPrinted() throws {
        let n = try #require(MeetingNotes.parse(Self.reply))
        #expect(n.actionItems.map(\.when) == ["Friday", "", ""])
        let md = n.markdown(date: Date(timeIntervalSince1970: 0), duration: 600)
        #expect(!md.contains("not specified"))
        #expect(!md.contains("by later"))
        #expect(MeetingNotes.ActionItem(who: "you", what: "x", when: "by Friday").tidied.when == "Friday")
        #expect(MeetingNotes.ActionItem(who: "you", what: "x", when: "after this call").tidied.when == "after this call")
        #expect(ActionItemScan.parse(#"{"actions":[{"who":"them","what":"ship it","when":"TBD"}]}"#).first?.when == "")
    }

    @Test func ownersReadAsPeople() {
        func owner(_ who: String) -> String { MeetingNotes.ActionItem(who: who, what: "x", when: "").owner }
        #expect(owner("you") == "You")
        // A voice's number is not a person: nobody in particular
        // (`NotesContract`), which a page writes as "Someone on the call".
        #expect(owner("them (speaker 2)") == "")
        #expect(owner("speaker 12") == "")
        #expect(owner("Dana") == "Dana")
        #expect(owner("them") == "")
        #expect(MeetingNotes.ActionItem(who: "them", what: "fix it", when: "").line == "- **Someone on the call**: fix it")
        #expect(MeetingNotes.ActionItem(who: "you", what: "call", when: "Friday").label == "You: call — by Friday")
    }

    @Test func thePromptAsksForYouAndCarriesTheInvite() {
        #expect(MeetingSummaryPrompt.system.contains("never \"the note-taker\""))
        #expect(MeetingSummaryPrompt.system.contains("\"topics\""))
        #expect(MeetingSummaryPrompt.system.contains("\"speakers\""))
        let user = MeetingSummaryPrompt.user(
            transcript: "[00:00] you: hi", date: Date(timeIntervalSince1970: 0), duration: 60,
            context: .init(eventTitle: "Weekly sync", invited: ["Dana Roth", "Eli Finn"]))
        #expect(user.contains("\u{201C}Weekly sync\u{201D}"))
        #expect(user.contains("Dana Roth, Eli Finn"))
        // Nothing known: nothing said about it.
        let bare = MeetingSummaryPrompt.user(transcript: "x", date: Date(timeIntervalSince1970: 0), duration: 60)
        #expect(!bare.contains("Invited") && !bare.contains("calendar") && !bare.contains("quick pass"))
    }
}

struct TranscriptNamingTests {

    static let transcript = """
    [00:02] you: Hey, can everyone hear me?
    [00:05] them (speaker 1): Hi, this is Dana from finance, I can hear you fine.
    [00:09] them (speaker 2): Morning. Eli here, sorry I am late.
    [00:14] them (speaker 3): Thanks Dana. Shall we start with the budget?
    """

    private func apply(_ proposals: [TranscriptNaming.Proposal], book: SpeakerNameBook? = nil,
                       attendees: [String] = [], you: String? = "Sam") -> SpeakerNameBook {
        TranscriptNaming.apply(proposals, to: book ?? SpeakerNameBook(names: [1, 2, 3].map { SpeakerName(speaker: $0) }),
                               clusters: [1, 2, 3], transcript: Self.transcript, attendees: attendees, youName: you)
    }

    @Test func aVoiceThatSaysWhoItIsGetsItsName() {
        let book = apply([.init(speaker: 1, name: "Dana", evidence: "[00:05] them (speaker 1): Hi, this is Dana from finance, I can hear you fine."),
                          .init(speaker: 2, name: "Eli", evidence: "Morning. Eli here, sorry I am late.")],
                         attendees: ["Dana Roth", "Eli Finn", "Maya Katz"])
        // The invite's spelling, because only one invitee is a Dana.
        #expect(book.name(for: 1) == "Dana Roth")
        #expect(book.name(for: 2) == "Eli Finn")
        #expect(book.name(for: 3) == nil)
        #expect(book.entry(for: 1)?.confidence == .likely)
        #expect(book.entry(for: 1)?.source == .transcript)
    }

    @Test func aNameWithNoLineBehindItIsRefused() {
        // No evidence, evidence that is not in the transcript, a name
        // nobody said.
        #expect(!apply([.init(speaker: 1, name: "Dana", evidence: "")]).hasNames)
        #expect(!apply([.init(speaker: 1, name: "Dana", evidence: "Hello, Dana speaking from the London office today.")]).hasNames)
        #expect(!apply([.init(speaker: 3, name: "Priya", evidence: "Thanks Dana. Shall we start with the budget?")]).hasNames)
    }

    @Test func twoVoicesAreNeverOnePerson() {
        let line = "Hi, this is Dana from finance, I can hear you fine."
        #expect(!apply([.init(speaker: 1, name: "Dana", evidence: line),
                        .init(speaker: 3, name: "Dana", evidence: line)]).hasNames)
        // And one voice offered two names gets neither.
        #expect(!apply([.init(speaker: 1, name: "Dana", evidence: line),
                        .init(speaker: 1, name: "Eli", evidence: "Morning. Eli here, sorry I am late.")]).hasNames)
    }

    @Test func aNameAlreadyThereAndTheOwnersOwnAreLeftAlone() {
        var book = SpeakerNameBook(names: [1, 2, 3].map { SpeakerName(speaker: $0) })
        book.assign("Dan Levy", to: 1)
        let line = "Hi, this is Dana from finance, I can hear you fine."
        let out = apply([.init(speaker: 1, name: "Dana", evidence: line)], book: book)
        #expect(out.name(for: 1) == "Dan Levy")
        #expect(out.entry(for: 1)?.source == .user)
        // A voice on the far end is never the owner.
        #expect(!apply([.init(speaker: 1, name: "Dana", evidence: line)], you: "Dana").hasNames)
        // A voice that was not in the meeting is not named.
        #expect(!apply([.init(speaker: 9, name: "Dana", evidence: line)]).hasNames)
    }

    @Test func theNotesFollowTheNames() throws {
        let reply = NotesShapeTests.reply
        let proposals = TranscriptNaming.parse(reply)
        #expect(proposals == [.init(speaker: 2, name: "Dana", evidence: "[00:05] them (speaker 2): Hi, this is Dana from finance.")])
        let before = SpeakerNameBook(names: [SpeakerName(speaker: 2)])
        let after = TranscriptNaming.apply(proposals, to: before, clusters: [2],
                                           transcript: "[00:05] them (speaker 2): Hi, this is Dana from finance.")
        let notes = TranscriptNaming.named(try #require(MeetingNotes.parse(reply)), from: before, to: after)
        #expect(notes.summary == "You and Dana went through pricing.")
        #expect(notes.actionItems[1].who == "Dana")
        #expect(notes.actionItems[0].who == "you")
    }

    /// End to end through `MeetingSummary.write`: the record, the notes
    /// and the transcript on disk all carry the name.
    @Test func aMeetingIsWrittenWithTheNamesItSaid() async throws {
        struct Canned: MeetingBrain {
            let reply: String
            func complete(system: String, user: String) async throws -> String { reply }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let segs = [you("Hey, can you hear me?", 2, 4), them("Hi, this is Dana from finance.", 5, 8, 1),
                    them("I will check the churn numbers.", 12, 15, 1)]
        let reply = #"{"title":"T","summary":"You spoke with speaker 1.","action_items":[{"who":"them (speaker 1)","what":"Check the churn numbers","when":""}],"speakers":[{"speaker":1,"name":"Dana","evidence":"Hi, this is Dana from finance."}]}"#
        let out = await MeetingSummary.write(folder: dir, segments: segs, startedAt: Date(), duration: 20,
                                             drift: DriftReport(systemFrames: 320_000, micFrames: 320_000, wallSeconds: 20),
                                             youName: "Sam", brain: Canned(reply: reply), summarise: true)
        #expect(out.record.nameBook.name(for: 1) == "Dana")
        #expect(out.record.notes?.summary == "You spoke with Dana.")
        #expect(out.record.notes?.actionItems.first?.who == "Dana")
        let transcript = try String(contentsOf: dir.appendingPathComponent("transcript.txt"), encoding: .utf8)
        #expect(transcript.contains("[00:05] Dana: Hi, this is Dana from finance."))
        // And it reads back as the voice it was.
        #expect(Timeline.parse(transcript, names: out.record.nameBook).contains { $0.speaker == .them(1) })
    }
}

/// `#expect` cannot call a mutating method on a value it captured.
private final class Quiet {
    private var q = QuietMeeting()
    func observe(lastSpoken: Double?, at now: Double, paused: Bool, mayStop: Bool) -> QuietMeeting.Action {
        q.observe(lastSpoken: lastSpoken, at: now, paused: paused, mayStop: mayStop)
    }
    func keepGoing(at now: Double) { q.keepGoing(at: now) }
}
private final class Settle {
    private var s = OutputChangeSettle(settle: 0.3)
    func built(on uid: String?) { s.built(on: uid) }
    func announced(at now: Double) { s.announced(at: now) }
    func shouldRebuild(at now: Double, currentOutput uid: String?) -> Bool {
        s.shouldRebuild(at: now, currentOutput: uid)
    }
}

struct QuietMeetingTests {

    @Test func asksAfterTenQuietMinutesAndStopsAfterThirty() {
        let b = Quiet()
        #expect(b.observe(lastSpoken: 100, at: 600, paused: false, mayStop: true) == .none)
        #expect(b.observe(lastSpoken: 100, at: 700, paused: false, mayStop: true) == .ask)
        // Asked once, not every second.
        #expect(b.observe(lastSpoken: 100, at: 701, paused: false, mayStop: true) == .none)
        #expect(b.observe(lastSpoken: 100, at: 1899, paused: false, mayStop: true) == .none)
        #expect(b.observe(lastSpoken: 100, at: 1900, paused: false, mayStop: true) == .stop)
        #expect(b.observe(lastSpoken: 100, at: 1901, paused: false, mayStop: true) == .none)
    }

    @Test func somebodySpeakingStartsTheClockAgain() {
        let b = Quiet()
        #expect(b.observe(lastSpoken: 0, at: 600, paused: false, mayStop: true) == .ask)
        #expect(b.observe(lastSpoken: 900, at: 905, paused: false, mayStop: true) == .none)
        // Thirty minutes after the first words, but only ten after the last.
        #expect(b.observe(lastSpoken: 900, at: 1500, paused: false, mayStop: true) == .ask)
        #expect(b.observe(lastSpoken: 900, at: 1800, paused: false, mayStop: true) == .none)
    }

    @Test func itNeverStopsByItselfWhenThatIsSwitchedOff() {
        let b = Quiet()
        #expect(b.observe(lastSpoken: nil, at: 600, paused: false, mayStop: false) == .ask)
        #expect(b.observe(lastSpoken: nil, at: 9000, paused: false, mayStop: false) == .none)
    }

    @Test func keepGoingIsBelievedForHalfAnHour() {
        let b = Quiet()
        #expect(b.observe(lastSpoken: 0, at: 600, paused: false, mayStop: true) == .ask)
        b.keepGoing(at: 620)
        // No stop at thirty minutes: the person answered.
        #expect(b.observe(lastSpoken: 0, at: 1800, paused: false, mayStop: true) == .none)
        #expect(b.observe(lastSpoken: 0, at: 2419, paused: false, mayStop: true) == .none)
        #expect(b.observe(lastSpoken: 0, at: 2420, paused: false, mayStop: true) == .ask)
    }

    @Test func offTheRecordIsNotQuiet() {
        let b = Quiet()
        #expect(b.observe(lastSpoken: 0, at: 3000, paused: true, mayStop: true) == .none)
        #expect(b.observe(lastSpoken: 0, at: 3300, paused: false, mayStop: true) == .none)
        #expect(b.observe(lastSpoken: 0, at: 3600, paused: false, mayStop: true) == .ask)
    }
}

struct MeetingsThatNeedHelpTests {

    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-help-\(UUID().uuidString)")
            .appendingPathComponent("2026-11-11-1706")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    final class Asked: MeetingBrain, @unchecked Sendable {
        private let lock = NSLock()
        private var users: [String] = []
        var lastUser: String { lock.withLock { users.last ?? "" } }
        func complete(system: String, user: String) async throws -> String {
            lock.withLock { users.append(user) }
            return #"{"title":"Recovered","summary":"It was written."}"#
        }
    }

    /// Killed mid-meeting: a transcript in arrival order and no record.
    @Test func aMeetingWithNoRecordCanStillHaveItsNotesWritten() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        try "[00:12] them: and the second point is the budget.\n[00:02] you: Shall we start?\n[00:20] you: Agreed.\n"
            .write(to: dir.appendingPathComponent("transcript.txt"), atomically: true, encoding: .utf8)
        let listed = MeetingListing.recovered(folder: dir)
        #expect(MeetingNotesRewrite.isOffered(for: listed, folder: dir))
        let brain = Asked()
        let done = try await MeetingNotesRewrite.run(folder: dir, brain: brain, pauseBetween: .zero).get()
        #expect(done.written)
        #expect(done.record.notes?.title == "Recovered")
        #expect(done.record.folder == dir.path)
        #expect(done.record.durationSeconds == 20)
        // Read in the order it was said, not the order it arrived.
        let asked = brain.lastUser
        let first = try #require(asked.range(of: "Shall we start?"))
        let second = try #require(asked.range(of: "the second point"))
        #expect(first.lowerBound < second.lowerBound)
        // And the record is there now, so the list reads it normally.
        let back = try MeetingRecord.load(dir.appendingPathComponent("meeting.json"))
        #expect(back.summarised && back.startedAt == MeetingFolder.date(from: "2026-11-11-1706"))
    }

    @Test func aFolderWithNothingToReadIsStillRefused() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        #expect(!MeetingNotesRewrite.canRewrite(folder: dir))
        try "not a transcript\n".write(to: dir.appendingPathComponent("transcript.txt"), atomically: true, encoding: .utf8)
        #expect(!MeetingNotesRewrite.canRewrite(folder: dir))
    }

    @Test func aRoomRecordedOnOneMicrophoneIsSaidToBe() {
        let room = (0..<12).map { Segment(start: Double($0) * 5, end: Double($0) * 5 + 4, speaker: .you, text: "Line \($0).") }
        #expect(MeetingSummaryPrompt.isOneMicrophone(room))
        // One stray line from the call side does not make it a call…
        #expect(MeetingSummaryPrompt.isOneMicrophone(room + [Segment(start: 70, end: 71, speaker: .them(1), text: "Hi.")]))
        // …a conversation does, and so does too little to judge.
        #expect(!MeetingSummaryPrompt.isOneMicrophone(room + [Segment(start: 70, end: 71, speaker: .them(1), text: "Hi."),
                                                              Segment(start: 72, end: 73, speaker: .them(1), text: "Yes.")]))
        #expect(!MeetingSummaryPrompt.isOneMicrophone(Array(room.prefix(3))))
        let said = MeetingSummaryPrompt.user(transcript: "x", date: Date(timeIntervalSince1970: 0), duration: 60,
                                             context: .init(oneMicrophone: true))
        #expect(said.contains("Only the microphone was recorded"))
    }

    @Test func aMeetingIsFoundByAnythingInItsNotes() {
        var record = MeetingRecord(startedAt: Date(timeIntervalSince1970: 1_762_900_000), durationSeconds: 600, folder: "/x")
        record.notes = MeetingNotes(title: "Pricing review", summary: "The basic tier stays.",
                                    actionItems: [.init(who: "Dana Roth", what: "Pull the churn numbers", when: "")],
                                    topics: [.init(heading: "Annual plan", points: ["The discount is 10%."])])
        record.speakerNames = [SpeakerName(speaker: 1, name: "René Müller")]
        let utc = TimeZone(identifier: "UTC")!, us = Locale(identifier: "en_US")
        func found(_ q: String) -> Bool { MeetingListing.matches(record, query: q, locale: us, timeZone: utc) }
        #expect(found("") && found("pricing") && found("CHURN dana") && found("annual 10%"))
        #expect(found("rene muller"))          // accents and case folded
        #expect(found("nov 11"))               // when it was
        #expect(!found("pricing budget"))      // every word, not any
    }
}

struct OutputChangeSettleTests {

    @Test func oneRebuildForABurstAMomentAfterTheLast() {
        let b = Settle()
        b.built(on: "speakers")
        #expect(!b.shouldRebuild(at: 10, currentOutput: "airpods"))   // nothing announced
        b.announced(at: 10.0)
        b.announced(at: 10.1)
        #expect(!b.shouldRebuild(at: 10.3, currentOutput: "airpods")) // 0.2 s after the last
        #expect(b.shouldRebuild(at: 10.4, currentOutput: "airpods"))
        #expect(!b.shouldRebuild(at: 10.5, currentOutput: "airpods")) // once
    }

    @Test func anAnnouncementThatChangedNothingRebuildsNothing() {
        let b = Settle()
        b.built(on: "speakers")
        b.announced(at: 5)
        #expect(!b.shouldRebuild(at: 6, currentOutput: "speakers"))
        // And back again after a real change is a change.
        b.announced(at: 7)
        #expect(b.shouldRebuild(at: 8, currentOutput: "airpods"))
        b.built(on: "airpods")
        b.announced(at: 9)
        #expect(b.shouldRebuild(at: 10, currentOutput: "speakers"))
    }
}

struct SpeakerChangeTests {

    /// One token per word, 0.4 s each, no pauses; `B` from `change` on.
    private func tokens(_ words: [String]) -> [TimedToken] {
        words.enumerated().map { TimedToken("▁" + $1, Double($0) * 0.4, Double($0) * 0.4 + 0.35) }
    }
    private func split(_ words: [String], changeAt index: Int) -> [String] {
        let at = Double(index) * 0.4
        return Timeline.segments(from: tokens(words)) { $0 >= at ? .them(2) : .them(1) }
            .map { "\($0.speaker.label)|\($0.text)" }
    }

    static let talk = ["Tell", "me", "the", "new", "number.", "Yes,", "I", "will", "send", "it", "today."]

    @Test func aChangeAWordEarlyOrLateIsMovedToTheFullStop() {
        let right = ["them (speaker 1)|Tell me the new number.", "them (speaker 2)|Yes, I will send it today."]
        #expect(split(Self.talk, changeAt: 5) == right)   // exactly right
        #expect(split(Self.talk, changeAt: 4) == right)   // "number." given away early
        #expect(split(Self.talk, changeAt: 3) == right)
        #expect(split(Self.talk, changeAt: 6) == right)   // "Yes," kept too long
        #expect(split(Self.talk, changeAt: 7) == right)
    }

    @Test func aChangeInTheMiddleOfASentenceIsLeftWhereItIs() {
        // Three words from any full stop: the diarizer is believed.
        #expect(split(Self.talk, changeAt: 8)
                    == ["them (speaker 1)|Tell me the new number. Yes, I will", "them (speaker 2)|send it today."])
    }

    /// FluidAudio's tokens open a word with a space, not with "▁".
    @Test func aLeadingSpaceOpensAWordToo() {
        let toks = [TimedToken(" Tell", 0, 0.3), TimedToken(" me", 0.4, 0.6), TimedToken(".", 0.6, 0.7),
                    TimedToken(" Yes", 0.8, 1.0), TimedToken(",", 1.0, 1.1), TimedToken(" sure", 1.2, 1.5)]
        let out = Timeline.segments(from: toks) { $0 >= 0.75 ? .them(2) : .them(1) }
        #expect(out.map { "\($0.speaker.label)|\($0.text)" } == ["them (speaker 1)|Tell me.", "them (speaker 2)|Yes, sure"])
    }

    @Test func aWordIsNeverCutInTwo() {
        // "January" in three pieces, the voice changing inside it.
        let toks = [TimedToken("▁in", 0, 0.2), TimedToken("▁Jan", 0.3, 0.5), TimedToken("u", 0.5, 0.7),
                    TimedToken("ary", 0.7, 0.9), TimedToken("▁works", 1.0, 1.3)]
        let out = Timeline.segments(from: toks) { $0 >= 0.62 ? .them(2) : .them(1) }
        #expect(out.map(\.text).joined(separator: " ").contains("January"))
        #expect(!out.contains { $0.text.hasPrefix("ary") || $0.text.hasSuffix("Janu") })
    }
}

struct RoomMeetingTests {

    @Test func theOwnerHasToBePlainlyTheOwner() {
        #expect(RoomOwner.pick(["A": 0.71, "B": 0.22]) == "A")
        #expect(RoomOwner.pick(["A": 0.50, "B": 0.10]) == nil)        // not sure enough
        #expect(RoomOwner.pick(["A": 0.70, "B": 0.64]) == nil)        // two that could be
        #expect(RoomOwner.pick([:]) == nil)                           // nobody enrolled
        #expect(RoomOwner.pick(["A": 0.80]) == "A")
        // Measured on a two-voice recording of other people (2026-12-02):
        // 0.40 and 0.08 against the owner's stored voice. Neither is them.
        #expect(RoomOwner.pick(["S1": 0.40, "S2": 0.08]) == nil)
    }

    @Test func theOwnerIsYouAndTheRestAreNumberedInOrder() {
        let spans = [SpeakerSpan("x", 0, 5), SpeakerSpan("me", 5, 9), SpeakerSpan("y", 9, 12), SpeakerSpan("x", 12, 15)]
        let known = Timeline.roomLookup(spans, owner: "me")
        #expect(known(1) == .them(1) && known(6) == .you && known(10) == .them(2) && known(13) == .them(1))
        let unknown = Timeline.roomLookup(spans, owner: nil)
        #expect(unknown(1) == .them(1) && unknown(6) == .them(2) && unknown(10) == .them(3))
        #expect(Timeline.roomLookup([], owner: nil)(3) == .you)
    }

    @Test func aSampleOfAVoiceIsItsLongestTurns() {
        let audio = [Float](repeating: 0.1, count: 16_000 * 20)
        let spans = [SpeakerSpan("a", 0, 0.5), SpeakerSpan("a", 2, 8), SpeakerSpan("b", 8, 12), SpeakerSpan("a", 12, 15)]
        // The half-second turn is too short to be worth anything.
        #expect(RoomOwner.sample(of: "a", spans: spans, in: audio).count == 16_000 * 9)
        #expect(RoomOwner.sample(of: "a", spans: spans, in: audio, seconds: 4).count == 16_000 * 4)
        #expect(RoomOwner.sample(of: "nobody", spans: spans, in: audio).isEmpty)
    }

    static let transcript = """
    [00:01] them (speaker 1): Shall we go through the budget?
    [00:05] Dana: Yes. The hosting bill went up.
    [00:09] them (speaker 1): I will look at it on Monday.
    a line somebody typed in by hand
    """

    @Test func thisIsMeTurnsOneVoiceIntoYou() {
        var record = MeetingRecord(startedAt: Date(timeIntervalSince1970: 0), durationSeconds: 60, folder: "/x",
                                   speakers: [1, 2], summarised: true)
        record.ownerVoiceUnknown = true
        record.speakerNames = [SpeakerName(speaker: 1), SpeakerName(speaker: 2, name: "Dana", confidence: .confirmed, source: .user)]
        record.notes = MeetingNotes(title: "Budget", summary: "Speaker 1 and Dana went through the budget. Dana said speaker 1 should check.",
                                    actionItems: [.init(who: "them (speaker 1)", what: "Look at the hosting bill", when: "Monday"),
                                                  .init(who: "Dana", what: "Send speaker 1 the invoice", when: "")])
        let out = SpeakerRename.claim(record: record, transcript: Self.transcript,
                                      summary: "- **Speaker 1**: Look at the hosting bill", speaker: 1)
        #expect(out.transcript.contains("[00:01] you: Shall we go through the budget?"))
        #expect(out.transcript.contains("[00:09] you: I will look at it on Monday."))
        #expect(out.transcript.contains("[00:05] Dana: Yes."))
        #expect(out.transcript.contains("a line somebody typed in by hand"))      // never a line lost
        #expect(out.record.notes?.summary == "You and Dana went through the budget. Dana said you should check.")
        #expect(out.record.notes?.actionItems.map(\.who) == ["you", "Dana"])
        #expect(out.record.notes?.actionItems[1].what == "Send you the invoice")
        #expect(out.summary == "- **You**: Look at the hosting bill")
        #expect(out.record.speakers == [2] && !out.record.ownerVoiceUnknown)
        #expect(out.record.nameBook.name(for: 2) == "Dana")
        // And it reads back as the owner's.
        #expect(Timeline.parse(out.transcript, names: out.record.nameBook).filter(\.speaker.isYou).count == 2)
    }

    struct Canned: MeetingBrain {
        func complete(system: String, user: String) async throws -> String { #"{"title":"T","summary":"S"}"# }
    }

    /// A room whose owner was not picked out has no `you` line. That must
    /// not read as "the microphone transcribed nothing".
    @Test func aRoomIsNotACaptureFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-room-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let segs = (0..<20).map { Segment(start: Double($0) * 6, end: Double($0) * 6 + 5, speaker: .them($0 % 2 + 1), text: "Line \($0).") }
        var health = ChannelHealth()
        for t in 0..<120 { health.observe(micDb: -25, systemDb: -200, at: Double(t)) }
        let levels = ChannelEvidence(health: health, micChannels: nil)
        func write(room: RoomVerdict?) async -> MeetingRecord {
            await MeetingSummary.write(folder: dir, segments: segs, startedAt: Date(), duration: 120,
                                       drift: DriftReport(systemFrames: 1_920_000, micFrames: 1_920_000, wallSeconds: 120),
                                       room: room, brain: Canned(), summarise: true, deleteRecordings: true,
                                       levels: levels).record
        }
        // Read by label, with no room: the microphone "carried audio and
        // produced no lines", and the recording is kept as evidence.
        #expect(await write(room: nil).recordingsKeptReason != nil)
        let room = await write(room: RoomVerdict(voices: 2, ownerFound: false))
        #expect(room.recordingsKeptReason == nil)
        #expect(room.ownerVoiceUnknown)
        #expect(await write(room: RoomVerdict(voices: 2, ownerFound: true)).ownerVoiceUnknown == false)
    }

    @Test func thePromptSaysWhetherYouAreKnown() {
        func said(_ room: RoomVerdict) -> String {
            MeetingSummaryPrompt.user(transcript: "x", date: Date(timeIntervalSince1970: 0), duration: 60,
                                      context: .init(oneMicrophone: true, room: room))
        }
        #expect(said(.init(voices: 2, ownerFound: true)).contains("recognised by their voice"))
        #expect(said(.init(voices: 3, ownerFound: false)).contains("do not write \"you\" for anyone"))
        // The room's own words, not the one-microphone fallback's as well.
        #expect(!said(.init(voices: 2, ownerFound: true)).contains("every line below is labelled"))
    }
}
