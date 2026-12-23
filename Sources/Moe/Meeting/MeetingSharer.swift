import AppKit
import Foundation
import MoeIsland
import MoeMeeting

/// What the end of a meeting is about to share (docs/MEETING-SHARING.md §5.2).
struct PendingMeetingShare: Equatable {
    enum State: Equatable {
        /// Counting down, or waiting to be asked.
        case waiting
        case sending
        /// "Sent to Dan Ross."
        case sent(String)
        /// A sentence; nothing, or not everything, was shared.
        case failed(String)
    }

    var folder: URL
    var record: MeetingRecord
    var shares: [PlannedShare]
    var startedAt: Date
    /// Every share is on a countdown rule. One "ask" rule makes it ask.
    var countdown: Bool
    /// How long the countdown runs (`Conductor.meetingShareCountdownSeconds`).
    var seconds: TimeInterval = TimeInterval(ShareCountdown.seconds)
    var state: State = .waiting
    /// When the clock stopped because the strip could not be seen; nil
    /// while it runs. The line holds still at what was left.
    var pausedAt: Date?

    /// Seconds still to run at `now`.
    func left(now: Date) -> TimeInterval {
        max(0, seconds - (pausedAt ?? now).timeIntervalSince(startedAt))
    }

    /// The strip's line at `now`.
    func line(now: Date) -> String {
        switch state {
        case .waiting:
            return ShareCountdown.line(shares, remaining: countdown
                                       ? ShareCountdown.remaining(startedAt: startedAt, now: pausedAt ?? now,
                                                                  total: seconds) : nil)
        case .sending: return "Sharing the notes…"
        case .sent(let line), .failed(let line): return line
        }
    }
}

/// Why the end-of-meeting strip cannot be seen.
enum MeetingShareUnseen: String, Hashable {
    case island = "the notes panel is folded or hidden"
    case locked = "the screen is locked"
    case display = "the display is asleep"
}

/// The work of one share, used by the end-of-meeting strip and the share
/// sheet alike: the document at its level, sealed, to the edge, written
/// down beside the meeting.
@MainActor
enum MeetingSharing {
    /// How long a link lives.
    static let days = 30
    static let needsAccount = "Sign in to your Memoe account to share meeting notes."

    static var ruleBookURL: URL { Paths.home.appendingPathComponent(ShareRuleBook.fileName) }

    static func loadRules() -> ShareRuleBook {
        let book = ShareRuleBook.load(ruleBookURL)
        if book.dropped > 0 {
            Log.write("share: \(book.dropped) sharing rule(s) could not be read and were left out")
        }
        return book
    }

    static func saveRules(_ book: ShareRuleBook) {
        do { try book.save(ruleBookURL) } catch {
            Log.write("share: the sharing rules could not be saved — \(error.localizedDescription)")
        }
    }

    /// Share one meeting with one person. The receipt, or a sentence.
    static func send(record: MeetingRecord, folder: URL, to recipient: ShareRecipient,
                     content: ShareContentLevel, rule: String?) async -> Result<ShareReceipt, ShareFailure> {
        guard let courier = Cloud.meetingShares else { return .failure(ShareFailure(needsAccount)) }
        guard recipient.isValid else { return .failure(ShareFailure("That is not an email address.")) }
        let from = MeetingSession.ownerName() ?? ""
        let transcript: String? = content == .full
            ? (try? String(contentsOf: folder.appendingPathComponent(TranscriptFile.safeName(record.transcriptFile)),
                           encoding: .utf8))
            : nil
        guard let document = ShareDocument.render(record, level: content, from: from, transcript: transcript) else {
            return .failure(ShareFailure("This meeting has no notes to share yet."))
        }
        let sealed: SealedShare
        do { sealed = try SealedShare.seal(document) } catch {
            return .failure(ShareFailure("The notes could not be locked for sharing."))
        }
        guard sealed.sealed.count <= SealedShare.maxBytes else {
            return .failure(ShareFailure("This meeting is too long to share with its transcript. Share the notes without it."))
        }
        // The same notes as a PDF, attached to the email. One that cannot be
        // drawn or is too big costs the attachment, never the share.
        let pdf = ShareDocumentPDF.render(document).flatMap { try? sealed.sealPDF($0) }
        // The id is minted once and written down before the request goes:
        // the edge treats the same id as the same share, so a request whose
        // answer was lost -- retried, or Share pressed again -- reuses it and
        // is never a second share or a second mail.
        let shareID: String
        if let earlier = ShareReceipts.pending(to: recipient.address, content: content, in: folder) {
            shareID = earlier.id
        } else {
            shareID = UUID().uuidString.lowercased()
            do {
                try ShareReceipts.append(ShareReceipt(id: shareID, recipient: recipient, content: content,
                                                      sentAt: Date(), expiresAt: nil, rule: rule, pending: true),
                                         in: folder)
            } catch {
                Log.write("share: the pending receipt could not be written — \(error.localizedDescription)")
            }
        }
        do {
            let sent = try await courier.share(id: shareID, recipient: recipient.address, senderName: from,
                                               sealed: sealed.sealed, keyText: sealed.keyText, days: days,
                                               pdf: pdf)
            let receipt = ShareReceipt(id: sent.id, recipient: recipient, content: content, sentAt: Date(),
                                       expiresAt: sent.expiresAt, rule: rule)
            do { try ShareReceipts.finish(receipt, in: folder) } catch {
                Log.write("share: shared, but the receipt could not be written beside the meeting — \(error.localizedDescription)")
            }
            Log.write("share: \(folder.lastPathComponent) shared (\(content.rawValue)\(rule == nil ? ", by hand" : ", rule \(rule!)"))")
            return .success(receipt)
        } catch {
            Log.write("share: \(folder.lastPathComponent) not shared — \(error)")
            return .failure(ShareFailure(String(describing: error)))
        }
    }

