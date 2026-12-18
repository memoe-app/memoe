import AppKit
import MoeDesign
import MoeMeeting
import SwiftUI
import UniformTypeIdentifiers

/// Settings › Meetings.
///
/// Simple by default: what is happening now, then the meetings you have
/// had — a name, how long, one line about it. Click one and you get the
/// summary, the action items as things you can tick, and the transcript
/// folded away. No paths, no file names, no switches you have to
/// understand: those live under Advanced, for the people who want them.
struct MeetingsPane: View {
    @ObservedObject var conductor: Conductor
    @State private var past: [MeetingRecord] = []
    /// The folder of the meeting whose detail is open, if any. Held as the
    /// folder rather than the record so a reload keeps the right one open.
    @State private var openFolder: String?
    /// The offer to read the invite, when the calendar is not readable yet.
    /// Held in state so pressing the button can refresh it.
    @State private var calendarOffer: String?
    @State private var calendarRefused = false
    /// What is typed into "Search your meetings", and the meetings whose
    /// transcript — not their notes — is where it was found.
    @State private var query = ""
    @State private var saidIn: Set<String> = []
    /// A snapshot's pose: one meeting open, with "Write the notes" as it
    /// stands in that state. Nothing is read from disk for it.
    struct Posed {
        var record: MeetingRecord
        var notes: MeetingNotesWriter.State
    }
    var posed: Posed?

    var body: some View {
        Group {
            if let posed {
                MeetingDetail(conductor: conductor, record: posed.record, onBack: {}, onChanged: {},
                              posedNotes: posed.notes)
            } else if let folder = openFolder, let record = past.first(where: { $0.folder == folder }) {
                MeetingDetail(conductor: conductor, record: record,
                              onBack: { openFolder = nil },
                              onChanged: { reload() })
            } else {
                list
            }
        }
        // The pane draws its own header now.
        .onAppear(perform: reload)
        .onChange(of: conductor.meeting) { _, _ in reload() }
        // The notes panel's Edit opens that meeting; its page opens the sheet.
        .onAppear { openAskedMeeting() }
        .onChange(of: conductor.meetingShareEditFolder) { _, _ in openAskedMeeting() }
    }

    private func openAskedMeeting() {
        guard posed == nil, let asked = conductor.meetingShareEditFolder else { return }
        reload()
        let path = URL(fileURLWithPath: asked).standardizedFileURL.path
        if let hit = past.first(where: { URL(fileURLWithPath: $0.folder).standardizedFileURL.path == path }) {
            openFolder = hit.folder
        }
    }

    // MARK: - The list

