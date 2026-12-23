import CryptoKit
import Foundation

// Meeting sharing (docs/MEETING-SHARING.md): who a meeting's notes go to,
// by hand or by a rule, how much of them, and the sealed document the
// recipient's link opens. Everything here is pure — no network, no views —
// so every rule that decides whether something leaves the Mac is a test.

// MARK: - What, to whom, how

/// How much of a meeting a share carries. The audio is never one of them.
public enum ShareContentLevel: String, Codable, CaseIterable, Sendable {
    case summary
    case summaryAndActions
    case full

    /// Smaller sends less. When two rules for one person disagree, the one
    /// that sends less wins (docs/MEETING-SHARING.md §3.4).
    public var rank: Int {
        switch self {
        case .summary: return 0
        case .summaryAndActions: return 1
        case .full: return 2
        }
    }

    public var label: String {
        switch self {
        case .summary: return "Summary"
        case .summaryAndActions: return "Summary and next steps"
        case .full: return "Full notes and transcript"
        }
    }

    /// What a new rule starts as (the owner's default).
    public static let standard: ShareContentLevel = .summaryAndActions
}

/// Ask every time, or send by itself once the countdown runs out.
public enum ShareMode: String, Codable, CaseIterable, Sendable {
    case ask
    case countdown

    public var label: String {
        switch self {
        case .ask: return "Ask me each time"
        case .countdown: return "Send after a 60-second countdown"
        }
    }
}

/// Someone notes can go to. An email address in slice 1; slice 2 adds
/// delivery into a Memoe account for the same address.
public struct ShareRecipient: Codable, Equatable, Hashable, Sendable {
    public var address: String
    public var name: String?

    public init(address: String, name: String? = nil) {
        self.address = ShareRecipient.normalise(address)
        let n = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = (n?.isEmpty ?? true) ? nil : n
    }

    /// The address as compared and sent: trimmed, lowercased, any
    /// `mailto:` or `Name <…>` wrapping taken off.
    public static func normalise(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = s.lastIndex(of: "<"), let close = s.lastIndex(of: ">"), open < close {
            s = String(s[s.index(after: open)..<close])
        }
        if s.lowercased().hasPrefix("mailto:") { s = String(s.dropFirst(7)) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// One `@`, something either side, a dot in the domain, no spaces. The
    /// edge applies its own check; this one is for saying so before Send.
    public static func isValidAddress(_ raw: String) -> Bool {
        let s = normalise(raw)
        guard s.count <= 254, !s.contains(where: { $0.isWhitespace || $0 == "," || $0 == ";" }) else { return false }
        let parts = s.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].count >= 3 else { return false }
        let domain = parts[1]
        return domain.contains(".") && !domain.hasPrefix(".") && !domain.hasSuffix(".") && !domain.contains("..")
    }

    public var isValid: Bool { Self.isValidAddress(address) }

    /// "Dan Ross", or the address when there is no name.
    public var display: String { name ?? address }

    /// The part after `@`.
    public var domain: String { address.split(separator: "@").last.map(String.init) ?? "" }
}

/// Which meetings a rule is for.
public struct ShareMatch: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// One meeting, by its folder.
        case meeting
        /// Every occurrence of a calendar event, by its iCalendar UID.
        case series
        /// Any meeting whose invite lists this address.
        case attendee
        /// Any meeting with an invitee at this domain.
        case domain
        /// Any meeting whose title contains these words.
        case title