    /// "Stop sharing". A sentence when it could not be stopped.
    static func stop(_ receipt: ShareReceipt, folder: URL) async -> String? {
        guard let courier = Cloud.meetingShares else { return needsAccount }
        do {
            _ = try await courier.stop(receipt.id)
            try? ShareReceipts.markRevoked(receipt.id, in: folder)
            Log.write("share: stopped sharing \(folder.lastPathComponent) (\(receipt.id))")
            return nil
        } catch {
            return "Memoe's server could not be reached, so they still have the notes in Memoe. Try again in a moment."
        }
    }

    /// A meeting shared with this account, opened on this Mac: the notes
    /// as the sender chose to share them. Nil for a request (no notes come
    /// until Accept) or for anything that does not open — never guessed.
    nonisolated static func document(of share: ReceivedShare) -> ShareDocument? {
        guard let sealed = share.ciphertext,
              let plain = try? SealedShare.open(sealed, key: share.key) else { return nil }
        return try? JSONDecoder().decode(ShareDocument.self, from: plain)
    }

    /// "Every time" in the share sheet.
    enum Every: Hashable { case once, series, person }

    /// The rules "Every time" makes for several people: one rule per
    /// person. Each person is planned, paused, edited and removed on their
    /// own (Settings › Sharing lists them one by one), and two rules for one
    /// person already resolve to the one that sends less — a rule holding
    /// several people would have to be split to say any of that.
    static func makeRules(for people: [ShareRecipient], every: Every, record: MeetingRecord,
                          content: ShareContentLevel, mode: ShareMode) -> [ShareRule] {
        guard every != .once else { return [] }
        return people.compactMap { person in
            let match: ShareMatch = every == .series
                ? ShareMatch(kind: .series, value: record.calendarSeries ?? "",
                             label: record.eventTitle ?? MeetingListing.title(record))
                : ShareMatch(kind: .attendee, value: person.address)
            let rule = ShareRule(recipient: person, match: match, content: content, mode: mode)
            return rule.isUsable ? rule : nil
        }
    }

    /// Share one meeting with each of these people, one share apiece — own
    /// link, own key, own receipt. What became of each, in order.
    /// Who the share sheet opens with, each at their own level: the shares
    /// kept to ask about, else the people this meeting's rules name. A
    /// paused rule names nobody.
    nonisolated static func prefill(parked: [PlannedShare], rules: [ShareRule]) -> [(ShareRecipient, ShareContentLevel)] {
        if !parked.isEmpty { return parked.map { ($0.recipient, $0.content) } }
        var seen = Set<String>()
        return rules.filter { !$0.paused && seen.insert($0.recipient.address).inserted }
            .map { ($0.recipient, $0.content) }
    }

