import AppKit
import Foundation
import MoeMeeting

/// A meeting's requests to the brain, over the same
/// `POST /v1/chat/completions` the conversation and the dictation polisher
/// use, on sessions of their own so they never share a transcript with the
/// chat.
///
/// # Why there is more than one session
///
/// A meeting asks the brain five different things: action items every
/// minute, a recap when you come back, a caption for a screenshot, the
/// notes at the end, and — if it is switched on — a request to send those
/// notes to Telegram. All five used one `HermesMeetingBrain` with one
/// session id, which meant one conversation.
///
/// That is what broke the notes. The action scan runs about sixty times an
/// hour, and its whole prompt is *reply with `{"actions":[…]}` and nothing
/// else*. By the end of a long meeting the session has been told that sixty
/// times, and when the notes request arrives — a different prompt asking
/// for a six-key object — the model answers in the shape it has been
/// answering in all hour. `MeetingNotes.parse` rejects it, the record says
/// "the brain's reply was not notes", and an hour-long meeting has none.
///
/// Measured on 2026-09-08's 16:10 transcript, against this Mac's own
/// gateway, same prompt, same model:
///
///   * **on the meeting session** — 11.6 s, and the reply is
///     `{"actions":[{"who":…,"what":…,"when":…}]}`: the *scan's* format,
///     for a request that never mentioned actions;
///   * **on a fresh session** — 64.7 s, and the reply is the notes.
///
/// The eleven seconds are the tell, and they match the original failure
/// exactly: that meeting stopped at 21:12:30 and was recorded as having no
/// notes at 21:12:45. It was never a timeout or a dead child. The model was
/// answering the wrong question, quickly, because it had been asked that
/// question sixty times.
///
/// So each purpose gets its own session id. The notes get a **fresh** one
/// per request: the whole transcript is in the prompt, there is nothing to
/// carry over, and nothing may leak in.
final class HermesMeetingBrain: MeetingBrain, @unchecked Sendable {

    /// The five conversations and how their sessions are derived live in
    /// `MoeMeeting/MeetingBrainSessions.swift`, where they are testable.
    typealias Purpose = MeetingBrainPurpose

    private let endpoint: HermesEndpoint
    /// The model this purpose runs on: the provider's cheapest for the
    /// recurring jobs, the person's choice for the notes
    /// (`MeetingBrainPurpose.usesCheapestModel`).
    private let brain: BrainSelection
    /// The person's own choice, for when the cheap model is refused.
    private let chosen: BrainSelection
    private let session: URLSession
    private let purpose: Purpose
    /// Held only for the continuous purposes; nil means mint one per call.
    private let fixedSessionID: String?

    /// `meetingID` keeps one meeting's recurring sessions apart from the
    /// next meeting's, so an hour of last week's action items is not still
    /// in the conversation.
    init(config: Config, purpose: Purpose, meetingID: String) {
        endpoint = HermesEndpoint(config: config)
        chosen = BrainSelection(config: config)
        brain = purpose.usesCheapestModel ? .cheapest(config: config) : chosen
        self.purpose = purpose
        let cfg = HermesEndpoint.sessionConfiguration()
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 180
        session = URLSession(configuration: cfg)
        fixedSessionID = purpose.isContinuous
            ? MeetingBrainSession.id(meetingID: meetingID, purpose: purpose)
            : nil
    }

    private var sessionID: String { fixedSessionID ?? UUID().uuidString.lowercased() }

    func complete(system: String, user: String) async throws -> String {
        try await complete(system: system, user: user, image: nil)
    }

    /// The same request with a picture attached (a meeting screenshot to
    /// caption). `image` nil is exactly `complete(system:user:)`.
    func complete(system: String, user: String, image: ImageAttachment?) async throws -> String {
        let images = image.map { [$0] } ?? []
        var (data, status) = try await send(system: system, user: user, images: images, via: brain)
        // The cheap model is a table entry, not a promise the account serves
        // it (an API key without access to that model, a ChatGPT plan that
        // lists a different small one). A refusal costs one retry on the
        // person's own model, never the scan.
        if status != 200, brain != chosen, purpose.mayFallBackToChosenModel {
            Log.write("meeting: \(purpose.rawValue) on \(brain.model) answered HTTP \(status); "
                      + "retrying on \(chosen.model)")
            (data, status) = try await send(system: system, user: user, images: images, via: chosen)
        }
        guard status == 200 else { throw MeetingSessionError("the brain answered HTTP \(status)") }
        guard let text = DictationPolisher.content(from: data) else {
            throw MeetingSessionError("the brain's reply was unreadable")
        }
        // Hermes sends its failed-turn notices as the reply itself, with a
        // 200. Every meeting caller (captions, notes, transcript edits,
        // recaps) comes through here, so this is the one place a notice is
        // turned into the error it is — on 2026-12-09 two screenshot
        // captions were "⚠ Processing completed but no response was
        // generated…" word for word.
        if HermesErrorReply.matches(text) {
            throw MeetingSessionError("the brain answered with a failed-turn notice, not a reply: "
                                      + String(text.prefix(80)))
        }
        return text
    }

