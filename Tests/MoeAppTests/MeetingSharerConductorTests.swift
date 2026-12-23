import CryptoKit
import Foundation
import MoeIsland
import MoeMeeting
import Testing
@testable import Moe

/// docs/MEETING-SHARING.md §5.2, driven through the real Conductor: a rule
/// matches a meeting that just ended, the strip counts down, and what the
/// person presses decides whether the courier is ever called.
@MainActor
@Suite(.serialized)
struct MeetingSharerConductorTests {

    /// Records what would have gone to the edge, and keeps the key so the
    /// test can open what was sealed.
    final class FakeCourier: MeetingShareCourier, @unchecked Sendable {
        struct Call { let id: String; let recipient: String; let sealed: Data; let keyText: String; let days: Int }
        private let lock = NSLock()
        private var _calls: [Call] = []
        var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }
        /// Every id a request carried, refused or not.
        private var _tried: [String] = []
        var tried: [String] { lock.lock(); defer { lock.unlock() }; return _tried }
        var refuse: Error?
        /// Refuse only these addresses.
        var refuseTo: Set<String> = []
        var baa: Bool? = false
        var baaDelay: Duration = .zero

        func share(id: String, recipient: String, senderName: String, sealed: Data, keyText: String,
                   days: Int, pdf: Data?) async throws -> (id: String, expiresAt: Date?) {
            lock.lock(); _tried.append(id); lock.unlock()
            if let refuse { throw refuse }
            if refuseTo.contains(recipient) { throw MeetingShareRefusedForTest() }
            lock.lock(); _calls.append(Call(id: id, recipient: recipient, sealed: sealed, keyText: keyText, days: days))
            lock.unlock()
            return (id, Date(timeIntervalSinceNow: 30 * 86_400))
        }
        func stop(_ id: String) async throws -> Bool { true }
        func accountHasBAA() async -> Bool? {
            if baaDelay > .zero { try? await Task.sleep(for: baaDelay) }
            return baa
        }
        var received: [ReceivedShare] = []
        var answers: [(String, ShareAnswer)] = []
        func inbox() async throws -> [ReceivedShare] { received }
        func answer(_ id: String, _ answer: ShareAnswer) async throws { answers.append((id, answer)) }
        func delivery(set: ShareDeliveryChoice?) async throws -> ShareDeliveryChoice { set ?? .memoe }
    }

    private static func meeting(_ name: String) throws -> MeetingRecord {
        let folder = Paths.meetings.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var record = MeetingRecord(startedAt: Date(), durationSeconds: 600, folder: folder.path,
                                   notes: MeetingNotes(title: "Weekly sync",
                                                       summary: "The launch stays on the 14th."))
        record.attendees = [MeetingAttendee(name: "Dan Ross", email: "dan@acme.com")]
        return record
    }

    private static func make(rule mode: ShareMode,
                             people: [(String, String)] = [("dan@acme.com", "Dan Ross")]) throws -> (Conductor, FakeCourier) {
        try StallGuardConductorTests.requireScratchHome()
        let rules = people.map { address, name in
            ShareRule(recipient: ShareRecipient(address: address, name: name),
                      match: ShareMatch(kind: .attendee, value: "dan@acme.com"),
                      content: .summaryAndActions, mode: mode)
        }
        try ShareRuleBook(rules: rules).save(MeetingSharing.ruleBookURL)
        let (moe, _) = try StallGuardConductorTests.make()
        moe.cloudSnapshot = CloudSnapshot(tier: "free", enrolled: true)
        moe.meetingShareStrip(.island, seen: true)
        let courier = FakeCourier()
        Cloud.meetingShares = courier
        return (moe, courier)
    }

    private static func cleanUp(_ moe: Conductor) {
        moe.cancelPendingMeetingShares(why: "test over")
        moe.poseMeetingForTest(.off)
        Cloud.meetingShares = nil
        try? FileManager.default.removeItem(at: MeetingSharing.ruleBookURL)
    }

    @Test func aMatchingRuleShowsTheCountdownAndSendsNothingYet() throws {
        let (moe, courier) = try Self.make(rule: .countdown)
        defer { Self.cleanUp(moe) }
        moe.offerMeetingShares(try Self.meeting("share-countdown"))
        let pending = try #require(moe.meetingSharePending, "a matching rule offered nothing")
        #expect(pending.countdown)
        #expect(pending.state == .waiting)
        #expect(pending.line(now: pending.startedAt.addingTimeInterval(13)) == "Sending the notes to Dan Ross in 47 s")
        #expect(courier.calls.isEmpty, "the countdown is the consent: nothing goes before it runs out")
    }

    @Test func cancelSendsNothingEver() async throws {
        let (moe, courier) = try Self.make(rule: .countdown)
        defer { Self.cleanUp(moe) }
        moe.offerMeetingShares(try Self.meeting("share-cancel"))
        moe.cancelPendingMeetingShares()
        #expect(moe.meetingSharePending == nil)
        #expect(moe.meetingShareTimer == nil)
        // And a late Send now finds nothing to send.
        await moe.sendPendingMeetingShares(why: "late")
        #expect(courier.calls.isEmpty)
    }

    @Test func sendNowSealsTheNotesAndWritesTheReceipt() async throws {
        let (moe, courier) = try Self.make(rule: .countdown)
        defer { Self.cleanUp(moe) }
        let record = try Self.meeting("share-now")
        moe.offerMeetingShares(record)
        await moe.sendPendingMeetingShares(why: "Send now")

        let call = try #require(courier.calls.first)
        #expect(courier.calls.count == 1)
        #expect(call.recipient == "dan@acme.com")
        #expect(call.days == MeetingSharing.days)
        // What went is ciphertext, and the key it went with opens it.
        #expect(!String(decoding: call.sealed, as: UTF8.self).contains("launch"))
        let key = try #require(Data(base64Encoded: call.keyText.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="))
        let opened = try SealedShare.open(call.sealed, key: key)
        #expect(String(decoding: opened, as: UTF8.self).contains("The launch stays on the 14th."))

        #expect(moe.meetingSharePending?.state == .sent("Shared with Dan Ross."))
        let receipts = ShareReceipts.load(URL(fileURLWithPath: record.folder))
        // The id was minted on this Mac and is the one the receipt keeps.
        #expect(UUID(uuidString: call.id) != nil)
        #expect(receipts.map(\.id) == [call.id])
        #expect(receipts.first?.rule != nil)
    }

    @Test func anAskRuleWaitsForSendWithNoClock() throws {
        let (moe, courier) = try Self.make(rule: .ask)
        defer { Self.cleanUp(moe) }
        moe.offerMeetingShares(try Self.meeting("share-ask"))
        let pending = try #require(moe.meetingSharePending)
        #expect(!pending.countdown)
        #expect(moe.meetingShareTimer == nil, "an ask rule must not run a clock")
        #expect(pending.line(now: Date()) == "Share the notes with Dan Ross?")
        #expect(courier.calls.isEmpty)
    }

    @Test func withoutAnAccountItSaysSoAndSendsNothing() async throws {
        let (moe, courier) = try Self.make(rule: .countdown)
        defer { Self.cleanUp(moe) }
        moe.cloudSnapshot = CloudSnapshot(tier: nil, enrolled: false)
        moe.offerMeetingShares(try Self.meeting("share-signed-out"))
        #expect(moe.meetingSharePending?.state == .failed(MeetingSharing.needsAccount))
        #expect(moe.meetingShareTimer == nil)
        await moe.sendPendingMeetingShares(why: "Send now")
        #expect(courier.calls.isEmpty)
    }

    @Test func aRefusalIsSaidAndNoReceiptIsWritten() async throws {
        let (moe, courier) = try Self.make(rule: .countdown)
        defer { Self.cleanUp(moe) }
        struct Refused: Error, CustomStringConvertible { var description: String { "The email could not be sent, so nothing was shared." } }
        courier.refuse = Refused()
        let record = try Self.meeting("share-refused")
        moe.offerMeetingShares(record)
        await moe.sendPendingMeetingShares(why: "Send now")
        #expect(moe.meetingSharePending?.state == .failed("The email could not be sent, so nothing was shared."))
        // Only the id kept for a retry; no share.
        #expect(ShareReceipts.load(URL(fileURLWithPath: record.folder)).filter { !$0.isPending }.isEmpty)
    }

    @Test func deletingTheMeetingCancelsItsCountdown() throws {
        let (moe, courier) = try Self.make(rule: .countdown)
        defer { Self.cleanUp(moe) }
        let record = try Self.meeting("share-deleted")
        moe.offerMeetingShares(record)
        moe.deleteMeeting(folder: URL(fileURLWithPath: record.folder))
        #expect(moe.meetingSharePending == nil)
        #expect(courier.calls.isEmpty)
    }
}

