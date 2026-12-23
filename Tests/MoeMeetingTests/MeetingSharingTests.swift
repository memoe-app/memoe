import CoreGraphics
import CryptoKit
import Foundation
import Testing

@testable import MoeMeeting

@Suite("Meeting sharing")
struct MeetingSharingTests {

    private func record(title: String = "Weekly sync", series: String? = "uid-weekly@acme.com",
                        attendees: [MeetingAttendee] = [
                            MeetingAttendee(name: "Me", email: "me@home.org", isSelf: true),
                            MeetingAttendee(name: "Dan Ross", email: "Dan@Acme.com"),
                        ],
                        notes: Bool = true, folder: String = "/tmp/meetings/2026-12-04-1400") -> MeetingRecord {
        var r = MeetingRecord(startedAt: Date(timeIntervalSince1970: 1_796_000_000), durationSeconds: 47 * 60,
                              folder: folder)
        r.attendees = attendees
        r.calendarSeries = series
        r.eventTitle = title
        if notes {
            var n = MeetingNotes(title: title, summary: "You and Dan agreed to ship on Friday.",
                                 decisions: ["Ship Friday"],
                                 actionItems: [MeetingNotes.ActionItem(who: "Dan", what: "Send the build", when: "Thursday")],
                                 todos: ["Monitoring"], openQuestions: ["Who pays?"],
                                 topics: [MeetingNotes.Topic(heading: "Pricing", points: ["Fifty a seat"])])
            n.title = title
            r.notes = n
        }
        return r
    }

    private func rule(_ address: String, _ kind: ShareMatch.Kind, _ value: String,
                      content: ShareContentLevel = .standard, mode: ShareMode = .countdown,
                      paused: Bool = false) -> ShareRule {
        ShareRule(recipient: ShareRecipient(address: address), match: ShareMatch(kind: kind, value: value),
                  content: content, mode: mode, paused: paused)
    }

    // MARK: Matching

    @Test("each kind of match finds the meeting it names and no other")
    func matching() {
        let r = record()
        #expect(ShareMatch(kind: .series, value: "uid-weekly@acme.com").matches(r))
        #expect(!ShareMatch(kind: .series, value: "uid-other").matches(r))
        #expect(ShareMatch(kind: .attendee, value: "dan@acme.com").matches(r))
        #expect(ShareMatch(kind: .attendee, value: "DAN@ACME.COM ").matches(r))
        #expect(!ShareMatch(kind: .attendee, value: "eve@acme.com").matches(r))
        #expect(ShareMatch(kind: .domain, value: "acme.com").matches(r))
        #expect(ShareMatch(kind: .domain, value: "someone@acme.com").matches(r), "an address becomes its domain")
        #expect(!ShareMatch(kind: .domain, value: "home.org").matches(r), "your own address is not a guest")
        #expect(ShareMatch(kind: .title, value: "weekly").matches(r))
        #expect(!ShareMatch(kind: .title, value: "quarterly").matches(r))
        #expect(ShareMatch(kind: .meeting, value: "/tmp/meetings/2026-12-04-1400/").matches(r))
        #expect(!ShareMatch(kind: .meeting, value: "/tmp/meetings/2026-12-05-1400").matches(r))
    }

    @Test("an empty value matches nothing — an empty title rule is not a rule for everything")
    func emptyMatchesNothing() {
        let r = record()
        for kind in ShareMatch.Kind.allCases {
            #expect(!ShareMatch(kind: kind, value: "  ").matches(r))
        }
    }

    @Test("a meeting from before series were kept matches no series rule")
    func oldRecordNoSeries() {
        #expect(!ShareMatch(kind: .series, value: "uid-weekly@acme.com").matches(record(series: nil)))
    }

    // MARK: Planning

    @Test("a meeting with no notes shares nothing, whatever the rules say")
    func noNotesNoShare() {
        let book = ShareRuleBook(rules: [rule("dan@acme.com", .series, "uid-weekly@acme.com")])
        #expect(book.plan(for: record(notes: false)).isEmpty)
        #expect(book.plan(for: record()).count == 1)
    }