        /// Lower is more specific; the most specific rule for a person wins.
        public var specificity: Int {
            switch self {
            case .meeting: return 0
            case .series: return 1
            case .attendee: return 2
            case .domain: return 3
            case .title: return 4
            }
        }
    }

    public var kind: Kind
    public var value: String
    /// What to call it in a list — the series' title, say. Never matched on.
    public var label: String?

    public init(kind: Kind, value: String, label: String? = nil) {
        self.kind = kind
        self.label = label
        switch kind {
        case .attendee: self.value = ShareRecipient.normalise(value)
        case .domain:
            var v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let at = v.lastIndex(of: "@") { v = String(v[v.index(after: at)...]) }
            self.value = v
        case .title: self.value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        case .meeting, .series: self.value = value
        }
    }

    /// Empty values match nothing, ever — an empty "title contains" would
    /// otherwise be a rule for every meeting.
    public var isUsable: Bool { !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public func matches(_ record: MeetingRecord) -> Bool {
        guard isUsable else { return false }
        switch kind {
        case .meeting:
            return URL(fileURLWithPath: record.folder).standardizedFileURL.path
                == URL(fileURLWithPath: value).standardizedFileURL.path
        case .series:
            return record.calendarSeries == value
        case .attendee:
            return record.attendees.contains { ShareRecipient.normalise($0.email ?? "") == value }
        case .domain:
            return record.attendees.contains {
                guard !$0.isSelf, let email = $0.email else { return false }
                return ShareRecipient(address: email).domain == value
            }
        case .title:
            let titles = [record.notes?.title, record.eventTitle].compactMap { $0 }
            return titles.contains { $0.range(of: value, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    /// "Weekly sync", "meetings with dan@acme.com", "anyone at acme.com".
    public var describe: String {
        switch kind {
        case .meeting: return label.map { "\u{201C}\($0)\u{201D} only" } ?? "this meeting only"
        case .series: return label.map { "every \u{201C}\($0)\u{201D}" } ?? "every meeting in this series"
        case .attendee: return "meetings with \(value)"
        case .domain: return "meetings with anyone at \(value)"
        case .title: return "meetings called \u{201C}\(value)\u{201D}"
        }
    }
}

/// "Always share … with …": one rule, one recipient.
public struct ShareRule: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var createdAt: Date
    public var recipient: ShareRecipient
    public var match: ShareMatch
    public var content: ShareContentLevel
    public var mode: ShareMode
    public var paused: Bool

    public init(id: String = "r-" + UUID().uuidString.prefix(8).lowercased(), createdAt: Date = Date(),
                recipient: ShareRecipient, match: ShareMatch,
                content: ShareContentLevel = .standard, mode: ShareMode = .countdown, paused: Bool = false) {
        self.id = id
        // Whole seconds: the file keeps ISO-8601 without fractions, and a
        // rule should read back equal to the rule that was saved.
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
        self.recipient = recipient
        self.match = match
        self.content = content
        self.mode = mode
        self.paused = paused
    }

    /// A rule that can never be acted on: no valid address, or nothing to
    /// match. Dropped on load rather than guessed into a send.
    public var isUsable: Bool { recipient.isValid && match.isUsable }

    /// "Every “Weekly sync” → Dan Ross · Summary and next steps".
    public var describe: String {
        "\(match.describe.prefix(1).uppercased())\(match.describe.dropFirst()) \u{2192} \(recipient.display)"
    }
}

/// One share the end of a meeting would make.
public struct PlannedShare: Codable, Equatable, Sendable {
    public var recipient: ShareRecipient
    public var content: ShareContentLevel
    public var mode: ShareMode
    public var ruleID: String?

    public init(recipient: ShareRecipient, content: ShareContentLevel, mode: ShareMode, ruleID: String?) {
        self.recipient = recipient
        self.content = content
        self.mode = mode
        self.ruleID = ruleID
    }
}

// MARK: - The rule book

/// `meeting-sharing.json` in Moe's home: the rules, and whether the
/// patient-information warning has been shown on this Mac.
public struct ShareRuleBook: Equatable, Sendable {
    public static let fileName = "meeting-sharing.json"
    public static let version = 1

    public var rules: [ShareRule]
    public var patientWarningShown: Bool

    public init(rules: [ShareRule] = [], patientWarningShown: Bool = false) {
        self.rules = rules
        self.patientWarningShown = patientWarningShown
    }

    /// What `load` dropped, for the log. Not saved.
    public private(set) var dropped = 0

    /// Missing file → an empty book. Each rule is read on its own: one
    /// unreadable or unusable rule is dropped and counted, never coerced
    /// into one that sends (an unknown `content` does not become `full`).
    public static func load(_ url: URL) -> ShareRuleBook {
        guard let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return ShareRuleBook() }
        var book = ShareRuleBook(patientWarningShown: (object["patientWarningShown"] as? Bool) ?? false)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for raw in (object["rules"] as? [Any]) ?? [] {
            // `isValidJSONObject` first: handed a bare number, the writer
            // raises an Objective-C exception no `try?` can catch.
            guard raw is [String: Any], JSONSerialization.isValidJSONObject(raw),
                  let one = try? JSONSerialization.data(withJSONObject: raw),
                  let rule = try? decoder.decode(ShareRule.self, from: one), rule.isUsable
            else { book.dropped += 1; continue }
            book.rules.append(rule)
        }
        return book
    }

    public func save(_ url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let rulesJSON = try JSONSerialization.jsonObject(with: encoder.encode(rules))
        let body: [String: Any] = ["version": Self.version, "patientWarningShown": patientWarningShown,
                                   "rules": rulesJSON]
        let data = try JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public mutating func upsert(_ rule: ShareRule) {
        if let i = rules.firstIndex(where: { $0.id == rule.id }) { rules[i] = rule } else { rules.append(rule) }
    }

    public mutating func remove(_ id: String) { rules.removeAll { $0.id == id } }

    /// What the end of this meeting shares, one entry per person.
    ///
    /// Nothing for a meeting without notes: a share is of the notes, and a
    /// meeting whose notes failed has none to send. Paused rules are skipped.
    /// For each person the most specific rule wins, and between equally
    /// specific ones the one that sends less (§3.4); an `ask` among the
    /// winners' equals makes it ask, because asking is the safe mistake.
    public func plan(for record: MeetingRecord) -> [PlannedShare] {
        guard record.notes != nil else { return [] }
        let live = rules.filter { !$0.paused && $0.isUsable && $0.match.matches(record) }
        var byPerson: [String: [ShareRule]] = [:]
        var order: [String] = []
        for rule in live {
            if byPerson[rule.recipient.address] == nil { order.append(rule.recipient.address) }
            byPerson[rule.recipient.address, default: []].append(rule)
        }
        return order.compactMap { address in
            guard let candidates = byPerson[address] else { return nil }
            let best = candidates.map(\.match.kind.specificity).min() ?? 0
            let tied = candidates.filter { $0.match.kind.specificity == best }
            guard let winner = tied.min(by: { $0.content.rank < $1.content.rank }) else { return nil }
            let mode: ShareMode = tied.contains { $0.mode == .ask } ? .ask : winner.mode
            // The name from whichever rule has one.
            let name = candidates.compactMap(\.recipient.name).first
            return PlannedShare(recipient: ShareRecipient(address: address, name: name),
                                content: winner.content, mode: mode, ruleID: winner.id)
        }
    }

    /// The rules that name this meeting, for its page.
    public func rules(for record: MeetingRecord) -> [ShareRule] {
        rules.filter { $0.match.matches(record) }
    }
}

// MARK: - The countdown

/// The end-of-meeting notice's clock. The countdown is the consent for a
/// rule the person set: it is shown whether or not anyone is looking, and
/// nothing sends before it runs out unless they press Send now.
public enum ShareCountdown {
    public static let seconds = 60

    /// Whole seconds left, never below zero.
    public static func remaining(startedAt: Date, now: Date, total: TimeInterval = TimeInterval(seconds)) -> Int {
        let left = total - now.timeIntervalSince(startedAt)
        return max(0, Int(left.rounded(.up)))
    }

    public static func isDue(startedAt: Date, now: Date, total: TimeInterval = TimeInterval(seconds)) -> Bool {
        now.timeIntervalSince(startedAt) >= total
    }

    /// "Sending the notes to Dan Ross in 47 s" / "…to Dan Ross, Ana Li and
    /// 2 others in 47 s".
    public static func line(_ shares: [PlannedShare], remaining: Int?) -> String {
        let who = people(shares.map(\.recipient.display))
        guard let remaining else { return "Share the notes with \(who)?" }
        return "Sending the notes to \(who) in \(remaining) s"
    }

    /// "Dan Ross", "Dan Ross and Ana Li", "Dan Ross, Ana Li and Ben Ode",
    /// "Dan Ross, Ana Li and 2 others": two names at most before a count,
    /// so the strip stays one line however many people a meeting goes to.
    public static func people(_ names: [String]) -> String {
        switch names.count {
        case 0: return "nobody"
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        case 3: return "\(names[0]), \(names[1]) and \(names[2])"
        default: return "\(names[0]), \(names[1]) and \(names.count - 2) others"
        }
    }
}

// MARK: - Patient information

/// Warn once, never block (owner rule, docs/MEETING-SHARING.md §3.7).
public enum SharePatientWarning {
    public static let title = "Patient information"
    public static let text = "Notes sent by email leave Memoe. Make sure this person may see patient information."

    /// Due on an account with a BAA, the first time on this Mac. Unknown
    /// (`nil`: the lookup failed, or the Mac is signed out) counts as a BAA:
    /// a warning shown once too often costs a tap, one missed can cost a
    /// patient's privacy.
    public static func isDue(accountHasBAA: Bool?, alreadyShown: Bool) -> Bool {
        accountHasBAA != false && !alreadyShown
    }
}

// MARK: - The document the link opens

/// What the recipient's page draws. Plain strings only: the page sets them
/// with `textContent`, so nothing in the notes is ever read as markup.
public struct ShareDocument: Codable, Equatable, Sendable {
    public struct Section: Codable, Equatable, Sendable {
        public var heading: String
        /// Paragraphs for `text`, items for a list.
        public var lines: [String]
        public var list: Bool
        public init(heading: String, lines: [String], list: Bool) {
            self.heading = heading; self.lines = lines; self.list = list
        }
    }

    public var v: Int
    public var title: String
    public var when: String
    public var from: String
    public var sections: [Section]

    public init(title: String, when: String, from: String, sections: [Section]) {
        self.v = 1
        self.title = title
        self.when = when
        self.from = from
        self.sections = sections
    }

    /// The notes at `level`. `transcript` is read only for `.full`, and is
    /// the transcript as heard (`transcript.txt`), never the tidied copy.
    /// Nil when the meeting has no notes.
    public static func render(_ record: MeetingRecord, level: ShareContentLevel, from: String,
                              transcript: String? = nil, locale: Locale = .current) -> ShareDocument? {
        guard let notes = record.notes else { return nil }
        let f = DateFormatter()
        f.locale = locale
        f.dateStyle = .full
        f.timeStyle = .short
        let minutes = max(1, Int((record.durationSeconds / 60).rounded()))
        var sections: [Section] = []
        if !notes.summary.isEmpty {
            sections.append(Section(heading: "Summary", lines: [notes.summary], list: false))
        }
        // The sender's own first, then everyone else's compactly — one line
        // a person — as the notes page has it (`NextSteps`). What was only
        // asked of the sender is theirs to decide, so it goes out only with
        // everything, and what nobody took the same.
        let steps = NextSteps(notes)
        // Written for someone else to read: "You" would read as them. The
        // sender's own lines carry the sender's name; "You" only when there
        // is no name to use.
        let me = from.trimmingCharacters(in: .whitespaces)
        let mine = me.isEmpty ? "You" : me
        let named = steps.others.filter { $0.who != NextSteps.nobody }
        let unclaimed = steps.others.first { $0.who == NextSteps.nobody }?.steps.map(\.text) ?? []
        if level.rank >= ShareContentLevel.summaryAndActions.rank {
            if !steps.yours.isEmpty {
                sections.append(Section(heading: "Next steps", lines: steps.yours.map { "\(mine): \($0.text)" }, list: true))
            }
            if !named.isEmpty {
                sections.append(Section(heading: steps.yours.isEmpty ? "Next steps" : "Everyone else",
                                        lines: named.map { "\($0.who): " + $0.steps.map(\.text).joined(separator: "; ") },
                                        list: true))
            }
            if !notes.decisions.isEmpty {
                sections.append(Section(heading: "Decided", lines: notes.decisions, list: true))
            }
        }
        if level == .full {
            if !steps.asked.isEmpty {
                sections.append(Section(heading: me.isEmpty ? "Asked of you" : "Asked of \(me)", lines: steps.asked.map(\.text), list: true))
            }
            if !unclaimed.isEmpty {
                sections.append(Section(heading: "Nobody took these", lines: unclaimed, list: true))
            }
            if !notes.openQuestions.isEmpty {
                sections.append(Section(heading: "Still open", lines: notes.openQuestions, list: true))
            }
            for topic in notes.topics {
                sections.append(Section(heading: topic.heading.isEmpty ? "Discussion" : topic.heading,
                                        lines: topic.points, list: true))
            }
            if let transcript, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let paragraphs = transcript.components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    .map { me.isEmpty ? $0 : Self.namingSender($0, me) }
                sections.append(Section(heading: "Transcript", lines: paragraphs, list: false))
            }
        }
        return ShareDocument(title: notes.title, when: "\(f.string(from: record.startedAt)) · \(minutes) min",
                             from: from, sections: sections)
    }

    /// A transcript line's speaker "You" (`[00:01:02] You: …`) as the
    /// sender's name; any other line as it is.
    static func namingSender(_ line: String, _ name: String) -> String {
        guard let r = line.range(of: #"^(\[[0-9:]+\] )?You:"#, options: .regularExpression) else { return line }
        let stamp = line[r].dropLast("You:".count)
        return stamp + name + ":" + line[r.upperBound...]
    }

    public func json() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try e.encode(self)
    }
}

/// The document, sealed: AES-256-GCM under a key that travels only in the
/// link's `#fragment`. `nonce ‖ ciphertext ‖ tag`, the same combined form
/// WebCrypto takes once the first 12 bytes are split off as the IV.
public struct SealedShare: Equatable, Sendable {
    /// Bound into every seal, so a ciphertext cannot be passed off as
    /// anything else Memoe seals with AES-GCM.
    public static let associatedData = Data("memoe.meeting-share.v1".utf8)
    /// The edge refuses a share bigger than this (`meeting_shares.MAX_CIPHERTEXT`).
    public static let maxBytes = 512 * 1024

    public let key: Data
    public let sealed: Data

    public static func seal(_ document: ShareDocument, key: SymmetricKey = SymmetricKey(size: .bits256),
                            nonce: AES.GCM.Nonce = AES.GCM.Nonce()) throws -> SealedShare {
        try seal(plaintext: document.json(), key: key, nonce: nonce)
    }

    public static func seal(plaintext: Data, key: SymmetricKey = SymmetricKey(size: .bits256),
                            nonce: AES.GCM.Nonce = AES.GCM.Nonce()) throws -> SealedShare {
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: associatedData)
        guard let combined = box.combined else { throw CryptoKitError.incorrectParameterSize }
        return SealedShare(key: key.withUnsafeBytes { Data($0) }, sealed: combined)
    }

    public static func open(_ sealed: Data, key: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: sealed)
        return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: associatedData)
    }

    public init(key: Data, sealed: Data) {
        self.key = key
        self.sealed = sealed
    }

    /// Bound into the PDF's seal (`meeting_shares.PDF_ASSOCIATED_DATA`), so
    /// the notes' ciphertext cannot pass for the PDF, or the PDF for them.
    public static let pdfAssociatedData = Data("memoe.meeting-share.pdf.v1".utf8)
    /// The edge attaches no bigger PDF (`meeting_shares.MAX_PDF`).
    public static let maxPDFBytes = 2 * 1024 * 1024

    /// The notes as a PDF, sealed under this share's key, for the email to
    /// carry as an attachment. Nil when the PDF is too big to go.
    public func sealPDF(_ pdf: Data) throws -> Data? {
        guard pdf.count <= Self.maxPDFBytes else { return nil }
        let box = try AES.GCM.seal(pdf, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(),
                                   authenticating: Self.pdfAssociatedData)
        return box.combined
    }

    /// The key as it goes after `#`: base64url, no padding.
    public var keyText: String { Self.base64url(key) }

    public static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - What was shared