struct MeetingShareRefusedForTest: Error, CustomStringConvertible {
    var description: String { "Memoe's server could not be reached, so nothing was shared." }
}

/// The review of 2026-12-04: the countdown never sends with nobody able to
/// cancel it, keeps every waiting share, and its minute is a setting the
/// tests can shorten — so "nothing after the deadline" is a measured fact.
///
/// In the same suite as the tests above, so they run one at a time: they
/// all set `Cloud.meetingShares`, which is one value for the whole process.
extension MeetingSharerConductorTests {
    typealias Fake = FakeCourier

    private static func cdMeeting(_ name: String, people: [(String, String)] = [("dan@acme.com", "Dan Ross")]) throws -> MeetingRecord {
        let folder = Paths.meetings.appendingPathComponent(name + "-" + UUID().uuidString.prefix(6), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var record = MeetingRecord(startedAt: Date(), durationSeconds: 600, folder: folder.path,
                                   notes: MeetingNotes(title: "Weekly sync", summary: "The launch stays on the 14th."))
        record.attendees = people.map { MeetingAttendee(name: $0.1, email: $0.0) }
        return record
    }

    /// Rules for each person on any meeting with Dan; a short countdown.
    private static func cdMake(_ people: [(String, String)] = [("dan@acme.com", "Dan Ross")],
                             seconds: TimeInterval = 0.25, mode: ShareMode = .countdown) throws -> (Conductor, Fake) {
        try StallGuardConductorTests.requireScratchHome()
        let rules = people.map { address, name in
            ShareRule(recipient: ShareRecipient(address: address, name: name),
                      match: ShareMatch(kind: .attendee, value: "dan@acme.com"), content: .summary, mode: mode)
        }
        try ShareRuleBook(rules: rules).save(MeetingSharing.ruleBookURL)
        let (moe, _) = try StallGuardConductorTests.make()
        moe.cloudSnapshot = CloudSnapshot(tier: "free", enrolled: true)
        moe.meetingShareCountdownSeconds = seconds
        moe.meetingShareStrip(.island, seen: true)
        let courier = Fake()
        Cloud.meetingShares = courier
        return (moe, courier)
    }

    private static func cdCleanUp(_ moe: Conductor) {
        moe.cancelPendingMeetingShares(why: "test over")
        moe.poseMeetingForTest(.off)
        Cloud.meetingShares = nil
        try? FileManager.default.removeItem(at: MeetingSharing.ruleBookURL)
    }

    private static func cdFolder(_ r: MeetingRecord) -> URL { URL(fileURLWithPath: r.folder, isDirectory: true) }

    @Test func theCountdownSendsWhenItRunsOut() async throws {
        let (moe, courier) = try Self.cdMake()
        defer { Self.cdCleanUp(moe) }
        let record = try Self.cdMeeting("cd-expiry")
        moe.offerMeetingShares(record)
        #expect(courier.calls.isEmpty)
        try await Task.sleep(for: .milliseconds(800))
        #expect(courier.calls.map(\.recipient) == ["dan@acme.com"])
        #expect(moe.meetingSharePending?.state == .sent("Shared with Dan Ross."))
    }

    @Test func cancelSendsNothingAfterTheDeadline() async throws {
        let (moe, courier) = try Self.cdMake()
        defer { Self.cdCleanUp(moe) }
        moe.offerMeetingShares(try Self.cdMeeting("cd-cancel"))
        moe.cancelPendingMeetingShares()
        try await Task.sleep(for: .milliseconds(800))
        #expect(courier.calls.isEmpty)
    }

    @Test func deleteSendsNothingAfterTheDeadline() async throws {
        let (moe, courier) = try Self.cdMake()
        defer { Self.cdCleanUp(moe) }
        let record = try Self.cdMeeting("cd-delete")
        moe.offerMeetingShares(record)
        moe.deleteMeeting(folder: Self.cdFolder(record))
        try await Task.sleep(for: .milliseconds(800))
        #expect(courier.calls.isEmpty)
    }

    @Test func closingTheNotesPanelKeepsTheSharesAndSendsNothing() async throws {
        let (moe, courier) = try Self.cdMake()
        defer { Self.cdCleanUp(moe) }
        let record = try Self.cdMeeting("cd-dismiss")
        moe.poseMeetingForTest(.done(url: Self.cdFolder(record)))
        moe.offerMeetingShares(record)
        moe.dismissMeetingOutcome()   // the panel's ✕
        #expect(moe.meetingSharePending == nil)
        #expect(ParkedShares.load(Self.cdFolder(record)).map(\.recipient.address) == ["dan@acme.com"])
        try await Task.sleep(for: .milliseconds(800))
        #expect(courier.calls.isEmpty, "no Cancel on screen: nothing may send")
    }

    @Test func theNextMeetingStartingKeepsTheSharesAndSendsNothing() async throws {
        let (moe, courier) = try Self.cdMake()
        defer { Self.cdCleanUp(moe) }
        let record = try Self.cdMeeting("cd-next")
        moe.poseMeetingForTest(.done(url: Self.cdFolder(record)))
        moe.offerMeetingShares(record)
        moe.poseMeetingForTest(.starting)   // what accepting the next meeting's offer does
        #expect(moe.meetingSharePending == nil)
        #expect(ParkedShares.load(Self.cdFolder(record)).count == 1)
        try await Task.sleep(for: .milliseconds(800))
        #expect(courier.calls.isEmpty)
    }

    @Test func aSecondMeetingEndingKeepsTheFirstsShares() async throws {
        let (moe, courier) = try Self.cdMake()
        defer { Self.cdCleanUp(moe) }
        let first = try Self.cdMeeting("cd-first")
        let second = try Self.cdMeeting("cd-second")
        moe.offerMeetingShares(first)
        moe.offerMeetingShares(second)
        #expect(moe.meetingSharePending?.folder.path == Self.cdFolder(second).path)
        #expect(ParkedShares.load(Self.cdFolder(first)).map(\.recipient.address) == ["dan@acme.com"])
        try await Task.sleep(for: .milliseconds(800))
        #expect(courier.calls.count == 1, "only the second meeting's countdown ran out")
        #expect(ShareReceipts.load(Self.cdFolder(first)).isEmpty)
        #expect(ShareReceipts.load(Self.cdFolder(second)).count == 1)
    }

    @Test func editKeepsEveryWaitingShareForTheSheet() throws {
        let people = [("dan@acme.com", "Dan Ross"), ("ana@b.io", "Ana Li"), ("ben@c.io", "Ben Ode")]
        let (moe, courier) = try Self.cdMake(people)
        defer { Self.cdCleanUp(moe) }
        let record = try Self.cdMeeting("cd-edit", people: people)
        moe.offerMeetingShares(record)
        #expect(moe.meetingSharePending?.line(now: moe.meetingSharePending!.startedAt)
                == "Sending the notes to Dan Ross, Ana Li and Ben Ode in 1 s")
        moe.editPendingMeetingShares()
        #expect(moe.meetingSharePending == nil)
        #expect(moe.meetingShareTimer == nil)
        #expect(moe.meetingShareEditFolder == record.folder)
        #expect(Set(ParkedShares.load(Self.cdFolder(record)).map(\.recipient.address))
                == ["dan@acme.com", "ana@b.io", "ben@c.io"])
        #expect(courier.calls.isEmpty)
    }

    @Test func wakingStartsTheClockAgainInFull() async throws {
        let (moe, courier) = try Self.cdMake(seconds: 0.5)
        defer { Self.cdCleanUp(moe) }
        moe.offerMeetingShares(try Self.cdMeeting("cd-wake"))
        try await Task.sleep(for: .milliseconds(300))
        moe.meetingShareWillSleep()
        moe.meetingShareDidWake()
        // Past the first deadline, inside the new one: nothing yet.
        try await Task.sleep(for: .milliseconds(350))
        #expect(courier.calls.isEmpty, "nothing sends in the moments after a wake")
        try await Task.sleep(for: .milliseconds(700))
        #expect(courier.calls.count == 1)
    }

    @Test func sleepingStopsTheClock() async throws {
        let (moe, courier) = try Self.cdMake()
        defer { Self.cdCleanUp(moe) }
        moe.offerMeetingShares(try Self.cdMeeting("cd-sleep"))
        moe.meetingShareWillSleep()
        try await Task.sleep(for: .milliseconds(800))
        #expect(courier.calls.isEmpty)
        #expect(moe.meetingSharePending?.state == .waiting)
    }
}

