import AppKit
import Contacts
import MoeDesign
import MoeMeeting
import SwiftUI

// The faces of meeting sharing (docs/MEETING-SHARING.md §5): the share
// sheet on a meeting's page, the "Shared with" list under its title, and the
// rules in Settings › Meeting Capture › Sharing.

/// Whether this Mac can share at all: the closed half is here and signed in.
@MainActor
func meetingSharingAvailable(_ conductor: Conductor) -> Bool {
    Cloud.meetingShares != nil && conductor.cloudSnapshot?.enrolled == true
}

/// Contacts, read only when Memoe already may (never asks from here).
enum ShareContacts {
    static var readable: Bool {
        let s = CNContactStore.authorizationStatus(for: .contacts)
        return s == .authorized || s.rawValue == 4 /* limited, macOS 15+ */
    }

    static func find(_ text: String) -> [ShareRecipient] {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard readable, q.count >= 2 else { return [] }
        let keys: [CNKeyDescriptor] = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                                       CNContactEmailAddressesKey as CNKeyDescriptor]
        let people = (try? CNContactStore().unifiedContacts(matching: CNContact.predicateForContacts(matchingName: q),
                                                            keysToFetch: keys)) ?? []
        return people.prefix(8).flatMap { c in
            c.emailAddresses.map { ShareRecipient(address: String($0.value),
                                                  name: CNContactFormatter.string(from: c, style: .fullName)) }
        }.filter(\.isValid)
    }
}

// MARK: - The share sheet

struct MeetingShareSheet: View {
    @ObservedObject var conductor: Conductor
    let record: MeetingRecord
    let close: () -> Void
    let onShared: () -> Void

    typealias Every = MeetingSharing.Every
    enum Phase: Equatable { case idle, sending, failed(String), done(String) }

    @State private var to = ""
    @State private var list = ShareRecipientList()
    @State private var content: ShareContentLevel = .standard
    /// The level a person came in with (a kept share, or their rule): they
    /// keep it. The menu is the level for everyone else.
    @State private var levels: [String: ShareContentLevel] = [:]
    @State private var every: Every = .once
    @State private var mode: ShareMode = .countdown
    @State private var phase: Phase = .idle
    /// Nil until the account has answered; Share waits for it.
    @State private var accountHasBAA: Bool?
    @State private var warning = false
    @State private var found: [ShareRecipient] = []
    /// Why a person could not be shared with, by address, after a try.
    @State private var notShared: [String: String] = [:]
    /// Who the last Share reached, each with what they got: the
    /// confirmation shows them until Done.
    @State private var sent: [(ShareRecipient, ShareContentLevel)] = []
    /// Rules that Share made ("Every time"), for the confirmation to say.
    @State private var madeRules = 0

    private var folder: URL { URL(fileURLWithPath: record.folder, isDirectory: true) }
    private var suggestions: [ShareRecipient] { MeetingSharing.suggestions(for: record) }
    private var invitees: [ShareRecipient] { ShareRecipientList.invitees(of: record) }

    /// Everyone Share would send to: the people added, and an address
    /// still being typed when it is a whole one.
    private var people: [ShareRecipient] {
        var all = list
        all.add(typed: to)
        return all.people
    }

    private var matches: [ShareRecipient] {
        let q = to.trimmingCharacters(in: .whitespaces).lowercased()
        let pool = suggestions + found
        var seen = Set<String>()
        let hits = pool.filter { r in
            !list.contains(r.address)
                && (q.isEmpty || r.address.contains(q) || (r.name?.lowercased().contains(q) ?? false))
        }.filter { seen.insert($0.address).inserted }
        return Array(hits.prefix(q.isEmpty ? 4 : 6))
    }

    var body: some View {
        if sent.isEmpty { form } else { confirmation }
    }

    // MARK: The confirmation, until Done