    private func send(system: String, user: String, images: [ImageAttachment],
                      via selection: BrainSelection) async throws -> (Data, Int) {
        let req = endpoint.chatRequest(sessionID: sessionID, sessionKey: purpose.sessionKey,
                                       system: system, user: user, stream: true, brain: selection,
                                       images: images,
                                       origin: nil)   // other people's words: never live
        let (data, response) = try await session.data(for: req)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// The voiceprint Moe already keeps for "was that you who said Hey Moe?",
/// asked a different question: which of the voices in this room is yours
/// (`MeetingTranscriber.diarizeRoom`). Its own instance of `OwnerVoice`, so
/// a meeting never waits on, or disturbs, the one the voice engine holds;
/// both read the same file. Nil whenever there is no enrolment worth the
/// name, and then every voice in the room is numbered.
struct MeetingOwnerVoiceprint: MeetingOwnerVoice {
    private let voice = OwnerVoice()
    func score(_ samples16k: [Float]) async -> Float? {
        try? await voice.load()
        return await voice.score(samples16k)
    }
}

struct MeetingSessionError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    init(_ d: String) { description = d }
    var errorDescription: String? { description }
}

/// One meeting from start to notes: the recorder, the live transcriber on
/// a 30 s clock, the summary at the end. Owned by `Conductor`, which holds
/// the published state; this is the part that touches audio and files.
@MainActor
final class MeetingSession {

    let folder: URL
    let recorder: MeetingRecorder
    let transcriber: MeetingTranscriber
    private var ticker: Task<Void, Never>?
    private var levelTimer: Timer?
    /// Latest levels, for the Meetings pane.
    private(set) var systemDb: Float = -200
    private(set) var micDb: Float = -200
    /// The 15 s "levels mic -52 dBFS, system -∞" line. `ChannelHealth`
    /// answers a boolean and the first real meeting proved that is not
    /// enough to tell quiet speech from a dead device.
    private var levelLog = LevelLog()
    /// The per-channel line and the wrong-channel check are each logged
    /// once: the first after the canceller has settled, the second late
    /// enough that a pause between sentences cannot be mistaken for a dead
    /// channel. See `MicChannelWatch`.
    private var channelWatch = MicChannelWatch()
    /// The last per-channel report, kept because `recorder.stop()` releases
    /// the microphone and with it the measurement — and the keep-audio
    /// decision at the end of `finish` needs it *after* the stop.
    private var micChannels: ChannelReport?
    /// The recording itself is over (`stopRecording`): the microphone and
    /// the call audio are let go, the files are closed. The notes are not
    /// written yet — that is `finish`, and it can take minutes.
    private(set) var recordingStopped = false
    /// What the microphone was, read in `stopRecording` because the stop
    /// takes the device's description with it; `finish` logs it later.
    private var stoppedOnWireless = false
    private var stoppedEchoCancelling = false
    /// `finish` has begun. Before it, a quit still leaves an "incomplete"
    /// record (`abandon`) even though the recorder has already stopped.
    private var finishBegan = false
    /// True once the tap has delivered a buffer. Stays false without the
    /// System Audio Recording grant — macOS delivers nothing rather than
    /// an error — or while the call app is silent.
    private(set) var tapDelivering = false
    /// "mic silent" / "no meeting audio" after 20 s of quiet on a channel.
    private(set) var health = ChannelHealth()
    private(set) var healthLine = ""
    /// Whether the call-audio stream is carrying anything at all, and what
    /// to do when it is not (`TapWatch`). Two of the three meetings on
    /// 2026-09-08 recorded an hour of digital silence on this stream and
    /// nothing in the app noticed.
    private var tapWatch = TapWatch()
    private var micWatch = MicWatch()
    /// Nothing could bring the call audio back. The island says so; it
    /// stays set for the rest of the meeting.
    private(set) var tapIsDead = false
    /// Called once, when that happens.
    var onTapDead: (() -> Void)?
    /// "Not on this computer" (`OffDevice`): what to do when only the
    /// microphone is hearing a conversation. Settings › Meeting Capture.
    var offDevicePolicy: OffDevicePolicy = .ask
    /// Where the conversation is, once the person said (or the setting
    /// did). Nil until then — and on every ordinary call.
    private(set) var place: MeetingPlace?
    private var offDeviceWatch = OffDeviceWatch()
    /// When the call window was last seen (`CallSpeakerRecorder`), in
    /// meeting seconds: a call on this Mac is present.
    private var callWindowSeenAt: Double?
    /// Whether a call app holds the microphone right now (the detector's
    /// answer, from `Conductor`). Nil: nothing to ask.
    var callAppNow: (() -> Bool)?
    /// Called once, when Moe should ask "What's happening?".
    var onAskPlace: (() -> Void)?
    /// Called when the place is settled, by the person or the setting.
    var onPlace: ((MeetingPlace) -> Void)?
    /// In a room or on a phone call: which microphone lines are the
    /// person's own voice so far (`LiveOwnerCheck`). Everything else on
    /// the microphone is "Someone" live.
    private(set) var liveOwner = LiveOwnerCheck()
    var onLiveOwner: ((LiveOwnerCheck) -> Void)?
    private var checkingOwner = false
    /// The call side, or the microphone, carried audio and then stopped,
    /// and the repairs did not bring it back: the sentence for the island.
    var onAudioLost: ((String) -> Void)?
    private(set) var bookmarks: [Bookmark] = []
    /// Who the calendar said was invited, read once at start (Phase B).
    /// Empty when there is no event, no attendees, or no Calendar access —
    /// and then nothing downstream changes.
    var attendees: [MeetingAttendee] = []
    /// Screenshots and clips taken during the meeting (Phase D), handed
    /// over by `Conductor` before `finish` so they land in the record.
    var captures: [CaptureRecord] = []
    /// "Zoom", when the meeting was started from the call offer.
    var callApp: String?
    /// The same app's bundle id: the call window read first.
    var callAppBundleID: String? {
        didSet { callSpeakers?.preferredBundleID = callAppBundleID }
    }
    /// Reads who is lit in the call window into `speaker-lights.ndjson`
    /// (`CallSpeakerReader`). Nil before `start`.
    private var callSpeakers: CallSpeakerRecorder?
    /// The owner's name on this call's own tile, once it has lit.
    var callOwnerName: String? { callSpeakers?.ownerName }
    /// What the calendar calls this meeting, read with the attendees.
    var eventTitle: String?
    /// The event's iCalendar UID, for "share this series" rules.
    var calendarSeries: String?
    /// Who owns this meeting's `meeting.json`. Two things can write it —
    /// `finish` and, when `finish` misses its deadline,
    /// `transcriptOnlyOutcome` — and only the first of them may.
    let recordClaim = RecordClaim()
    /// Settings › "Remember the voices you name".
    var rememberVoices = true
    /// Beside the owner's own voiceprint, and like it never synced.
    nonisolated static var voiceBookFile: URL {
        Config.homeDir.appendingPathComponent("voice", isDirectory: true)
            .appendingPathComponent("people-voices.json")
    }
    /// A meeting's named voices into the book. Also called when a voice is
    /// named or corrected on the meeting's page.
    nonisolated static func rememberVoices(in record: MeetingRecord) {
        let loaded = VoiceBook.load(voiceBookFile)
        // Audited before and after: a polluted sample is moved aside (never
        // deleted) and an entry that is two people is held out.
        var book = loaded.audited().book
        let learned = book.learn(from: record)
        let (audited, findings) = book.audited()
        book = audited
        guard book != loaded else { return }
        book.save(voiceBookFile)
        let held = findings.filter(\.held).count, moved = findings.map(\.quarantined).reduce(0, +)
        Log.write("meeting: voices remembered — \(learned.joined(separator: ", ")) (\(book.people.count) known"
                  + (held + moved > 0 ? "; \(moved) sample(s) set aside, \(held) held out" : "") + ")")
    }
    nonisolated static func forgetVoices() {
        try? FileManager.default.removeItem(at: voiceBookFile)
        Log.write("meeting: every remembered voice forgotten")
    }
    nonisolated static var knownVoices: [String] { VoiceBook.load(voiceBookFile).people.map(\.name).sorted() }

