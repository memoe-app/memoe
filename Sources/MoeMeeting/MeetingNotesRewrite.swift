import Foundation

/// Writes a meeting's notes again from its saved `transcript.txt`: the
/// current `MeetingSummaryPrompt`, the current dedupe in `ActionItemScan`,
/// and `summary.md` and the notes in `meeting.json` replaced.
///
/// Two callers, one implementation:
///
/// - **The Meetings pane's "Write the notes".** A meeting whose notes failed
///   ("Writing the notes took too long, so there are none.") or that was
///   stopped early kept that sentence for good; the transcript was there and
///   nothing in the app could read it again.
/// - **`swift run MeetingNotesRedo`**, the developer's tool this was moved
///   out of, for re-deriving old meetings after the prompt improves.
///
/// The transcript is never touched: it is the record, and everything here is
/// derived from it. A failure changes nothing on disk, so the meeting is
/// exactly as it was and can be tried again.
public enum MeetingNotesRewrite {

    public enum Failure: Error, Equatable, Sendable {
        /// `meeting.json` is missing or will not read.
        case noRecord
        /// `transcript.txt` is missing or empty.
        case noTranscript
        /// The brain could not be asked, or gave up. Its own words.
        case brain(String)
        /// The brain answered, and it was not notes.
        case notNotes(String)
        case couldNotWrite(String)

        /// For a person, in the Meetings pane. No path, no error code.
        public var sentence: String {
            switch self {
            case .noRecord:
                return "This meeting's record cannot be read, so there is nothing to write notes into."
            case .noTranscript:
                return "There is no transcript for this meeting, so there is nothing to write notes from."
            case .brain:
                return "Your AI could not be reached, so the notes were not written. The transcript is still here."
            case .notNotes:
                return "Your AI answered, but not with notes. The transcript is still here."
            case .couldNotWrite:
                return "The notes were written but could not be saved to this meeting's folder."
            }
        }

        /// For the log and the developer's tool.
        public var detail: String {
            switch self {
            case .noRecord: return "no readable meeting.json"
            case .noTranscript: return "transcript is empty or missing"
            case .brain(let why): return "brain unavailable: \(why)"
            case .notNotes(let excerpt): return "the reply was not notes: \(excerpt)"
            case .couldNotWrite(let why): return "could not write: \(why)"
            }
        }
    }

    public struct Done: Equatable, Sendable {
        /// The record as it now is on disk (or would be, on a dry run).
        public let record: MeetingRecord
        public let actionItemsBefore: Int
        public let attempts: Int
        public let written: Bool
    }

    /// The footer of a `summary.md` written when the notes are made here and
    /// the meeting had none to carry across.
    public static let footerLine =
        "Transcript: transcript.txt in this folder. Notes written by your AI from the transcript; check anything that matters."

    /// Whether this meeting is one whose notes are *missing* and can be
    /// written from the pane: it has none, and there is a record and a
    /// transcript to write them from. A meeting that has notes can have
    /// them written again from the page's menu (`canRewrite`).
    public static func isOffered(for record: MeetingRecord, folder: URL) -> Bool {
        guard !hasNotes(record) else { return false }
        return (try? load(folder).get()) != nil
    }

    /// There is a record and a transcript, so the notes can be written —
    /// for the first time or again.
    public static func canRewrite(folder: URL) -> Bool { (try? load(folder).get()) != nil }

    public static func hasNotes(_ record: MeetingRecord) -> Bool {
        guard record.summarised, let notes = record.notes else { return false }
        return !notes.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !notes.actionItems.isEmpty || !notes.decisions.isEmpty
    }

    /// The footer lines of an existing `summary.md`, unwrapped from their
    /// italics, or none when the file has no footer or is not there. They
    /// are facts about the recording — drift, off-the-record spans, why the
    /// audio was kept — which this pass has no way to recompute and no
    /// business dropping.
    public static func existingFooter(_ summary: URL) -> [String] {
        guard let text = try? String(contentsOf: summary, encoding: .utf8),
              let block = text.components(separatedBy: "\n---\n\n").last,
              block != text else { return [] }
        return block.split(separator: "\n").map {
            var line = $0.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("_") { line.removeFirst() }
            if line.hasSuffix("_") { line.removeLast() }
            return line
        }.filter { !$0.isEmpty }
    }