    static func shareWithEach(record: MeetingRecord, folder: URL, people: [ShareRecipient],
                              content: ShareContentLevel, levels: [String: ShareContentLevel] = [:],
                              rules: [String: String] = [:]) async -> [(ShareRecipient, ShareFailure?)] {
        var out: [(ShareRecipient, ShareFailure?)] = []
        for person in people {
            switch await send(record: record, folder: folder, to: person, content: levels[person.address] ?? content,
                              rule: rules[person.address]) {
            case .success: out.append((person, nil))
            case .failure(let f): out.append((person, f))
            }
        }
        let done = out.filter { $0.1 == nil }.map(\.0.address)
        if !done.isEmpty { try? ParkedShares.remove(done, in: folder) }
        return out
    }

    /// Whether to show the one-time patient-information warning before the
    /// first share. Waits for the account's answer when it is not known yet:
    /// a Share pressed before the page had heard back must not skip it. An
    /// answer that never comes (offline, signed out, the edge failing) is
    /// unknown, and unknown shows the warning.
    static func patientWarningDue(knownBAA: Bool?) async -> Bool {
        let baa: Bool?
        if let knownBAA { baa = knownBAA } else { baa = await Cloud.meetingShares?.accountHasBAA() ?? nil }
        return SharePatientWarning.isDue(accountHasBAA: baa, alreadyShown: loadRules().patientWarningShown)
    }

    /// Who to suggest in the share sheet: the invite (not you), then
    /// everyone shared with before.
    static func suggestions(for record: MeetingRecord) -> [ShareRecipient] {
        var seen = Set<String>()
        var out: [ShareRecipient] = []
        for a in record.attendees where !a.isSelf {
            guard let email = a.email, ShareRecipient.isValidAddress(email) else { continue }
            let r = ShareRecipient(address: email, name: a.displayName)
            if seen.insert(r.address).inserted { out.append(r) }
        }
        for r in ShareReceipts.recentRecipients(in: Paths.meetings) where seen.insert(r.address).inserted {
            out.append(r)
        }
        return out
    }
}

struct ShareFailure: Error, Equatable {
    let sentence: String
    init(_ sentence: String) { self.sentence = sentence }
}

@MainActor
extension Conductor {

    /// After a meeting's notes are written: what its rules share, on the
    /// notes panel, counting down or asking. A share still waiting from an
    /// earlier meeting is kept to ask about on that meeting's page, never
    /// dropped and never sent unseen.
    func offerMeetingShares(_ record: MeetingRecord) {
        parkPendingMeetingShares(why: "another meeting ended")
        let plan = MeetingSharing.loadRules().plan(for: record)
        guard !plan.isEmpty else { return }
        let folder = URL(fileURLWithPath: record.folder, isDirectory: true)
        var pending = PendingMeetingShare(folder: folder, record: record, shares: plan, startedAt: Date(),
                                          countdown: plan.allSatisfy { $0.mode == .countdown },
                                          seconds: meetingShareCountdownSeconds)
        if Cloud.meetingShares == nil || cloudSnapshot?.enrolled != true {
            pending.state = .failed(MeetingSharing.needsAccount)
            // Not lost: kept on the meeting's page, to share once signed in.
            keepToAsk(plan, in: folder, why: "not signed in")
        }
        // Offered while the strip cannot be seen: the clock starts held.
        if !meetingShareUnseen.isEmpty { pending.pausedAt = pending.startedAt }
        meetingSharePending = pending
        Log.write("share: \(plan.count) share(s) for \(folder.lastPathComponent), "
                  + (pending.countdown ? "\(Int(pending.seconds)) s countdown" : "asking")
                  + (pending.pausedAt == nil ? "" : ", held until the strip is on screen"))
        guard pending.countdown, pending.state == .waiting, pending.pausedAt == nil else { return }
        armMeetingShareClock()
    }

    /// Whether the strip can be seen, for one reason. The countdown holds
    /// while any reason says no, and runs on from where it stopped when the
    /// last one says yes: it only ever counts time it was on screen.
    func meetingShareStrip(_ why: MeetingShareUnseen, seen: Bool, now: Date = Date()) {
        let was = meetingShareUnseen.isEmpty
        if seen { meetingShareUnseen.remove(why) } else { meetingShareUnseen.insert(why) }
        guard was != meetingShareUnseen.isEmpty,
              var pending = meetingSharePending, pending.state == .waiting, pending.countdown else { return }
        if meetingShareUnseen.isEmpty {
            if let stopped = pending.pausedAt {
                pending.startedAt = pending.startedAt.addingTimeInterval(now.timeIntervalSince(stopped))
                pending.pausedAt = nil
            }
            meetingSharePending = pending
            armMeetingShareClock()
            Log.write("share: the countdown runs on — the strip is on screen")
        } else {
            meetingShareTimer?.cancel()
            meetingShareTimer = nil
            if pending.pausedAt == nil { pending.pausedAt = now }
            meetingSharePending = pending
            Log.write("share: the countdown holds — \(why.rawValue)")
        }
    }