/// The share sheet's work, without the sheet: several people, one share
/// each; rules one per person; the BAA answer awaited.
extension MeetingSharerConductorTests {

    private static func severalRecord() throws -> MeetingRecord {
        let folder = Paths.meetings.appendingPathComponent("several-" + UUID().uuidString.prefix(6), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var r = MeetingRecord(startedAt: Date(), durationSeconds: 600, folder: folder.path,
                              notes: MeetingNotes(title: "Weekly sync", summary: "The launch stays on the 14th."))
        r.calendarSeries = "uid-weekly@acme.com"
        r.eventTitle = "Weekly sync"
        return r
    }

    @Test func eachPersonGetsTheirOwnShare() async throws {
        try StallGuardConductorTests.requireScratchHome()
        let courier = Fake()
        courier.refuseTo = ["ben@c.io"]
        Cloud.meetingShares = courier
        defer { Cloud.meetingShares = nil }
        let r = try Self.severalRecord()
        let folder = URL(fileURLWithPath: r.folder, isDirectory: true)
        let people = [ShareRecipient(address: "dan@acme.com", name: "Dan Ross"),
                      ShareRecipient(address: "ana@b.io", name: "Ana Li"),
                      ShareRecipient(address: "ben@c.io", name: "Ben Ode")]
        try ParkedShares.add(people.map { PlannedShare(recipient: $0, content: .summary, mode: .countdown, ruleID: nil) },
                             in: folder)
        let outcome = await MeetingSharing.shareWithEach(record: r, folder: folder, people: people, content: .summary)
        #expect(outcome.map { $0.1 == nil } == [true, true, false])
        #expect(courier.calls.map(\.recipient) == ["dan@acme.com", "ana@b.io"])
        // Own id, own key, own sealed copy, own receipt.
        #expect(Set(courier.calls.map(\.id)).count == 2)
        #expect(Set(courier.calls.map(\.keyText)).count == 2)
        #expect(courier.calls[0].sealed != courier.calls[1].sealed)
        #expect(ShareReceipts.load(folder).filter { !$0.isPending }.map(\.address) == ["dan@acme.com", "ana@b.io"])
        // Who went is no longer waiting; who did not still is.
        #expect(ParkedShares.load(folder).map(\.recipient.address) == ["ben@c.io"])
        #expect(ShareResults.line(shared: ["Dan Ross", "Ana Li"], failed: 1) == "Shared with 2 · 1 could not be shared")
    }

    @Test func everyTimeMakesOneRulePerPerson() throws {
        let r = try Self.severalRecord()
        let people = [ShareRecipient(address: "dan@acme.com"), ShareRecipient(address: "ana@b.io")]
        let byPerson = MeetingSharing.makeRules(for: people, every: .person, record: r, content: .summary, mode: .ask)
        #expect(byPerson.map(\.recipient.address) == ["dan@acme.com", "ana@b.io"])
        #expect(byPerson.map(\.match) == [ShareMatch(kind: .attendee, value: "dan@acme.com"),
                                           ShareMatch(kind: .attendee, value: "ana@b.io")])
        #expect(byPerson.allSatisfy { $0.mode == .ask })
        let series = MeetingSharing.makeRules(for: people, every: .series, record: r, content: .summary, mode: .countdown)
        #expect(series.count == 2 && series.allSatisfy { $0.match.kind == .series && $0.match.value == "uid-weekly@acme.com" })
        #expect(MeetingSharing.makeRules(for: people, every: .once, record: r, content: .summary, mode: .ask).isEmpty)
    }

    @Test func thePatientWarningWaitsForTheAccountsAnswer() async throws {
        try StallGuardConductorTests.requireScratchHome()
        try ShareRuleBook().save(MeetingSharing.ruleBookURL)
        defer { try? FileManager.default.removeItem(at: MeetingSharing.ruleBookURL) }
        let courier = Fake()
        courier.baa = true
        courier.baaDelay = .milliseconds(200)
        Cloud.meetingShares = courier
        defer { Cloud.meetingShares = nil }
        // Share pressed before the page heard back: it waits, and warns.
        #expect(await MeetingSharing.patientWarningDue(knownBAA: nil))
        #expect(!(await MeetingSharing.patientWarningDue(knownBAA: false)))
    }

    @Test func aLookupThatFailsShowsThePatientWarning() async throws {
        try StallGuardConductorTests.requireScratchHome()
        try ShareRuleBook().save(MeetingSharing.ruleBookURL)
        defer { try? FileManager.default.removeItem(at: MeetingSharing.ruleBookURL) }
        let courier = Fake()
        courier.baa = nil   // the edge did not answer, or did not say
        Cloud.meetingShares = courier
        defer { Cloud.meetingShares = nil }
        #expect(await MeetingSharing.patientWarningDue(knownBAA: nil))
        // Not shown again once it has been.
        var book = MeetingSharing.loadRules()
        book.patientWarningShown = true
        MeetingSharing.saveRules(book)
        #expect(!(await MeetingSharing.patientWarningDue(knownBAA: nil)))
    }
}

