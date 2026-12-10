import Foundation
import Testing
@testable import MoeMeeting

// Remembering a named voice between meetings (2026-12-02). The vectors are
// invented: three directions in a small space stand in for three people,
// and a nudge off a direction stands in for the same person on another day.

private func v(_ x: Float, _ y: Float, _ z: Float) -> [Float] { [x, y, z, 0.1] }
private let eli = v(1, 0, 0), justin = v(0, 1, 0), dana = v(0, 0, 1)
private func near(_ a: [Float], _ by: Float = 0.25) -> [Float] { [a[0] + by, a[1] + by, a[2], a[3]] }

@Suite struct VoiceMemory {

    @Test func fingerprintsAreNumberedAsTheTranscriptNumbersThem() {
        let spans = [
            SpeakerSpan("B", 0, 4, embedding: eli),
            SpeakerSpan("A", 5, 6, embedding: justin),
            SpeakerSpan("B", 7, 8, embedding: near(eli, 0.1)),
            SpeakerSpan("C", 9, 10),                       // no fingerprint: left out
        ]
        let prints = VoicePrints.centroids(spans)
        #expect(prints.map(\.speaker) == [1, 2])
        #expect(VoicePrints.similarity(prints[0].vector, eli) > 0.95)
        #expect(VoicePrints.similarity(prints[1].vector, justin) > 0.99)
        // In a room, the owner's own voice is not one of the numbered ones.
        #expect(VoicePrints.centroids(spans, owner: "B").map(\.speaker) == [1])
    }

    @Test func aNamedVoiceIsRecognisedInTheNextMeeting() {
        var book = VoiceBook()
        book.learn("Eli", eli)
        book.learn("Justin", justin)
        let found = book.recognise([VoicePrint(speaker: 1, vector: near(justin)),
                                    VoicePrint(speaker: 2, vector: near(eli)),
                                    VoicePrint(speaker: 3, vector: dana)])
        #expect(found.map(\.name) == ["Justin", "Eli"])
        #expect(found.map(\.speaker) == [1, 2])       // and the stranger keeps a number
    }

    /// A wrong name is worse than "Speaker 2": every doubtful case is no name.
    @Test func doubtIsNoName() {
        var book = VoiceBook()
        book.learn("Eli", eli)
        book.learn("Ellis", near(eli, 0.05))           // two people who sound alike
        #expect(book.recognise([VoicePrint(speaker: 1, vector: eli)]).isEmpty)

        var one = VoiceBook()
        one.learn("Eli", eli)
        // Not like him at all.
        #expect(one.recognise([VoicePrint(speaker: 1, vector: dana)]).isEmpty)
        // Two voices that both sound like Eli: neither is called Eli.
        #expect(one.recognise([VoicePrint(speaker: 1, vector: eli),
                               VoicePrint(speaker: 2, vector: near(eli, 0.1))]).isEmpty)
        // A name the invite already used in this meeting is left alone.
        #expect(one.recognise([VoicePrint(speaker: 1, vector: eli)], taken: ["eli"]).isEmpty)
    }

    @Test func aRecordTeachesItsNamedVoicesButNeverARecognisedOne() {
        var r = MeetingRecord(startedAt: Date(timeIntervalSince1970: 0), durationSeconds: 60, folder: "/tmp/x")
        r.speakers = [1, 2, 3]
        r.voiceprints = [VoicePrint(speaker: 1, vector: eli), VoicePrint(speaker: 2, vector: justin),
                         VoicePrint(speaker: 3, vector: dana)]
        r.speakerNames = [
            SpeakerName(speaker: 1, name: "Eli", confidence: .confirmed, source: .user),
            SpeakerName(speaker: 2, name: "Justin", confidence: .likely, source: .voice),
            SpeakerName(speaker: 3),
        ]
        var book = VoiceBook()
        #expect(book.learn(from: r) == ["Eli"])
        #expect(book.people.map(\.name) == ["Eli"])
        // The same person again moves the mean, and counts.
        r.voiceprints = [VoicePrint(speaker: 1, vector: near(eli))]
        book.learn(from: r)
        #expect(book.people.count == 1 && book.people[0].meetings == 2)
        book.forget("eli")
        #expect(book.people.isEmpty)
    }

    @Test func aRecognisedNameOnlyFillsAnEmptyPlace() {
        var names = SpeakerNameBook(names: [SpeakerName(speaker: 1, name: "Dana", confidence: .likely, source: .calendar)])
        names.recognise("Eli", as: 1)                  // already Dana
        names.recognise("Dana", as: 2)                 // Dana is speaker 1
        names.recognise("Eli", as: 2)
        #expect(names.name(for: 1) == "Dana")
        #expect(names.name(for: 2) == "Eli")
        #expect(names.entry(for: 2)?.source == .voice)
    }

    @Test func theBookAndTheRecordSurviveTheirFiles() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("moe-voices-\(UUID().uuidString)/people-voices.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var book = VoiceBook()
        book.learn("Eli", eli)
        book.save(url)
        #expect(VoiceBook.load(url).people.map(\.name) == ["Eli"])
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(VoiceBook.load(url.appendingPathExtension("missing")).people.isEmpty)

        var r = MeetingRecord(startedAt: Date(timeIntervalSince1970: 0), durationSeconds: 60, folder: "/tmp/x")
        r.voiceprints = [VoicePrint(speaker: 1, vector: eli)]
        let back = try MeetingRecord.decoder().decode(MeetingRecord.self, from: r.json())
        #expect(back.voiceprints == r.voiceprints)
    }
}