    @Test("a paused rule sends nothing")
    func pausedRule() {
        let book = ShareRuleBook(rules: [rule("dan@acme.com", .series, "uid-weekly@acme.com", paused: true)])
        #expect(book.plan(for: record()).isEmpty)
    }

    @Test("one person, several rules: the most specific wins, then the one sending less")
    func oneWinnerPerPerson() {
        let book = ShareRuleBook(rules: [
            rule("dan@acme.com", .domain, "acme.com", content: .summary),
            rule("dan@acme.com", .series, "uid-weekly@acme.com", content: .full),
            rule("dan@acme.com", .series, "uid-weekly@acme.com", content: .summaryAndActions),
        ])
        let plan = book.plan(for: record())
        #expect(plan.count == 1)
        #expect(plan.first?.content == .summaryAndActions)
        #expect(plan.first?.ruleID == book.rules[2].id)
    }

    @Test("an ask among the winning rules makes it ask")
    func askWinsTies() {
        let book = ShareRuleBook(rules: [
            rule("dan@acme.com", .series, "uid-weekly@acme.com", mode: .countdown),
            rule("dan@acme.com", .series, "uid-weekly@acme.com", content: .full, mode: .ask),
        ])
        #expect(book.plan(for: record()).first?.mode == .ask)
    }

    @Test("two people, two shares, in the order their rules were made")
    func twoPeople() {
        let book = ShareRuleBook(rules: [rule("dan@acme.com", .series, "uid-weekly@acme.com"),
                                         rule("priya@acme.com", .title, "weekly", mode: .ask)])
        #expect(book.plan(for: record()).map(\.recipient.address) == ["dan@acme.com", "priya@acme.com"])
    }

    // MARK: The book on disk