/// One share, written beside the meeting (`shares.json`) so its page can
/// say who has it and stop it.
public struct ShareReceipt: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var address: String
    public var name: String?
    public var content: ShareContentLevel
    public var sentAt: Date
    public var expiresAt: Date?
    public var rule: String?
    public var revokedAt: Date?
    /// Written before the request goes, with the id it carries; cleared when
    /// the edge answers. A pending receipt is not a share anyone has: it is
    /// the id a retry must reuse, so a request whose answer was lost is
    /// never a second share and a second mail.
    public var pending: Bool?

    public init(id: String, recipient: ShareRecipient, content: ShareContentLevel, sentAt: Date,
                expiresAt: Date?, rule: String?, revokedAt: Date? = nil, pending: Bool? = nil) {
        self.id = id
        self.address = recipient.address
        self.name = recipient.name
        self.content = content
        self.sentAt = sentAt
        self.expiresAt = expiresAt
        self.rule = rule
        self.revokedAt = revokedAt
        self.pending = pending
    }

    public var isPending: Bool { pending == true }

    public var recipient: ShareRecipient { ShareRecipient(address: address, name: name) }

    /// Live: not stopped, not run out.
    public func isLive(now: Date = Date()) -> Bool {
        !isPending && revokedAt == nil && (expiresAt.map { $0 > now } ?? true)
    }
}