@Suite struct VoiceExemplars {

    private func v(_ x: Float, _ y: Float, _ z: Float) -> [Float] { [x, y, z, 0.1] }

    /// The clean stretches only: long enough, not too long, nobody over them.
    @Test func exemplarsAreTheLongCleanStretches() {
        let a = v(1, 0, 0), b = v(0, 1, 0)
        let spans = [
            SpeakerSpan("A", 0, 0.6, embedding: a),            // a blip
            SpeakerSpan("A", 1, 5, embedding: a),              // clean, 4 s
            SpeakerSpan("A", 6, 9, embedding: v(1, 0.3, 0)),   // talked over by B
            SpeakerSpan("B", 8, 12, embedding: b),
            SpeakerSpan("A", 20, 45, embedding: a),            // too long to be one breath
            SpeakerSpan("A", 50, 52, embedding: v(1, 0.1, 0)), // clean, 2 s
        ]
        let ex = VoicePrints.exemplars(of: "A", in: spans)
        #expect(ex.count == 2)
        #expect(VoicePrints.similarity(ex[0], a) > 0.99)       // longest first
        let prints = VoicePrints.centroids(spans)
        #expect(prints.first { $0.speaker == 1 }?.exemplars?.count == 2)
    }

    /// The cap still holds, and every sample records where it came from.
    @Test func samplesAreCappedAndKeepTheirProvenance() {
        let laptop = v(1, 0, 0)
        var book = VoiceBook()
        book.learn("Person Q", laptop, exemplars: [laptop], source: .named, at: Date(timeIntervalSince1970: 0))
        for _ in 0..<10 { book.learn("Person Q", laptop, exemplars: [laptop], source: .light, at: Date(timeIntervalSince1970: 9)) }
        #expect(book.people[0].exemplars?.count == VoiceBook.maxExemplars)
        #expect(book.people[0].provenance?.count == VoiceBook.maxExemplars)
        #expect(book.people[0].provenance?.last == VoiceBook.Provenance(source: .light, meeting: Date(timeIntervalSince1970: 9)))
    }
}

// Voice book hygiene (docs/MEETING-ACCURACY.md, step 8). Invented vectors:
// directions in a small space stand in for people. Each guard was reverted
// once and seen red; the revert is named on the test.
@Suite struct VoiceBookHygiene {

    private func v(_ x: Float, _ y: Float, _ z: Float) -> [Float] { [x, y, z, 0.1] }
    private var a: [Float] { v(1, 0, 0) }
    private var b: [Float] { v(0, 1, 0) }
    private var c: [Float] { v(0, 0, 1) }
    private func near(_ x: [Float], _ by: Float = 0.2) -> [Float] { [x[0] + by, x[1] + by * 0.5, x[2] + by * 0.3, x[3]] }