    private var list: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "Meetings") {
                if conductor.meeting.isRecording {
                    PaneButton(title: "Note this") { conductor.addMeetingBookmark() }
                        .help("Bookmark this moment (⌃⌥Space, or a tap of the hold key, does the same)")
                    PaneButton(title: conductor.meetingPaused ? "Back on the record" : "Off the record") {
                        conductor.toggleMeetingPause()
                    }
                    .help("Pause: nothing said while paused is recorded or transcribed")
                } else {
                    addRecordingButton
                }
                startButton
            }

            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.roomy) {
                    nowStrip
                    if let importProblem {
                        Text(importProblem)
                            .font(Theme.Typo.ui(12))
                            .foregroundStyle(Theme.warn)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    SharedWithMeSection(conductor: conductor)
                    meetingList
                    MeetingAdvanced(conductor: conductor)
                }
                .padding(.horizontal, Theme.Space.wide)
                .padding(.vertical, Theme.Space.roomy)
            }
        }
        .background(Theme.raised)
    }

    /// The one filled button in the pane. Stop is red — it is the only
    /// control here whose effect a person needs to find in a hurry.
    /// "Add a recording…": notes for audio Memoe did not record.
    @State private var importProblem: String?
    private var addRecordingButton: some View {
        Button {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = MeetingImport.extensions.compactMap { UTType(filenameExtension: $0) }
            panel.allowsMultipleSelection = false
            panel.message = "Choose a recording. Moe writes its transcript and notes; the file itself is left as it is."
            guard panel.runModal() == .OK, let url = panel.url else { return }
            importProblem = nil
            conductor.importRecording(url) { problem in
                importProblem = problem
                reload()
            }
        } label: {
            Text(conductor.meetingImporting.map { "Reading \($0)…" } ?? "Add a recording…")
                .font(Theme.Typo.ui(12, weight: .semibold))
                .foregroundStyle(Theme.ink2)
                .lineLimit(1)
                .padding(.horizontal, Theme.Space.cosy)
                .padding(.vertical, 5)
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.pill, style: .continuous)
                        .strokeBorder(Theme.rule, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(conductor.meetingImporting != nil || conductor.meeting.isBusy || conductor.meeting.isRecording)
        .help("Turn an audio or video file into a meeting with a transcript and notes")
    }

    private var startButton: some View {
        Button { conductor.requestMeeting(from: .page) } label: {
            Text(conductor.meeting.isRecording ? "Stop" : "Start meeting")
                .font(Theme.Typo.ui(12, weight: .semibold))
                .foregroundStyle(Theme.onAccent)
                .padding(.horizontal, Theme.Space.cosy)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.pill, style: .continuous)
                        .fill(conductor.meeting.isRecording ? Theme.bad : Theme.accent)
                )
        }
        .buttonStyle(.plain)
        .disabled(conductor.meeting.isBusy)
        .opacity(conductor.meeting.isBusy ? 0.5 : 1)
    }

    /// Your own notes, while it records: a few words on what matters, and
    /// the notes are built around them (`MyNotes`).
    private var myNotesBox: some View {
        VStack(alignment: .leading, spacing: Theme.Space.tight) {
            Text("Your notes")
                .font(Theme.Typo.ui(12, weight: .semibold))
                .foregroundStyle(Theme.ink2)
            ZStack(alignment: .topLeading) {
                if conductor.meetingMyNotes.isEmpty {
                    Text("Jot what matters to you — a few words is enough. The notes are written around them, filled in from what was said.")
                        .font(Theme.Typo.prose(13))
                        .foregroundStyle(Theme.ink3)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $conductor.meetingMyNotes)
                    .font(Theme.Typo.prose(13))
                    .foregroundStyle(Theme.ink)
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel("Your notes for this meeting")
            }
            .frame(minHeight: 110, maxHeight: 220)
            .padding(Theme.Space.small)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                    .fill(Theme.sunk)
            )
        }
        .frame(maxWidth: Theme.measure, alignment: .leading)
    }

    private var nowStrip: some View {
        VStack(alignment: .leading, spacing: Theme.Space.small) {
            HStack(spacing: Theme.Space.small) {
                Circle()
                    .fill(conductor.meeting.isRecording && !conductor.meetingPaused
                          ? Theme.bad : Theme.ink3.opacity(0.5))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(nowText)
                    .font(Theme.Typo.ui(13, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                if !conductor.meetingHealth.isEmpty {
                    Text(conductor.meetingHealth)
                        .font(Theme.Typo.ui(11))
                        .foregroundStyle(Theme.warn)
                }
                Spacer()
            }

            if !conductor.meetingStatus.isEmpty {
                Text(conductor.meetingStatus)
                    .font(Theme.Typo.ui(11))
                    .foregroundStyle(Theme.ink3)
            }

            if conductor.meeting.isRecording { myNotesBox }

            Text("""
            Moe records your microphone and the call's audio, writes the transcript \
            and the notes, and answers you in text while it listens — hold \(conductor.config.talkKey.inSentence) and \
            whisper, or click the notch and type. Everyone in the meeting should \
            know: it is \(MeetingOwner.assistantLabel(userName: MeetingSession.ownerName())) \
            in the room, and the announcement is one click away when you start.
            """)
            .font(Theme.Typo.prose(13))
            .foregroundStyle(Theme.ink2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: Theme.measure, alignment: .leading)

            // Names in the notes come from the invite. Offered, never
            // insisted on: a meeting records and reads exactly the same
            // without it, so this is an improvement to accept and not a
            // problem to fix.
            if let calendarOffer {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.small) {
                    Text(calendarOffer)
                        .font(Theme.Typo.ui(11))
                        .foregroundStyle(Theme.ink3)
                    Spacer(minLength: Theme.Space.small)
                    PaneButton(title: calendarRefused ? "Open Settings" : "Use my calendar") {
                        Task {
                            _ = await MeetingInvite.requestAccess()
                            refreshCalendarOffer()
                        }
                    }
                }
                .padding(.top, Theme.Space.tight)
            }

            HStack(spacing: Theme.Space.tight) {
                Text("Screenshots, screen recording and call detection are configured in")
                    .font(Theme.Typo.ui(11))
                    .foregroundStyle(Theme.ink3)
                Button("Settings \u{203A} Meeting Capture") {
                    SettingsWindow.show(conductor: conductor, at: .meetingCapture)
                }
                .buttonStyle(.link)
                .font(Theme.Typo.ui(11))
            }
            .padding(.top, Theme.Space.tight)

            Toggle("Ask before starting", isOn: Binding(
                get: { conductor.config.meetingAskBeforeStart },
                set: { conductor.setMeetingAskBeforeStart($0) }))
                .toggleStyle(.switch)
                .font(Theme.Typo.ui(12))
                .padding(.top, Theme.Space.tight)
            Text(MeetingStart.askDetail)
                .font(Theme.Typo.ui(11))
                .foregroundStyle(Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Theme.Space.cosy)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(Theme.rule, lineWidth: Theme.Stroke.edge)
        )
    }

    @ViewBuilder
    private var meetingList: some View {
        VStack(alignment: .leading, spacing: Theme.Space.small) {
            HStack(alignment: .firstTextBaseline) {
                Text("Your meetings")
                    .font(Theme.Typo.label(9))
                    .tracking(Theme.tracking)
                    .foregroundStyle(Theme.ink3)
                Spacer()
                // Across meetings: the ones listed — all, or a search's.
                if shown.filter({ $0.summaryFile != nil }).count >= 2 {
                    Button { conductor.askAboutMeetings(shown, query: query) } label: {
                        Label(query.isEmpty ? "Ask Moe about your meetings" : "Ask Moe about these",
                              systemImage: "bubble.left")
                            .font(Theme.Typo.ui(12, weight: .medium))
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .help("Opens a conversation with the notes of the meetings listed here attached")
                }
            }

            if past.isEmpty {
                Text("None yet. Start one above, and the notes land here when it ends.")
                    .font(Theme.Typo.prose(14))
                    .foregroundStyle(Theme.ink2)
            }

            // Worth a field once there is more than a screenful to look
            // through; before that the list is its own search.
            if past.count >= 5 {
                HStack(spacing: Theme.Space.small) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.ink3)
                        .accessibilityHidden(true)
                    TextField("Search your meetings: a name, a word, something that was said", text: $query)
                        .textFieldStyle(.plain)
                        .font(Theme.Typo.ui(13))
                        .foregroundStyle(Theme.ink)
                        .accessibilityLabel("Search your meetings")
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.ink3)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear the search")
                    }
                }
                .padding(.horizontal, Theme.Space.base)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                        .fill(Theme.sunk)
                )
                .task(id: query) { await searchTranscripts() }

                if !query.isEmpty, shown.isEmpty {
                    Text("Nothing in your meetings matches \u{201C}\(query)\u{201D}.")
                        .font(Theme.Typo.prose(14))
                        .foregroundStyle(Theme.ink2)
                        .padding(.top, Theme.Space.tight)
                }
            }

            ForEach(shown, id: \.folder) { record in
                Button { openFolder = record.folder } label: {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.base) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(MeetingListing.title(record))
                                .font(Theme.Typo.ui(13, weight: .medium))
                                .foregroundStyle(Theme.ink)
                            // The day first: a person looking for last
                            // Tuesday's call finds it by when it was, and
                            // the row said everything about a meeting
                            // except that.
                            Text(MeetingListing.dateLabel(record.startedAt) + " · "
                                 + (saidInTranscriptOnly(record) ? "Said in this meeting." : MeetingListing.blurb(record)))
                                .font(Theme.Typo.ui(11))
                                .foregroundStyle(Theme.ink3)
                                .lineLimit(1).truncationMode(.tail)
                        }
                        Spacer(minLength: Theme.Space.small)
                        Text(Timeline.clock(record.durationSeconds))
                            .font(Theme.Typo.data(10))
                            .foregroundStyle(Theme.ink3)
                            .accessibilityLabel(MeetingsPane.spokenLength(record.durationSeconds))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.ink3)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, Theme.Space.base)
                    .contentShape(Rectangle())
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Theme.rule).frame(height: 1)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens this meeting's notes")
            }
        }
    }

    /// The meetings the search leaves: found in the notes, or in what was
    /// said.
    private var shown: [MeetingRecord] {
        guard !MeetingListing.terms(query).isEmpty else { return past }
        return past.filter { MeetingListing.matches($0, query: query) || saidIn.contains($0.folder) }
    }

    /// Found only in the transcript: the row says so, because nothing in
    /// its title or its one line would explain why it is there.
    private func saidInTranscriptOnly(_ record: MeetingRecord) -> Bool {
        !MeetingListing.terms(query).isEmpty && saidIn.contains(record.folder)
            && !MeetingListing.matches(record, query: query)
    }

    /// The transcripts, read off the main thread a moment after the typing
    /// stops. `task(id:)` cancels the one before when the query changes.
    private func searchTranscripts() async {
        let query = query
        guard MeetingListing.terms(query).contains(where: { $0.count >= 3 }) else { saidIn = []; return }
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        let records = past
        let found = await Task.detached(priority: .userInitiated) {
            Set(records.filter { MeetingListing.transcriptMatches($0, query: query) }.map(\.folder))
        }.value
        guard !Task.isCancelled else { return }
        saidIn = found
    }

    /// "42:07" on screen; "42 minutes" aloud.
    static func spokenLength(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return "Under a minute" }
        if minutes < 60 { return minutes == 1 ? "1 minute" : "\(minutes) minutes" }
        let hours = minutes / 60, rest = minutes % 60
        let h = hours == 1 ? "1 hour" : "\(hours) hours"
        return rest == 0 ? h : "\(h) \(rest) minute\(rest == 1 ? "" : "s")"
    }

    private var nowText: String {
        switch conductor.meeting {
        case .off: return "Not recording"
        case .starting: return "Starting…"
        case .recording: return conductor.meetingPaused ? "Off the record · \(conductor.meetingClock)" : "Recording · \(conductor.meetingClock)"
        case .stopping: return "Writing your notes…"
        case .done: return "Notes ready"
        }
    }

    private func reload() {
        // `MeetingListing.load` keys each record on the folder it was read
        // from and keeps a meeting whose `meeting.json` is missing or
        // corrupt in the list, saying so. Reading the records straight out
        // of the JSON dropped those folders silently: a directory full of
        // recordings under a heading that said "None yet."
        past = MeetingListing.load(directory: Paths.meetings)
        if let open = openFolder, !past.contains(where: { $0.folder == open }) { openFolder = nil }
        refreshCalendarOffer()
    }

    private func refreshCalendarOffer() {
        calendarOffer = MeetingInvite.offer
        calendarRefused = MeetingInvite.access == .denied
    }
}