    /// What Share did, kept on screen until Done: who, at which address,
    /// what they got, and how it reached them.
    private var confirmation: some View {
        VStack(alignment: .leading, spacing: Theme.Space.cosy) {
            HStack(spacing: Theme.Space.small) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Theme.good)
                    .accessibilityHidden(true)
                Text(sent.count == 1 ? "Notes sent" : "Notes sent to \(sent.count) people")
                    .font(Theme.Typo.heading(20))
                    .foregroundStyle(Theme.ink)
            }
            Text(MeetingListing.title(record))
                .font(Theme.Typo.ui(12))
                .foregroundStyle(Theme.ink3)
            VStack(alignment: .leading, spacing: Theme.Space.snug) {
                ForEach(sent, id: \.0.address) { person, level in
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.small) {
                        Image(systemName: "envelope").foregroundStyle(Theme.ink3).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(person.name ?? person.address)
                                .font(Theme.Typo.ui(13, weight: .medium)).foregroundStyle(Theme.ink)
                            Text(person.name == nil ? level.label : "\(person.address) · \(level.label)")
                                .font(Theme.Typo.ui(11)).foregroundStyle(Theme.ink3)
                        }
                    }
                }
            }
            Text(ShareConfirmation.text(people: sent.count, rules: madeRules))
                .font(Theme.Typo.prose(12))
                .foregroundStyle(Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)
            if let left = leftOver, !left.isEmpty {
                Text(left).font(Theme.Typo.prose(12)).foregroundStyle(Theme.bad)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                PaneButton(title: "See what they got") { preview() }
                Spacer()
                if leftOver != nil {
                    PaneButton(title: "Try the others again") { sent = []; phase = .idle }
                }
                PaneButton(title: "Done", prominent: true, action: close)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Theme.Space.wide)
        .frame(width: 460)
        .background(Theme.raised)
    }

    /// Who could not be shared with, when some could: said under the list.
    private var leftOver: String? {
        if case .failed(let why) = phase { return why }
        return nil
    }

    /// The PDF the first person got, opened in Preview from a temporary
    /// file: exactly what was attached, drawn again from the same notes.
    private func preview() {
        guard let (_, level) = sent.first else { return }
        let transcript: String? = level == .full
            ? (try? String(contentsOf: folder.appendingPathComponent(TranscriptFile.safeName(record.transcriptFile)),
                           encoding: .utf8))
            : nil
        guard let doc = ShareDocument.render(record, level: level, from: MeetingSession.ownerName() ?? "",
                                             transcript: transcript),
              let pdf = ShareDocumentPDF.render(doc) else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("memoe-shared-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(ShareDocumentPDF.fileName(doc.title))
        guard (try? pdf.write(to: url, options: .atomic)) != nil else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: The form

    private var form: some View {
        VStack(alignment: .leading, spacing: Theme.Space.cosy) {
            VStack(alignment: .leading, spacing: Theme.Space.tight) {
                Text("Share this meeting")
                    .font(Theme.Typo.heading(20))
                    .foregroundStyle(Theme.ink)
                Text(MeetingListing.title(record))
                    .font(Theme.Typo.ui(12))
                    .foregroundStyle(Theme.ink3)
            }

            VStack(alignment: .leading, spacing: Theme.Space.snug) {
                if !list.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(list.people, id: \.address) { person in token(person) }
                    }
                }
                TextField(list.isEmpty ? "Name or email address" : "Add someone else", text: $to)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { commitTyped() }
                    .onChange(of: to) { _, value in
                        if value.contains(",") || value.contains(";") || value.contains("\n") {
                            commitTyped()
                            return
                        }
                        let q = value
                        Task.detached(priority: .userInitiated) {
                            let people = ShareContacts.find(q)
                            await MainActor.run { if to == q { found = people } }
                        }
                    }
                let everyoneLeft = invitees.filter { !list.contains($0.address) }
                if !everyoneLeft.isEmpty && invitees.count > 1 {
                    Button {
                        for p in invitees { list.add(p) }
                    } label: {
                        Label("Everyone from the invite (\(invitees.count))", systemImage: "person.2")
                            .font(Theme.Typo.ui(12, weight: .medium))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(Capsule().fill(Theme.ink.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.ink)
                }
                ForEach(matches, id: \.address) { r in
                    Button { list.add(r); to = "" } label: {
                        HStack(spacing: Theme.Space.small) {
                            Image(systemName: "person.crop.circle").foregroundStyle(Theme.ink3)
                                .accessibilityHidden(true)
                            Text(r.name ?? r.address).font(Theme.Typo.ui(12, weight: .medium)).foregroundStyle(Theme.ink)
                            if r.name != nil {
                                Text(r.address).font(Theme.Typo.ui(11)).foregroundStyle(Theme.ink3)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(spacing: 0) {
                SettingRow(title: "What they get") {
                    SettingMenu(value: content.label) {
                        Picker("", selection: $content) {
                            ForEach(ShareContentLevel.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden().pickerStyle(.inline)
                    }
                }
                SettingRow(title: "Every time", detail: everyDetail) {
                    SettingMenu(value: everyLabel(every)) {
                        Picker("", selection: $every) {
                            Text(everyLabel(.once)).tag(Every.once)
                            if record.calendarSeries != nil { Text(everyLabel(.series)).tag(Every.series) }
                            Text(everyLabel(.person)).tag(Every.person)
                        }
                        .labelsHidden().pickerStyle(.inline)
                    }
                }
                if every != .once {
                    SettingRow(title: "When a meeting ends", last: true) {
                        SettingMenu(value: mode.label) {
                            Picker("", selection: $mode) {
                                ForEach(ShareMode.allCases, id: \.self) { Text($0.label).tag($0) }
                            }
                            .labelsHidden().pickerStyle(.inline)
                        }
                    }
                }
            }

            Text(footnote)
                .font(Theme.Typo.prose(12))
                .foregroundStyle(phaseIsFailure ? Theme.bad : Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                PaneButton(title: "Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                PaneButton(title: shareTitle, prominent: true) { press() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(people.isEmpty || phase == .sending || !meetingSharingAvailable(conductor))
            }
        }
        .padding(Theme.Space.wide)
        .frame(width: 460)
        .background(Theme.raised)
        .task {
            prefill()
            // Nil stays nil: Share asks again, and unknown shows the warning.
            accountHasBAA = await Cloud.meetingShares?.accountHasBAA() ?? nil
        }
        .alert(SharePatientWarning.title, isPresented: $warning) {
            Button("Share") {
                var book = MeetingSharing.loadRules()
                book.patientWarningShown = true
                MeetingSharing.saveRules(book)
                go()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(SharePatientWarning.text)
        }
    }

    /// One person in the "To" field: their name, a cross to take them off,
    /// and, after a try that did not reach them, why.
    @ViewBuilder private func token(_ person: ShareRecipient) -> some View {
        let problem = notShared[person.address]
        HStack(spacing: 4) {
            if problem != nil {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.bad)
                    .accessibilityLabel("Not shared")
            }
            Text(person.display).font(Theme.Typo.ui(12, weight: .medium)).foregroundStyle(Theme.ink)
                .help(problem ?? person.address)
            // Their own level, when it is not the menu's.
            if let own = levels[person.address], own != content {
                Text(own.label).font(Theme.Typo.ui(11)).foregroundStyle(Theme.ink3)
            }
            Button { list.remove(person.address); notShared[person.address] = nil; levels[person.address] = nil } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.ink3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(person.display)")
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Capsule().fill(problem == nil ? Theme.ink.opacity(0.06) : Theme.bad.opacity(0.10)))
    }

    private var shareTitle: String {
        if phase == .sending { return "Sharing…" }
        return people.count > 1 ? "Share with \(people.count)" : "Share"
    }

    private func commitTyped() {
        let rest = list.add(typed: to)
        if rest == to.trimmingCharacters(in: .whitespaces), let first = matches.first {
            list.add(first)
            to = ""
        } else {
            to = rest
        }
    }

    private var phaseIsFailure: Bool { if case .failed = phase { return true }; return false }

    private var footnote: String {
        if !meetingSharingAvailable(conductor) { return MeetingSharing.needsAccount }
        switch phase {
        case .failed(let why): return why
        case .done(let line): return line
        default:
            return ShareConfirmation.before(people: people.count)
        }
    }

    private func everyLabel(_ e: Every) -> String {
        switch e {
        case .once: return "Just this meeting"
        case .series: return "Every \u{201C}\(record.eventTitle ?? MeetingListing.title(record))\u{201D}"
        case .person: return people.count > 1 ? "Every meeting with each of them" : "Every meeting with them"
        }
    }

    private var everyDetail: String {
        switch every {
        case .once: return ""
        case .series: return "Each time this calendar event comes round, after its notes are written."
        case .person: return "Any meeting whose invite has their address on it. One rule per person."
        }
    }

    /// From the strip's Edit, a share that was kept to ask about, or a
    /// meeting that already has rules: start with everyone they name.
    private func prefill() {
        guard list.isEmpty, to.isEmpty else { return }
        let people = MeetingSharing.prefill(parked: ParkedShares.load(folder),
                                            rules: MeetingSharing.loadRules().rules(for: record))
        for (person, level) in people {
            list.add(person)
            levels[person.address] = level
        }
        // The menu starts on the level they share at; when they differ, each
        // keeps their own and the menu is for whoever is added here.
        if let first = people.first?.1, people.allSatisfy({ $0.1 == first }) { content = first }
    }

    private func press() {
        let known = accountHasBAA
        Task {
            if await MeetingSharing.patientWarningDue(knownBAA: known) {
                warning = true
                return
            }
            go()
        }
    }

    private func go() {
        let people = self.people
        guard !people.isEmpty else { return }
        for p in people { list.add(p) }
        to = ""
        var ruleIDs: [String: String] = [:]
        let made = MeetingSharing.makeRules(for: people, every: every, record: record, content: content, mode: mode)
            .map { rule -> ShareRule in
                var rule = rule
                rule.content = self.levels[rule.recipient.address] ?? rule.content
                return rule
            }
        if !made.isEmpty {
            var book = MeetingSharing.loadRules()
            for rule in made {
                book.upsert(rule)
                ruleIDs[rule.recipient.address] = rule.id
            }
            MeetingSharing.saveRules(book)
            Log.write("share: \(made.count) rule(s) made from the share sheet (\(every), \(mode.rawValue))")
        }
        phase = .sending
        notShared = [:]
        let record = record, folder = folder, content = content, levels = levels
        Task {
            let outcome = await MeetingSharing.shareWithEach(record: record, folder: folder, people: people,
                                                             content: content, levels: levels, rules: ruleIDs)
            let shared = outcome.filter { $0.1 == nil }.map(\.0)
            let failed = outcome.compactMap { r, f in f.map { (r, $0) } }
            // Who went comes off the list; who did not stays, with why, for
            // another Share.
            for p in shared { list.remove(p.address) }
            for (p, f) in failed { notShared[p.address] = f.sentence }
            let line = ShareResults.line(shared: shared.map(\.display), failed: failed.count)
            if !shared.isEmpty { onShared() }
            madeRules = made.count
            // Stays on screen until Done: who got it, at which address, and
            // what they got. Nothing closes by itself.
            sent = shared.map { ($0, levels[$0.address] ?? content) }
            if failed.isEmpty {
                phase = .done(line)
            } else {
                phase = .failed(line + (line.hasSuffix(".") ? " " : ". ") + failed[0].1.sentence)
            }
        }
    }
}

// MARK: - "Shared with" on a meeting's page

struct MeetingSharedWith: View {
    let folder: URL
    /// Bumped by the page after a share, so the list reads the file again.
    let generation: Int
    @State private var receipts: [ShareReceipt] = []
    @State private var stopping: Set<String> = []
    @State private var problem: String?

    var body: some View {
        Group {
            if !receipts.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Space.snug) {
                    Text("Shared with")
                        .font(Theme.Typo.ui(13, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    ForEach(receipts) { r in
                        HStack(spacing: Theme.Space.small) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(r.recipient.display).font(Theme.Typo.ui(12, weight: .medium))
                                    .foregroundStyle(r.isLive() ? Theme.ink : Theme.ink3)
                                Text(detail(r)).font(Theme.Typo.ui(11)).foregroundStyle(Theme.ink3)
                            }
                            Spacer()
                            if r.isLive() {
                                PaneButton(title: stopping.contains(r.id) ? "Stopping…" : "Stop sharing") { stop(r) }
                                    .disabled(stopping.contains(r.id))
                                    .help("Takes the notes out of their Memoe. The email they got can't be taken back.")
                            }
                        }
                    }
                    if let problem {
                        Text(problem).font(Theme.Typo.ui(11)).foregroundStyle(Theme.bad)
                    }
                }
                .frame(maxWidth: Theme.measure, alignment: .leading)
            }
        }
        .task(id: "\(folder.path)#\(generation)") { receipts = ShareReceipts.load(folder).filter { !$0.isPending } }
    }

    private func detail(_ r: ShareReceipt) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        var parts = [r.recipient.name == nil ? nil : r.recipient.address, r.content.label,
                     "sent \(f.string(from: r.sentAt))"].compactMap { $0 }
        if let stopped = r.revokedAt { parts.append("stopped \(f.string(from: stopped))") }
        if r.rule != nil { parts.append("by a rule") }
        return parts.joined(separator: " · ")
    }

    private func stop(_ r: ShareReceipt) {
        stopping.insert(r.id)
        problem = nil
        Task {
            problem = await MeetingSharing.stop(r, folder: folder)
            stopping.remove(r.id)
            receipts = ShareReceipts.load(folder).filter { !$0.isPending }
        }
    }
}

// MARK: - Shares kept to ask about, on a meeting's page

/// Shares that were counting down when the notes panel went (✕, the next
/// meeting, Edit): never sent, kept here to ask again.
struct ParkedSharesNotice: View {
    let folder: URL
    let generation: Int
    let share: () -> Void
    @State private var parked: [PlannedShare] = []

    var body: some View {
        Group {
            if let line = ParkedShares.line(parked) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.small) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(line).font(Theme.Typo.ui(12, weight: .medium)).foregroundStyle(Theme.ink)
                        Text("Your sharing rules had these ready when the notes panel closed. Nothing was sent.")
                            .font(Theme.Typo.ui(11)).foregroundStyle(Theme.ink3)
                    }
                    Spacer()
                    PaneButton(title: "Share…", prominent: true, action: share)
                    PaneButton(title: "Don't share") {
                        ParkedShares.clear(in: folder)
                        Log.write("share: kept shares dismissed for \(folder.lastPathComponent)")
                        parked = []
                    }
                }
                .padding(Theme.Space.base)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.ink.opacity(0.04)))
                .frame(maxWidth: Theme.measure, alignment: .leading)
            }
        }
        .task(id: "\(folder.path)#\(generation)") { parked = ParkedShares.load(folder) }
    }
}

