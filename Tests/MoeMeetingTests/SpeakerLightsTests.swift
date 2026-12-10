import Foundation
import Testing
@testable import MoeMeeting

// Names from the call window's speaking light (`SpeakerLightMatch`).
//
// The two fixtures are real, scrubbed: the light timelines another notetaker
// read off the 2026-12-07 Meet and Teams calls, and Memoe's own transcript
// lines of the same calls with the words removed. Every person is "Person
// <letter>"; "Person O" is the owner. What the light should say about each
// voice was measured independently, by hand, in
// research_notes/Meeting accuracy architecture/01-call-window-speakers.md §2:
//
//   Meet:  speaker 1 → A (96 %), speaker 2 → B (88 %), speaker 4 → C (81 %),
//          you → O (78 %); speakers 3 and 5 too short to say.
//   Teams: speaker 6 → E (83 %), speaker 3 → A (86 %), speaker 1 split
//          three ways; "you" heard the loudspeaker.
//
// Each guard here was reverted and the suite watched going red; the
// revert is named on the test.

enum LightFixture {
    static let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("fixtures/speaker-lights")

    static func log(_ name: String) throws -> SpeakerLightLog {
        let text = try String(contentsOf: dir.appendingPathComponent("\(name).lights.ndjson"), encoding: .utf8)
        return try #require(SpeakerLightLog.parse(text))
    }

    /// `start end who words`, `who` a cluster number or `you`.
    static func segments(_ name: String) throws -> [Segment] {
        let text = try String(contentsOf: dir.appendingPathComponent("\(name).segments.tsv"), encoding: .utf8)
        return text.split(separator: "\n").compactMap { line in
            guard !line.hasPrefix("#") else { return nil }
            let f = line.split(separator: "\t")
            guard f.count >= 3, let s = Double(f[0]), let e = Double(f[1]) else { return nil }
            let who: Speaker = f[2] == "you" ? .you : .them(Int(f[2]))
            return Segment(start: s, end: e, speaker: who, text: "")
        }
    }

    /// The meeting started at the epoch; the light's own clock started
    /// `meta.startedAtEpochMs` later, which is how the fixtures were cut.
    static func match(_ name: String, youName: String? = nil, invited: [String] = []) throws -> SpeakerLightMatch.Result {
        let log = try log(name)
        return SpeakerLightMatch.match(log: log, clockOffset: log.clockOffset(meetingStartedAt: Date(timeIntervalSince1970: 0)),
                                       segments: try segments(name), youName: youName, invited: invited)
    }
}

struct SpeakerLightLogTests {

    @Test func bothRealLogsParse() throws {
        let meet = try LightFixture.log("meet")
        #expect(meet.meta.platform == "google_meet")
        #expect(meet.meta.markerClasses == ["kssMZb"])
        #expect(meet.participants.count == 4)
        #expect(meet.observations.count == 379)   // 378 rows + the paused row
        let teams = try LightFixture.log("teams")
        #expect(teams.meta.platform == "teams")
        #expect(teams.participants.count == 12)
    }

