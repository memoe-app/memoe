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

    /// One person on two microphones is two samples, and matches either.
    @Test func aPersonIsRecognisedByTheBestOfTheirSamples() {
        let laptop = v(1, 0, 0), headset = v(0, 1, 0)
        var book = VoiceBook()
        book.learn("Eli", laptop, exemplars: [laptop])
        book.learn("Eli", headset, exemplars: [headset])
        #expect(book.people.count == 1 && book.people[0].exemplars?.count == 2)
        // The mean of the two is like neither; the samples are like each.
        let found = book.recognise([VoicePrint(speaker: 1, vector: headset, exemplars: [headset])])
        #expect(found.map(\.name) == ["Eli"])
        // And no more than six are kept.
        for _ in 0..<10 { book.learn("Eli", laptop, exemplars: [laptop]) }
        #expect(book.people[0].exemplars?.count == VoiceBook.maxExemplars)
    }
}