/// `shares.json`: the receipts of one meeting. The only record on this Mac
/// of which links are out there, so it is never thrown away because part
/// of it does not read: an entry that does not decode is skipped when
/// reading and kept, word for word, when writing; a file that is not a
/// list at all is copied aside before a new one is started.
public enum ShareReceipts {
    public static let fileName = "shares.json"

    public static func url(in folder: URL) -> URL { folder.appendingPathComponent(fileName) }

    /// The copy made of a file that did not read in full, beside it.
    public static func backupURL(in folder: URL) -> URL { folder.appendingPathComponent(fileName + ".bak") }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    /// Every entry as it is on disk. A file that exists and is not a JSON
    /// list is copied aside (once) and read as empty.
    private static func entries(_ folder: URL) -> [Any] {
        let file = url(in: folder)
        guard let data = try? Data(contentsOf: file) else { return [] }
        if let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] { return list }
        backUp(folder)
        return []
    }

    private static func backUp(_ folder: URL) {
        let fm = FileManager.default
        let copy = backupURL(in: folder)
        guard !fm.fileExists(atPath: copy.path) else { return }
        try? fm.copyItem(at: url(in: folder), to: copy)
    }

    private static func decode(_ raw: Any) -> ShareReceipt? {
        guard raw is [String: Any], JSONSerialization.isValidJSONObject(raw),
              let one = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
        return try? decoder.decode(ShareReceipt.self, from: one)
    }

    /// The receipts that read. One that does not is skipped, and the file
    /// is copied aside (once) so nothing is lost if it is ever rewritten.
    public static func load(_ folder: URL) -> [ShareReceipt] {
        let raw = entries(folder)
        let good = raw.compactMap(decode)
        if good.count < raw.count { backUp(folder) }
        return good
    }

    public static func save(_ receipts: [ShareReceipt], in folder: URL) throws {
        try encoder.encode(receipts).write(to: url(in: folder), options: .atomic)
    }

    private static func write(_ raw: [Any], in folder: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: raw, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url(in: folder), options: .atomic)
    }

    private static func object(_ receipt: ShareReceipt) throws -> Any {
        try JSONSerialization.jsonObject(with: encoder.encode(receipt))
    }

    /// One more receipt; every entry already there stays, read or not.
    public static func append(_ receipt: ShareReceipt, in folder: URL) throws {
        var raw = entries(folder)
        raw.append(try object(receipt))
        try write(raw, in: folder)
    }

    /// How long a pending id is worth reusing: the edge ends a share whose
    /// work never ran after ten minutes, so past that a retry is a new share.
    public static let pendingReuse: TimeInterval = 9 * 60

    /// The id an unanswered request to this person, at this level, already
    /// carries — reused by a retry, Share pressed again included.
    public static func pending(to address: String, content: ShareContentLevel, now: Date = Date(),
                               in folder: URL) -> ShareReceipt? {
        load(folder).last {
            $0.isPending && $0.revokedAt == nil && $0.content == content
                && $0.address.lowercased() == address.lowercased()
                && now.timeIntervalSince($0.sentAt) < pendingReuse
        }
    }

    /// The edge answered: the pending entry with this id becomes the receipt
    /// (appended if there was none to finish).
    public static func finish(_ receipt: ShareReceipt, in folder: URL) throws {
        var raw = entries(folder)
        var done = receipt
        done.pending = nil
        var found = false
        for i in raw.indices {
            guard let r = decode(raw[i]), r.id == receipt.id else { continue }
            raw[i] = try object(done)
            found = true
        }
        if !found { raw.append(try object(done)) }
        try write(raw, in: folder)
    }

    public static func markRevoked(_ id: String, at date: Date = Date(), in folder: URL) throws {
        var raw = entries(folder)
        for i in raw.indices {
            guard var r = decode(raw[i]), r.id == id, r.revokedAt == nil else { continue }
            r.revokedAt = date
            raw[i] = try object(r)
        }
        try write(raw, in: folder)
    }

    /// "Shared with Dan Ross and Priya" — live shares only.
    public static func line(_ receipts: [ShareReceipt], now: Date = Date()) -> String? {
        var seen = Set<String>()
        let names = receipts.filter { $0.isLive(now: now) }.compactMap { r -> String? in
            seen.insert(r.address).inserted ? r.recipient.display : nil
        }
        guard !names.isEmpty else { return nil }
        return "Shared with " + ShareCountdown.people(names)
    }

    /// Everyone this Mac has shared a meeting with, most recent first —
    /// the share sheet's suggestions.
    public static func recentRecipients(in meetingsRoot: URL, limit: Int = 20) -> [ShareRecipient] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: meetingsRoot, includingPropertiesForKeys: nil)) ?? []
        let all = folders.flatMap { load($0) }.sorted { $0.sentAt > $1.sentAt }
        var seen = Set<String>()
        return all.compactMap { seen.insert($0.address).inserted ? $0.recipient : nil }.prefix(limit).map { $0 }
    }
}