// MARK: - One meeting

/// The summary, the action items, the transcript folded away, Delete.
private struct MeetingDetail: View {
    @ObservedObject var conductor: Conductor
    let record: MeetingRecord
    let onBack: () -> Void
    let onChanged: () -> Void

    @State private var transcript = ""
    @State private var transcriptOpen = false
    /// The readable copy is shown unless this is on (`CleanBook`).
    @State private var showOriginal = false
    @State private var hasReadable = false
    /// The long parts start folded: the page opens on what was agreed.
    @State private var discussionOpen = false
    @State private var othersOpen = false
    @State private var moreOfYoursOpen = false
    @State private var myNotesOpen = false
    @State private var peopleOpen = false
    @State private var confirmingDelete = false
    @State private var sharing = false
    /// Bumped after a share so "Shared with" reads its file again.
    @State private var shareGeneration = 0
    /// Items whose Reminder is being created. `record` is a value read off
    /// disk, so it still says `reminded == false` until the reload lands —
    /// without this a second click on the same box makes a second Reminder.
    @State private var ticking: Set<Int> = []
    /// The voice whose name is being typed by hand, and what has been typed.
    @State private var typingFor: Int?
    /// The voice whose "Remember their voice…" consent line is open.
    @State private var consentingFor: Int?
    @State private var typed = ""
    /// Voices whose rename is still being written to disk.
    @State private var renaming: Set<Int> = []
    /// "Write the notes": whether this meeting is one it is offered on (no
    /// notes, and a transcript to write them from), and how it is going.
    @State private var notesOffered: Bool
    @State private var notesWriting: MeetingNotesWriter.State
    private let isPosed: Bool
    /// "Write the notes again", behind a confirmation: it replaces them.
    @State private var confirmingRewrite = false
    /// What to pay attention to this time, typed in that question.
    @State private var rewriteFocus = ""
    /// Which of the copy buttons has just been pressed, so it can say so.
    @State private var copied: String?

    /// `posedNotes` is for a snapshot, which runs no task and waits for
    /// nothing: the button as it stands in that state.
    init(conductor: Conductor, record: MeetingRecord, onBack: @escaping () -> Void,
         onChanged: @escaping () -> Void, posedNotes: MeetingNotesWriter.State? = nil) {
        self.conductor = conductor
        self.record = record
        self.onBack = onBack
        self.onChanged = onChanged
        isPosed = posedNotes != nil
        // A posed meeting that has notes is the page as it reads; one
        // without is the "Write the notes" box.
        _notesOffered = State(initialValue: posedNotes != nil && !MeetingNotesRewrite.hasNotes(record))
        _notesWriting = State(initialValue: posedNotes ?? .idle)
    }

    private var folder: URL { URL(fileURLWithPath: record.folder, isDirectory: true) }

