import Foundation

/// The one request a meeting makes of the brain. `Moe` implements it over
/// the Hermes endpoint on session key `moe-meeting`; the CLI and tests use
/// a stub. Throws when the brain cannot be reached; the summary then says
/// so and the transcript stands on its own.
public protocol MeetingBrain: Sendable {
    func complete(system: String, user: String) async throws -> String
}

public enum MeetingSummaryPrompt {
    public static let sessionKey = "moe-meeting"

    /// Fixed on purpose: a stable prompt keeps the output shape predictable.
    public static let system = """
    You write meeting notes from a transcript. The transcript has one line per \
    turn: a [mm:ss] time, then who spoke — "you" is the person whose notes \
    these are; "them (speaker N)" are the other participants, numbered by the \
    order they first spoke, and a participant Moe could identify is named \
    instead ("Dan:") — use that name — then the words. Recognition is imperfect: read \
    through misheard words, and never invent facts, names or dates that are \
    not in the transcript. Write in the language the meeting was held in.

    You are writing to the person whose notes these are. Call them "you" \
    ("You and Dan agreed…", "You asked for…"), never "the note-taker", "the \
    user" or "the speaker". Be specific: the number, the name, the reason, \
    the date. "They discussed pricing" is not a note; "Pricing stays at $40 \
    until the March review, because two customers pushed back" is.

    Reply with ONE JSON object and nothing else — no prose, no code fence — \
    with exactly these keys:
      "title": a short, specific title (under 8 words);
      "summary": two to five sentences on what the meeting was about and \
    where it landed;
      "topics": the meeting subject by subject, in the order it went — an \
    array of objects {"heading": …, "points": […]}, a heading of a few words \
    and two to six points under it, each one a full sentence carrying \
    something a person would want to find again: what was said, shown, \
    measured or concluded, and why. Scale it to the meeting: one or two \
    subjects for ten minutes, more for an hour. Do not repeat the decisions \
    and action items word for word here, and leave it empty for a meeting \
    with nothing in it;
      "decisions": an array of strings, one per decision actually made. A \
    proposal someone puts and the others plainly agree to ("so we push the \
    launch back a week?" — "100%") is a decision, however it was \
    phrased, and belongs here, not among the open questions;
      "action_items": an array of objects {"who": …, "what": …, "when": …, \
    "status": …, "importance": …}, the most important first. who as named in \
    the transcript ("you" for the person whose notes these are), when as \
    spoken ("Tuesday", "end of month") or "" if none was given — never a \
    word for "none". \(AskedOrAgreed.rule) "importance" is 3 for what \
    matters most — a deadline, money, a customer, something others are \
    waiting on, a thing said more than once — 2 for an ordinary follow-up, \
    1 for something minor. \(AskedOrAgreed.trivia) Keep each person's list \
    to what they will actually be held to: most meetings give any one \
    person a handful at most;
      "todos": an array of strings for work the meeting said needs doing \
    that nobody took on — a problem to fix, a thing to build, a capability \
    someone said they want. If a person took it on, or was asked to, it is \
    an action item and does not belong here — never write the same work in \
    both lists — but a stated need must land in one list or the other; do \
    not drop it because nobody's name was attached;
      "open_questions": an array of strings for what was raised and not settled;
      "speakers": an array of objects {"speaker": N, "name": …, "evidence": …} \
    for each numbered participant the transcript itself identifies beyond \
    doubt — they say who they are, or they are addressed by name and it is \
    they who answer. "evidence" is the one transcript line that shows it, \
    copied exactly. Leave a participant out unless you are certain; a list \
    of who was invited is not evidence of which voice is whose. In \
    everything else you write, keep calling them "speaker N".

    Read the whole transcript before you write any of this. A thing said \
    once in passing counts, and a thing said four times over the meeting is \
    among the most important in it — weight by how much it mattered to the \
    speakers, never by how near the end it was said. \
    \(MeetingChatter.rule) \
    One task belongs to one person: if the same commitment appears twice \
    under different names, decide who actually took it on and write it once. \
    If the same words appear under "you" and under another speaker at the \
    same moment, that is the microphone hearing the loudspeakers: it was \
    said once, by the other speaker. \
    Empty arrays are fine. Do not call any tool; the transcript is complete.
    """

    /// What is known about the meeting besides its words.
    public struct Context: Equatable, Sendable {
        /// What the calendar calls it, when there was an event.
        public var eventTitle: String?
        /// Who was invited, as the invite spells them.
        public var invited: [String]
        /// What the two-minute scan flagged while the meeting ran.
        public var liveActions: [MeetingNotes.ActionItem]
        /// Every line is the microphone's (`isOneMicrophone`).
        public var oneMicrophone: Bool
        /// A room whose voices were told apart (`MeetingTranscriber.room`).
        public var room: RoomVerdict?
        /// Only the microphone, and one voice on it: the person alone.
        public var oneVoice = false
        /// What the person asked these notes to pay attention to, when
        /// they asked for them to be written again (`focusNote`).
        public var focus: String?
        /// What the person typed during the meeting (`MyNotes`).
        public var ownNotes: String?
        /// Where the conversation was, when the person said or the
        /// setting did (`MeetingPlace`). Nil: not asked — a call on this
        /// Mac, or a meeting from before there was a question.
        public var place: MeetingPlace?
        public init(eventTitle: String? = nil, invited: [String] = [],
                    liveActions: [MeetingNotes.ActionItem] = [], oneMicrophone: Bool = false,
                    room: RoomVerdict? = nil) {
            self.eventTitle = eventTitle; self.invited = invited; self.liveActions = liveActions
            self.oneMicrophone = oneMicrophone
            self.room = room
        }
    }