// MARK: - Shares kept to ask about

/// `shares-pending.json` beside a meeting: shares that were on their way
/// when the notes panel went — closed, replaced by the next meeting, or
/// opened to edit — and so were never sent. They are kept for the
/// meeting's page to ask about again; nothing here ever sends by itself.
public enum ParkedShares {
    public static let fileName = "shares-pending.json"

    public static func url(in folder: URL) -> URL { folder.appendingPathComponent(fileName) }

    public static func load(_ folder: URL) -> [PlannedShare] {
        guard let data = try? Data(contentsOf: url(in: folder)),
              let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [] }
        return list.compactMap { raw in
            guard raw is [String: Any], JSONSerialization.isValidJSONObject(raw),
                  let one = try? JSONSerialization.data(withJSONObject: raw),
                  let share = try? JSONDecoder().decode(PlannedShare.self, from: one),
                  share.recipient.isValid else { return nil }
            return share
        }
    }

    /// These as well as any already kept; one per person, the newer winning.
    public static func add(_ shares: [PlannedShare], in folder: URL) throws {
        var all = load(folder)
        for share in shares {
            all.removeAll { $0.recipient.address == share.recipient.address }
            all.append(share)
        }
        try save(all, in: folder)
    }

    /// Done with these people (shared, or not to be).
    public static func remove(_ addresses: [String], in folder: URL) throws {
        let gone = Set(addresses.map(ShareRecipient.normalise))
        try save(load(folder).filter { !gone.contains($0.recipient.address) }, in: folder)
    }

    public static func clear(in folder: URL) {
        try? FileManager.default.removeItem(at: url(in: folder))
    }

    static func save(_ shares: [PlannedShare], in folder: URL) throws {
        if shares.isEmpty { clear(in: folder); return }
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(shares).write(to: url(in: folder), options: .atomic)
    }

    /// "Not shared yet: Dan Ross and Ana Li."
    public static func line(_ shares: [PlannedShare]) -> String? {
        guard !shares.isEmpty else { return nil }
        return "Not shared yet: \(ShareCountdown.people(shares.map(\.recipient.display)))."
    }
}