    /// One sample of someone else in an entry used to be enough: the best
    /// single pair decided. The whole-voice average does not swing on it.
    /// Revert: `score` back to the best exemplar pair → B's voice is named
    /// "Person A". Red.
    @Test func oneStraySampleDoesNotNameAStranger() {
        var book = VoiceBook()
        book.learn("Person A", a, exemplars: [a, near(a), b])     // b: a merged voice's stretch
        let stranger = VoicePrint(speaker: 1, vector: b, exemplars: [b], seconds: 300)
        #expect(book.recognise([stranger]).isEmpty)
        let her = VoicePrint(speaker: 2, vector: near(a, 0.1), exemplars: [c], seconds: 300)
        #expect(book.recognise([her]).map(\.name) == ["Person A"])
    }

    /// Revert: the `minSeconds` guard → the ghost is named. Red.
    @Test func aGhostVoiceIsNotScored() {
        var book = VoiceBook()
        book.learn("Person A", a)
        #expect(book.recognise([VoicePrint(speaker: 1, vector: a, seconds: 6)]).isEmpty)
        #expect(book.recognise([VoicePrint(speaker: 1, vector: a, seconds: 60)]).count == 1)
        // A record from before seconds were kept is still scored.
        #expect(book.recognise([VoicePrint(speaker: 1, vector: a)]).count == 1)
    }

    /// Revert: the `onCall` filter → Person A is named on a call they were
    /// never on. Red.
    @Test func onlyPeopleOnTheCallAreCandidates() {
        var book = VoiceBook()
        book.learn("Person A", a)
        let voice = [VoicePrint(speaker: 1, vector: a, seconds: 60)]
        #expect(book.recognise(voice, onCall: ["Kim Ash", "Lee Park"]).isEmpty)
        #expect(book.recognise(voice, onCall: ["Person A"]).count == 1)
        #expect(book.recognise(voice, onCall: nil).count == 1)          // not known: the book
        var first = VoiceBook()
        first.learn("Dana", a)
        #expect(first.recognise(voice, onCall: ["Dana Roe"]).count == 1)  // a first name, one Dana
        #expect(first.recognise(voice, onCall: ["Dana Roe", "Dana Lin"]).isEmpty)
    }

    /// Only the person's naming and the light's confirmed stretches teach.
    /// Revert: the `.calendar, .transcript` case to learn → the invite's
    /// guess is learned. Red.
    @Test func onlyConfirmedNamesTeach() {
        var r = MeetingRecord(startedAt: Date(timeIntervalSince1970: 100), durationSeconds: 600, folder: "/tmp/x")
        var lit = VoicePrint(speaker: 1, vector: a, exemplars: [a, near(a), b], seconds: 300)
        lit.lightConfirmed = [true, true, false]
        r.voiceprints = [lit, VoicePrint(speaker: 2, vector: b, exemplars: [b], seconds: 300),
                         VoicePrint(speaker: 3, vector: c, exemplars: [c], seconds: 300)]
        r.speakerNames = [
            SpeakerName(speaker: 1, name: "Person A", confidence: .likely, source: .platform,
                        light: .init(share: 0.95, seconds: 200)),
            SpeakerName(speaker: 2, name: "Person B", confidence: .likely, source: .calendar),
            SpeakerName(speaker: 3, name: "Person C", confidence: .likely, source: .transcript),
        ]
        var book = VoiceBook()
        #expect(book.learn(from: r) == ["Person A"])
        // Two of three samples: the one the light did not confirm stays out.
        #expect(book.people[0].exemplars?.count == 2)
        #expect(book.people[0].provenance?.map(\.source) == [.light, .light])
        // A weak light teaches nothing.
        r.speakerNames[0].light = .init(share: 0.6, seconds: 200)
        var none = VoiceBook()
        #expect(none.learn(from: r).isEmpty)
    }

    /// The audit moves a disagreeing sample aside and keeps it. Revert:
    /// `quarantineBelow` to -1 → nothing is set aside. Red.
    @Test func theAuditSetsAStraySampleAside() {
        var book = VoiceBook()
        book.learn("Person A", a, exemplars: [a, near(a, 0.1), near(a, 0.2), b])
        book.learn("Person B", b, exemplars: [b, near(b, 0.1), near(b, 0.2)])
        let (out, findings) = book.audited()
        #expect(findings.map(\.quarantined) == [1, 0])
        #expect(findings.map(\.held) == [false, false])
        #expect(out.people[0].exemplars?.count == 3)
        #expect(out.people[0].quarantined?.count == 1)                  // kept, not deleted
        // The entry's average had the stray in it; the samples left decide.
        #expect(VoicePrints.similarity(out.people[0].centroid, a) > 0.95)
        // Run twice, nothing more moves.
        #expect(out.audited().findings.map(\.quarantined) == [0, 0])
    }