    /// The countdown's clock, from now. A suspending clock: it does not run
    /// while the Mac sleeps, and waking re-arms it in full anyway.
    private func armMeetingShareClock() {
        meetingShareTimer?.cancel()
        guard let pending = meetingSharePending, pending.pausedAt == nil else { return }
        let seconds = pending.left(now: Date())
        let folder = pending.folder
        meetingShareTimer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)), clock: .suspending)
            guard !Task.isCancelled, let self, self.meetingSharePending?.folder == folder else { return }
            await self.sendPendingMeetingShares(why: "the countdown ran out")
        }
    }

    /// The Mac is going to sleep: the clock stops.
    func meetingShareWillSleep() {
        guard meetingSharePending?.state == .waiting, meetingSharePending?.countdown == true else { return }
        meetingShareTimer?.cancel()
        meetingShareTimer = nil
        Log.write("share: the countdown stopped for sleep")
    }

    /// The Mac woke: a countdown still waiting starts again from the full
    /// minute, with the strip on screen. Nothing sends in the first moments
    /// after a wake that nobody has seen.
    func meetingShareDidWake(now: Date = Date()) {
        guard var pending = meetingSharePending, pending.state == .waiting, pending.countdown else { return }
        pending.startedAt = now
        pending.pausedAt = meetingShareUnseen.isEmpty ? nil : now
        meetingSharePending = pending
        armMeetingShareClock()
        Log.write("share: the countdown started again after a wake")
    }

    /// The strip is going — the notes panel closed, the next meeting
    /// started, or Edit — with shares still waiting: they are kept beside
    /// the meeting for its page to ask about, and nothing is sent.
    func parkPendingMeetingShares(why: String) {
        meetingShareTimer?.cancel()
        meetingShareTimer = nil
        guard let pending = meetingSharePending else { return }
        meetingSharePending = nil
        guard pending.state == .waiting || pending.state == .failed(MeetingSharing.needsAccount) else { return }
        keepToAsk(pending.shares, in: pending.folder, why: why)
    }

    private func keepToAsk(_ shares: [PlannedShare], in folder: URL, why: String) {
        do {
            try ParkedShares.add(shares, in: folder)
            Log.write("share: \(shares.count) share(s) kept to ask on the meeting's page — \(why)")
        } catch {
            Log.write("share: not shared, and could not be kept to ask later (\(why)) — \(error.localizedDescription)")
        }
        meetingSharesParked += 1
    }

    /// Send now, Send, or the countdown running out.
    func sendPendingMeetingShares(why: String) async {
        guard var pending = meetingSharePending, pending.state == .waiting else { return }
        meetingShareTimer?.cancel()
        meetingShareTimer = nil
        pending.state = .sending
        meetingSharePending = pending
        Log.write("share: sending — \(why)")
        var sent: [String] = []
        var failed: [String] = []
        for share in pending.shares {
            switch await MeetingSharing.send(record: pending.record, folder: pending.folder, to: share.recipient,
                                             content: share.content, rule: share.ruleID) {
            case .success:
                sent.append(share.recipient.display)
                try? ParkedShares.remove([share.recipient.address], in: pending.folder)
            case .failure(let f): failed.append(f.sentence)
            }
        }
        guard meetingSharePending?.folder == pending.folder else { return }
        if failed.isEmpty {
            pending.state = .sent("Shared with \(ShareCountdown.people(sent)).")
        } else if sent.isEmpty {
            pending.state = .failed(failed[0])
        } else {
            pending.state = .failed(ShareResults.line(shared: sent, failed: failed.count) + ". " + failed[0])
        }
        meetingSharePending = pending
    }

    /// Cancel, or Not this time: nothing is sent for this meeting.
    func cancelPendingMeetingShares(why: String = "cancelled") {
        meetingShareTimer?.cancel()
        meetingShareTimer = nil
        guard let pending = meetingSharePending else { return }
        if pending.state == .waiting {
            Log.write("share: not shared — \(why)")
        }
        meetingSharePending = nil
    }

    /// Edit: the clock stops, every waiting share is kept, and the meeting's
    /// share sheet opens with all of them in it. Nothing is sent.
    func editPendingMeetingShares() {
        guard let pending = meetingSharePending else { return }
        parkPendingMeetingShares(why: "opened to edit")
        meetingShareEditFolder = pending.folder.path
        (NSApp?.delegate as? AppDelegate)?.showMainWindow(at: .meetings)
    }
}