    /// The record for a folder that has a transcript and no readable
    /// `meeting.json`: Moe was killed, or crashed, or the Mac lost power
    /// while the meeting was recording.
    ///
    /// The live pass appends every line to `transcript.txt` as it is
    /// recognised, so an hour of meeting is on disk — and with no record
    /// beside it the page said "Moe could not read this meeting's record"
    /// and offered nothing, because "Write the notes" began by reading the
    /// record. The folder's name says when it started and the last line
    /// says how long it ran, which is all a record needs to begin with.
    static func recovered(_ folder: URL) -> (record: MeetingRecord, transcript: String)? {
        guard let transcript = try? String(contentsOf: folder.appendingPathComponent("transcript.txt"), encoding: .utf8),
              !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let segments = Timeline.parse(transcript)
        guard !segments.isEmpty else { return nil }
        var record = MeetingListing.recovered(folder: folder)
        record.durationSeconds = segments.map(\.end).max() ?? 0
        record.speakers = Timeline.speakerNumbers(segments)
        record.incomplete = true
        return (record, transcript)
    }

    static func load(_ folder: URL) -> Result<(record: MeetingRecord, transcript: String), Failure> {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("meeting.json")),
              let record = try? MeetingRecord.decoder().decode(MeetingRecord.self, from: data) else {
            if let found = recovered(folder) { return .success(found) }
            return .failure(.noRecord)
        }
        // `transcriptFile` is read out of a file anybody can edit: a plain
        // name inside this folder, or it is not this meeting's transcript.
        guard !record.transcriptFile.contains("/"), record.transcriptFile != "..",
              let transcript = try? String(contentsOf: folder.appendingPathComponent(record.transcriptFile),
                                           encoding: .utf8),
              !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.noTranscript)
        }
        return .success((record, transcript))
    }

    /// One meeting. `attempts` and `pauseBetween` are `NotesRequest`'s: a
    /// retired session and a reply in prose are both worth one more ask.
    /// The transcript as the notes are written from it: the same lines,
    /// without the ones that are the far end heard twice, in paragraphs.
    ///
    /// Only what the model reads. The file is the record and stays as it
    /// is — and if even one line of it does not read back (a hand edit, an
    /// older shape), the model gets the file exactly as it stands rather
    /// than a version with that line missing.
    static func readable(_ transcript: String, names: SpeakerNameBook) -> String {
        let lines = transcript.split(separator: "\n", omittingEmptySubsequences: true)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let parsed = Timeline.parse(transcript, names: names)
        guard parsed.count == lines.count, !parsed.isEmpty else { return transcript }
        // In time order first. A meeting that was finished is already; one
        // that was cut short is in the order its lines arrived, the two
        // streams' ten-second windows one after the other.
        let ordered = Timeline.merge(parsed, [])
        return Timeline.format(Timeline.paragraphs(Timeline.withoutEcho(ordered)), names: names)
    }

    /// Whether every line is the microphone's: a meeting in a room, or a
    /// call whose audio never reached the recorder.
    static func isOneMicrophone(_ transcript: String, names: SpeakerNameBook) -> Bool {
        let parsed = Timeline.parse(transcript, names: names)
        return MeetingSummaryPrompt.isOneMicrophone(parsed)
    }

    /// `youName` is the name Moe knows the owner by, so a voice is never
    /// given it.
    public static func run(folder: URL, brain: MeetingBrain, dryRun: Bool = false,
                           attempts: Int = 2, pauseBetween: Duration = .seconds(3),
                           youName: String? = nil, focus: String? = nil) async -> Result<Done, Failure> {
        let loaded: (record: MeetingRecord, transcript: String)
        switch load(folder) {
        case .failure(let f): return .failure(f)
        case .success(let l): loaded = l
        }
        var record = loaded.record
        let summaryURL = folder.appendingPathComponent("summary.md")
        let recordURL = folder.appendingPathComponent("meeting.json")
        let before = record.notes?.actionItems.count ?? 0

        let invited = SpeakerNaming.nameable(attendees: record.attendees, youName: youName)
        let reading = readable(loaded.transcript, names: record.nameBook)
        var context = MeetingSummaryPrompt.Context(
            eventTitle: record.eventTitle, invited: invited,
            oneMicrophone: isOneMicrophone(loaded.transcript, names: record.nameBook),
            // Still nobody's: the same thing the first writing was told.
            room: record.ownerVoiceUnknown ? RoomVerdict(voices: record.speakers.count, ownerFound: false) : nil)
        context.focus = focus
        context.ownNotes = MyNotes.read(folder)
        // Where it was, as the person said at the time — or now, from the
        // meeting's page (`Conductor.setMeetingPlace`).
        context.place = record.place
        var ask = NotesRequest(
            system: MeetingSummaryPrompt.system,
            user: MeetingSummaryPrompt.user(transcript: reading, date: record.startedAt,
                                            duration: record.durationSeconds, bookmarks: record.bookmarks,
                                            captures: record.captures, context: context))
        ask.attempts = attempts
        ask.pauseBetween = pauseBetween
        let reply: String
        let took: Int
        do {
            (reply, took) = try await ask.run(brain: brain)
        } catch {
            return .failure(.brain((error as? LocalizedError)?.errorDescription ?? String(describing: error)))
        }
        guard var notes = MeetingNotes.parse(reply) else {
            return .failure(.notNotes(NotesRequest.excerpt(reply)))
        }
        // The summary's own list goes through the same sieve as a live
        // scan's, because a single pass over a long transcript repeats
        // itself too.
        notes.actionItems = ActionItemScan.merge(notes.actionItems, [])
        notes.actionItems = MeetingEvidence.attach(notes.actionItems, to: MeetingEvidence.lines(loaded.transcript))

        // The voices the meeting itself named. A name already there — the
        // invite's, or one a person chose — is never replaced.
        let oldBook = record.nameBook
        let clusters = Array(Set(record.speakers).union(oldBook.names.map { $0.speaker })).sorted()
        let newBook = TranscriptNaming.apply(TranscriptNaming.parse(reply), to: oldBook, clusters: clusters,
                                             transcript: reading, attendees: invited, youName: youName)
        var transcript = loaded.transcript
        if newBook != oldBook {
            notes = TranscriptNaming.named(notes, from: oldBook, to: newBook)
            record.speakerNames = newBook.names
            // Only the `who` of a line it can read; never a line lost.
            transcript = SpeakerRename.relabelled(loaded.transcript, from: oldBook, to: newBook)
        }

        notes = NotesContract.enforce(notes, names: record.nameBook, transcript: transcript,
                                      invited: invited, youName: youName)
        notes = NextSteps.settle(notes)

        var footer = existingFooter(summaryURL)
        if footer.isEmpty {
            footer = [record.driftNote, footerLine].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        let markdown = notes.markdown(date: record.startedAt, duration: record.durationSeconds,
                                      bookmarks: record.bookmarks, captures: record.captures, footer: footer)
        record.notes = notes
        record.summarised = true
        record.summaryFile = "summary.md"
        record.summaryFailure = nil
        // The folder it was found in, whatever the record says (or, for a
        // meeting recovered from its transcript, did not say).
        record.folder = folder.path
        guard !dryRun else {
            return .success(Done(record: record, actionItemsBefore: before, attempts: took, written: false))
        }
        do {
            try markdown.write(to: summaryURL, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: summaryURL.path)
            if transcript != loaded.transcript {
                let url = folder.appendingPathComponent(record.transcriptFile)
                try transcript.write(to: url, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            try record.json().write(to: recordURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recordURL.path)
        } catch {
            return .failure(.couldNotWrite(error.localizedDescription))
        }
        return .success(Done(record: record, actionItemsBefore: before, attempts: took, written: true))
    }
}