    var onTimeline: (([Segment]) -> Void)?
    /// The words being said now, not yet a settled line (`onPreview`).
    var onPreview: (([Segment]) -> Void)?
    /// The timeline for the panel (`MeetingTranscriber.liveTimeline`).
    var onShown: (([Segment]) -> Void)?
    /// The health line changed.
    var onHealth: ((String) -> Void)?
    /// The call window has moved on to a different call (`CallSwitch`):
    /// this meeting should end there and the next begin. On the main actor.
    var onCallSwitched: ((CallSwitch.Switch) -> Void)?
    /// The readable copy of the transcript (`MeetingTranscriptCleaner`); nil runs
    /// the meeting without one.
    var cleaner: MeetingTranscriptCleaner?

    init(base: URL, asr: MeetingAsr, diarizer: MeetingDiarizer?) throws {
        folder = try MeetingRecorder.makeFolder(base: base)
        recorder = MeetingRecorder(folder: folder)
        transcriber = MeetingTranscriber(folder: folder, asr: asr, diarizer: diarizer)
        transcriber.ownerVoice = MeetingOwnerVoiceprint()
        transcriber.onUpdate = { [weak self] segments in
            // What the panel draws: the same lines without the echoes a
            // loudspeaker call leaves on the microphone. Everything that
            // keeps its place in the timeline by counting reads the plain
            // one, which only ever grows.
            let shown = self?.transcriber.liveTimeline ?? segments
            if let cleaner = self?.cleaner { Task { await cleaner.offer(segments) } }
            Task { @MainActor in
                self?.onTimeline?(segments)
                self?.onShown?(shown)
            }
        }
        transcriber.onPreview = { [weak self] segments in
            Task { @MainActor in self?.onPreview?(segments) }
        }
    }