    @Test func aFailedReadIsUnknownAndAMuteOnlyRowCarriesTheLight() throws {
        let log = try #require(SpeakerLightLog.parse("""
            {"meta":{"v":1,"platform":"google_meet","startedAtEpochMs":5000}}
            {"obs":{"tMs":0,"source":"meet_tab","speaking":["p1"],"muted":[]}}
            {"obs":{"tMs":1000,"source":"meet_tab","muted":["p2"]}}
            {"obs":{"tMs":2000,"source":"meet_tab","reason":"read_failed","speaking":null}}
            {"obs":{"tMs":3000,"source":"meet_tab","speaking":[]}}
            {"obs":{"tMs":4000,"source":"meet_t
            """))
        #expect(log.observations.count == 4)              // the torn last line is skipped
        #expect(log.observations[1].carriesForward)
        #expect(log.observations[2].speaking == nil)
        #expect(log.observations[2].reason == "read_failed")
        #expect(log.observations[3].speaking == [])
        #expect(log.clockOffset(meetingStartedAt: Date(timeIntervalSince1970: 2)) == 3)
    }

    @Test func aFileWithNoObservationIsNoLog() {
        #expect(SpeakerLightLog.parse("") == nil)
        #expect(SpeakerLightLog.parse(#"{"meta":{"v":1}}"#) == nil)
    }
}

struct SpeakerLightNameTests {

    @Test func badgesComeOff() {
        #expect(SpeakerLightNames.normalise("Person C Unverified")?.name == "Person C")
        #expect(SpeakerLightNames.normalise("Person G External unfamiliar")?.name == "Person G")
        #expect(SpeakerLightNames.normalise("Person A (Guest)")?.name == "Person A")
        #expect(SpeakerLightNames.normalise("Person A, Muted")?.name == "Person A")
        #expect(SpeakerLightNames.normalise("  Person\u{00A0}A  ")?.name == "Person A")
    }

    @Test func aYouBadgeMarksTheOwner() {
        let a = SpeakerLightNames.normalise("Person O (You)")
        #expect(a?.name == "Person O")
        #expect(a?.isSelf == true)
        #expect(SpeakerLightNames.normalise("Person O (Host, me)")?.isSelf == true)
        #expect(SpeakerLightNames.normalise("Person A")?.isSelf == false)
    }

    @Test func labelsThatAreNotPeopleAreDropped() {
        for junk in ["Has control of production tools", "Person A is presenting", "Presentation",
                     "Fireflies.ai Notetaker", "Otter.ai", "Read.ai meeting notes", "Meeting Bot", "",
                     "you", "12:30"] {
            #expect(SpeakerLightNames.normalise(junk) == nil, "\(junk) is not a person")
        }
    }
}

struct SpeakerLightMatchTests {

    // MARK: The Meet call

    @Test func meetNamesEveryVoiceItHeardForLong() throws {
        let r = try LightFixture.match("meet")
        #expect(r.voice(1)?.verdict == .named("Person A"))
        #expect(r.voice(2)?.verdict == .named("Person B"))
        #expect(r.voice(4)?.verdict == .named("Person C"))
        // Seven and three seconds: too little to put a name on.
        #expect(r.voice(3)?.name == nil)
        #expect(r.voice(5)?.name == nil)
    }

    @Test func theLagIsFoundNotAssumed() throws {
        // Measured by hand at −2.0 s on both calls (01 §2).
        for name in ["meet", "teams"] {
            let r = try LightFixture.match(name)
            #expect(r.lagFound, "\(name)")
            #expect(abs(r.lag - -2.0) <= 0.5, "\(name): lag \(r.lag)")
        }
    }

    /// Revert: `lit = weights` → `lit = [:]` for unknown spans (unknown read
    /// as nobody) — readable share and the owner from the microphone both
    /// change. Here the owner is not on the roster as self, so only the
    /// microphone can say who it is.
    @Test func meetFindsTheOwnerFromTheMicrophoneNotTheLight() throws {
        let r = try LightFixture.match("meet")
        #expect(r.owner == "Person O")
        #expect(r.ownerFrom == "microphone")
        // And no system voice is ever named the owner.
        #expect(!r.voices.contains { $0.name == "Person O" })
    }

    /// Not a check: what the match made of each real call, for the record.
    @Test func whatTheTwoRealCallsSay() throws {
        for name in ["meet", "teams"] {
            let r = try LightFixture.match(name)
            print("[\(name)] \(r.line)")
            for v in r.voices {
                print("[\(name)]   speaker \(v.speaker): readable \(Int(v.readable)) s, lit \(Int(v.lit)) s, "
                      + v.shares.prefix(3).map { "\($0.name) \(Int(($0.share * 100).rounded()))%" }.joined(separator: ", ")
                      + " — \(v.verdict)")
            }
        }
    }

    @Test func unknownIsNotNobody() throws {
        // The Meet window was readable for 96 % of the call by time. If a
        // failed read counted as "nobody lit", readable time would be the
        // whole call.
        let r = try LightFixture.match("meet")
        #expect(r.readableShare > 0.85 && r.readableShare < 0.995, "\(r.readableShare)")
        var log = try LightFixture.log("meet")
        log.observations = log.observations.map { var o = $0; if o.speaking == nil { o.speaking = [] }; return o }
        let blind = SpeakerLightMatch.match(log: log, clockOffset: log.clockOffset(meetingStartedAt: Date(timeIntervalSince1970: 0)),
                                            segments: try LightFixture.segments("meet"))
        #expect(blind.readableShare > r.readableShare)
    }

    // MARK: The Teams call

    @Test func teamsNamesTheClearVoicesAndLeavesTheSplitOneAlone() throws {
        let r = try LightFixture.match("teams")
        #expect(r.voice(6)?.verdict == .named("Person E"))
        #expect(r.voice(3)?.verdict == .named("Person A"))
        // Speaker 1 was three people to the diarizer (01 §2): never named,
        // and said to be mixed.
        #expect(r.voice(1)?.name == nil)
        if case .mixed = r.voice(1)?.verdict {} else { Issue.record("speaker 1 is mixed, got \(String(describing: r.voice(1)?.verdict))") }
        // No voice gets a name it holds less than 70 % of.
        for v in r.voices { if let top = v.top, v.name != nil { #expect(top.share >= SpeakerLightMatch.minShare) } }
    }

    @Test func teamsOwnerComesFromTheRosterAndTheControlLabelIsNoOne() throws {
        let r = try LightFixture.match("teams")
        #expect(r.owner == "Person O")
        #expect(r.ownerFrom == "roster")
        #expect(!r.voices.flatMap(\.shares).contains { $0.name.lowercased().contains("control") })
    }

    @Test func rejoinsWithABadgeAreOnePerson() throws {
        let r = try LightFixture.match("teams")
        let all = Set(r.voices.flatMap(\.shares).map(\.name))
        #expect(!all.contains { $0.contains("Unverified") || $0.contains("External") })
        // Person C appears under two pids, "Person C" and "Person C Unverified".
        #expect(all.contains("Person C"))
    }

    /// Revert: `var w = 1 / n` → `var w = 1.0` (every lit tile gets the whole
    /// time). Teams lights two or three tiles at once a third of the time,
    /// and full credit to each lets a bystander outvote the speaker.
    @Test func severalLitAtOnceShareTheCredit() throws {
        let r = try LightFixture.match("teams")
        let total = r.voices.reduce(0.0) { $0 + $1.lit }
        let readable = r.voices.reduce(0.0) { $0 + $1.readable }
        // With 1/n, lit time can never exceed readable time.
        #expect(total <= readable + 0.001, "lit \(total) > readable \(readable)")
    }

    @Test func aMixedVoiceSaysWhereTheLightChangedHands() throws {
        let r = try LightFixture.match("teams")
        let mixed = r.voices.filter { if case .mixed = $0.verdict { return true } else { return false } }
        #expect(!mixed.isEmpty)
        for v in mixed {
            guard case .mixed(let splits) = v.verdict else { continue }
            #expect(!splits.isEmpty, "speaker \(v.speaker) is mixed but no split was found")
            for s in splits { #expect(s.from != s.to) }
        }
    }

    // MARK: Synthetic edges

    static func log(_ rows: [String]) -> SpeakerLightLog {
        SpeakerLightLog.parse(rows.joined(separator: "\n"))!
    }

    @Test func oneVoiceMayBeOnePersonTwice() {
        // Diarization split one person into two voices: both point at them.
        let l = Self.log([#"{"participant":{"pid":"a","name":"Person A"}}"#,
                          #"{"obs":{"tMs":0,"speaking":["a"]}}"#,
                          #"{"obs":{"tMs":10000,"speaking":["a"]}}"#,
                          #"{"obs":{"tMs":20000,"speaking":["a"]}}"#,
                          #"{"obs":{"tMs":30000,"speaking":["a"]}}"#,
                          #"{"obs":{"tMs":40000,"speaking":["a"]}}"#,
                          #"{"obs":{"tMs":50000,"speaking":["a"]}}"#,
                          #"{"end":{"tMs":60000}}"#])
        let segs = [Segment(start: 0, end: 29, speaker: .them(1), text: ""),
                    Segment(start: 30, end: 59, speaker: .them(2), text: "")]
        let r = SpeakerLightMatch.match(log: l, clockOffset: 0, segments: segs)
        #expect(r.voice(1)?.name == "Person A")
        #expect(r.voice(2)?.name == "Person A")
    }

    /// Revert: `all >= minEvidenceSeconds` → `all >= 0` and the short voice
    /// is named.
    @Test func tooLittleLightNamesNothing() {
        let l = Self.log([#"{"participant":{"pid":"a","name":"Person A"}}"#,
                          #"{"obs":{"tMs":0,"speaking":["a"]}}"#, #"{"end":{"tMs":12000}}"#])
        let r = SpeakerLightMatch.match(log: l, clockOffset: 0,
                                        segments: [Segment(start: 0, end: 12, speaker: .them(1), text: "")])
        #expect(r.voice(1)?.name == nil)
        #expect(r.voice(1)?.verdict == .unsure)
    }

    /// Revert: `lead >= minLead` → `true` and a 72/28 voice... is still
    /// named; a 60/40 one must never be.
    @Test func noClearMajorityNoName() {
        var rows = [#"{"participant":{"pid":"a","name":"Person A"}}"#, #"{"participant":{"pid":"b","name":"Person B"}}"#]
        for i in 0..<10 { rows.append(#"{"obs":{"tMs":\#(i * 10000),"speaking":["\#(i < 6 ? "a" : "b")"]}}"#) }
        rows.append(#"{"end":{"tMs":100000}}"#)
        let r = SpeakerLightMatch.match(log: Self.log(rows), clockOffset: 0,
                                        segments: [Segment(start: 0, end: 100, speaker: .them(1), text: "")])
        #expect(r.voice(1)?.name == nil)
        if case .mixed = r.voice(1)?.verdict {} else { Issue.record("a 60/40 voice is mixed, got \(String(describing: r.voice(1)?.verdict))") }
    }

    @Test func aReadingGoesStaleWhenTheReaderStopsWriting() {
        // One reading, then nothing for a minute: only 15 s of it counts.
        let l = Self.log([#"{"participant":{"pid":"a","name":"Person A"}}"#, #"{"obs":{"tMs":0,"speaking":["a"]}}"#])
        let r = SpeakerLightMatch.match(log: l, clockOffset: 0,
                                        segments: [Segment(start: 0, end: 60, speaker: .them(1), text: "")])
        #expect(abs((r.voice(1)?.lit ?? 0) - SpeakerLightMatch.staleAfter) < 0.01)
    }

    /// Revert: `hold` → `.infinity` and the dead reader's one reading
    /// covers the whole minute.
    @Test func withAHeartbeatASilentReaderIsUnknown() {
        let l = Self.log([#"{"meta":{"v":1,"heartbeatMs":10000}}"#,
                          #"{"participant":{"pid":"a","name":"Person A"}}"#, #"{"obs":{"tMs":0,"speaking":["a"]}}"#,
                          #"{"obs":{"tMs":60000,"speaking":[]}}"#, #"{"end":{"tMs":61000}}"#])
        let r = SpeakerLightMatch.match(log: l, clockOffset: 0,
                                        segments: [Segment(start: 0, end: 60, speaker: .them(1), text: "")])
        #expect(abs((r.voice(1)?.lit ?? 0) - 15) < 0.01)
    }

    @Test func withoutAHeartbeatAReadingHoldsToTheNextRow() {
        // Wispr's change-only log: one person lit for a minute is one row.
        let l = Self.log([#"{"participant":{"pid":"a","name":"Person A"}}"#, #"{"obs":{"tMs":0,"speaking":["a"]}}"#,
                          #"{"obs":{"tMs":60000,"speaking":[]}}"#, #"{"end":{"tMs":61000}}"#])
        let r = SpeakerLightMatch.match(log: l, clockOffset: 0,
                                        segments: [Segment(start: 0, end: 60, speaker: .them(1), text: "")])
        #expect(abs((r.voice(1)?.lit ?? 0) - 60) < 0.01)
    }

    @Test func aFirstNameTakesTheInvitesSpelling() {
        let l = Self.log([#"{"participant":{"pid":"a","name":"Sam"}}"#, #"{"obs":{"tMs":0,"speaking":["a"]}}"#,
                          #"{"obs":{"tMs":10000,"speaking":["a"]}}"#, #"{"obs":{"tMs":20000,"speaking":["a"]}}"#,
                          #"{"end":{"tMs":30000}}"#])
        let r = SpeakerLightMatch.match(log: l, clockOffset: 0,
                                        segments: [Segment(start: 0, end: 30, speaker: .them(1), text: "")],
                                        invited: ["Sam Rivers", "Tal Oren"])
        #expect(r.voice(1)?.name == "Sam Rivers")
    }
}

struct PlatformNamePrecedenceTests {

    static func result(_ voices: [SpeakerLightMatch.Voice], owner: String? = nil) -> SpeakerLightMatch.Result {
        SpeakerLightMatch.Result(lag: 0, lagFound: true, purity: 1, owner: owner, ownerFrom: owner == nil ? nil : "roster",
                                 voices: voices, readableShare: 1, platform: "teams")
    }

    static func voice(_ n: Int, _ verdict: SpeakerLightMatch.Verdict, _ shares: [(String, Double)]) -> SpeakerLightMatch.Voice {
        let all = shares.reduce(0) { $0 + $1.1 }
        return .init(speaker: n, readable: all, lit: all,
                     shares: shares.map { .init(name: $0.0, seconds: $0.1, share: $0.1 / all) }, verdict: verdict)
    }

    @Test func theLightBeatsTheInviteAndTheUserBeatsTheLight() {
        var book = SpeakerNameBook(names: [
            SpeakerName(speaker: 1, name: "Dan", candidates: ["Dan"], confidence: .likely, source: .calendar),
            SpeakerName(speaker: 2, name: "Ruth", confidence: .confirmed, source: .user),
        ])
        book.applyPlatform(Self.result([Self.voice(1, .named("Sam"), [("Sam", 90)]),
                                        Self.voice(2, .named("Sam"), [("Sam", 95)])]))
        // The user's Ruth stands, so Sam goes to voice 1.
        #expect(book.entry(for: 2)?.name == "Ruth")
        #expect(book.entry(for: 2)?.source == .user)
        #expect(book.entry(for: 1)?.name == "Sam")
        #expect(book.entry(for: 1)?.source == .platform)
        #expect(book.entry(for: 1)?.confidence == .likely)
        #expect(book.entry(for: 1)?.candidates.first == "Sam")
    }

    @Test func theVoiceBookAndTheTranscriptOnlyFillWhatTheLightLeft() {
        var book = SpeakerNameBook(names: [SpeakerName(speaker: 1), SpeakerName(speaker: 2)])
        book.applyPlatform(Self.result([Self.voice(1, .named("Sam"), [("Sam", 90)])]))
        book.recognise("Tal", as: 1)                     // the voice book disagrees
        #expect(book.name(for: 1) == "Sam")
        let transcript = "[00:01] Sam: hello Tal how are you today\n[00:05] them (speaker 2): fine thanks Sam"
        let out = TranscriptNaming.apply([.init(speaker: 1, name: "Tal", evidence: "hello Tal how are you today")],
                                         to: book, clusters: [1, 2], transcript: transcript)
        #expect(out.name(for: 1) == "Sam")
    }

    @Test func aNameTheLightGivesComesOffAWeakerVoice() {
        var book = SpeakerNameBook(names: [SpeakerName(speaker: 1),
                                           SpeakerName(speaker: 2, name: "Sam", confidence: .likely, source: .voice)])
        book.applyPlatform(Self.result([Self.voice(1, .named("Sam"), [("Sam", 90)])]))
        #expect(book.name(for: 1) == "Sam")
        #expect(book.name(for: 2) == nil)
    }

    /// One name, one voice: a book whose names repeat cannot be read back
    /// by `speaker(named:)`, so renaming the second voice later would
    /// rewrite the first one's lines. The longer voice keeps it, whichever
    /// comes first. Revert: name whichever voice comes last (drop the
    /// `holder` check) and the 30-second voice wins.
    @Test func onePersonOnTwoVoicesNamesTheLongerOne() {
        var book = SpeakerNameBook(names: [SpeakerName(speaker: 1), SpeakerName(speaker: 2)])
        book.applyPlatform(Self.result([Self.voice(1, .named("Sam"), [("Sam", 300)]),
                                        Self.voice(2, .named("Sam"), [("Sam", 30)])]))
        #expect(book.name(for: 1) == "Sam")
        #expect(book.name(for: 2) == nil)
        #expect(book.entry(for: 2)?.candidates.first == "Sam")
    }

    @Test func unsureAndMixedVoicesGetCandidatesNeverTheOwner() {
        var book = SpeakerNameBook(names: [SpeakerName(speaker: 1, candidates: ["Dan"])])
        book.applyPlatform(Self.result([Self.voice(1, .mixed([]), [("Sam", 40), ("Owner Person", 35), ("Tal", 30)])],
                                       owner: "Owner Person"))
        #expect(book.name(for: 1) == nil)
        #expect(book.entry(for: 1)?.candidates == ["Sam", "Tal", "Dan"])
    }

    @Test func theVoiceBookLearnsFromTheLightOnlyWhenItWasOverwhelming() {
        var record = MeetingRecord(startedAt: Date(), durationSeconds: 600, folder: "/tmp/x", speakers: [1, 2])
        record.voiceprints = [VoicePrint(speaker: 1, vector: [1, 0, 0]), VoicePrint(speaker: 2, vector: [0, 1, 0])]
        record.speakerNames = [
            SpeakerName(speaker: 1, name: "Sam", confidence: .likely, source: .platform,
                        light: .init(share: 0.95, seconds: 300)),
            SpeakerName(speaker: 2, name: "Tal", confidence: .likely, source: .platform,
                        light: .init(share: 0.75, seconds: 300)),
        ]
        var vb = VoiceBook()
        let learned = vb.learn(from: record)
        #expect(learned == ["Sam"])
    }
}

struct PlatformNamesInTheNotesTests {

    /// Remembers what it was asked, and names the action item's owner by
    /// whatever the transcript it was given calls the first voice — which
    /// is what a model does.
    final class Brain: MeetingBrain, @unchecked Sendable {
        private let lock = NSLock()
        private var asked = ""
        var prompt: String { lock.lock(); defer { lock.unlock() }; return asked }
        func complete(system: String, user: String) async throws -> String {
            lock.lock(); asked = user; lock.unlock()
            let who = user.contains("Sam Rivers:") ? "Sam Rivers" : "speaker 1"
            return #"{"title":"Release","summary":"\#(who) will ship on Tuesday.","decisions":[],"action_items":[{"who":"\#(who)","what":"ship the release","when":"Tuesday"}],"open_questions":[],"topics":[]}"#
        }
    }

    static let segments = [
        Segment(start: 0, end: 30, speaker: .them(1), text: "we ship the release on Tuesday"),
        Segment(start: 31, end: 33, speaker: .you, text: "sounds good to me"),
    ]
    static let drift = DriftReport(systemSeconds: 34, micSeconds: 34, wallSeconds: 34)

    static func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lights-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func theTranscriptAndTheNotesUseTheNameFromTheCall() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        try """
            {"meta":{"v":1,"platform":"teams","startedAtEpochMs":\(Int(start.timeIntervalSince1970 * 1000))}}
            {"participant":{"pid":"p1","name":"Sam Rivers"}}
            {"obs":{"tMs":0,"speaking":["p1"]}}
            {"obs":{"tMs":10000,"speaking":["p1"]}}
            {"obs":{"tMs":20000,"speaking":["p1"]}}
            {"obs":{"tMs":30000,"speaking":[]}}
            {"end":{"tMs":34000}}
            """.write(to: dir.appendingPathComponent(SpeakerLightLog.fileName), atomically: true, encoding: .utf8)
        let brain = Brain()
        let out = await MeetingSummary.write(folder: dir, segments: Self.segments, startedAt: start, duration: 34,
                                             drift: Self.drift, brain: brain, summarise: true)
        // The AI read the transcript with the name in it, never the number.
        #expect(brain.prompt.contains("Sam Rivers: we ship the release"))
        #expect(!brain.prompt.contains("speaker 1"))
        #expect(out.record.speakerLights == SpeakerLightLog.fileName)
        #expect(out.record.nameBook.name(for: 1) == "Sam Rivers")
        #expect(out.record.speakerNames.first?.source == .platform)
        let transcript = try String(contentsOf: dir.appendingPathComponent("transcript.txt"), encoding: .utf8)
        #expect(transcript.contains("Sam Rivers: we ship the release"))
        #expect(out.record.notes?.actionItems.first?.who == "Sam Rivers")
        // It is in the saved record, so the meeting says where its names came from.
        let saved = try MeetingRecord.load(dir.appendingPathComponent("meeting.json"))
        #expect(saved.speakerLights == SpeakerLightLog.fileName)
    }

    /// No lights file, no change: byte for byte what a meeting wrote before.
    @Test func withoutALightsFileNothingChanges() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let brain = Brain()
        let out = await MeetingSummary.write(folder: dir, segments: Self.segments, startedAt: start, duration: 34,
                                             drift: Self.drift, brain: brain, summarise: true)
        #expect(out.record.speakerLights == nil)
        #expect(out.record.lightsLine == nil)
        #expect(out.record.nameBook.name(for: 1) == nil)
        #expect(brain.prompt.contains("them (speaker 1): we ship the release"))
        // The live pass's transcript is not even touched.
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.txt").path))
        #expect(out.record.notes?.actionItems.first?.who == "speaker 1")
        let json = try String(contentsOf: dir.appendingPathComponent("meeting.json"), encoding: .utf8)
        #expect(!json.contains("speakerLights"))
        #expect(!json.contains("\"light\""))
    }
}