/// Slice 2: a share received into this account opens on this Mac with the
/// key its device unsealed, and only then.
struct ReceivedShareOpeningTests {
    private static func received(_ document: ShareDocument, request: Bool = false) throws -> (ReceivedShare, SealedShare) {
        let sealed = try SealedShare.seal(document)
        return (ReceivedShare(id: "s-1", senderName: "Eli Gold", isRequest: request, receivedAt: Date(),
                              expiresAt: nil, key: sealed.key, ciphertext: request ? nil : sealed.sealed), sealed)
    }

    @Test func anAcceptedShareOpensToTheSendersDocument() throws {
        let doc = ShareDocument(title: "Weekly sync", when: "4 Dec", from: "Eli Gold",
                                sections: [.init(heading: "Summary", lines: ["The launch stays."], list: false)])
        let (share, _) = try Self.received(doc)
        #expect(MeetingSharing.document(of: share) == doc)
    }

    @Test func aRequestCarriesNoNotes() throws {
        let doc = ShareDocument(title: "Weekly sync", when: "", from: "", sections: [])
        let (share, _) = try Self.received(doc, request: true)
        #expect(MeetingSharing.document(of: share) == nil)
    }

    @Test func theWrongKeyOpensNothing() throws {
        let doc = ShareDocument(title: "Weekly sync", when: "", from: "", sections: [])
        let (share, sealed) = try Self.received(doc)
        let wrong = ReceivedShare(id: share.id, senderName: share.senderName, isRequest: false,
                                  receivedAt: nil, expiresAt: nil, key: Data(repeating: 7, count: 32),
                                  ciphertext: sealed.sealed)
        #expect(MeetingSharing.document(of: wrong) == nil)
    }
}