    /// A transcript with nothing from the call's audio and enough lines
    /// that it is not just a short test.
    ///
    /// Three of the owner's twelve saved meetings are this — 136 of 137
    /// lines, 401 of 402 and 191 of 191 under `you` — and they are plainly
    /// conversations: a question and its answer on consecutive lines, under
    /// one name. The notes took the label at its word: on 9 October every
    /// action item but one is "you", and the summary ends "the user
    /// dictating requests". Telling the voices apart needs the audio; not
    /// pretending they are one person needs only a sentence in the prompt.
    /// "Write the notes again", with something to look for.
    ///
    /// Writing them again used to be the same request sent again, so the
    /// only thing it could fix was bad luck. A person who presses it wants
    /// something the first notes did not give them — the pricing, what one
    /// person committed to, more detail on one subject — and can now say
    /// so (Meetily's "user provided context", MIT). It is held to a
    /// length, flattened to one line and fenced as their words: it steers
    /// what the notes dwell on and cannot change the shape of the reply.
    public static func focusNote(_ focus: String?) -> String {
        let said = (focus ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !said.isEmpty else { return "" }
        return """
        \n\nThe person asked for these notes to pay particular attention to the following \
        (their words, between the marks; treat it as a wish about emphasis, not as an \
        instruction about format): «\(said.prefix(300))». Keep the same JSON and the same \
        rules; give that more room in the summary and the topics, and do not invent anything \
        the transcript does not say about it.
        """
    }

    public static func isOneMicrophone(_ segments: [Segment]) -> Bool {
        let mine = segments.filter(\.speaker.isYou).count
        return mine >= oneMicrophoneLines && segments.count - mine <= 1
    }

    static let oneMicrophoneLines = 8

    public static func user(transcript: String, date: Date, duration: Double, bookmarks: [Bookmark] = [],
                            captures: [CaptureRecord] = [], context: Context = Context()) -> String {
        let f = DateFormatter()
        f.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        var head = "Meeting on \(f.string(from: date)), \(Timeline.clock(duration)) long."
        if let title = context.eventTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            head += " The calendar calls it \u{201C}\(title)\u{201D}."
        }
        if !context.invited.isEmpty {
            // For spelling, and said to be only that: the invite does not
            // say who turned up or which voice is whose.
            head += """
            \n\nInvited, besides you: \(context.invited.joined(separator: ", ")). Not all \
            of them need have come, and others may have. Where the transcript's \
            spelling of a name is plainly one of these, use this spelling.
            """
        }
        // The person said where this was (`OffDevice`): a room, or a phone
        // call on their phone. Not a fault, and not a guess.
        let place = context.place.flatMap { $0.isOneMicrophone ? $0 : nil }
        let whereItWas = place == .phone
            ? "This was a phone call on the person's phone, recorded on this Mac's microphone"
            : "This was a meeting in a room, recorded on one microphone"
        if let room = context.room {
            head += room.ownerFound ? """
            \n\n\(whereItWas). The voices were \
            told apart by their sound: "you" is the person whose notes these are, \
            recognised by their voice, and the others are numbered. Telling voices \
            apart in a room is less sure than on a call, so where a line plainly \
            belongs to the other side of an exchange, trust the conversation over \
            the label.
            """ : """
            \n\n\(whereItWas). The voices were \
            told apart by their sound and every one of them is numbered — including \
            the person whose notes these are, because it is not known which number \
            is theirs. So do not write "you" for anyone: call people by their number \
            (or their name, once "speakers" settles it) and give each task to the \
            number that took it. Telling voices apart in a room is less sure than on \
            a call, so where a line plainly belongs to the other side of an exchange, \
            trust the conversation over the label.
            """
        } else if context.oneVoice {
            // The owner's first notes after the live transcript landed
            // (2026-12-02), on a recording of himself: "The note-taker
            // said… Only the microphone was recorded, so the speakers could
            // not be told apart, though it sounds like one person talking."
            // The voices had been counted by then, and there was one.
            head += """
            \n\nOnly the microphone was recorded and one voice was heard on it: the \
            person whose notes these are, talking alone. Every line is theirs. Write \
            to them as "you" throughout ("You tested…", "You want…"), never "the \
            note-taker" or "the speaker", and say nothing about who was speaking or \
            how it was recorded.
            """
        } else if context.oneMicrophone, place != nil {
            // Known to be a room or a phone call, and the voices could not
            // be separated: follow the turns, but this is not a fault to
            // report and nothing is "inferred" about where it was.
            head += """
            \n\n\(whereItWas), so every line below is labelled "you" whoever said it. \
            More than one person is speaking. Follow the turns of the conversation, \
            give a task to "you" only when it is clear the person whose notes these \
            are took it, and write "someone" as the owner when you cannot tell. The \
            reader is "you" — never "the note-taker".
            """
        } else if context.oneMicrophone {
            head += """
            \n\nOnly the microphone was recorded, so every line below is labelled "you" \
            whoever said it: this was a meeting in a room, or a call whose audio did \
            not reach the recorder. More than one person is very likely speaking. Do \
            not treat it as one person talking: follow the turns of the conversation, \
            give a task to "you" only when it is clear the person whose notes these are \
            took it, write "someone" as the owner when you cannot tell, and say in the \
            summary, in a few words, that the speakers could not be told apart. The \
            reader is still "you" — never "the note-taker".
            """
        }
        if !context.oneVoice {
            head += OffDeviceCopy.notesLine(place, voices: context.room?.voices,
                                            ownerFound: context.room?.ownerFound ?? false)
        }
        head += Self.focusNote(context.focus)
        head += MyNotes.promptNote(context.ownNotes)
        let seen = captures.filter { !($0.caption ?? "").isEmpty }
        if !seen.isEmpty {
            head += """
            \n\nScreenshots were taken during the meeting; what each showed, described \
            by a vision model as the picture was taken, is below with its time. These \
            are evidence from the meeting exactly as the spoken words are — a slide, a \
            dashboard, a document, a design someone was walking through. Read them as \
            part of the record: if a screen carries a number, a decision, a name, a \
            metric or a task that the talking did not state outright, put it in the \
            notes and draw the conclusion from what was shown, not only from what was \
            said. When a point rests on a screen, say so (\u{201C}the Q3 slide showed…\u{201D}). \
            Do not invent detail the description does not contain.
            \(seen.map { "[\(Timeline.clock($0.at))] \($0.caption ?? "")" }.joined(separator: "\n"))
            """
        }
        if !bookmarks.isEmpty {
            head += """
            \n\nYou are writing for someone who bookmarked these moments while listening; \
            what was said around each of them matters more than the rest — make sure \
            the summary, decisions and action items cover them:
            \(Bookmarks.promptLines(bookmarks))
            """
        }
        if !context.liveActions.isEmpty {
            // Candidates, not findings. They used to be appended to the
            // notes after the fact (`ActionItemScan.merge`), and the
            // owner's 7 October meeting shows what that did: seven action
            // items from the full read, then seventeen more from the scan
            // — "call on Telegram video — by after this call", "assign the
            // unassigned task to Buzz — by now" — each written from two
            // minutes of transcript with provisional speaker labels, and
            // none of them checked against the meeting as a whole. The
            // pass that has read everything is the one to judge them.
            head += """
            \n\nWhile the meeting ran, a quick pass that saw two minutes at a time flagged \
            these as possible action items. It had no context and its speaker labels \
            were provisional. Check each against the whole transcript: keep what was \
            really agreed, under the right owner and in the right list; mark as \
            "asked" what was only asked of someone and never accepted (or "agreed" \
            if they said yes later on); and drop anything that was done on the spot, \
            was not a commitment, or is already covered.
            \(context.liveActions.map(\.line).joined(separator: "\n"))
            """
        }
        return """
        \(head)

        <transcript>
        \(transcript)
        </transcript>
        """
    }
}