// MARK: - Settings › Meeting Capture › Sharing

struct MeetingSharingSettings: View {
    @ObservedObject var conductor: Conductor
    @State private var book = MeetingSharing.loadRules()
    @State private var editing: ShareRule?
    @State private var adding = false

    var body: some View {
        SettingGroup(title: "Sharing") {
            if book.rules.isEmpty {
                SettingRow(title: "Share meetings automatically",
                           detail: "A rule sends a meeting's notes to someone each time it matches: a calendar series, anyone from a company, a title. When a meeting ends you see who it is going to, with a minute to cancel.",
                           last: true) {
                    PaneButton(title: "Add a rule…") { adding = true }
                }
            } else {
                ForEach(book.rules) { rule in
                    SettingRow(title: rule.describe, detail: detail(rule)) {
                        Menu {
                            Button("Edit…") { editing = rule }
                            Button(rule.paused ? "Resume" : "Pause") {
                                var r = rule
                                r.paused.toggle()
                                save { $0.upsert(r) }
                            }
                            Divider()
                            Button("Delete", role: .destructive) { save { $0.remove(rule.id) } }
                        } label: {
                            Image(systemName: "ellipsis").foregroundStyle(Theme.ink2)
                                .frame(width: 26, height: 22).contentShape(Rectangle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Change this rule")
                    }
                }
                HStack {
                    Spacer()
                    PaneButton(title: "Add a rule…") { adding = true }
                }
                .padding(.top, Theme.Space.tight)
            }
            if meetingSharingAvailable(conductor) {
                ShareDeliveryRow()
            }
            if !meetingSharingAvailable(conductor) {
                Text(MeetingSharing.needsAccount)
                    .font(Theme.Typo.ui(11))
                    .foregroundStyle(Theme.warn)
                    .padding(.top, Theme.Space.tight)
            }
        }
        .sheet(item: $editing) { rule in
            ShareRuleEditor(rule: rule, isNew: false, close: { editing = nil }) { saved in
                save { $0.upsert(saved) }
                editing = nil
            }
        }
        .sheet(isPresented: $adding) {
            ShareRuleEditor(rule: ShareRule(recipient: ShareRecipient(address: ""),
                                            match: ShareMatch(kind: .attendee, value: "")),
                            isNew: true, close: { adding = false }) { saved in
                save { $0.upsert(saved) }
                adding = false
            }
        }
        .onAppear { book = MeetingSharing.loadRules() }
    }

    private func detail(_ rule: ShareRule) -> String {
        let when = rule.mode == .countdown
            ? "Sends a minute after the notes are written, unless you cancel."
            : "Asks you each time."
        return "\(rule.content.label). \(when)" + (rule.paused ? " Paused." : "")
    }

    private func save(_ change: (inout ShareRuleBook) -> Void) {
        var fresh = MeetingSharing.loadRules()
        change(&fresh)
        MeetingSharing.saveRules(fresh)
        book = fresh
    }
}

/// One rule, every part of it changeable.
struct ShareRuleEditor: View {
    @State var rule: ShareRule
    let isNew: Bool
    let close: () -> Void
    let save: (ShareRule) -> Void

    @State private var address = ""
    @State private var name = ""
    @State private var value = ""
    /// Nil until the account has answered, and when it could not: Save asks
    /// again, and unknown shows the warning.
    @State private var accountHasBAA: Bool?
    @State private var warning = false

    init(rule: ShareRule, isNew: Bool, close: @escaping () -> Void, save: @escaping (ShareRule) -> Void) {
        _rule = State(initialValue: rule)
        self.isNew = isNew
        self.close = close
        self.save = save
        _address = State(initialValue: rule.recipient.address)
        _name = State(initialValue: rule.recipient.name ?? "")
        _value = State(initialValue: rule.match.value)
    }

    /// A series is made from a meeting (its page's share sheet), because
    /// its id comes from the calendar; a new rule here picks one of the rest.
    private var kinds: [ShareMatch.Kind] {
        rule.match.kind == .series ? [.series] : [.attendee, .domain, .title]
    }

    private var built: ShareRule {
        var r = rule
        r.recipient = ShareRecipient(address: address, name: name)
        r.match = ShareMatch(kind: rule.match.kind, value: rule.match.kind == .series ? rule.match.value : value,
                             label: rule.match.label)
        return r
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.cosy) {
            Text(isNew ? "A new sharing rule" : "Sharing rule")
                .font(Theme.Typo.heading(20))
                .foregroundStyle(Theme.ink)
            VStack(alignment: .leading, spacing: Theme.Space.small) {
                TextField("Their email address", text: $address).textFieldStyle(.roundedBorder)
                TextField("Their name (optional)", text: $name).textFieldStyle(.roundedBorder)
            }
            VStack(spacing: 0) {
                SettingRow(title: "Which meetings") {
                    SettingMenu(value: kindLabel(rule.match.kind)) {
                        Picker("", selection: Binding(get: { rule.match.kind },
                                                      set: { rule.match = ShareMatch(kind: $0, value: value) })) {
                            ForEach(kinds, id: \.self) { Text(kindLabel($0)).tag($0) }
                        }
                        .labelsHidden().pickerStyle(.inline)
                    }
                }
                if rule.match.kind != .series {
                    TextField(placeholder, text: $value).textFieldStyle(.roundedBorder)
                        .padding(.bottom, Theme.Space.small)
                }
                SettingRow(title: "What they get") {
                    SettingMenu(value: rule.content.label) {
                        Picker("", selection: $rule.content) {
                            ForEach(ShareContentLevel.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden().pickerStyle(.inline)
                    }
                }
                SettingRow(title: "When a meeting ends") {
                    SettingMenu(value: rule.mode.label) {
                        Picker("", selection: $rule.mode) {
                            ForEach(ShareMode.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden().pickerStyle(.inline)
                    }
                }
                SettingRow(title: "Paused", last: true) {
                    VoicePane.lever($rule.paused)
                }
            }
            if !built.isUsable && !(address.isEmpty && value.isEmpty) {
                Text(built.recipient.isValid ? "Say which meetings this is for." : "That is not an email address.")
                    .font(Theme.Typo.ui(11)).foregroundStyle(Theme.bad)
            }
            HStack {
                Spacer()
                PaneButton(title: "Cancel", action: close).keyboardShortcut(.cancelAction)
                PaneButton(title: "Save", prominent: true) { press() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!built.isUsable)
            }
        }
        .padding(Theme.Space.wide)
        .frame(width: 460)
        .background(Theme.raised)
        .task { accountHasBAA = await Cloud.meetingShares?.accountHasBAA() ?? nil }
        .alert(SharePatientWarning.title, isPresented: $warning) {
            Button("Save the rule") {
                var book = MeetingSharing.loadRules()
                book.patientWarningShown = true
                MeetingSharing.saveRules(book)
                save(built)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(SharePatientWarning.text)
        }
    }

    private func press() {
        guard isNew else { save(built); return }
        let known = accountHasBAA
        Task {
            if await MeetingSharing.patientWarningDue(knownBAA: known) {
                warning = true
                return
            }
            save(built)
        }
    }

    private var placeholder: String {
        switch rule.match.kind {
        case .attendee: return "An address on the invite, like dan@acme.com"
        case .domain: return "A company's domain, like acme.com"
        case .title: return "Words in the meeting's title"
        case .series, .meeting: return ""
        }
    }

    private func kindLabel(_ kind: ShareMatch.Kind) -> String {
        switch kind {
        case .series: return rule.match.label.map { "Every \u{201C}\($0)\u{201D}" } ?? "This calendar series"
        case .attendee: return "Meetings with someone"
        case .domain: return "Meetings with a company"
        case .title: return "Meetings with a title"
        case .meeting: return "One meeting"
        }
    }
}

// MARK: - Meetings › Shared with me (slice 2)

/// Meetings other Memoe users shared with this account. Read from the edge
/// each time the page opens and opened here with this Mac's device key;
/// nothing decrypted is kept on disk, so a share that was stopped or ran out
/// is simply gone the next time.
struct SharedWithMeSection: View {
    @ObservedObject var conductor: Conductor
    @State private var shares: [ReceivedShare] = []
    @State private var open: ReceivedShare?
    @State private var problem: String?
    @State private var working: Set<String> = []

    var body: some View {
        Group {
            if !shares.isEmpty || problem != nil {
                VStack(alignment: .leading, spacing: Theme.Space.small) {
                    Text("Shared with me")
                        .font(Theme.Typo.ui(13, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    ForEach(shares) { share in row(share) }
                    if let problem {
                        Text(problem).font(Theme.Typo.ui(11)).foregroundStyle(Theme.bad)
                    }
                }
                .padding(.bottom, Theme.Space.base)
            }
        }
        .task(id: conductor.cloudSnapshot?.enrolled) { await reload() }
        .sheet(item: $open) { share in
            SharedMeetingView(share: share, document: MeetingSharing.document(of: share)) { open = nil }
        }
    }

    @ViewBuilder private func row(_ share: ReceivedShare) -> some View {
        let from = share.senderName.isEmpty ? (share.senderEmail.isEmpty ? "Someone using Memoe" : share.senderEmail)
                                             : share.senderName
        let account = share.senderEmail.isEmpty || share.senderEmail == from ? "" : " (\(share.senderEmail))"
        if share.isRequest {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.small) {
                VStack(alignment: .leading, spacing: 1) {
                    // Verbatim: a sender's name and address are theirs to
                    // type, and never read as formatting.
                    Text(verbatim: "\(from)\(account) wants to share meeting notes with you")
                        .font(Theme.Typo.ui(12, weight: .medium)).foregroundStyle(Theme.ink)
                    Text(verbatim: share.senderEmail.isEmpty
                         ? "Accept, and what they share comes straight here from now on."
                         : "Their Memoe account is signed in as \(share.senderEmail). Accept, and what they share comes straight here from now on.")
                        .font(Theme.Typo.ui(11)).foregroundStyle(Theme.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                PaneButton(title: "Accept", prominent: true) { answer(share, .accept) }
                PaneButton(title: "Decline") { answer(share, .decline) }
                PaneButton(title: "Block", danger: true) { answer(share, .block) }
            }
            .disabled(working.contains(share.id))
        } else {
            Button { open = share } label: {
                HStack(spacing: Theme.Space.small) {
                    Image(systemName: "person.2").foregroundStyle(Theme.ink3).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(MeetingSharing.document(of: share)?.title ?? "Meeting notes")
                            .font(Theme.Typo.ui(12, weight: .medium)).foregroundStyle(Theme.ink)
                        Text("from \(from)\(account)" + (share.receivedAt.map { " · " + MeetingListing.dateLabel($0) } ?? ""))
                            .font(Theme.Typo.ui(11)).foregroundStyle(Theme.ink3)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func reload() async {
        guard let courier = Cloud.meetingShares, conductor.cloudSnapshot?.enrolled == true else {
            shares = []
            return
        }
        do {
            shares = try await courier.inbox()
            problem = nil
        } catch {
            problem = nil   // quiet: the page works without it, and the next visit tries again
            Log.write("share: the shared-with-me list could not be read — \(error)")
        }
    }

    private func answer(_ share: ReceivedShare, _ what: ShareAnswer) {
        guard let courier = Cloud.meetingShares else { return }
        working.insert(share.id)
        Task {
            do {
                try await courier.answer(share.id, what)
                Log.write("share: \(what.rawValue) a share made to this account")
            } catch {
                problem = "Memoe's server could not be reached. Try again in a moment."
            }
            working.remove(share.id)
            await reload()
        }
    }
}

/// A shared meeting, read on this Mac.
struct SharedMeetingView: View {
    let share: ReceivedShare
    let document: ShareDocument?
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.cosy) {
            if let document {
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.base) {
                        Text(document.title).font(Theme.Typo.heading(20)).foregroundStyle(Theme.ink)
                        Text([document.when, document.from.isEmpty ? "" : "Shared by \(document.from)"]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(Theme.Typo.ui(12)).foregroundStyle(Theme.ink3)
                        ForEach(Array(document.sections.enumerated()), id: \.offset) { _, section in
                            VStack(alignment: .leading, spacing: Theme.Space.tight) {
                                Text(section.heading).font(Theme.Typo.ui(13, weight: .semibold))
                                    .foregroundStyle(Theme.ink)
                                ForEach(Array(section.lines.enumerated()), id: \.offset) { _, line in
                                    Text((section.list ? "• " : "") + line)
                                        .font(Theme.Typo.prose(13)).foregroundStyle(Theme.ink2)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("These notes do not open on this Mac.")
                    .font(Theme.Typo.prose(13)).foregroundStyle(Theme.ink2)
            }
            HStack {
                Spacer()
                PaneButton(title: "Done", prominent: true, action: close).keyboardShortcut(.defaultAction)
            }
        }
        .padding(Theme.Space.wide)
        .frame(width: 540, height: 560)
        .background(Theme.raised)
    }
}

/// Settings › Meeting Capture › Sharing: where shares sent to this
/// account's address open.
struct ShareDeliveryRow: View {
    @State private var choice: ShareDeliveryChoice?

    var body: some View {
        SettingRow(title: "Shares sent to my address",
                   detail: "When someone using Memoe shares meeting notes with you. Open in Memoe puts them under Meetings › Shared with me; people you have accepted no longer email you too. Email only keeps them out of Memoe.") {
            SettingMenu(value: (choice ?? .memoe).label) {
                Picker("", selection: Binding(get: { choice ?? .memoe }, set: { set($0) })) {
                    ForEach(ShareDeliveryChoice.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden().pickerStyle(.inline)
            }
        }
        .task { choice = try? await Cloud.meetingShares?.delivery(set: nil) }
    }

    private func set(_ value: ShareDeliveryChoice) {
        let before = choice
        choice = value
        Task {
            do { choice = try await Cloud.meetingShares?.delivery(set: value) } catch { choice = before }
        }
    }
}