    func start() throws {
        try recorder.start()
        Log.write("meeting: recording to \(folder.lastPathComponent)")
        // Which devices were actually opened. A meeting that hears nothing
        // is nearly always the wrong one — the default input having quietly
        // become a Continuity mic on a phone in another room, a headset
        // asleep — and until now nothing anywhere said which device this
        // was, so a near-silent recording could not be diagnosed at all.
        Log.write("meeting: mic \(recorder.micDescription)")
        // The first second and a half of the microphone is muted because
        // the echo canceller is still converging and the far end leaks in
        // at full level. With no canceller running there is nothing to
        // wait for, and the mute simply ate the first words of the meeting
        // ("All right, testing if" on 2026-12-02).
        if !recorder.isEchoCancelling { transcriber.micWarmUpSeconds = 0 }
        Log.write("meeting: system tap on \(recorder.tapDescription)")
        // Who is speaking, from the call window itself. Its own queue and
        // its own deadlines: nothing about the recording waits on it.
        let speakers = CallSpeakerRecorder(folder: folder, epoch: recorder.epoch)
        speakers.preferredBundleID = callAppBundleID
        // Every read is on the reader's one queue, so the rule's state
        // is only ever touched there.
        let calls = CallSwitchBox()
        speakers.onCallSeen = { [weak self] platform, url, t in
            if platform != nil { Task { @MainActor in self?.callWindowSeenAt = t } }
            let key = platform.map { CallSwitch.key(platform: $0, url: url) }
            guard let decided = calls.observe(key, at: t) else { return }
            Log.write("meeting: the call window moved from \(decided.from) to \(decided.to) — "
                      + "\(decided.from) last seen at \(Timeline.clock(decided.lastSeenOld)), "
                      + "\(decided.to) seen for \(Int(CallSwitch.holdSeconds)) s by \(Timeline.clock(decided.decidedAt))")
            Task { @MainActor in self?.onCallSwitched?(decided) }
        }
        speakers.start()
        callSpeakers = speakers
        // A change of headphones mid-call: the tap follows it at once.
        recorder.onOutputChange = { line in Log.write("meeting: \(line)") }
        let recorder = self.recorder
        let transcriber = self.transcriber
        if let line = recorder.noteRoute() { Log.write("meeting: \(line)") }
        transcriber.isolatedRanges = { [weak recorder] in recorder?.isolatedRanges ?? [] }
        transcriber.exposedRanges = { [weak recorder] in recorder?.exposedRanges ?? [] }
        ticker = Task.detached(priority: .utility) { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                // Two seconds, not five. The poll adds to the window's own
                // wait — a full window can sit finished for the rest of the
                // interval before anyone asks for it — so a 5 s poll on top
                // of a 30 s window was up to 35 s before a line appeared.
                // A tick with no full window does almost nothing: it compares
                // two frame counts and returns.
                //
                // Half a second since 2026-12-02: a tick is now also what
                // shows the words being said and settles a line at its
                // pause, so it is the pace the transcript moves at.
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { break }
                ticks += 1
                if ticks % 4 == 0, let line = recorder.noteRoute() { Log.write("meeting: \(line)") }
                await transcriber.tick(available: { recorder.frames($0) }, url: { recorder.url($0) })
                await self?.checkOwnerLive()
            }
        }
        // Ten times a second, because the meters report the rms since the
        // last drain: draining once a second averages a 100 ms word into
        // 900 ms of silence and loses 10 dB of it.
        //
        // And one drainer only. Not because two would each see half the
        // audio — they would not; `LevelMeter.drain` accumulates and
        // resets, so every sample reaches exactly one drain and none is
        // lost — but because a second drainer makes the interval behind
        // every reading unpredictable. A "one second" reading becomes
        // whatever was left since the other timer's last 100 ms drain, and
        // an interval you cannot state is a level you cannot compare
        // against a floor or write in a log.
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let l = self.recorder.levels()
                self.systemDb = l.systemDb
                self.micDb = l.micDb
                self.callSpeakers?.noteSystemLevel(l.systemDb)
                self.tapDelivering = self.recorder.tapIsDelivering
                let now = self.recorder.elapsed
                self.health.observe(micDb: l.micDb, systemDb: l.systemDb, at: now)
                if let levels = self.levelLog.observe(micDb: l.micDb, systemDb: l.systemDb, at: now) {
                    Log.write("meeting: \(levels)")
                }
                let channels = self.recorder.micChannelReport()
                if let channels { self.micChannels = channels }
                // A microphone that has gone quiet under a running engine
                // is rebuilt rather than reported: "mic silent" for an hour
                // is what this line used to be the only answer to.
                if let rebuilt = self.recorder.micWatchdog() {
                    Log.write("meeting: \(rebuilt)")
                }
                if !self.recorder.isPaused,
                   let since = self.micWatch.observe(micQuiet: self.health.micSilent(at: now),
                                                     callSounding: !self.health.systemSilent(at: now),
                                                     micRestarts: self.recorder.mic?.restarts ?? 0,
                                                     at: now) {
                    let at = self.health.lastMicSound ?? since
                    Log.write("meeting: microphone silent since \(Timeline.clock(at)) after a restart "
                              + "— telling the user at \(Timeline.clock(now))")
                    self.onAudioLost?(MicWatch.lostNotice(since: Timeline.clock(at)))
                }
                self.watchTheTap(at: now)
                self.watchForOffDevice(at: now)
                for line in self.channelWatch.observe(channels, at: now) {
                    Log.write("meeting: mic \(line)")
                }
                let line = self.health.status(at: now, paused: self.recorder.isPaused)
                if line != self.healthLine {
                    self.healthLine = line
                    if !line.isEmpty { Log.write("meeting: \(line) at \(Timeline.clock(now))") }
                    self.onHealth?(line)
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        levelTimer = t
    }