// MARK: - A share arriving (docs/MEETING-SHARING.md §6)

/// Which received shares are new to this Mac. The ids already told about are
/// kept in Moe's home; the first look on a Mac (no file yet) only learns what
/// is there, so signing in never raises a card for every old share at once.
enum ShareArrivals {
    static var url: URL { Paths.home.appendingPathComponent("meeting-shares-seen.json") }
    /// The card's one button: open Meetings › Shared with me.
    static let openButton = "shared-meeting"

    /// (the shares to say, the ids to keep). `seen` nil: the first look.
    /// Ids no longer listed (stopped, run out) are forgotten, so the file
    /// stays as small as the inbox.
    nonisolated static func fresh(_ received: [ReceivedShare], seen: Set<String>?) -> (new: [ReceivedShare], seen: Set<String>) {
        let now = Set(received.map(\.id))
        guard let seen else { return ([], now) }
        return (received.filter { !seen.contains($0.id) }, now)
    }

    static func loadSeen() -> Set<String>? {
        guard let data = try? Data(contentsOf: url),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return nil }
        return Set(ids)
    }

    static func saveSeen(_ ids: Set<String>) {
        guard let data = try? JSONEncoder().encode(ids.sorted()) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// The card's words. Nothing of the meeting: its notes open on the page.
    nonisolated static func notice(for share: ReceivedShare, at: Date) -> NoticeInput {
        let who = share.senderName.isEmpty ? (share.senderEmail.isEmpty ? "Someone" : share.senderEmail) : share.senderName
        let from = share.senderEmail.isEmpty || share.senderEmail == who ? who : "\(who) (\(share.senderEmail))"
        let text = share.isRequest
            ? "\(from) shared meeting notes with you. Open Meetings to accept or decline them."
            : "\(from) shared meeting notes with you. They are in Meetings, under Shared with me."
        var input = NoticeInput(text: text, at: share.receivedAt ?? at)
        input.title = "Meeting notes from \(who)"
        input.summary = text
        input.kind = InboxItem.Kind.brief.rawValue
        input.source = "Meetings"
        input.subject = "meeting-share:\(share.id)"
        input.buy = openButton
        input.buyTitle = "Open"
        return input
    }
}

/// Looks for shares arriving while Memoe runs: soon after launch, then every
/// five minutes. Each look also catches up this account's later Macs
/// (`EdgeMeetingShares.catchUp`). Quiet when signed out or offline.
@MainActor
final class SharedMeetingWatch {
    static let shared = SharedMeetingWatch()
    private var timer: Timer?
    private weak var conductor: Conductor?
    private var looking = false

    static func start(_ conductor: Conductor) {
        let watch = shared
        watch.conductor = conductor
        watch.timer?.invalidate()
        let t = Timer(timeInterval: 300, repeats: true) { _ in
            Task { @MainActor in await SharedMeetingWatch.shared.look() }
        }
        RunLoop.main.add(t, forMode: .common)
        watch.timer = t
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(30))
            await SharedMeetingWatch.shared.look()
        }
    }

    func look() async {
        guard !looking, let conductor, let courier = Cloud.meetingShares,
              conductor.cloudSnapshot?.enrolled == true else { return }
        looking = true
        defer { looking = false }
        guard let received = try? await courier.inbox() else { return }
        let (new, seen) = ShareArrivals.fresh(received, seen: ShareArrivals.loadSeen())
        ShareArrivals.saveSeen(seen)
        for share in new {
            conductor.receiveNotice(ShareArrivals.notice(for: share, at: Date()))
        }
        if !new.isEmpty { Log.write("meeting share: \(new.count) new share(s) said on the island") }
    }
}