    @Test("rules survive a save and a load")
    func roundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("share-book-\(UUID().uuidString)")
        let url = dir.appendingPathComponent(ShareRuleBook.fileName)
        var book = ShareRuleBook(rules: [rule("dan@acme.com", .series, "uid-weekly@acme.com", content: .full)])
        book.patientWarningShown = true
        try book.save(url)
        let back = ShareRuleBook.load(url)
        #expect(back.rules == book.rules)
        #expect(back.patientWarningShown)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test("an unreadable rule is dropped, never turned into one that sends")
    func badRulesDropped() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("share-book-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(ShareRuleBook.fileName)
        let good = #"{"id":"r-1","createdAt":"2026-12-04T10:00:00Z","recipient":{"address":"dan@acme.com"},"match":{"kind":"series","value":"u"},"content":"summary","mode":"countdown","paused":false}"#
        let unknownLevel = #"{"id":"r-2","createdAt":"2026-12-04T10:00:00Z","recipient":{"address":"dan@acme.com"},"match":{"kind":"series","value":"u"},"content":"everything","mode":"countdown","paused":false}"#
        let noAddress = #"{"id":"r-3","createdAt":"2026-12-04T10:00:00Z","recipient":{"address":"not an address"},"match":{"kind":"series","value":"u"},"content":"summary","mode":"countdown","paused":false}"#
        let emptyMatch = #"{"id":"r-4","createdAt":"2026-12-04T10:00:00Z","recipient":{"address":"dan@acme.com"},"match":{"kind":"title","value":""},"content":"summary","mode":"countdown","paused":false}"#
        try Data(#"{"version":1,"rules":[\#(good),\#(unknownLevel),\#(noAddress),\#(emptyMatch),7]}"#.utf8).write(to: url)
        let book = ShareRuleBook.load(url)
        #expect(book.rules.map(\.id) == ["r-1"])
        #expect(book.dropped == 4)
    }

    @Test("no file is an empty book")
    func missingFile() {
        #expect(ShareRuleBook.load(URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString)")).rules.isEmpty)
    }

    // MARK: Addresses

    @Test("addresses are normalised and checked")
    func addresses() {
        #expect(ShareRecipient(address: " Dan Ross <Dan@Acme.com> ").address == "dan@acme.com")
        #expect(ShareRecipient(address: "mailto:dan@acme.com").address == "dan@acme.com")
        #expect(ShareRecipient.isValidAddress("dan@acme.com"))
        for bad in ["dan", "dan@", "@acme.com", "dan@acme", "dan@@acme.com", "dan acme@x.com",
                    "a@b.com, c@d.com", "dan@.com", "dan@acme..com"] {
            #expect(!ShareRecipient.isValidAddress(bad), "\(bad)")
        }
    }

    // MARK: The countdown

    @Test("sixty seconds, counted up, never below zero")
    func countdown() {
        let t0 = Date(timeIntervalSince1970: 1000)
        #expect(ShareCountdown.seconds == 60)
        #expect(ShareCountdown.remaining(startedAt: t0, now: t0) == 60)
        #expect(ShareCountdown.remaining(startedAt: t0, now: t0.addingTimeInterval(12.4)) == 48)
        #expect(ShareCountdown.remaining(startedAt: t0, now: t0.addingTimeInterval(90)) == 0)
        #expect(!ShareCountdown.isDue(startedAt: t0, now: t0.addingTimeInterval(59.9)))
        #expect(ShareCountdown.isDue(startedAt: t0, now: t0.addingTimeInterval(60)))
    }

    @Test("the notice says who and how long")
    func countdownLine() {
        let dan = PlannedShare(recipient: ShareRecipient(address: "dan@acme.com", name: "Dan Ross"),
                               content: .summary, mode: .countdown, ruleID: nil)
        let priya = PlannedShare(recipient: ShareRecipient(address: "priya@acme.com"),
                                 content: .summary, mode: .countdown, ruleID: nil)
        #expect(ShareCountdown.line([dan], remaining: 47) == "Sending the notes to Dan Ross in 47 s")
        #expect(ShareCountdown.line([dan, priya], remaining: nil) == "Share the notes with Dan Ross and priya@acme.com?")
    }

    // MARK: Patient information

    @Test("the warning is due once, and only on a BAA account")
    func patientWarning() {
        #expect(SharePatientWarning.isDue(accountHasBAA: true, alreadyShown: false))
        #expect(!SharePatientWarning.isDue(accountHasBAA: true, alreadyShown: true))
        #expect(!SharePatientWarning.isDue(accountHasBAA: false, alreadyShown: false))
    }

    @Test("unknown is not a no: a failed BAA lookup still shows the warning")
    func patientWarningWhenUnknown() {
        #expect(SharePatientWarning.isDue(accountHasBAA: nil, alreadyShown: false))
        #expect(!SharePatientWarning.isDue(accountHasBAA: nil, alreadyShown: true))
    }

    // MARK: What is sent

    @Test("each level carries what it says and no more")
    func levels() throws {
        let r = record()
        let summary = try #require(ShareDocument.render(r, level: .summary, from: "Me", transcript: "Dan: hello"))
        #expect(summary.sections.map(\.heading) == ["Summary"])
        let actions = try #require(ShareDocument.render(r, level: .summaryAndActions, from: "Me", transcript: "Dan: hello"))
        #expect(actions.sections.map(\.heading) == ["Summary", "Next steps", "Decided"])
        #expect(actions.sections[1].lines == ["Dan: Send the build — by Thursday"])
        let full = try #require(ShareDocument.render(r, level: .full, from: "Me", transcript: "Dan: hello\n\nMe: hi"))
        #expect(full.sections.map(\.heading) == ["Summary", "Next steps", "Decided", "Nobody took these",
                                                 "Still open", "Pricing", "Transcript"])
        #expect(full.sections.last?.lines == ["Dan: hello", "Me: hi"])
        #expect(ShareDocument.render(record(notes: false), level: .full, from: "Me") == nil)
    }

    // MARK: Sealing

    @Test("a sealed share opens with its key and not with another")
    func sealOpen() throws {
        let doc = try #require(ShareDocument.render(record(), level: .summary, from: "Me"))
        let sealed = try SealedShare.seal(doc)
        #expect(sealed.key.count == 32)
        let back = try SealedShare.open(sealed.sealed, key: sealed.key)
        #expect(try JSONDecoder().decode(ShareDocument.self, from: back) == doc)
        #expect(throws: (any Error).self) { try SealedShare.open(sealed.sealed, key: Data(repeating: 7, count: 32)) }
        #expect(!sealed.keyText.contains("="), "base64url, unpadded, for a URL fragment")
        #expect(!sealed.keyText.contains("+") && !sealed.keyText.contains("/"))
    }

    /// The same bytes the edge's own meeting-share test opens with Python's
    /// AESGCM and the page opens with WebCrypto: key 0x00…1f, nonce 0xa0…ab,
    /// plaintext `{"v":1}`, associated data `memoe.meeting-share.v1`. If this
    /// constant changes, the edge's copy must change with it.
    static let vectorKey = Data((0..<32).map { UInt8($0) })
    static let vectorNonce = Data((0..<12).map { UInt8(0xa0 + $0) })
    static let vectorSealed = "oKGio6SlpqeoqaqrnToKD3/6fzEs1Lhb81KEKy94f/vy4KQ="

    @Test("the cross-language vector: Swift, Python and the page agree on the bytes")
    func vector() throws {
        let sealed = try SealedShare.seal(plaintext: Data(#"{"v":1}"#.utf8),
                                          key: SymmetricKey(data: Self.vectorKey),
                                          nonce: try AES.GCM.Nonce(data: Self.vectorNonce))
        #expect(sealed.sealed.base64EncodedString() == Self.vectorSealed)
    }

    @Test("without the associated data it does not open — the binding is real")
    func associatedDataBinds() throws {
        let sealed = try SealedShare.seal(plaintext: Data("x".utf8))
        let box = try AES.GCM.SealedBox(combined: sealed.sealed)
        #expect(throws: (any Error).self) { try AES.GCM.open(box, using: SymmetricKey(data: sealed.key)) }
    }

    // MARK: Receipts

    @Test("receipts say who has it, and Stop sharing takes them off the line")
    func receipts() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-r-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date()
        try ShareReceipts.append(ShareReceipt(id: "s1", recipient: ShareRecipient(address: "dan@acme.com", name: "Dan"),
                                              content: .summary, sentAt: now, expiresAt: now.addingTimeInterval(86400),
                                              rule: nil), in: folder)
        try ShareReceipts.append(ShareReceipt(id: "s2", recipient: ShareRecipient(address: "eve@acme.com"),
                                              content: .summary, sentAt: now, expiresAt: now.addingTimeInterval(-1),
                                              rule: nil), in: folder)
        #expect(ShareReceipts.line(ShareReceipts.load(folder), now: now) == "Shared with Dan")
        try ShareReceipts.markRevoked("s1", in: folder)
        #expect(ShareReceipts.line(ShareReceipts.load(folder), now: now) == nil)
        #expect(ShareReceipts.load(folder).first?.revokedAt != nil)
    }

    @Test("the series id reaches meeting.json and back")
    func seriesRoundTrip() throws {
        let r = record()
        let back = try MeetingRecord.decoder().decode(MeetingRecord.self, from: r.json())
        #expect(back.calendarSeries == "uid-weekly@acme.com")
    }

    // MARK: Review fixes (2026-12-04)

    private func temp(_ tag: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test("the strip names two people at most, then counts")
    func countdownLineScales() {
        let names = ["Dan Ross", "Ana Li", "Ben Ode", "Cy Wu"]
        let shares = names.enumerated().map { i, n in
            PlannedShare(recipient: ShareRecipient(address: "p\(i)@acme.com", name: n),
                         content: .summary, mode: .countdown, ruleID: nil)
        }
        #expect(ShareCountdown.line(Array(shares.prefix(3)), remaining: 47)
                == "Sending the notes to Dan Ross, Ana Li and Ben Ode in 47 s")
        #expect(ShareCountdown.line(shares, remaining: 47)
                == "Sending the notes to Dan Ross, Ana Li and 2 others in 47 s")
        #expect(ShareCountdown.remaining(startedAt: Date(timeIntervalSince1970: 0),
                                         now: Date(timeIntervalSince1970: 0.1), total: 0.5) == 1)
    }

    @Test("one receipt that does not read is skipped, kept, and backed up")
    func receiptsSurviveABadEntry() throws {
        let folder = try temp("bad")
        let good = """
        {"address":"dan@acme.com","content":"summary","id":"s1","sentAt":"2026-12-01T10:00:00Z"}
        """
        let bad = #"{"address":"eve@acme.com","content":"everything-and-more","id":"s2","sentAt":"yesterday"}"#
        let original = Data("[\(good),\(bad)]".utf8)
        try original.write(to: ShareReceipts.url(in: folder))
        #expect(ShareReceipts.load(folder).map(\.id) == ["s1"])
        #expect(try Data(contentsOf: ShareReceipts.backupURL(in: folder)) == original)
        // Writing keeps the entry it could not read, word for word.
        try ShareReceipts.append(ShareReceipt(id: "s3", recipient: ShareRecipient(address: "ana@b.io"),
                                              content: .summary, sentAt: Date(), expiresAt: nil, rule: nil), in: folder)
        try ShareReceipts.markRevoked("s1", in: folder)
        #expect(ShareReceipts.load(folder).map(\.id) == ["s1", "s3"])
        #expect(ShareReceipts.load(folder).first?.revokedAt != nil)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: ShareReceipts.url(in: folder))) as? [[String: Any]]
        #expect(raw?.count == 3)
        #expect(raw?[1]["content"] as? String == "everything-and-more")
    }

    @Test("a receipts file that is not a list is copied aside before a new one starts")
    func receiptsSurviveAWholeBadFile() throws {
        let folder = try temp("worse")
        let original = Data("{ not a list".utf8)
        try original.write(to: ShareReceipts.url(in: folder))
        #expect(ShareReceipts.load(folder).isEmpty)
        try ShareReceipts.append(ShareReceipt(id: "s1", recipient: ShareRecipient(address: "ana@b.io"),
                                              content: .summary, sentAt: Date(), expiresAt: nil, rule: nil), in: folder)
        #expect(try Data(contentsOf: ShareReceipts.backupURL(in: folder)) == original)
        #expect(ShareReceipts.load(folder).map(\.id) == ["s1"])
    }

    @Test("shares kept to ask about: one per person, removed as they go")
    func parked() throws {
        let folder = try temp("parked")
        let dan = PlannedShare(recipient: ShareRecipient(address: "dan@acme.com", name: "Dan Ross"),
                               content: .summary, mode: .countdown, ruleID: "r1")
        let ana = PlannedShare(recipient: ShareRecipient(address: "ana@b.io", name: "Ana Li"),
                               content: .full, mode: .countdown, ruleID: "r2")
        try ParkedShares.add([dan], in: folder)
        try ParkedShares.add([dan, ana], in: folder)
        #expect(ParkedShares.load(folder) == [dan, ana])
        #expect(ParkedShares.line(ParkedShares.load(folder)) == "Not shared yet: Dan Ross and Ana Li.")
        try ParkedShares.remove(["DAN@acme.com"], in: folder)
        #expect(ParkedShares.load(folder) == [ana])
        try ParkedShares.remove(["ana@b.io"], in: folder)
        #expect(!FileManager.default.fileExists(atPath: ParkedShares.url(in: folder).path))
        #expect(ParkedShares.line([]) == nil)
    }

    @Test("several people: typed, pasted, deduplicated, and the invite without you")
    func recipientList() {
        var list = ShareRecipientList()
        let left = list.add(typed: "dan@acme.com, Ana Li <ana@b.io>; not an address\nDAN@acme.com")
        #expect(list.people == [ShareRecipient(address: "dan@acme.com"), ShareRecipient(address: "ana@b.io", name: "Ana Li")])
        #expect(left == "not an address")
        let again = list.add(ShareRecipient(address: "dan@acme.com", name: "Dan Ross"))
        #expect(!again)
        #expect(list.people[0].name == "Dan Ross")
        list.remove("ANA@b.io")
        #expect(list.addresses == ["dan@acme.com"])
        var r = record()
        r.attendees = [MeetingAttendee(name: "Me", email: "me@clinic.example", isSelf: true),
                       MeetingAttendee(name: "Dan Ross", email: "dan@acme.com"),
                       MeetingAttendee(name: "Room 4", email: nil),
                       MeetingAttendee(name: "Ana Li", email: "ana@b.io")]
        #expect(ShareRecipientList.invitees(of: r).map(\.address) == ["dan@acme.com", "ana@b.io"])
    }

    @Test("results say how many, never why an address is what it is")
    func results() {
        #expect(ShareResults.line(shared: ["Dan Ross"], failed: 0) == "Shared with Dan Ross.")
        #expect(ShareResults.line(shared: ["a", "b", "c"], failed: 0) == "Shared with 3 people.")
        #expect(ShareResults.line(shared: ["a", "b", "c"], failed: 1) == "Shared with 3 · 1 could not be shared")
        #expect(ShareResults.line(shared: [], failed: 2) == "None of the 2 could be shared.")
    }
}