    /// Is the call-audio stream carrying anything, and if not, repair it.
    ///
    /// Called from the level timer, but only once a second: the two facts
    /// it needs are the sink's cumulative sound flag (free) and Core
    /// Audio's process list (cached at 1.2 s by `ProcessList.Signals`, and
    /// there is no point asking faster than it refreshes).
    ///
    /// Off the record the whole question is meaningless — both sinks are
    /// writing deliberate silence — so the clock is not fed at all.
    private func watchTheTap(at now: Double) {
        guard !recorder.isPaused, now - lastTapCheck >= 1 else { return }
        // Nothing is meant to come out of this Mac: there is no call audio
        // to miss.
        guard !(place?.isOneMicrophone ?? false) else { return }
        lastTapCheck = now
        let action = tapWatch.observe(
            // "Has not sounded for twenty seconds" is enough to try the
            // repairs; "has never carried a value at all" is what may
            // interrupt the person. See TapWatch — the two grades are the
            // difference between the 10:20 meeting (1.2 s of sound in
            // 2,126) and the 16:10 one (59 million exact zeros).
            systemQuiet: health.systemSilent(at: now),
            systemEverSounded: recorder.systemHasSound,
            somethingIsPlaying: OutputActivity.othersPlaying(),
            echoCancelling: recorder.isEchoCancelling,
            // Nothing has been said into the microphone yet, so there is
            // nothing to be misattributed and nothing worth interrupting
            // for. Five seconds of it, so a chair scraping is not speech.
            micHasSpeech: health.micSoundSeconds >= 5,
            // Someone in the room is talking right now — the person is in a
            // conversation the call side has stopped carrying.
            micSoundingNow: !health.micSilent(at: now),
            at: now)
        switch action {
        case .none:
            return
        case .dropEchoCancellation:
            if let line = recorder.dropEchoCancellation() {
                Log.write("meeting: no call audio at \(Timeline.clock(now)) — \(line)")
            }
        case .rebuildTap:
            Log.write("meeting: no call audio at \(Timeline.clock(now)) — \(recorder.rebuildTap())")
        case .reportDead:
            tapIsDead = true
            Log.write("meeting: call audio never arrived (echo cancellation dropped, tap rebuilt "
                      + "\(tapWatch.rebuildCount)×) — telling the user at \(Timeline.clock(now))")
            onTapDead?()
        case .reportLost(let since):
            // The last time the call side carried sound is the honest
            // "stopped at"; the watch only saw the quiet once it was 20 s old.
            let at = health.lastSystemSound ?? since
            Log.write("meeting: call audio stopped at \(Timeline.clock(at)) and did not come back "
                      + "(echo cancellation dropped, tap rebuilt \(tapWatch.rebuildCount)×) — "
                      + "telling the user at \(Timeline.clock(now))")
            onAudioLost?(TapWatch.lostNotice(since: Timeline.clock(at)))
        }
    }

    private var lastTapCheck: Double = -1

    /// Is this a conversation only the microphone hears — people in the
    /// room, a phone call on the person's phone? Once a second; asks once
    /// (`OffDeviceWatch`), or settles it by the setting without asking.
    private func watchForOffDevice(at now: Double) {
        guard place == nil, !recorder.isPaused, now - lastOffDeviceCheck >= 1 else { return }
        lastOffDeviceCheck = now
        let windowSeen = callWindowSeenAt.map { now - $0 < 5 } ?? false
        let present = windowSeen || (callAppNow?() ?? false) || OutputActivity.othersPlaying()
        guard offDeviceWatch.observe(at: now, micSoundSeconds: health.micSoundSeconds,
                                     callSoundSeconds: health.systemSoundSeconds, callPresent: present)
        else { return }
        if let decided = offDevicePolicy.place {
            Log.write("meeting: only the microphone hears this at \(Timeline.clock(now)) — "
                      + "\(decided.rawValue), by the setting")
            setPlace(decided)
        } else {
            Log.write("meeting: only the microphone hears this at \(Timeline.clock(now)) — asking where it is")
            onAskPlace?()
        }
    }

    private var lastOffDeviceCheck: Double = -1