// MARK: - Several people at once

/// The share sheet's "To" field: any number of people, each once. Each one
/// gets their own share — own link, own key, own receipt — never one link
/// for many.
public struct ShareRecipientList: Equatable, Sendable {
    public private(set) var people: [ShareRecipient] = []

    public init(_ people: [ShareRecipient] = []) {
        for p in people { _ = add(p) }
    }

    public var isEmpty: Bool { people.isEmpty }
    public var addresses: [String] { people.map(\.address) }

    public func contains(_ address: String) -> Bool { addresses.contains(ShareRecipient.normalise(address)) }

    /// False for an invalid address or one already on the list (a name
    /// learned later is kept).
    @discardableResult
    public mutating func add(_ person: ShareRecipient) -> Bool {
        guard person.isValid else { return false }
        if let i = people.firstIndex(where: { $0.address == person.address }) {
            if people[i].name == nil, let name = person.name { people[i].name = name }
            return false
        }
        people.append(person)
        return true
    }

    public mutating func remove(_ address: String) {
        let a = ShareRecipient.normalise(address)
        people.removeAll { $0.address == a }
    }

    /// What was typed or pasted — "dan@acme.com, Ana <ana@b.io>; x" — taken
    /// apart at commas, semicolons and line breaks. The addresses are added;
    /// what is returned is the part that was not one, to leave in the field.
    @discardableResult
    public mutating func add(typed text: String) -> String {
        var left: [String] = []
        for piece in text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline }) {
            let raw = piece.trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty else { continue }
            var name: String?
            if let open = raw.lastIndex(of: "<"), raw.contains(">") {
                let n = raw[..<open].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                name = n.isEmpty ? nil : n
            }
            let person = ShareRecipient(address: raw, name: name)
            if person.isValid { add(person) } else { left.append(raw) }
        }
        return left.joined(separator: ", ")
    }

    /// The people on the meeting's invite, without the person sharing:
    /// "Everyone from the invite".
    public static func invitees(of record: MeetingRecord) -> [ShareRecipient] {
        var list = ShareRecipientList()
        for a in record.attendees where !a.isSelf {
            guard let email = a.email else { continue }
            list.add(ShareRecipient(address: email, name: a.displayName))
        }
        return list.people
    }
}