    /// An entry that is two people is held out of recognition. Revert: the
    /// `person.held != true` filter in `recognise` → it is still matched. Red.
    @Test func anEntryThatIsTwoPeopleIsHeldOut() {
        var book = VoiceBook()
        book.learn("Person D", a, exemplars: [a, b])
        let (out, findings) = book.audited()
        #expect(findings.first?.held == true)
        #expect(out.people[0].held == true)
        #expect(out.recognise([VoicePrint(speaker: 1, vector: a, seconds: 60)]).isEmpty)
        #expect(out.people.count == 1)                                  // still there
    }

    /// The meeting's own naming reads the book this way: audited, and only
    /// the people on the invite. Revert: `onCall` not passed in
    /// `MeetingSummary.write` → Person A is named on a call they were never
    /// invited to; `.audited()` dropped → the two-person entry names a
    /// voice. Red.
    @Test func theMeetingReadsTheBookThroughTheHygiene() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let segs = [Segment(start: 0, end: 60, speaker: .them(1), text: "one"),
                    Segment(start: 60, end: 120, speaker: .them(2), text: "two")]
        let prints = [VoicePrint(speaker: 1, vector: a, exemplars: [a], seconds: 60),
                      VoicePrint(speaker: 2, vector: b, exemplars: [b], seconds: 60)]
        func named(book: VoiceBook, invited: [String]) async -> [String?] {
            let url = dir.appendingPathComponent("book-\(UUID().uuidString).json")
            book.save(url)
            let out = await MeetingSummary.write(
                folder: dir, segments: segs, startedAt: Date(), duration: 120,
                drift: DriftReport(systemFrames: 1_920_000, micFrames: 1_920_000, wallSeconds: 120),
                attendees: invited.map { MeetingAttendee(name: $0) }, voiceprints: prints, voiceBook: url,
                brain: nil, summarise: false)
            return [1, 2].map { out.record.nameBook.name(for: $0) }
        }
        var known = VoiceBook()
        known.learn("Person A", a)
        #expect(await named(book: known, invited: ["Kim Ash", "Lee Park"]) == [nil, nil])
        #expect(await named(book: known, invited: ["Person A", "Lee Park"]) == ["Person A", nil])
        var mixed = VoiceBook()
        mixed.learn("Person A", a, exemplars: [a, b, c])
        #expect(await named(book: mixed, invited: ["Person A", "Lee Park"]) == [nil, nil])
    }

    /// The light confirms a stretch when it lit that person alone.
    @Test func theLightConfirmsAStretch() {
        let rows = [#"{"meta":{"v":1,"platform":"google_meet"}}"#,
                    #"{"participant":{"pid":"a","name":"Person A"}}"#,
                    #"{"participant":{"pid":"b","name":"Person B"}}"#,
                    #"{"obs":{"tMs":0,"speaking":["a"]}}"#,
                    #"{"obs":{"tMs":20000,"speaking":["a","b"]}}"#,
                    #"{"obs":{"tMs":30000,"speaking":null,"reason":"source_missing"}}"#,
                    #"{"obs":{"tMs":40000,"speaking":["a"]}}"#,
                    #"{"obs":{"tMs":54000,"speaking":["b"]}}"#,
                    #"{"end":{"tMs":60000}}"#]
        let log = SpeakerLightLog.parse(rows.joined(separator: "\n"))!
        func ok(_ name: String, _ s: Double, _ e: Double) -> Bool {
            SpeakerLightMatch.confirms(log: log, clockOffset: 0, lag: 0, name: name, start: s, end: e)
        }
        #expect(ok("Person A", 2, 8))
        #expect(!ok("Person B", 2, 8))
        #expect(!ok("Person A", 22, 28))      // someone else lit too
        #expect(!ok("Person A", 31, 38))      // unreadable
        // Mostly A, but B alone for the last six seconds: not A's stretch.
        // Revert: drop "only that person lit" → confirmed. Red.
        #expect(ok("Person A", 41, 53))
        #expect(!ok("Person A", 40, 60))
    }
}