    /// One microphone line a tick, oldest first: is it the person's voice?
    /// Only in a room or on a phone call, and only with a voiceprint to
    /// compare against; without one every line stays "Someone" until the
    /// after-call pass, which is the honest answer.
    private func checkOwnerLive() async {
        guard place?.isOneMicrophone == true, !checkingOwner, let voice = transcriber.ownerVoice,
              let line = liveOwner.next(transcriber.liveTimeline) else { return }
        checkingOwner = true
        defer { checkingOwner = false }
        let from = Int(line.start * meetingSampleRate)
        let count = Int(min(line.end - line.start, LiveOwnerCheck.longest) * meetingSampleRate)
        let url = recorder.url(.mic)
        let samples = await Task.detached(priority: .utility) { try? Wav.readFrames(url, from: from, count: count) }.value
        let score: Float? = if let samples, !samples.isEmpty { await voice.score(samples) } else { nil }
        let before = liveOwner.heard.count
        liveOwner.record(line, score: score)
        if liveOwner.heard.count != before { onLiveOwner?(liveOwner) }
    }

    /// Where the conversation is: the person's answer, or the setting's.
    ///
    /// In a room or on a phone, everything Moe does for a call on this Mac
    /// is turned off, because each of those reads something that is not
    /// there: the call window (there is none — or it is a different call),
    /// echo cancellation (nothing comes out of the Mac to cancel, and its
    /// gain control flattens a phone's speaker), and the warning about
    /// call audio that never arrived (it never will). The transcriber is
    /// told, so the live transcript stops saying "You" for every voice
    /// and the after-call pass tells the voices apart.
    func setPlace(_ new: MeetingPlace) {
        offDeviceWatch.settle()
        guard place != new else { return }
        place = new
        transcriber.place = new
        if new.isOneMicrophone {
            callSpeakers?.stopSoon()
            if let line = recorder.dropEchoCancellation() { Log.write("meeting: \(line)") }
        }
        Log.write("meeting: place is \(new.rawValue) at \(Timeline.clock(recorder.elapsed))")
        onPlace?(new)
    }

    var elapsed: Double { recorder.elapsed }
    var isPaused: Bool { recorder.isPaused }

    /// "Note this": a timestamp; the label comes from the transcript at the end.
    func addBookmark() {
        let t = recorder.elapsed
        bookmarks.append(Bookmark(time: t))
        Log.write("meeting: bookmark at \(Timeline.clock(t))")
    }

    /// Off the record. Nothing of the stretch is kept — silence goes to
    /// disk, the recogniser sees nothing, the record notes the gap.
    func setPaused(_ paused: Bool) {
        if paused { recorder.pause() } else { recorder.resume() }
        Log.write("meeting: \(paused ? "off the record" : "back on the record") at \(Timeline.clock(recorder.elapsed))")
    }

    /// End the recording, and nothing else: the live pass stops, the
    /// microphone and the call audio are let go and the files are closed.
    /// Synchronous and idempotent, so `Conductor` can call it the moment
    /// Stop is pressed and hand the microphone back to the voice ("Hey
    /// Moe", the talk key) while the notes are written — everything after
    /// this in `finish` reads the files on disk, never the device.
    func stopRecording() {
        guard !recordingStopped else { return }
        recordingStopped = true
        ticker?.cancel(); ticker = nil
        levelTimer?.invalidate(); levelTimer = nil
        // Before the stop: it releases the microphone, and the per-channel
        // measurement goes with it.
        if let channels = recorder.micChannelReport() { micChannels = channels }
        // Read before the stop, too: which microphone it was goes with it.
        let transport = AudioDevices.defaultInput()?.transport ?? ""
        stoppedOnWireless = transport.localizedCaseInsensitiveContains("wireless")
            || transport.localizedCaseInsensitiveContains("bluetooth")
        stoppedEchoCancelling = recorder.isEchoCancelling
        recorder.stop()
    }

    /// `stopRecording`, then the call window's speaker lights closed, so
    /// the lights file is finished before the notes read it.
    func stopCapture() async {
        stopRecording()
        await callSpeakers?.stop()
    }