    private func openShareIfAsked() {
        guard !isPosed, let asked = conductor.meetingShareEditFolder,
              URL(fileURLWithPath: asked).standardizedFileURL.path == folder.standardizedFileURL.path else { return }
        conductor.meetingShareEditFolder = nil
        sharing = true
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.roomy) {
                    title
                    if !isPosed {
                        ParkedSharesNotice(folder: folder,
                                           generation: shareGeneration * 1000 + conductor.meetingSharesParked,
                                           share: { sharing = true })
                        MeetingSharedWith(folder: folder, generation: shareGeneration)
                    }
                    audioNotes
                    summary
                    writeNotes
                    screens
                    actionItems
                    decisions
                    openQuestions
                    VStack(alignment: .leading, spacing: 0) {
                        myNotesFold
                        discussion
                        speakerNames
                        transcriptSection
                    }
                    .frame(maxWidth: Theme.measure, alignment: .leading)
                }
                .padding(.horizontal, Theme.Space.wide)
                .padding(.vertical, Theme.Space.roomy)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Theme.raised)
        .onAppear { if record.ownerVoiceUnknown { peopleOpen = true } }
        .task(id: record.folder + (record.summarised ? "+" : "-")) {
            guard !isPosed, notesWriting == .idle else { return }
            let record = record
            notesOffered = await Task.detached { MeetingNotesWriter.isOffered(for: record) }.value
        }
        .sheet(isPresented: $sharing) {
            MeetingShareSheet(conductor: conductor, record: record,
                              close: { sharing = false; shareGeneration += 1 },
                              onShared: { shareGeneration += 1 })
        }
        // The notes panel's Edit: this meeting's share sheet, once.
        .onAppear { openShareIfAsked() }
        .onChange(of: conductor.meetingShareEditFolder) { _, _ in openShareIfAsked() }
        .confirmationDialog("Delete this meeting?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) {
                conductor.deleteMeeting(folder: folder)
                onBack()
                onChanged()
            }
            Button("Keep it", role: .cancel) {}
        } message: {
            Text("The recording, the transcript and the notes all go. This cannot be undone.")
        }
        .alert("Write these notes again?", isPresented: $confirmingRewrite) {
            TextField("Anything to focus on? (optional)", text: $rewriteFocus)
            Button("Write them again") { startWritingNotes() }
            Button("Keep these", role: .cancel) { rewriteFocus = "" }
        } message: {
            Text("Your AI reads the transcript again and replaces these notes. Say what you want more of — a subject, a person, the numbers — or leave it empty. The transcript stays as it is, and action items you have ticked stay in Reminders.")
        }
    }

    // MARK: Taking the notes somewhere

    /// Copy, show, write again, delete: one ⋯ menu in the header.
    ///
    /// They were a row of four outlined buttons under the title and a red
    /// outlined Delete above it — five controls of equal weight in front of
    /// the first word of the notes, none of them what the page is for.
    private var moreMenu: some View {
        Menu {
            if record.notes != nil {
                Button("Copy notes") { copy(notesMarkdown(), as: "notes") }
            }
            Button("Copy transcript") {
                let url = folder.appendingPathComponent(TranscriptFile.safeName(record.transcriptFile))
                copy((try? String(contentsOf: url, encoding: .utf8)) ?? "", as: "transcript")
            }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            if MeetingNotesRewrite.hasNotes(record), notesWriting != .writing {
                Divider()
                Button("Write the notes again…") { confirmingRewrite = true }
            }
            Divider()
            Button("Delete this meeting…", role: .destructive) { confirmingDelete = true }
        } label: {
            Image(systemName: copied == nil ? "ellipsis" : "checkmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.ink2)
                .frame(width: 30, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Copy, show in Finder, write the notes again, delete")
        .accessibilityLabel("More for this meeting")
    }

    /// The notes file as it stands — a person may have edited it — and the
    /// record's own notes when the file is not there.
    private func notesMarkdown() -> String {
        if let file = record.summaryFile,
           let text = try? String(contentsOf: folder.appendingPathComponent(TranscriptFile.safeName(file)), encoding: .utf8),
           !text.isEmpty {
            return text
        }
        return record.notes?.markdown(date: record.startedAt, duration: record.durationSeconds,
                                      bookmarks: record.bookmarks, captures: record.captures) ?? ""
    }

    private func copy(_ text: String, as what: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = what
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            if copied == what { copied = nil }
        }
    }

    /// Back belongs at the top left, where every other Mac app puts it — it
    /// was at the bottom of a form, under the transcript, which is the last
    /// place someone looks for the way out.
    private var header: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.base) {
                Button(action: onBack) {
                    HStack(spacing: Theme.Space.tight) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .semibold))
                            .accessibilityHidden(true)
                        Text("All meetings")
                            .font(Theme.Typo.ui(12, weight: .semibold))
                    }
                    .foregroundStyle(Theme.ink2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to all meetings")

                Spacer()

                if record.notes != nil {
                    PaneButton(title: "Share…", symbol: "person.badge.plus") { sharing = true }
                        .help("Send these notes to someone, once or every time")
                }
                PaneButton(title: "Ask Moe about this", symbol: "bubble.left", prominent: true) {
                    conductor.askAboutMeeting(record)
                }
                .help("A new conversation with this meeting's notes and transcript attached")
                moreMenu
            }
            .padding(.horizontal, Theme.Space.wide)
            .padding(.vertical, Theme.Space.base)
            Rectangle().fill(Theme.rule).frame(height: 1)
        }
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: Theme.Space.tight) {
            Text(MeetingListing.title(record))
                .font(Theme.Typo.display(26))
                .foregroundStyle(Theme.ink)
                .textSelection(.enabled)
            Text(metaLine)
                .font(Theme.Typo.ui(12))
                .foregroundStyle(Theme.ink3)
                .textSelection(.enabled)
        }
    }

    /// "Dec 2, 2:00 PM · 47 min · with Eli, Justin and 2 others"
    private var metaLine: String {
        var parts = [MeetingListing.dateLabel(record.startedAt), MeetingsPane.spokenLength(record.durationSeconds)]
        let people = MeetingPage.people(record)
        if !people.isEmpty { parts.append(people) }
        return parts.joined(separator: " · ")
    }

    /// A section's name. Larger and darker than the 9-point tracked label
    /// it replaces: with the long parts folded there are few of them, and
    /// they are how the page is scanned.
    private func heading(_ text: String) -> some View {
        Text(text)
            .font(Theme.Typo.ui(13, weight: .semibold))
            .foregroundStyle(Theme.ink)
            .accessibilityAddTraits(.isHeader)
    }

    /// A folded part of the page: a rule, its name, how much is in it, and
    /// a chevron. One shape for Discussion, People and Transcript.
    private func fold<Content: View>(_ name: String, detail: String, open: Binding<Bool>,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(Theme.rule).frame(height: 1)
            Button {
                withAnimation(.easeOut(duration: 0.15)) { open.wrappedValue.toggle() }
            } label: {
                HStack(spacing: Theme.Space.small) {
                    Text(name)
                        .font(Theme.Typo.ui(13, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    Text(detail)
                        .font(Theme.Typo.ui(12))
                        .foregroundStyle(Theme.ink3)
                        .lineLimit(1)
                    Spacer(minLength: Theme.Space.small)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.ink3)
                        .rotationEffect(.degrees(open.wrappedValue ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.vertical, Theme.Space.base)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(name), \(detail)")
            .accessibilityValue(open.wrappedValue ? "Open" : "Closed")
            if open.wrappedValue {
                content().padding(.bottom, Theme.Space.roomy)
            }
        }
    }

    /// One line of a list: a small dot and the sentence.
    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.small) {
            Circle().fill(Theme.ink3).frame(width: 3.5, height: 3.5)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 4 }
                .accessibilityHidden(true)
            Text(text)
                .font(Theme.Typo.prose(14))
                .foregroundStyle(Theme.ink2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The one place a person can find out that this meeting's audio is still
    /// on disk although the setting said delete it — and the other way round.
    /// `recordingsKeptReason` used to be written into meeting.json and read by
    /// nothing: the only telling was a sentence on the island's status line,
    /// gone the moment the panel was dismissed. Recordings of other people
    /// outliving the setting that promised to delete them has to be
    /// discoverable later, not only in passing.
    @ViewBuilder private var audioNotes: some View {
        if let why = record.recordingsKeptReason {
            noteRow(why, symbol: "waveform.circle", tint: Theme.warn)
        }
        if let why = record.recordingsDeletedNote {
            noteRow(why, symbol: "waveform.slash", tint: Theme.ink3)
        }
    }

    private func noteRow(_ text: String, symbol: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.small) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(tint)
                .padding(.top, 2)
                .accessibilityHidden(true)
            Text(text)
                .font(Theme.Typo.ui(12))
                .foregroundStyle(tint)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Theme.Space.base)
        .frame(maxWidth: Theme.measure, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                .fill(Theme.sunk)
        )
    }

    @ViewBuilder private var summary: some View {
        if let notes = record.notes, !notes.summary.isEmpty {
            Text(notes.summary)
                .font(Theme.Typo.prose(15))
                .foregroundStyle(Theme.ink2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: Theme.measure, alignment: .leading)
        } else {
            Text(MeetingListing.blurb(record))
                .font(Theme.Typo.prose(15))
                .foregroundStyle(Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: Theme.measure, alignment: .leading)
        }
    }

    /// A meeting with no notes and a transcript: write them now. The notes
    /// failed, or the meeting was stopped early, and that used to be final.
    @ViewBuilder private var writeNotes: some View {
        if notesOffered || notesWriting != .idle {
            VStack(alignment: .leading, spacing: Theme.Space.small) {
                HStack(alignment: .top, spacing: Theme.Space.small) {
                    if notesWriting == .writing {
                        ProgressView().controlSize(.small)
                            .accessibilityHidden(true)
                    } else if case .failed = notesWriting {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.warn)
                            .padding(.top, 2)
                            .accessibilityHidden(true)
                    }
                    Text(MeetingNotesWriter.line(notesWriting))
                        .font(Theme.Typo.ui(12))
                        .foregroundStyle(Theme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if notesWriting != .writing {
                    PaneButton(title: MeetingNotesWriter.buttonTitle(notesWriting), prominent: true) { startWritingNotes() }
                        .help("Your AI reads the saved transcript and writes the notes")
                }
            }
            .padding(Theme.Space.base)
            .frame(maxWidth: Theme.measure, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                    .fill(Theme.sunk)
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Notes for this meeting")
        }
    }

    private func startWritingNotes() {
        guard notesWriting != .writing else { return }
        notesWriting = .writing
        let folder = folder
        let brain = HermesMeetingBrain(config: conductor.config, purpose: .notes, meetingID: "rewrite")
        Task {
            let focus = rewriteFocus
            rewriteFocus = ""
            let result = await MeetingNotesWriter.write(folder: folder, brain: brain, focus: focus)
            notesWriting = result
            if result == .idle {
                notesOffered = false
                onChanged()
            }
        }
    }

    /// The pictures: a strip of thumbnails, each opening the file. Clips
    /// show as a film icon with their length.
    @ViewBuilder private var screens: some View {
        let shots = record.captures.filter { CaptureFile.isSafe($0.file) }
        if !shots.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.snug) {
                Text("Screens")
                    .font(Theme.Typo.label(9))
                    .tracking(Theme.tracking)
                    .foregroundStyle(Theme.ink3)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: Theme.Space.base) {
                        ForEach(shots, id: \.file) { c in
                            CaptureThumb(capture: c, url: folder.appendingPathComponent(c.file))
                        }
                    }
                    .padding(.vertical, Theme.Space.tight)
                }
                Text("\(shots.count) \(shots.count == 1 ? "capture" : "captures"), in the meeting's folder under shots/ and clips/. Click one to open it.")
                    .font(Theme.Typo.ui(11))
                    .foregroundStyle(Theme.ink3)
            }
            .frame(maxWidth: Theme.measure, alignment: .leading)
        }
    }

    @ViewBuilder private var decisions: some View {
        if let notes = record.notes, !notes.decisions.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.snug) {
                heading("Decided")
                ForEach(notes.decisions, id: \.self) { bullet($0) }
            }
            .frame(maxWidth: Theme.measure, alignment: .leading)
        }
    }

    /// Yours first, then what was asked of you, then everyone else — folded.
    ///
    /// Every action item of the meeting was here, by person, and a stand-up
    /// gave the owner twenty of them of which one was his (2026-12-17). Now
    /// the page leads with his own, most important first and at most
    /// `NextSteps.shownLimit` before "N more"; then the requests he did not
    /// take on, his to decide; then everyone else's and what nobody took,
    /// under one fold that starts closed (`NextSteps`).
    @ViewBuilder private var actionItems: some View {
        if let notes = record.notes {
            let steps = NextSteps(notes)
            if !steps.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Space.base) {
                    if !steps.yours.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.Space.tight) {
                            heading("Your next steps")
                            ForEach(steps.shown, id: \.index) { stepRow($0) }
                            if !steps.folded.isEmpty {
                                Button {
                                    withAnimation(.easeOut(duration: 0.15)) { moreOfYoursOpen.toggle() }
                                } label: {
                                    Text(moreOfYoursOpen ? "Show fewer"
                                         : "\(steps.folded.count) more of yours")
                                        .font(Theme.Typo.ui(12, weight: .medium))
                                        .foregroundStyle(Theme.accent)
                                }
                                .buttonStyle(.plain)
                                .accessibilityValue(moreOfYoursOpen ? "Open" : "Closed")
                                if moreOfYoursOpen {
                                    ForEach(steps.folded, id: \.index) { stepRow($0) }
                                }
                            }
                        }
                    }
                    if !steps.asked.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.Space.tight) {
                            heading("Asked of you")
                            Text("You were asked these and did not clearly take them on. Tick one if you will.")
                                .font(Theme.Typo.ui(11))
                                .foregroundStyle(Theme.ink3)
                                .fixedSize(horizontal: false, vertical: true)
                            ForEach(steps.asked, id: \.index) { stepRow($0) }
                        }
                    }
                    if !(steps.yours.isEmpty && steps.asked.isEmpty) {
                        Text("Tick one to put it in your Reminders.")
                            .font(Theme.Typo.ui(11))
                            .foregroundStyle(Theme.ink3)
                    }
                    if !steps.others.isEmpty {
                        fold(steps.yours.isEmpty && steps.asked.isEmpty ? "Next steps" : "Everyone else",
                             detail: MeetingPage.count(steps.othersCount, "step", "steps"),
                             open: $othersOpen) {
                            VStack(alignment: .leading, spacing: Theme.Space.base) {
                                ForEach(steps.others, id: \.who) { group in
                                    VStack(alignment: .leading, spacing: Theme.Space.tight) {
                                        Text(group.who)
                                            .font(Theme.Typo.ui(12, weight: .semibold))
                                            .foregroundStyle(Theme.ink3)
                                        ForEach(Array(group.steps.enumerated()), id: \.offset) { _, step in
                                            if step.index == nil { bullet(step.text) } else { stepRow(step) }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: Theme.measure, alignment: .leading)
            }
        }
    }

    /// One step with its tick: a circle that puts it in Reminders, the
    /// words, and what was actually said under them.
    @ViewBuilder private func stepRow(_ step: NextSteps.Step) -> some View {
        if let index = step.index {
            let done = step.reminded || ticking.contains(index)
            Button { if !done { tick(index) } } label: {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.small) {
                    Image(systemName: done ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 13))
                        .foregroundStyle(done ? Theme.accent : Theme.ink3)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.text)
                            .font(Theme.Typo.prose(14))
                            .foregroundStyle(done ? Theme.ink3 : Theme.ink2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        // What was actually said: the check on a step the AI wrote.
                        if let said = step.evidence {
                            Text(said)
                                .font(Theme.Typo.ui(11))
                                .foregroundStyle(Theme.ink3)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(done)
            .help(done ? "In your Reminders" : "Add to your Reminders")
            .accessibilityLabel("\(step.who): \(step.text)")
            .accessibilityValue(done ? "In your Reminders" : "Not in Reminders")
            .accessibilityHint("Adds it to your Reminders")
        }
    }

    /// What the person typed while it recorded, as they typed it.
    @ViewBuilder private var myNotesFold: some View {
        if let mine = MyNotes.read(URL(fileURLWithPath: record.folder, isDirectory: true)) {
            fold("Your notes", detail: "as you typed them", open: $myNotesOpen) {
                Text(mine)
                    .font(Theme.Typo.prose(14))
                    .foregroundStyle(Theme.ink2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: Theme.measure, alignment: .leading)
            }
        }
    }

    /// The meeting subject by subject: what the summary has no room for.
    /// Folded: it is most of the page's length and the part read least.
    @ViewBuilder private var discussion: some View {
        if let notes = record.notes, !notes.topics.isEmpty {
            fold("Discussion", detail: MeetingPage.count(notes.topics.count, "topic", "topics"),
                 open: $discussionOpen) {
                VStack(alignment: .leading, spacing: Theme.Space.base) {
                    ForEach(Array(notes.topics.enumerated()), id: \.offset) { _, topic in
                        VStack(alignment: .leading, spacing: Theme.Space.snug) {
                            if !topic.heading.isEmpty {
                                Text(topic.heading)
                                    .font(Theme.Typo.ui(13, weight: .semibold))
                                    .foregroundStyle(Theme.ink2)
                                    .textSelection(.enabled)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            ForEach(topic.points, id: \.self) { bullet($0) }
                        }
                    }
                }
            }
        }
    }

    /// What the meeting asked and nobody answered. summary.md has carried
    /// this heading since the notes gained the field, and until 2026-09-16
    /// this page drew every other heading in the file and not this one —
    /// so a question was on disk and nowhere on the screen. Same shape as
    /// Decisions: a dash a line, only when there is something to show.
    @ViewBuilder private var openQuestions: some View {
        if let notes = record.notes, !notes.openQuestions.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.snug) {
                heading("Still open")
                ForEach(notes.openQuestions, id: \.self) { bullet($0) }
            }
            .frame(maxWidth: Theme.measure, alignment: .leading)
        }
    }

    private var transcriptSection: some View {
        fold("Transcript", detail: "everything that was said", open: $transcriptOpen) {
            Group {
                if transcript.isEmpty {
                    Text("The transcript is empty.")
                        .font(Theme.Typo.prose(14))
                        .foregroundStyle(Theme.ink3)
                } else {
                    if hasReadable {
                        HStack {
                            Text(showOriginal ? "Exactly as the speech model heard it."
                                              : "Cleaned up for reading. The original is kept.")
                                .font(Theme.Typo.prose(12))
                                .foregroundStyle(Theme.ink3)
                            Spacer()
                            Toggle("Show original", isOn: $showOriginal)
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .font(Theme.Typo.prose(12))
                        }
                    }
                    ScrollView {
                        // Prose, not data: it is a conversation, read in
                        // paragraphs (`TranscriptFile.forReading`).
                        Text(transcript)
                            .font(Theme.Typo.prose(13))
                            .lineSpacing(2)
                            .foregroundStyle(Theme.ink2)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Theme.Space.base)
                    }
                    .frame(height: 420)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                            .fill(Theme.sunk)
                    )
                }
            }
        }
        .onChange(of: transcriptOpen) { _, open in if open { loadTranscript() } }
        .onChange(of: showOriginal) { _, _ in
            transcript = ""
            loadTranscript()
        }
    }

    /// Who was speaking, and where a name gets corrected.
    ///
    /// From main, moved out of its `Form` `Section` into the pane's own
    /// register. A voice is "Dan", or it is "Speaker 2" until somebody says —
    /// nothing here says cluster or diarizer.
    @ViewBuilder private var speakerNames: some View {
        if !voices.isEmpty {
            fold("People", detail: peopleDetail, open: $peopleOpen) {
            VStack(alignment: .leading, spacing: Theme.Space.snug) {
                // A room, and Moe could not tell which voice was the
                // owner's: say so here, where the answer is one menu away.
                if record.ownerVoiceUnknown {
                    Text("This was recorded in a room, on one microphone, and Moe could not tell which voice is yours. Pick it: **This is me**.")
                        .font(Theme.Typo.ui(12))
                        .foregroundStyle(Theme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // A phone call, and the Mac's call history has one call that
                // fits it. Offered, never set: the history says a call
                // happened, not whose voice this is.
                if let caller = callerOffer {
                    HStack(alignment: .firstTextBaseline) {
                        Text("A phone call — your call history has one with **\(caller.name)** at this time.")
                            .font(Theme.Typo.ui(12))
                            .foregroundStyle(Theme.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: Theme.Space.small)
                        Button("Name the caller \(caller.name)") { rename(caller.speaker, to: caller.name) }
                            .disabled(renaming.contains(caller.speaker))
                    }
                }

                ForEach(voices, id: \.speaker) { entry in
                    VStack(alignment: .leading, spacing: Theme.Space.snug) {
                        HStack {
                            Text(entry.label)
                                .font(Theme.Typo.ui(13))
                                .foregroundStyle(Theme.ink)
                            if entry.source == .voice, entry.name != nil {
                                Text("recognised by voice")
                                    .font(Theme.Typo.ui(11))
                                    .foregroundStyle(Theme.ink3)
                            }
                            if entry.source == .platform, entry.name != nil {
                                Text("from the call")
                                    .font(Theme.Typo.ui(11))
                                    .foregroundStyle(Theme.ink3)
                            }
                            // In a room or on a phone call: a voice is kept
                            // for next time only with its owner's OK.
                            if let name = entry.name, record.place?.isOneMicrophone == true,
                               record.voiceprints?.contains(where: { $0.speaker == entry.speaker }) == true {
                                if record.voicesConsented.contains(entry.speaker) {
                                    Text("voice remembered on this Mac")
                                        .font(Theme.Typo.ui(11))
                                        .foregroundStyle(Theme.ink3)
                                } else {
                                    Button("Remember \(name)'s voice…") { consentingFor = entry.speaker }
                                        .buttonStyle(.link)
                                        .font(Theme.Typo.ui(11))
                                }
                            }
                            Spacer(minLength: Theme.Space.small)
                            Menu(entry.name == nil ? "Give this voice a name" : "Change") {
                                if record.ownerVoiceUnknown {
                                    Button("This is me") { claim(entry.speaker) }
                                    Divider()
                                }
                                ForEach(choices(for: entry), id: \.self) { name in
                                    Button(name) { rename(entry.speaker, to: name) }
                                }
                                Button("Someone else…") {
                                    typed = entry.name ?? ""
                                    typingFor = entry.speaker
                                }
                                if entry.name != nil {
                                    Divider()
                                    Button("Not sure who this was") { rename(entry.speaker, to: nil) }
                                }
                            }
                            .fixedSize()
                            .disabled(renaming.contains(entry.speaker))
                        }
                        if consentingFor == entry.speaker, let name = entry.name {
                            HStack(alignment: .firstTextBaseline) {
                                Text("Only if \(name) agreed. Moe keeps their voice on this Mac, so it can name them in your next meeting. Forget it any time in Settings › Meetings.")
                                    .font(Theme.Typo.ui(11))
                                    .foregroundStyle(Theme.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: Theme.Space.small)
                                Button("\(name) agreed") { consent(entry.speaker) }
                                Button("Cancel") { consentingFor = nil }
                            }
                            .font(Theme.Typo.ui(12))
                        }
                        if typingFor == entry.speaker {
                            HStack {
                                TextField("Their name", text: $typed)
                                    .onSubmit { saveTyped(entry.speaker) }
                                Button("Save") { saveTyped(entry.speaker) }
                                    .disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
                                Button("Cancel") { typingFor = nil }
                            }
                            .font(Theme.Typo.ui(12))
                        }
                    }
                    .padding(.vertical, Theme.Space.tight)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Theme.rule).frame(height: 1)
                    }
                }

                let hint = SpeakerNaming.explanation(SpeakerNameBook(names: voices))
                if !hint.isEmpty {
                    Text(hint)
                        .font(Theme.Typo.ui(11))
                        .foregroundStyle(Theme.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            }
        }
    }

    /// The caller from the call history, for the one voice that is not
    /// the person's — and only while that voice has no name and the name
    /// is on no other voice.
    private var callerOffer: (speaker: Int, name: String)? {
        guard record.place == .phone, let name = record.callerSuggestion,
              voices.count == 1, let only = voices.first, only.name == nil,
              !voices.contains(where: { $0.name == name }) else { return nil }
        return (only.speaker, name)
    }

    /// "Eli, Justin · 2 voices without a name"
    private var peopleDetail: String {
        let named = voices.compactMap(\.name).filter { !$0.isEmpty }
        let unnamed = voices.count - named.count
        var parts: [String] = []
        if !named.isEmpty { parts.append(named.joined(separator: ", ")) }
        if unnamed > 0 { parts.append("\(MeetingPage.count(unnamed, "voice", "voices")) without a name") }
        return parts.joined(separator: " · ")
    }

    /// One row per voice heard. Taken from the record's names *and* from
    /// the plain speaker numbers, so a meeting recorded before there were
    /// names — or one whose notes timed out — can still be named by hand.
    private var voices: [SpeakerName] {
        let book = record.nameBook
        let numbers = Set(record.speakers).union(book.names.map(\.speaker)).sorted()
        return numbers.map { book.entry(for: $0) ?? SpeakerName(speaker: $0) }
    }

    /// The names to offer for a voice: whoever was invited (the candidates
    /// the invite gave this meeting), plus anything already typed for
    /// another voice, minus this voice's current name.
    private func choices(for entry: SpeakerName) -> [String] {
        var out: [String] = []
        for name in entry.candidates + record.speakerNames.compactMap(\.name)
            + SpeakerNaming.nameable(attendees: record.attendees, youName: MeetingSession.ownerName()) {
            guard name != entry.name, !out.contains(name) else { continue }
            out.append(name)
        }
        return out
    }

    private func consent(_ speaker: Int) {
        consentingFor = nil
        guard !renaming.contains(speaker) else { return }
        renaming.insert(speaker)
        Task {
            _ = await Conductor.consentToVoice(in: record, speaker: speaker)
            renaming.remove(speaker)
            onChanged()
        }
    }

    private func saveTyped(_ speaker: Int) {
        let name = typed.trimmingCharacters(in: .whitespaces)
        typingFor = nil
        guard !name.isEmpty else { return }
        rename(speaker, to: name)
    }

    /// One name, everywhere in this meeting: the transcript, the notes and
    /// the record. `Conductor.renameSpeaker` does the writing.
    private func rename(_ speaker: Int, to name: String?) {
        guard !renaming.contains(speaker) else { return }
        renaming.insert(speaker)
        Task {
            _ = await Conductor.renameSpeaker(in: record, speaker: speaker, to: name)
            transcript = ""
            if transcriptOpen { loadTranscript() }
            renaming.remove(speaker)
            onChanged()
        }
    }

    /// "This is me". The labels are swapped at once; the sentences around
    /// them were written about a numbered stranger, so the page then offers
    /// to write the notes again.
    private func claim(_ speaker: Int) {
        guard !renaming.contains(speaker) else { return }
        renaming.insert(speaker)
        Task {
            _ = await Conductor.claimSpeaker(in: record, speaker: speaker)
            transcript = ""
            if transcriptOpen { loadTranscript() }
            renaming.remove(speaker)
            onChanged()
            if MeetingNotesRewrite.hasNotes(record) { confirmingRewrite = true }
        }
    }

    private func tick(_ index: Int) {
        guard !ticking.contains(index) else { return }
        ticking.insert(index)
        Task {
            await Conductor.tickActionItem(in: record, index: index)
            onChanged()
            // Kept until the reloaded record says `reminded`, so the box
            // never flicks back to empty and invites a second click.
        }
    }

    /// Bounded on both counts: the name is taken as a file name inside this
    /// meeting's folder and nothing else, and only the first
    /// `TranscriptFile.maxBytes` are read — a whole day's transcript in one
    /// `Text` lays out on the main thread and hangs the window.
    private func loadTranscript() {
        guard transcript.isEmpty else { return }
        let url = folder.appendingPathComponent(TranscriptFile.safeName(record.transcriptFile))
        var text = TranscriptFile.read(url)
        // The readable copy, built from the record line for line with the
        // cleaned words the meeting's book holds. A meeting from before it
        // existed has no book and reads as it always did.
        let book = CleanBook.load(folder)
        hasReadable = !book.lines.isEmpty
        if hasReadable, !showOriginal {
            text = text.split(separator: "\n", omittingEmptySubsequences: false)
                .map { CleanBook.readableLine(String($0), book: book) }.joined(separator: "\n")
        }
        transcript = TranscriptFile.forReading(text, names: record.nameBook)
    }
}
// MARK: - Capture

/// One thumbnail in the Screens strip.
private struct CaptureThumb: View {
    let capture: CaptureRecord
    let url: URL
    @State private var image: NSImage?

    /// "Screenshot at 12:40. <what the AI saw in it>."
    private var spoken: String {
        let what = capture.kind == .recording ? "Clip" : "Screenshot"
        let caption = capture.caption.map { $0.isEmpty ? "" : ". \($0)" } ?? ""
        return "\(what) at \(Timeline.clock(capture.at))\(caption)"
    }

    var body: some View {
        Button { NSWorkspace.shared.open(url) } label: {
            VStack(alignment: .leading, spacing: Theme.Space.tight) {
                ZStack {
                    RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                        .fill(Theme.sunk)
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 160, height: 100)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous))
                    } else {
                        VStack(spacing: 4) {
                            Image(systemName: capture.kind == .recording ? "film" : "photo")
                                .font(.system(size: 20))
                                .foregroundStyle(Theme.ink3)
                                .accessibilityHidden(true)
                            if capture.kind == .recording, let d = capture.durationSeconds {
                                Text(Timeline.clock(d)).font(Theme.Typo.data(10)).foregroundStyle(Theme.ink3)
                            }
                        }
                    }
                }
                .frame(width: 160, height: 100)
                Text("\(Timeline.clock(capture.at)) · \(capture.reason.isEmpty ? (capture.kind == .recording ? "clip" : "screenshot") : capture.reason.replacingOccurrences(of: "-", with: " "))")
                    .font(Theme.Typo.data(10))
                    .foregroundStyle(Theme.ink3)
                    .lineLimit(1)
                if let caption = capture.caption, !caption.isEmpty {
                    Text(caption)
                        .font(Theme.Typo.ui(11))
                        .foregroundStyle(Theme.ink2)
                        .lineLimit(2)
                        .frame(width: 160, alignment: .leading)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityHint("Opens it")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { NSWorkspace.shared.open(url) }
        .onAppear {
            guard capture.kind == .screenshot, image == nil else { return }
            let u = url
            Task.detached(priority: .utility) {
                let img = NSImage(contentsOf: u)
                await MainActor.run { image = img }
            }
        }
    }
}

// MARK: - Advanced

/// Everything the simple pane deliberately leaves out: where the files are,
/// whether the audio is kept, the shortcut, and whether the transcript goes
/// to your AI at all.
private struct MeetingAdvanced: View {
    @ObservedObject var conductor: Conductor
    @State private var open = false
    @State private var knownVoices: [String] = MeetingSession.knownVoices

    var body: some View {
        // Outside a `Form` now, so the toggles need to be asked for as
        // switches — a bare macOS Toggle draws a checkbox.
        Group {
            DisclosureGroup(isExpanded: $open) {
                VStack(alignment: .leading, spacing: Theme.Space.base) {
                Toggle("Summarise with your AI", isOn: Binding(
                    get: { conductor.config.meetingSummarise },
                    set: { conductor.setMeetingSummarise($0) }))
                Text("""
                While the meeting runs, the new lines go to your connected AI every two \
                minutes so it can spot action items and answer you; at the end the whole \
                transcript goes once for the notes. Off, nothing \
                leaves this Mac and only the transcript is written.
                """)
                .font(.caption).foregroundStyle(.secondary)

                Toggle("Keep the audio after the notes are written", isOn: Binding(
                    get: { !conductor.config.meetingDeleteRecordings },
                    set: { conductor.setMeetingDeleteRecordings(!$0) }))
                Text("""
                Off by default: the recordings are deleted once the notes exist, and the \
                transcript and notes stay. The audio is kept anyway when the notes could not \
                be written — or when almost nothing was transcribed and the meeting was \
                under \(Int(CaptureCheck.keepCeilingSeconds / 60)) minutes, because then the \
                recording is the only evidence of why and it is small enough to be worth \
                keeping. Past that the recordings are deleted as asked; each meeting's page \
                says which happened.
                """)
                    .font(.caption).foregroundStyle(.secondary)

                Toggle("Remember the voices you name", isOn: Binding(
                    get: { conductor.config.meetingRememberVoices },
                    set: { conductor.setMeetingRememberVoices($0) }))
                Text("""
                When a voice in a meeting has a name — you gave it one, or the meeting made \
                it plain — Moe keeps a fingerprint of how it sounds and uses the name in \
                later meetings. The fingerprints stay on this Mac and are sent nowhere. \
                \(knownVoices.isEmpty ? "No voices are remembered yet." : "Remembered: \(knownVoices.joined(separator: ", ")).")
                """)
                .font(.caption).foregroundStyle(.secondary)
                if !knownVoices.isEmpty {
                    Button("Forget every voice") {
                        MeetingSession.forgetVoices()
                        knownVoices = []
                    }
                }

                let telegramTarget = conductor.meetingTelegramTarget
                // The stored setting, never `stored && configured`.
                //
                // It was the second of those, and a control that shows
                // something other than what is stored is a control that
                // lies about what will happen. Disconnect the bot and this
                // switch went to off while `meetingSendTelegram` stayed
                // true — so the user, believing they had turned it off (or
                // never turned it on), reconnected the bot later and
                // sending silently re-armed itself. The setting sends a
                // meeting's notes off the Mac; it is not one to be wrong
                // about in that direction.
                //
                // `.disabled` is the right way to say "not now": it greys
                // the switch without changing what it reads, and the
                // caption underneath says what is missing.
                Toggle("Send the notes to my Telegram when a meeting ends", isOn: Binding(
                    get: { conductor.config.meetingSendTelegram },
                    set: { conductor.setMeetingSendTelegram($0) }))
                .disabled(telegramTarget == nil)
                Text(TelegramSelf.switchExplanation(target: telegramTarget,
                                                    on: conductor.config.meetingSendTelegram))
                    .font(.caption).foregroundStyle(.secondary)

                Toggle("⌃⌥M starts and stops a meeting", isOn: Binding(
                    get: { conductor.config.meetingHotkey },
                    set: { conductor.setMeetingHotkey($0) }))
                Text("Off by default: a global shortcut that records other people is one you should have switched on yourself.")
                    .font(.caption).foregroundStyle(.secondary)

                Toggle("⌃⌥S takes a screenshot and ⌃⌥R records the screen, while a meeting is on", isOn: Binding(
                    get: { conductor.config.meetingCaptureHotkeys },
                    set: { conductor.setMeetingCaptureHotkeys($0) }))
                Text("The two shortcuts exist only while Moe is recording a meeting; the rest of the time they are nobody's.")
                    .font(.caption).foregroundStyle(.secondary)

                LabeledContent("Folder") {
                    HStack {
                        Text(Paths.meetings.path).foregroundStyle(.secondary).textSelection(.enabled)
                        Button("Open folder") {
                            try? FileManager.default.createDirectory(at: Paths.meetings, withIntermediateDirectories: true,
                                                                     attributes: [.posixPermissions: 0o700])
                            NSWorkspace.shared.open(Paths.meetings)
                        }
                    }
                }
                Text("One folder per meeting: system.wav, mic.wav, transcript.txt, summary.md, meeting.json, and shots/ and clips/ for what was captured. Readable only by your account.")
                    .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, Theme.Space.small)
                .frame(maxWidth: Theme.measure, alignment: .leading)
            } label: {
                Text("Advanced")
                    .font(Theme.Typo.label(9))
                    .tracking(Theme.tracking)
                    .foregroundStyle(Theme.ink3)
            }
            .toggleStyle(.switch)
        }
    }
}