// MARK: - Re-review: one id per share, kept shares, a clock only on screen

extension MeetingSharerConductorTests {

    private static func rrRecord(_ name: String) throws -> MeetingRecord {
        let folder = Paths.meetings.appendingPathComponent(name + "-" + UUID().uuidString.prefix(6), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var record = MeetingRecord(startedAt: Date(), durationSeconds: 600, folder: folder.path,
                                   notes: MeetingNotes(title: "Weekly sync", summary: "The launch stays on the 14th."))
        record.attendees = [MeetingAttendee(name: "Dan Ross", email: "dan@acme.com")]
        return record
    }

    @Test func aRetryReusesTheIdWrittenBeforeTheFirstTry() async throws {
        try StallGuardConductorTests.requireScratchHome()
        let courier = Fake()
        courier.refuse = MeetingShareRefusedForTest()
        Cloud.meetingShares = courier
        defer { Cloud.meetingShares = nil }
        let r = try Self.rrRecord("rr-retry")
        let folder = URL(fileURLWithPath: r.folder, isDirectory: true)
        let dan = ShareRecipient(address: "dan@acme.com", name: "Dan Ross")
        _ = await MeetingSharing.send(record: r, folder: folder, to: dan, content: .summary, rule: nil)
        // The id was on disk before the request went, and is no share yet.
        let first = try #require(courier.tried.first)
        #expect(ShareReceipts.load(folder).map(\.id) == [first])
        let before = ShareReceipts.load(folder)
        #expect(before.count == 1 && before[0].isPending)
        #expect(ShareReceipts.line(ShareReceipts.load(folder)) == nil)
        // Share pressed again: the same id, and one receipt, now a share.
        courier.refuse = nil
        _ = await MeetingSharing.send(record: r, folder: folder, to: dan, content: .summary, rule: nil)
        #expect(courier.tried == [first, first])
        let after = ShareReceipts.load(folder)
        #expect(after.map(\.id) == [first])
        let finished = after.filter { !$0.isPending && $0.isLive() }
        #expect(finished.count == 1)
        // Another level is another share.
        _ = await MeetingSharing.send(record: r, folder: folder, to: dan, content: .full, rule: nil)
        #expect(Set(courier.tried).count == 2)
    }

    @Test func signedOutSharesAreKeptToAskAbout() throws {
        let (moe, courier) = try Self.cdMake()
        defer { Self.cdCleanUp(moe) }
        moe.cloudSnapshot = CloudSnapshot(tier: nil, enrolled: false)
        let record = try Self.rrRecord("rr-signed-out")
        moe.offerMeetingShares(record)
        #expect(moe.meetingSharePending?.state == .failed(MeetingSharing.needsAccount))
        #expect(ParkedShares.load(Self.cdFolder(record)).map(\.recipient.address) == ["dan@acme.com"])
        // And the strip going keeps them too.
        try FileManager.default.removeItem(at: ParkedShares.url(in: Self.cdFolder(record)))
        moe.parkPendingMeetingShares(why: "test")
        #expect(ParkedShares.load(Self.cdFolder(record)).map(\.recipient.address) == ["dan@acme.com"])
        #expect(courier.calls.isEmpty)
    }

    @Test func theSheetOpensWithEachPersonAtTheirOwnLevelAndNoPausedRule() {
        let dan = ShareRecipient(address: "dan@acme.com", name: "Dan Ross")
        let ana = ShareRecipient(address: "ana@b.io", name: "Ana Li")
        let any = ShareMatch(kind: .attendee, value: "dan@acme.com")
        let rules = [ShareRule(recipient: dan, match: any, content: .full),
                     ShareRule(recipient: ana, match: any, content: .summary),
                     ShareRule(recipient: ShareRecipient(address: "ben@c.io"), match: any, content: .full, paused: true)]
        let fromRules = MeetingSharing.prefill(parked: [], rules: rules)
        #expect(fromRules.map(\.0.address) == ["dan@acme.com", "ana@b.io"])
        #expect(fromRules.map(\.1) == [.full, .summary])
        let parked = [PlannedShare(recipient: ana, content: .summaryAndActions, mode: .countdown, ruleID: nil)]
        let fromParked = MeetingSharing.prefill(parked: parked, rules: rules)
        #expect(fromParked.map(\.0.address) == ["ana@b.io"])
        #expect(fromParked.map(\.1) == [.summaryAndActions])
    }

    @Test func eachPersonIsSentAtTheirOwnLevel() async throws {
        try StallGuardConductorTests.requireScratchHome()
        let courier = Fake()
        Cloud.meetingShares = courier
        defer { Cloud.meetingShares = nil }
        let r = try Self.rrRecord("rr-levels")
        let folder = URL(fileURLWithPath: r.folder, isDirectory: true)
        let people = [ShareRecipient(address: "dan@acme.com"), ShareRecipient(address: "ana@b.io")]
        _ = await MeetingSharing.shareWithEach(record: r, folder: folder, people: people, content: .summary,
                                               levels: ["dan@acme.com": .full])
        let levels = Dictionary(uniqueKeysWithValues: ShareReceipts.load(folder).map { ($0.address, $0.content) })
        #expect(levels == ["dan@acme.com": .full, "ana@b.io": .summary])
    }

    @Test func theClockHoldsWhileTheStripCannotBeSeen() async throws {
        // A 3 s countdown, hidden 1 s in: ~2 s left when it runs on. The
        // margins are seconds, not tenths — in the full suite the main actor
        // can be late by hundreds of milliseconds, and with a 1 s countdown
        // hidden at 0.6 s that lateness alone left less than the 0.15 s the
        // check below waits (gate on cc5aa1eb5).
        let (moe, courier) = try Self.cdMake(seconds: 3.0)
        defer { Self.cdCleanUp(moe) }
        moe.offerMeetingShares(try Self.cdMeeting("cd-unseen"))
        try await Task.sleep(for: .milliseconds(1000))
        moe.meetingShareStrip(.island, seen: false)        // the panel folded
        let held = try #require(moe.meetingSharePending)
        let shown = held.line(now: Date())
        try await Task.sleep(for: .milliseconds(700))
        #expect(courier.calls.isEmpty, "the clock ran while nobody could see it")
        #expect(moe.meetingSharePending?.line(now: Date()) == shown, "the strip's clock moved while held")
        moe.meetingShareStrip(.locked, seen: false)
        moe.meetingShareStrip(.island, seen: true)         // panel open, screen still locked
        try await Task.sleep(for: .milliseconds(700))
        #expect(courier.calls.isEmpty)
        moe.meetingShareStrip(.locked, seen: true)         // on screen again: ~2 s left, not a fresh three
        try await Task.sleep(for: .milliseconds(150))
        #expect(courier.calls.isEmpty)
        try await Task.sleep(for: .milliseconds(2450))     // 2.6 s on: past the ~2 s left, short of a fresh 3
        #expect(courier.calls.count == 1, "it started over instead of running on")
    }

    @Test func offeredUnseenItWaitsForTheStrip() async throws {
        let (moe, courier) = try Self.cdMake()
        defer { Self.cdCleanUp(moe) }
        moe.meetingShareStrip(.island, seen: false)
        moe.offerMeetingShares(try Self.cdMeeting("cd-offered-unseen"))
        #expect(moe.meetingShareTimer == nil)
        try await Task.sleep(for: .milliseconds(600))
        #expect(courier.calls.isEmpty)
        moe.meetingShareStrip(.island, seen: true)
        try await Task.sleep(for: .milliseconds(700))
        #expect(courier.calls.count == 1)
    }
}

/// A share arriving says so once on the island (docs/MEETING-SHARING.md §6).
@Suite struct ShareArrivalTests {
    func share(_ id: String, request: Bool = true, name: String = "Eli Gold",
               email: String = "eli@clinic.example") -> ReceivedShare {
        ReceivedShare(id: id, senderName: name, senderEmail: email, isRequest: request, receivedAt: nil,
                      expiresAt: nil, key: Data(count: 32), ciphertext: nil)
    }