/// What the share sheet says once it has tried everybody. Every failure
/// here is the Mac's or the edge's — never anything about who the address
/// belongs to, which the edge never says.
/// The share sheet's words before Share and after it (the owner,
/// 2026-12-22: what happens, and who got what, said plainly and kept on
/// screen). The notes are in the email itself, with a PDF of them.
public enum ShareConfirmation {
    /// Under the form, before Share.
    public static func before(people: Int) -> String {
        (people > 1 ? "Each person gets their own email" : "They get an email")
            + " with the notes written in it and a PDF of them attached. Once it is sent it can't be "
            + "taken back. The recording is never shared."
    }

    /// Under the list of who got it, after Share.
    public static func text(people: Int, rules: Int) -> String {
        var out = (people > 1 ? "Each of them got an email" : "They got an email")
            + " with the notes in it and a PDF attached. Someone who uses Memoe may get them in Memoe "
            + "instead."
        if rules > 0 {
            out += " They will get the notes after every matching meeting from now on. Change that in Settings › "
                + "Meeting Capture › Sharing."
        }
        return out
    }
}

public enum ShareResults {
    public static func line(shared: [String], failed: Int) -> String {
        if failed == 0 {
            return shared.count == 1 ? "Shared with \(shared[0])." : "Shared with \(shared.count) people."
        }
        if shared.isEmpty {
            return failed == 1 ? "It could not be shared." : "None of the \(failed) could be shared."
        }
        return "Shared with \(shared.count) · \(failed) could not be shared"
    }
}