    /// Stop capture (if `stopRecording` has not already), finish the
    /// transcript, write the notes.
    ///
    /// `onCaptureStopped` is called as soon as the microphone, the call
    /// audio and the call window are let go — seconds in, long before the
    /// notes — so the next call can start recording while these are
    /// written.
    func finish(brain: MeetingBrain?, summarise: Bool, deleteRecordings: Bool,
                liveActions: [MeetingNotes.ActionItem] = [],
                onCaptureStopped: (() -> Void)? = nil) async -> MeetingSummary.Outcome {
        let claim = recordClaim
        finishBegan = true
        await stopCapture()
        onCaptureStopped?()
        let wireless = stoppedOnWireless
        let echoCancelling = stoppedEchoCancelling
        let dropouts = echoCancelling ? recorder.micDropouts.onlyStalls : recorder.micDropouts
        if dropouts.count > 0 {
            Log.write(String(format: "meeting: microphone dropped out %d time(s), %.1f s in all%@",
                             dropouts.count, dropouts.seconds, wireless ? " (wireless)" : ""))
        }
        let dropoutNote = dropouts.note(headset: wireless)
        let drift = recorder.drift
        Log.write("meeting: stopped after \(Timeline.clock(recorder.elapsed)); "
                  + "system \(recorder.frames(.system)) frames, mic \(recorder.frames(.mic)) frames"
                  + (drift.isNoteworthy ? "; \(drift.note)" : ""))
        // What the meters saw of each stream over the whole meeting.
        // Logged because the bar it is judged against — a twentieth of the
        // meeting — is reasoned rather than measured: the one call where
        // somebody sits silent and types settles it, and this line is where
        // that answer is read off.
        let evidence = ChannelEvidence(health: health, micChannels: micChannels)
        Log.write("meeting: \(evidence.line(duration: recorder.elapsed))")
        let recorder = self.recorder
        let pauses = recorder.pauses
        // How many voices the after-call grouping may find: the people the
        // call window listed, else the invite, plus one.
        transcriber.speakerLimit = OfflineDiarization.speakerLimit(
            roster: OfflineDiarization.rosterCount(SpeakerLightLog.load(folder: folder)),
            invited: attendees.count)
        // The live readable copy stops here: the after-call pass is about to
        // hand over its final lines, and `cleaner.finish` cleans those.
        await cleaner?.endLive()
        let segments = await transcriber.finish(available: { recorder.frames($0) }, url: { recorder.url($0) },
                                                pauses: pauses)
        if let line = transcriber.roomLine { Log.write("meeting: \(line)") }
        for line in transcriber.afterCallLines { Log.write("meeting: \(line)") }
        let outcome = await MeetingSummary.write(
            folder: folder, segments: segments, startedAt: recorder.epoch, duration: recorder.elapsed,
            drift: drift, warnings: transcriber.warnings + [dropoutNote].compactMap { $0 },
            bookmarks: bookmarks, pauses: pauses,
            liveActions: liveActions, attendees: attendees, youName: Self.ownerName(),
            eventTitle: eventTitle, calendarSeries: calendarSeries, room: transcriber.room, oneVoice: transcriber.oneVoice,
            place: place,
            // Who the phone call was with, from the Mac's own call history:
            // offered on the page, never set.
            caller: place == .phone ? PhoneCallHistory.caller(start: recorder.epoch, duration: recorder.elapsed) : nil,
            voiceprints: transcriber.voiceprints, voiceBook: rememberVoices ? Self.voiceBookFile : nil,
            captures: captures, callApp: callApp,
            brain: brain, summarise: summarise, deleteRecordings: deleteRecordings,
            // Without this the keep-audio rule cannot tell a microphone
            // that carried audio and transcribed nothing — evidence, keep
            // it — from a webinar the user listened to in silence, where
            // the recording is other people's voices held against the
            // setting that promised to delete them.
            levels: evidence,
            claim: claim)
        guard outcome.wroteRecord else {
            Log.write("meeting: finish came back after the deadline had been answered; "
                      + "nothing written, the record on disk stands")
            return outcome
        }
        Log.write("meeting: \(outcome.message) (\(segments.count) lines, speakers \(outcome.record.speakers))")
        // After the notes, never before them: the readable copy is for
        // reading, and the notes do not wait on it.
        if let cleaner { Task.detached { await cleaner.finish() } }
        let named = outcome.record.speakerNames.compactMap(\.name)
        if !named.isEmpty { Log.write("meeting: named — \(named.joined(separator: ", "))") }
        if let line = outcome.record.voiceLine { Log.write("meeting: \(line)") }
        if let line = outcome.record.lightsLine { Log.write("meeting: \(line)") }
        if rememberVoices { Self.rememberVoices(in: outcome.record) }
        return outcome
    }

    /// How long `finish` gets before the app stops waiting for it.
    ///
    /// Nothing inside it has a timeout of its own except the summary
    /// request: loading the speech model, recognising the tail and
    /// diarizing the whole system stream do not. If one of them never
    /// returns, the meeting parks at `.stopping` and the panel says
    /// "Writing your notes…" for as long as the app runs, with no way out
    /// and no notes.
    ///
    /// It has to scale with the recording, because diarization's cost is
    /// proportional to it; the arithmetic and the reasoning are in
    /// `MeetingFinishBudget`, where they can be tested.
    static func finishDeadline(recorded duration: Double) -> Double {
        MeetingFinishBudget.seconds(recorded: duration)
    }