    @Test func theFirstLookOnlyLearnsWhatIsThere() {
        let (new, seen) = ShareArrivals.fresh([share("a"), share("b")], seen: nil)
        #expect(new.isEmpty)
        #expect(seen == ["a", "b"])
    }

    @Test func aNewShareIsSaidOnceAndAGoneOneIsForgotten() {
        let (new, seen) = ShareArrivals.fresh([share("b"), share("c")], seen: ["a", "b"])
        #expect(new.map(\.id) == ["c"])
        #expect(seen == ["b", "c"])
        #expect(ShareArrivals.fresh([share("b"), share("c")], seen: seen).new.isEmpty)
    }

    @Test func theCardHasADoItAndPassesTheInboxGate() {
        let input = ShareArrivals.notice(for: share("s-9"), at: Date())
        #expect(input.title == "Meeting notes from Eli Gold")
        #expect(input.text.contains("eli@clinic.example") && input.text.contains("accept or decline"))
        #expect(input.buy == ShareArrivals.openButton && input.buyTitle == "Open")
        #expect(input.subject == "meeting-share:s-9")
        #expect(InboxGate.decide(input) == .card(.buy))
        let accepted = ShareArrivals.notice(for: share("s-8", request: false, name: "", email: "x@y.example"), at: Date())
        #expect(accepted.title == "Meeting notes from x@y.example")
        #expect(accepted.text.contains("Shared with me"))
    }
}