// MARK: - The notes as a PDF, and the confirmation (2026-12-22)

@Suite struct ShareDocumentPDFTests {
    private func doc(lines: Int = 3) -> ShareDocument {
        ShareDocument(title: "Weekly sync", when: "Thursday", from: "Eli", sections: [
            .init(heading: "Summary", lines: ["We agreed the plan."], list: false),
            .init(heading: "Transcript", lines: (0..<lines).map { "Line \($0) of what was said in the meeting." },
                  list: false),
        ])
    }

    private func pages(_ data: Data) -> Int {
        CGPDFDocument(CGDataProvider(data: data as CFData)!)?.numberOfPages ?? 0
    }

    @Test func thePDFOpensAsOnePage() throws {
        let data = try #require(ShareDocumentPDF.render(doc()))
        #expect(data.starts(with: Data("%PDF-".utf8)))
        #expect(pages(data) == 1)
    }

    @Test func aLongTranscriptRunsOntoMorePagesAndEnds() throws {
        let data = try #require(ShareDocumentPDF.render(doc(lines: 600)))
        #expect(pages(data) > 5 && pages(data) < 60)
    }

    @Test func thePDFIsSealedUnderTheShareKeyWithItsOwnLabel() throws {
        let sealed = try SealedShare.seal(doc())
        let pdf = try #require(ShareDocumentPDF.render(doc()))
        let box = try #require(try sealed.sealPDF(pdf))
        let opened = try AES.GCM.open(try AES.GCM.SealedBox(combined: box), using: SymmetricKey(data: sealed.key),
                                      authenticating: SealedShare.pdfAssociatedData)
        #expect(opened == pdf)
        // Not under the notes' label: one cannot pass for the other.
        #expect(throws: (any Error).self) { try SealedShare.open(box, key: sealed.key) }
        #expect(try sealed.sealPDF(Data(count: SealedShare.maxPDFBytes + 1)) == nil)
    }

    @Test func theFileNameMatchesTheEdges() {
        // The server names the attachment the same way.
        #expect(ShareDocumentPDF.fileName("Q4 / plan: <draft>") == "Q4 plan draft.pdf")
        #expect(ShareDocumentPDF.fileName("...") == "Meeting notes.pdf")
    }

    @Test func theWordsSayTheNotesAreInTheEmailAndCannotBeTakenBack() {
        #expect(ShareConfirmation.before(people: 1).contains("can't be taken back"))
        #expect(ShareConfirmation.before(people: 2).hasPrefix("Each person"))
        #expect(!ShareConfirmation.before(people: 1).contains("link"))
        #expect(ShareConfirmation.text(people: 1, rules: 0).contains("PDF attached"))
        #expect(!ShareConfirmation.text(people: 1, rules: 0).contains("Settings"))
        #expect(ShareConfirmation.text(people: 1, rules: 1).contains("Settings › Meeting Capture › Sharing"))
    }
}