    /// What the meeting becomes when `finish` misses that deadline: the
    /// transcript the live pass already wrote, and a record that says why
    /// there are no notes. The audio is deliberately not deleted.
    ///
    /// This record is the meeting's, and it stays. `Deadline.run` stops
    /// waiting for `finish`; it cannot stop it, so `finish` may still write
    /// afterwards — and it used to, over the top of this, leaving the panel
    /// saying "Writing the notes took too long" while a different record
    /// sat on disk with `incomplete` gone and the audio deleted. The late
    /// record is also the worse one: its summary request was cancelled with
    /// the task, so it says "brain unavailable" where this one says the
    /// truth about what happened. `recordClaim` gives the file one owner
    /// (see `RecordClaim`); the writes below are behind it.
    func transcriptOnlyOutcome(reason: String) -> MeetingSummary.Outcome {
        ticker?.cancel(); ticker = nil
        levelTimer?.invalidate(); levelTimer = nil
        recorder.stop()
        callSpeakers?.stopSoon()
        let segments = transcriber.timeline
        var record = MeetingRecord(startedAt: recorder.epoch, durationSeconds: recorder.elapsed,
                                   folder: folder.path, speakers: Timeline.speakerNumbers(segments),
                                   driftNote: recorder.drift.note, summaryFailure: reason,
                                   bookmarks: Bookmarks.labelled(bookmarks, in: segments),
                                   offTheRecord: recorder.pauses.spans)
        record.captures = captures
        record.callApp = callApp
        record.calendarSeries = calendarSeries
        record.incomplete = true
        let url = folder.appendingPathComponent("meeting.json")
        // The other ordering: `finish` wrote in the moments before the box
        // settled, so its record — complete, with its notes — is already
        // there. Then this one is the worse of the two and the honest thing
        // is to show what is on disk rather than replace it and report a
        // failure the user does not have.
        guard recordClaim.claim() else {
            let existing = (try? MeetingRecord.load(url)) ?? record
            Log.write("meeting: finish finished as the deadline fired; its record stands")
            return MeetingSummary.Outcome(
                record: existing,
                summaryURL: existing.summaryFile.map { folder.appendingPathComponent($0) },
                recordURL: url,
                message: existing.summarised ? "Notes written." : "Transcript saved.")
        }
        if let data = try? record.json() {
            try? data.write(to: url)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        Log.write("meeting: \(reason) — transcript kept (\(segments.count) lines), audio kept")
        return MeetingSummary.Outcome(record: record, summaryURL: nil, recordURL: url,
                                      message: "Transcript saved. Writing the notes took too long, so there are none.")
    }

    /// The app is quitting mid-meeting: close the WAVs (headers patched, so
    /// they play), keep what the live pass already wrote to transcript.txt,
    /// and leave a `meeting.json` that says the meeting is incomplete — so
    /// the Meetings pane lists it and nothing looks like finished notes.
    func abandon() {
        ticker?.cancel(); ticker = nil
        levelTimer?.invalidate(); levelTimer = nil
        let wasRecording = recorder.isRecording
        recorder.stop()
        callSpeakers?.stopSoon()
        // Stopped by `stopRecording` but `finish` not yet begun (the clip
        // and the captions are being wound up): as incomplete as a quit
        // mid-recording, and kept the same way.
        guard wasRecording || (recordingStopped && !finishBegan) else { return }
        var record = MeetingRecord(startedAt: recorder.epoch, durationSeconds: recorder.elapsed, folder: folder.path,
                                   summaryFailure: "Moe quit while the meeting was being recorded",
                                   bookmarks: bookmarks, offTheRecord: recorder.pauses.spans)
        record.incomplete = true
        let url = folder.appendingPathComponent("meeting.json")
        // The same one-owner rule, for completeness: quitting mid-meeting
        // means `finish` never ran, so this always wins — but the file has
        // one writer either way.
        guard recordClaim.claim() else {
            Log.write("meeting: abandoned, but the record already had an owner; left as it is")
            return
        }
        if let data = try? record.json() {
            try? data.write(to: url)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        Log.write("meeting: abandoned after \(Timeline.clock(recorder.elapsed)) (incomplete)")
    }

    // MARK: - Whose assistant

    /// The user's first name from Hermes's USER.md (`$HERMES_HOME` or
    /// ~/.hermes), for "<Name>'s assistant is taking notes". Read, never
    /// written: memory files are Hermes's.
    static func ownerName() -> String? {
        let url = hermesHome().appendingPathComponent("memories/USER.md")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return MeetingOwner.name(fromUserMD: text)
    }

    /// `telegram:<own id>` when Hermes has a Telegram bot and an allowed
    /// user (its `.env`), else nil. Read only.
    static func telegramSelfTarget() -> String? {
        let url = hermesHome().appendingPathComponent(".env")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return TelegramSelf.target(envText: text)
    }

    static func hermesHome() -> URL {
        HermesHome.resolve(env: ProcessInfo.processInfo.environment["HERMES_HOME"],
                           userHome: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    // MARK: - Permission

    /// System Settings › Privacy & Security › Screen & System Audio
    /// Recording. The grant is "System Audio Recording Only"; the pane is
    /// shared with Screen Recording.
    static let audioCaptureSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!

    static func openAudioCaptureSettings() {
        NSWorkspace.shared.open(audioCaptureSettingsURL)
    }
}

/// `CallSwitch` behind a lock, for the call-window reader's queue.
final class CallSwitchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var rule = CallSwitch()
    func observe(_ key: String?, at t: Double) -> CallSwitch.Switch? {
        lock.lock(); defer { lock.unlock() }
        return rule.observe(key, at: t)
    }
}