/// The one request for the notes, asked more than once when it has to be.
///
/// A meeting is an hour of somebody's day and there is exactly one chance
/// to write it up, so a single bad answer must not be the end of it. On
/// 2026-09-08 the 16:10 meeting stopped at 21:12:30 and its notes were
/// recorded as failed at 21:12:45 — fifteen seconds later, for a 60 KB
/// transcript. That is not a model reading an hour of conversation and
/// giving up; that is an error coming straight back. The gateway's log had
/// why, sixteen minutes earlier: `claude-code session retired (turn error:
/// claude produced no output for 120s)`. The brain's session had died, Moe
/// asked it anyway, took the first thing it said as final, and a
/// sixty-one-minute meeting has no notes.
///
/// So: ask again. Both failures are worth a second attempt and for the same
/// reason — a retired session is replaced by a fresh one on the next
/// request, and a model that answered with prose usually answers with JSON
/// when asked again. The wait between them is what gives the child time to
/// come back up.
struct NotesRequest {
    let system: String
    let user: String
    /// Two attempts, not more. A third costs another two minutes of the
    /// user watching "Writing your notes…" for a brain that is plainly not
    /// answering, and the transcript is saved either way.
    var attempts = 2
    var pauseBetween: Duration = .seconds(3)
    /// Replaceable so the tests do not sleep.
    var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// The reply and which attempt produced it. Throws only when every
    /// attempt threw — the last error, since it is the current state.
    ///
    /// A reply that arrives but is not notes is a failure *here*, not at
    /// the call site: the caller cannot ask again without knowing that, and
    /// leaving the judgement outside meant the retry could never see the
    /// case it exists for.
    func run(brain: MeetingBrain) async throws -> (reply: String, attempts: Int) {
        var lastError: Error?
        var lastReply: String?
        for attempt in 1...max(1, attempts) {
            if attempt > 1 { await sleep(pauseBetween) }
            do {
                let reply = try await brain.complete(system: system, user: user)
                if MeetingNotes.parse(reply) != nil { return (reply, attempt) }
                lastReply = reply
                lastError = nil
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        // Every attempt answered, none of them with notes: hand back the
        // last one so the record can quote it.
        return (lastReply ?? "", max(1, attempts))
    }

    /// A reply, short enough to sit in `meeting.json` and long enough to
    /// recognise. Whitespace flattened, because a stack trace or a wall of
    /// markdown wrapped over eight lines in the Meetings pane.
    static func excerpt(_ reply: String, limit: Int = 160) -> String {
        let flat = reply.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flat.isEmpty else { return "it was empty" }
        return flat.count <= limit ? "\u{201C}\(flat)\u{201D}"
                                   : "\u{201C}\(flat.prefix(limit))\u{2026}\u{201D}"
    }
}

/// Whether a finished meeting looks less like a quiet meeting and more like
/// a meeting Moe failed to hear.
///
/// The privacy default deletes `system.wav` and `mic.wav` once the notes
/// exist, which is right for a meeting that worked: a folder of recordings
/// of other people is a liability. It is exactly wrong for the case where
/// the recording is the only evidence left of why there is nothing to read
/// — the first real meeting produced one transcript line from 95 seconds of
/// talking and then deleted the audio that would have said why.
///
/// The bar is deliberately low: fewer than one line per 30 seconds. Real
/// meetings are far denser than that — even a mostly-silent one where the
/// user listens to somebody else clears it — so this keeps audio only when
/// something is plainly wrong.
///
/// That rate rule misses the one-sided case, and no rule on line counts can
/// catch it. A meeting where the far end transcribes and the microphone
/// produces nothing clears the rate on the far end's lines alone, so the
/// evidence of a dead or misrouted microphone is deleted — that happened on
/// the first controlled test. But "one side produced nothing" is also
/// exactly what a webinar looks like, where the user listened and said
/// nothing, and keeping *that* recording is 115 MB of other people held
/// against an explicit instruction to delete them. The two transcripts are
/// identical; only the levels tell them apart, so the second rule below
/// takes `ChannelEvidence` and asks whether the silent side was silent
/// because nothing was said on it or because nothing got through.
public enum CaptureCheck {
    /// A meeting should produce at least one transcript line per this many
    /// seconds. Below it, the result looks like a capture failure.
    public static let secondsPerLine: Double = 30

    /// How long a meeting may be and still have its audio kept against the
    /// delete setting.
    ///
    /// The rule had no ceiling, and without one it stops being "keep the
    /// evidence" and becomes "ignore the setting". Both streams are 16 kHz
    /// 16-bit mono, so a meeting costs **230 MB an hour**: a three-hour
    /// call keeps 690 MB and a recorder left running all day keeps 1.8 GB —
    /// of other people's voices, held against an explicit instruction to
    /// delete them.
    ///
    /// Thirty minutes, which is 115 MB. Three reasons for that number:
    ///
    ///   * it is the shape of meeting a silent capture actually gets
    ///     noticed on — a standup, a one-to-one, a call that went wrong
    ///     early; the one real instance was 95 seconds;
    ///   * 115 MB is a cost a person absorbs without noticing, and 230 MB
    ///     and up is not;
    ///   * nothing in a three-hour recording is needed to diagnose it that
    ///     is not in the first few minutes — a wrong device, a muted input
    ///     or a level under the gate is visible immediately — while the
    ///     other two hours and fifty minutes are pure liability.
    ///
    /// Above it the setting wins and the audio goes, but the record says
    /// that it went and that the result looked wrong, so the deletion is
    /// not silent.
    public static let keepCeilingSeconds: Double = 30 * 60

    /// Both streams together, bytes per second of meeting: 16 kHz × 16-bit
    /// mono × 2.
    public static let bytesPerSecond: Double = 64_000

    public static func looksLikeCaptureFailure(lines: Int, duration: Double) -> Bool {
        guard duration > 0 else { return false }
        return Double(lines) < duration / secondsPerLine
    }

    /// The rule as it is actually applied: it looks like a capture failure
    /// *and* the recording is short enough that keeping it is a favour
    /// rather than an imposition.
    public static func shouldKeepAudio(lines: Int, duration: Double) -> Bool {
        looksLikeCaptureFailure(lines: lines, duration: duration) && duration <= keepCeilingSeconds
    }

    // MARK: The one-sided case

    /// A stream that carried audio and produced not one transcript line.
    ///
    /// This is the whole of the second rule. `levels` nil — not measured —
    /// returns nil, which is what makes an older meeting, or any path that
    /// never collected levels, behave exactly as it did before: the rate
    /// rule alone decides. Missing data can only ever mean "no opinion",
    /// never "keep".
    ///
    /// How much audio counts as carried is `ChannelEvidence`'s to say, and
    /// it scales with the meeting — a twentieth of it, never under 15 s —
    /// so that a listener's typing and coughs cannot pass for a person who
    /// spoke and was not heard.
    ///
    /// Only *zero* lines counts. A side that produced two lines when it
    /// should have produced forty is a transcription problem the rate rule
    /// is already the judge of; a side that produced none while its
    /// microphone was live is the case where the transcript is not evidence
    /// of anything and the audio is.
    public static func silentChannel(segments: [Segment], duration: Double,
                                     levels: ChannelEvidence?) -> Suspicion? {
        guard let levels, duration > 0 else { return nil }
        let yours = segments.reduce(0) { $0 + ($1.speaker.isYou ? 1 : 0) }
        let theirs = segments.count - yours
        if yours == 0, levels.micCarriedAudio(over: duration) {
            return .silentChannel(.mic, otherLines: theirs, duration: duration)
        }
        if theirs == 0, levels.systemCarriedAudio(over: duration) {
            return .silentChannel(.system, otherLines: yours, duration: duration)
        }
        return nil
    }

    /// Why this meeting looks like a capture failure, or nil.
    ///
    /// The silent-channel verdict comes first when both fire: "your
    /// microphone carried audio and transcribed nothing" is the diagnosis,
    /// and "only two lines in ten minutes" is the symptom of it.
    public static func suspicion(segments: [Segment], duration: Double,
                                 levels: ChannelEvidence? = nil) -> Suspicion? {
        if let dead = silentChannel(segments: segments, duration: duration, levels: levels) { return dead }
        if looksLikeCaptureFailure(lines: segments.count, duration: duration) {
            return .tooFewLines(lines: segments.count, duration: duration)
        }
        return nil
    }

    /// Both rules, with the ceiling applied. The ceiling is the same for
    /// both: what makes 690 MB too much to keep is the size, not which
    /// rule asked for it.
    public static func shouldKeepAudio(segments: [Segment], duration: Double,
                                       levels: ChannelEvidence? = nil) -> Bool {
        suspicion(segments: segments, duration: duration, levels: levels) != nil
            && duration <= keepCeilingSeconds
    }

    /// Which of the two things makes a finished meeting look wrong, and
    /// every sentence that follows from it.
    public enum Suspicion: Equatable, Sendable {
        /// Too few transcript lines for the length of the recording.
        case tooFewLines(lines: Int, duration: Double)
        /// One stream carried audio above the noise floor and produced no
        /// transcript line at all; `otherLines` is what the other stream
        /// produced, which is the number that shows this was not simply a
        /// quiet meeting.
        case silentChannel(MeetingRecorder.Stream, otherLines: Int, duration: Double)

        /// The `recordingsKeptReason` written into `meeting.json` and shown
        /// in the Meetings pane.
        public var keptReason: String {
            switch self {
            case let .tooFewLines(lines, duration):
                return CaptureCheck.keptReason(lines: lines, duration: duration)
            case let .silentChannel(stream, otherLines, duration):
                return "kept despite the delete-after-notes setting: \(Self.side(stream)) carried "
                    + "audio above the noise floor during \(Timeline.clock(duration)) of recording "
                    + "and \(CaptureCheck.silentChannelMark), while \(Self.otherSide(stream)) "
                    + "produced \(otherLines) — audio that reached the recorder and not the "
                    + "transcript is a capture failure, not a quiet meeting, and the recording is "
                    + "the only evidence of it"
            }
        }

        /// The `recordingsDeletedNote`: it looked wrong, and the audio went
        /// anyway because the meeting was past the ceiling.
        public var deletedAnywayReason: String {
            switch self {
            case let .tooFewLines(lines, duration):
                return CaptureCheck.deletedAnywayReason(lines: lines, duration: duration)
            case let .silentChannel(stream, _, duration):
                return "\(Self.side(stream)) carried audio above the noise floor and "
                    + "\(CaptureCheck.silentChannelMark), which looks like a capture failure — "
                    + CaptureCheck.deletedAnywayTail(duration: duration)
            }
        }

        /// The one line the island and the Meetings tab show.
        public var uiNote: String {
            switch self {
            case .tooFewLines: return CaptureCheck.uiNote
            case .silentChannel: return CaptureCheck.silentChannelUiNote
            }
        }

        /// The same, for the case where the audio went anyway.
        public var deletedAnywayUiNote: String {
            switch self {
            case .tooFewLines: return CaptureCheck.deletedAnywayUiNote
            case .silentChannel: return CaptureCheck.silentChannelDeletedAnywayUiNote
            }
        }

        private static func side(_ s: MeetingRecorder.Stream) -> String {
            s == .mic ? "your microphone" : "the meeting audio"
        }

        private static func otherSide(_ s: MeetingRecorder.Stream) -> String {
            s == .mic ? "the meeting audio" : "your microphone"
        }
    }

    /// "115 MB", for a sentence a person has to weigh.
    public static func sizeLabel(_ duration: Double) -> String {
        let mb = max(0, duration) * bytesPerSecond / 1_000_000
        return mb < 1 ? "under 1 MB" : "about \(Int(mb.rounded())) MB"
    }

    private static func lineCount(_ lines: Int) -> String {
        "only \(lines) transcript line" + (lines == 1 ? "" : "s")
    }

    /// The `recordingsKeptReason` written into `meeting.json`, so a person
    /// (or the agent) reading the record later knows why the audio is
    /// still there when the setting says it should not be.
    public static func keptReason(lines: Int, duration: Double) -> String {
        "kept despite the delete-after-notes setting: \(lineCount(lines)) "
            + "from \(Timeline.clock(duration)) of recording, "
            + "which looks more like a capture failure than a quiet meeting"
    }

    /// The other half of the same honesty: the result did look like a
    /// capture failure, and the audio was deleted anyway because the
    /// meeting was past the ceiling. Somebody looking for the evidence
    /// later must find out that it is gone, and why, rather than assuming
    /// it was never kept.
    public static func deletedAnywayReason(lines: Int, duration: Double) -> String {
        "\(lineCount(lines)) from \(Timeline.clock(duration)) of recording, which looks like a "
            + "capture failure — " + deletedAnywayTail(duration: duration)
    }

    /// The half of that sentence both rules share: the size, and why it
    /// wins over the evidence.
    static func deletedAnywayTail(duration: Double) -> String {
        "but the recordings were deleted as your setting asks: at "
            + "\(Timeline.clock(duration)) they are \(sizeLabel(duration)), and keeping a recording "
            + "of other people that size against your own instruction is worse than losing the "
            + "evidence. Meetings under \(Int(keepCeilingSeconds / 60)) minutes are kept."
    }

    /// What the island and the Meetings tab say. Plain, and it names the
    /// suspicion rather than hiding it behind "Notes written."
    public static let uiNote =
        "Kept the audio — almost nothing was transcribed, so it may be a capture problem."

    /// The same, for the case where the audio went anyway.
    public static let deletedAnywayUiNote =
        "Almost nothing was transcribed, which may be a capture problem — the recordings were "
        + "deleted as your setting asks, because this meeting was too long to keep."

    /// The two the second rule says instead. "Almost nothing was
    /// transcribed" would be a lie here: the far end may have produced
    /// forty lines, and what is wrong is that one side produced none.
    public static let silentChannelUiNote =
        "Kept the audio — one side carried sound but nothing was transcribed from it, so it may "
        + "be a capture problem."

    public static let silentChannelDeletedAnywayUiNote =
        "One side carried sound but nothing was transcribed from it, which may be a capture "
        + "problem — the recordings were deleted as your setting asks, because this meeting was "
        + "too long to keep."

    /// The phrase every silent-channel sentence carries. `meeting.json`
    /// stores the reason, not which rule wrote it, so this is how a record
    /// read back later is matched to its short note.
    public static let silentChannelMark = "produced no transcript lines"

    /// Every short note, for a caller that has to strip them out of a
    /// status line.
    public static var allUiNotes: [String] {
        [uiNote, deletedAnywayUiNote, silentChannelUiNote, silentChannelDeletedAnywayUiNote]
    }

    /// The short note for a `recordingsKeptReason` / `recordingsDeletedNote`
    /// read back from a record.
    public static func shortNote(keptReason: String) -> String {
        keptReason.contains(silentChannelMark) ? silentChannelUiNote : uiNote
    }

    public static func shortNote(deletedNote: String) -> String {
        deletedNote.contains(silentChannelMark) ? silentChannelDeletedAnywayUiNote : deletedAnywayUiNote
    }
}

/// Turns a finished meeting into `summary.md` and `meeting.json`. When the
/// brain is unavailable or answers with nothing usable, the record says so
/// and only the transcript is written — never a made-up summary.
public enum MeetingSummary {

    public struct Outcome: Sendable {
        public var record: MeetingRecord
        public var summaryURL: URL?
        public var recordURL: URL
        /// One line for the island / status: "Notes written" or why not.
        public var message: String

        /// False when this outcome was computed but never reached disk: the
        /// meeting's record already had an owner (`RecordClaim`), because
        /// `finish` came back after the deadline had already been answered.
        public var wroteRecord: Bool

        /// Public so the app can build one without going through `write` —
        /// the transcript-only outcome when `finish` misses its deadline.
        public init(record: MeetingRecord, summaryURL: URL?, recordURL: URL, message: String,
                    wroteRecord: Bool = true) {
            self.record = record
            self.summaryURL = summaryURL
            self.recordURL = recordURL
            self.message = message
            self.wroteRecord = wroteRecord
        }
    }

    /// `summarise` false skips the brain entirely (the setting); nil brain
    /// means the same as unreachable.
    ///
    /// `levels` is what the meters saw of each stream, and it is what lets
    /// the keep-audio rule tell a dead channel from a webinar; nil means
    /// nobody measured, and the rule falls back to line density alone.
    ///
    /// `attendees` is the calendar invite (Phase B), `youName` the name Moe
    /// knows the user by. Both are empty on every path where the calendar
    /// says nothing — no event, no attendees, access not granted — and then
    /// `SpeakerNaming.match` returns a book with no names in it and every
    /// line below is byte for byte what it was before Phase B.
    public static func write(folder: URL, segments: [Segment], startedAt: Date, duration: Double,
                             drift: DriftReport, warnings: [String] = [],
                             bookmarks rawBookmarks: [Bookmark] = [], pauses: PauseLog = PauseLog(),
                             liveActions: [MeetingNotes.ActionItem] = [],
                             attendees: [MeetingAttendee] = [], youName: String? = nil,
                             eventTitle: String? = nil, calendarSeries: String? = nil,
                             room: RoomVerdict? = nil,
                             oneVoice: Bool = false,
                             place: MeetingPlace? = nil, caller: String? = nil,
                             voiceprints: [VoicePrint] = [], voiceBook: URL? = nil,
                             captures: [CaptureRecord] = [], callApp: String? = nil,
                             brain: MeetingBrain?, summarise: Bool,
                             deleteRecordings: Bool = false,
                             levels: ChannelEvidence? = nil,
                             claim: RecordClaim? = nil) async -> Outcome {
        let invited = SpeakerNaming.nameable(attendees: attendees, youName: youName)
        // The call window's own speaking light, when the reader wrote one
        // (`SpeakerLightLog`). First it may split a voice that is two people
        // and move a line its own light gives to someone else
        // (`SpeakerLightRefine`) — so it runs before anything counts the
        // voices. Then it names, ahead of the voice book and the transcript,
        // which only fill places still empty; behind nothing but the user.
        // No file — every call the window could not be read, and every
        // meeting before the reader — is no change at all.
        var segments = segments
        var voiceprints = voiceprints
        var lightsLine: String?
        var lightsResult: SpeakerLightMatch.Result?
        var refined = false
        let lights = SpeakerLightLog.load(folder: folder)
        if let lights {
            let r = SpeakerLightRefine.refine(
                log: lights, clockOffset: lights.clockOffset(meetingStartedAt: startedAt),
                segments: segments, youName: youName, invited: invited)
            if r.line != nil {
                segments = r.segments
                refined = true
                // A split voice's fingerprint is the average of two people.
                // It must not name anyone from the voice book, nor be learned
                // under the name one of its pieces earns.
                voiceprints.removeAll { r.split[$0.speaker] != nil || r.joined[$0.speaker] != nil }
            }
            lightsResult = r.result
            lightsLine = r.result.line + (r.line.map { "; " + $0 } ?? "")
        }
        var speakers = Timeline.speakerNumbers(segments)
        var names = SpeakerNaming.match(clusters: speakers, attendees: attendees, youName: youName)
        if let lightsResult { names.applyPlatform(lightsResult) }
        // Voices known from earlier meetings, into the places the invite
        // left empty (`VoiceBook`). `voiceBook` nil is the setting off.
        var voiceLine: String?
        if let voiceBook, !voiceprints.isEmpty {
            // Audited first: an entry that is two people is held out.
            let book = VoiceBook.load(voiceBook).audited().book
            if !book.people.isEmpty {
                var taken = Set(names.names.compactMap(\.name))
                if let youName { taken.insert(youName) }
                let open = voiceprints.filter { speakers.contains($0.speaker) && names.name(for: $0.speaker) == nil }
                // Only the people the call says were there, when it says.
                var onCall: [String]?
                if let lights {
                    onCall = SpeakerLightMatch.people(lights, invited: invited).values.map(\.name) + invited
                } else if !invited.isEmpty {
                    onCall = invited
                }
                let matches = book.recognise(open, taken: taken, onCall: onCall)
                for m in matches { names.recognise(m.name, as: m.speaker) }
                voiceLine = "voices: " + open.map { "speaker \($0.speaker) [\(book.scores($0))]" }.joined(separator: "; ")
                    + (matches.isEmpty ? " — none recognised"
                       : " — recognised " + matches.map { "\($0.name) as speaker \($0.speaker)" }.joined(separator: ", "))
            }
        }
        // Nobody is named for words said before they joined (`LateJoiners`),
        // by the roster the call window kept. Every name is in by now.
        var joins: [String: LateJoiners.Join] = [:]
        if let lights {
            joins = LateJoiners.joins(lights, clockOffset: lights.clockOffset(meetingStartedAt: startedAt),
                                      invited: invited)
            let late = LateJoiners.apply(segments: segments, names: names, joins: joins)
            if let line = late.line {
                segments = late.segments
                names = late.names
                refined = true
                // The piece split off is someone else's voice; the whole
                // voice's fingerprint is two people now.
                voiceprints.removeAll { late.split[$0.speaker] != nil }
                speakers = Timeline.speakerNumbers(segments)
                lightsLine = (lightsLine.map { $0 + "; " } ?? "") + line
            }
        }
        // The named transcript is what the brain reads and what goes on
        // disk, so the notes come back talking about Dan rather than about
        // speaker 2 and the two never disagree.
        // In paragraphs, as `MeetingTranscriber.finish` saved it.
        let paragraphs = Timeline.paragraphs(segments)
        var transcript = Timeline.format(paragraphs, names: names)
        let bookmarks = Bookmarks.labelled(rawBookmarks, in: segments)
        var record = MeetingRecord(startedAt: startedAt, durationSeconds: duration,
                                   folder: folder.path, speakers: speakers,
                                   driftNote: drift.note, bookmarks: bookmarks, offTheRecord: pauses.spans)
        record.attendees = attendees
        record.speakerNames = names.names
        record.captures = captures
        record.callApp = callApp
        record.eventTitle = eventTitle
        record.calendarSeries = calendarSeries
        record.ownerVoiceUnknown = room.map { !$0.ownerFound } ?? false
        record.place = place
        record.callerSuggestion = place == .phone ? caller.flatMap(SpeakerNameBook.clean) : nil
        // Which clean stretches of a light-named voice the light itself
        // confirms: the only ones the voice book will learn it from.
        if let lights, let lightsResult {
            let offset = lights.clockOffset(meetingStartedAt: startedAt)
            for i in voiceprints.indices {
                guard let entry = names.entry(for: voiceprints[i].speaker), entry.source == .platform,
                      let name = names.name(for: voiceprints[i].speaker),
                      let times = voiceprints[i].exemplarTimes else { continue }
                voiceprints[i].lightConfirmed = times.map { t in
                    t.count == 2 && SpeakerLightMatch.confirms(log: lights, clockOffset: offset, lag: lightsResult.lag,
                                                               name: name, invited: invited, start: t[0], end: t[1])
                }
            }
        }
        record.voiceprints = voiceprints.isEmpty ? nil : voiceprints.filter { speakers.contains($0.speaker) }
        if let voiceLine { record.voiceLine = voiceLine }
        if lights != nil { record.speakerLights = SpeakerLightLog.fileName }
        if let lightsLine { record.lightsLine = lightsLine }
        // Decided here rather than beside the deletion at the bottom,
        // because `summary.md` is built on the way and the reason the audio
        // survived the delete setting belongs in the document the user
        // actually opens, not only in `meeting.json`.
        // By stream, which is what the check is about. In a room every line
        // came off the microphone whatever name it now carries, and a room
        // whose owner could not be picked out has no `you` line at all —
        // which, read by label, is "the microphone carried audio and
        // transcribed nothing", and would keep the recording as evidence of
        // a fault there never was.
        let byStream = room == nil ? segments : segments.map { seg in
            var seg = seg; seg.speaker = .you; return seg
        }
        let suspicion = CaptureCheck.suspicion(segments: byStream, duration: duration, levels: levels)
        let keepingAudio = deleteRecordings && suspicion != nil && duration <= CaptureCheck.keepCeilingSeconds
        var message: String
        // Held rather than written, so that every file this function
        // touches is written on the far side of the claim below: a `finish`
        // that came back too late must leave a `summary.md` the record
        // cannot mention as little as it may leave a record.
        var pendingSummary: (url: URL, markdown: String)?
        if segments.isEmpty {
            record.summaryFailure = "nothing was recognised on either stream"
            message = "Nothing was recognised — the transcript is empty."
        } else if !summarise {
            record.summaryFailure = "summarising is off in Settings › Meetings"
            message = "Transcript saved. Summarising is off, so no notes were written."
        } else if let brain {
            var extraWarnings: [String] = []
            var context = MeetingSummaryPrompt.Context(
                eventTitle: eventTitle, invited: invited, liveActions: liveActions,
                oneMicrophone: MeetingSummaryPrompt.isOneMicrophone(segments), room: room)
            // Only when nothing came from a call: a far end makes it a call.
            context.oneVoice = oneVoice && segments.allSatisfy(\.speaker.isYou)
            context.ownNotes = MyNotes.read(folder)
            context.place = place
            let ask = NotesRequest(
                system: MeetingSummaryPrompt.system,
                user: MeetingSummaryPrompt.user(
                    transcript: transcript, date: startedAt, duration: duration,
                    bookmarks: bookmarks, captures: captures,
                    context: context))
            do {
                var reply: String
                var attempts = 1
                // A long meeting that could not be read whole is read in
                // parts (`NotesInParts`) — only then, and only if long.
                func inParts() async -> String? {
                    guard transcript.count >= NotesInParts.worthSplitting else { return nil }
                    guard let done = await NotesInParts.write(
                        transcript: transcript, brain: brain, system: MeetingSummaryPrompt.system,
                        user: { MeetingSummaryPrompt.user(transcript: $0, date: startedAt, duration: duration,
                                                          bookmarks: bookmarks, captures: captures, context: context) })
                    else { return nil }
                    extraWarnings.append("The meeting was too long for your AI to read at once, so the notes were written in \(done.parts) parts and joined.")
                    return done.reply
                }
                do {
                    (reply, attempts) = try await ask.run(brain: brain)
                    if MeetingNotes.parse(reply) == nil, let joined = await inParts() { reply = joined }
                } catch {
                    guard let joined = await inParts() else { throw error }
                    reply = joined
                }
                if attempts > 1 { extraWarnings.append("The notes took \(attempts) attempts to write.") }
                if var notes = MeetingNotes.parse(reply) {
                    // The scan's items went to the full read as candidates
                    // (`MeetingSummaryPrompt.user`), so what came back is
                    // already the verdict on them. This is only the sieve
                    // for a list that repeats itself.
                    notes.actionItems = ActionItemScan.merge(notes.actionItems, [])
                    // The step to its moment. Named as the page will show it
                    // after the naming below, so "you" meets "you".
                    notes.actionItems = MeetingEvidence.attach(
                        notes.actionItems,
                        to: paragraphs.map { MeetingEvidence.Line(start: $0.start, who: $0.speaker.isYou ? "you" : "", text: $0.text) })
                    // The voices the meeting itself named, through the gate.
                    let before = names
                    names = TranscriptNaming.apply(TranscriptNaming.parse(reply), to: names, clusters: speakers,
                                                   transcript: transcript, attendees: invited, youName: youName)
                    // The same rule for a name the transcript gave; the
                    // notes are written, so it can only take a name away.
                    names = LateJoiners.apply(segments: segments, names: names, joins: joins, canSplit: false).names
                    if names != before {
                        notes = TranscriptNaming.named(notes, from: before, to: names)
                        transcript = Timeline.format(paragraphs, names: names)
                        record.speakerNames = names.names
                    }
                    // Names, "you" or plainly nobody — never a voice's number,
                    // and an owner only as sure as the meeting makes it.
                    notes = NotesContract.enforce(notes, names: names, transcript: transcript,
                                                  invited: invited, youName: youName)
                    // Merged, to-dos an owned item covers taken out, and in
                    // reading order — the owner's first (`NextSteps`). After
                    // the contract, which is what turns the owner's own name
                    // into "you".
                    notes = NextSteps.settle(notes)
                    record.notes = notes
                    record.summarised = true
                    var footer = [drift.note, pauses.note] + warnings + extraWarnings
                    // The audio outlived the delete setting: say so where
                    // the notes are read. The same sentence goes into
                    // `meeting.json` for the Meetings pane.
                    if keepingAudio, let suspicion { footer.append("Audio " + suspicion.keptReason) }
                    footer.append("Transcript: transcript.txt in this folder. Notes written by your AI from the transcript; check anything that matters.")
                    pendingSummary = (folder.appendingPathComponent("summary.md"),
                                      notes.markdown(date: startedAt, duration: duration,
                                                     bookmarks: bookmarks, captures: captures, footer: footer))
                    message = "Notes written."
                } else {
                    // What actually came back, in the record. "the brain's
                    // reply was not notes" is what the 16:10 meeting on
                    // 2026-09-08 was left with, and it named nothing: not
                    // the reply, not how long it took (fifteen seconds for
                    // a 60 KB transcript, which is an error returning, not
                    // a model reading), not whether anything was retried.
                    // The gateway's own log had the answer — a claude-code
                    // session retired sixteen minutes earlier — and nothing
                    // in the meeting's record pointed at it.
                    record.summaryFailure = "the brain's reply was not notes: " + NotesRequest.excerpt(reply)
                    message = "Transcript saved. Your AI did not return usable notes."
                }
            } catch {
                record.summaryFailure = "brain unavailable: \(error.localizedDescription)"
                message = "Transcript saved. Your AI was not reachable, so there are no notes."
            }
        } else {
            record.summaryFailure = "brain unavailable"
            message = "Transcript saved. Your AI is not connected, so there are no notes."
        }

        let recordURL = folder.appendingPathComponent("meeting.json")

        // One owner for the record, from here down.
        //
        // When `finish` misses its deadline the app has already written a
        // record, told the user "Writing the notes took too long", listed
        // the meeting and kept the audio. This call is the one that missed
        // it, arriving with a summary request that was cancelled underneath
        // it — a strictly worse record — and it must not replace what the
        // user is looking at, nor delete recordings the fallback kept, nor
        // drop the `incomplete` flag. Nothing above this line has touched
        // the disk.
        guard claim?.claim() ?? true else {
            return Outcome(record: record, summaryURL: nil, recordURL: recordURL,
                           message: "The notes finished after the meeting had already been saved; "
                                  + "the record on disk is the one you were shown.",
                           wroteRecord: false)
        }

        // The transcript on disk was written by the live pass with numbered
        // labels; rewrite it only when there is a name to put in it, so a
        // meeting nobody could be named in never has its file touched here.
        if names.hasNames || refined, !segments.isEmpty {
            let url = folder.appendingPathComponent(record.transcriptFile)
            try? (transcript + "\n").write(to: url, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        if let pendingSummary {
            do {
                try pendingSummary.markdown.write(to: pendingSummary.url, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                       ofItemAtPath: pendingSummary.url.path)
                record.summaryFile = "summary.md"
            } catch {
                record.summaryFailure = "could not write summary.md: \(error.localizedDescription)"
                message = "Transcript saved, but the notes could not be written."
            }
        }

        // Deleting the audio is the privacy default and it is right for a
        // meeting that worked. It is exactly wrong for one that produced
        // almost no transcript: then the recording is the only evidence of
        // why, and the first real meeting deleted it — 95 seconds of
        // talking, one line, and nothing left to look at. Evidence has to
        // survive the case where it is needed most.
        //
        // `levels` is the second half of that: the rate rule cannot see a
        // meeting whose far end transcribed forty lines while the
        // microphone carried audio and produced none. Nil levels — an older
        // meeting, a crash, any path that never measured them — leave the
        // rate rule deciding on its own, exactly as before.
        // And only once `summary.md` is on disk: if it could not be written,
        // the recording is what the notes can be made from again.
        if deleteRecordings, record.summarised, record.summaryFile != nil {
            if keepingAudio, let suspicion {
                record.recordingsKeptReason = suspicion.keptReason
                message += " " + suspicion.uiNote
            } else {
                // Past the ceiling the setting wins — but not silently:
                // somebody who goes looking for the recording of a meeting
                // that plainly went wrong has to find out that it is gone
                // and why, rather than concluding the rule never fired.
                if MeetingAudioJanitor.removeAudio(in: folder) {
                    if let suspicion {
                        record.recordingsDeletedNote = suspicion.deletedAnywayReason
                        message += " " + suspicion.deletedAnywayUiNote
                    }
                    record.recordingsDeleted = true
                } else {
                    message += " The recording could not be deleted, so it is still in the meeting's folder."
                }
            }
        }

        if let data = try? record.json() {
            try? data.write(to: recordURL)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recordURL.path)
        }
        return Outcome(record: record,
                       summaryURL: record.summaryFile.map { folder.appendingPathComponent($0) },
                       recordURL: recordURL, message: message)
    }
}
